# Scoped updates for the active Rust API and PDF worker.
function Get-TransitionPath([string]$Name) {
    return Join-Path (Join-Path $env:LOCALAPPDATA 'FirecrawlLocal') $Name
}

function Get-TransitionImageId([string]$Image) {
    $id = Invoke-McpDocker -Arguments @('image','inspect','--format','{{.Id}}',$Image)
    if ($id -cnotmatch '^sha256:[0-9a-f]{64}$') { throw 'Invalid transition image identity.' }
    return $id
}

function Get-AcceptedCandidateImage([string]$Image,[string]$Digest) {
    if ($Digest -cnotmatch '^sha256:[0-9a-f]{64}$') { throw 'Explicit accepted image digest required.' }
    $raw = Invoke-McpDocker -Arguments @('image','inspect','--format','{{.Id}}|{{json .RepoDigests}}',$Image)
    $parts = $raw.Split('|',2)
    if ($parts.Count -ne 2 -or $parts[0] -cnotmatch '^sha256:[0-9a-f]{64}$') { throw 'Candidate image identity invalid.' }
    $digests = @($parts[1] | ConvertFrom-Json)
    $repo = $Image -replace ':latest$',''
    if ($parts[0] -cne $Digest -and $digests -cnotcontains "$repo@$Digest") { throw 'Candidate differs from accepted image.' }
    return $parts[0]
}

function Assert-TransitionSource([string]$ProjectRoot,[string]$Revision) {
    if ($Revision -cnotmatch '^[0-9a-f]{40}$') { throw 'Explicit accepted source revision required.' }
    $dirty = @(& git -C $ProjectRoot status --porcelain)
    if ($LASTEXITCODE -ne 0 -or $dirty.Count -ne 0) { throw 'Use a clean reviewed checkout.' }
    $branch = & git -C $ProjectRoot branch --show-current
    if ($LASTEXITCODE -ne 0 -or $branch -cne 'main') { throw 'Use reviewed main.' }
    & git -C $ProjectRoot merge-base --is-ancestor $Revision HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Accepted revision is not an ancestor of main.' }
    # All files copied into either tested release image must match the
    # accepted revision. Other scripts/docs/config may have advanced.
    & git -C $ProjectRoot diff --quiet $Revision HEAD -- research/Dockerfile.rust-table-ci ':(glob)research/*.rs' ':(glob)research/*.patch' research/job-store public/Dockerfile.mcp public/package.json public/package-lock.json public/mcp-api-env.mjs public/mcp-api-bootstrap.mjs
    if ($LASTEXITCODE -ne 0) { throw 'Release runtime inputs differ from accepted revision; re-test required.' }
}

function Set-TransitionTag([string]$Id,[string]$Tag) {
    $null = Invoke-McpDocker -Arguments @('image','tag',$Id,$Tag)
    if ((Get-TransitionImageId $Tag) -cne $Id) { throw 'Transition image tag verification failed.' }
}

function Get-TransitionService([string]$Service) {
    if ($Service -cnotin @('api','pdf-ocr')) { throw 'Unreviewed transition service.' }
    $name = "firecrawl-$Service-1"
    $found = @(Invoke-McpDocker -Arguments @('container','ls','--all','--filter',"name=^/$name$",'--format','{{.Names}}'))
    if ($found.Count -eq 0 -or ($found.Count -eq 1 -and -not $found[0])) { return $null }
    if ($found.Count -ne 1 -or $found[0] -cne $name) { throw 'Ambiguous transition service.' }
    $format = '{{.Id}}|{{.Image}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{.State.Running}}'
    $parts = (Invoke-McpDocker -Arguments @('inspect','--format',$format,$name)).Split('|')
    if ($parts.Count -ne 5 -or $parts[0] -cnotmatch '^[0-9a-f]{64}$' -or $parts[1] -cnotmatch '^sha256:[0-9a-f]{64}$' -or
        $parts[2] -cne 'firecrawl' -or $parts[3] -cne $Service -or $parts[4] -cnotin @('true','false')) { throw 'Unreviewed production service identity.' }
    return @{id=$parts[0];image=$parts[1];running=($parts[4] -ceq 'true')}
}

function Stop-TransitionService([string]$Service) {
    $state = Get-TransitionService $Service
    if ($null -ne $state -and $state.running) {
        $null = Invoke-McpDocker -Arguments @('stop','--time','90',$state.id) -TimeoutSeconds 105
        if ((Get-TransitionService $Service).running) { throw 'Transition stop failed.' }
    }
}

function Start-OriginalTransitionService([string]$Service,[string]$Id,[string]$Image) {
    $state = Get-TransitionService $Service
    if ($null -eq $state -or $state.id -cne $Id -or $state.image -cne $Image) { throw 'Original rollback container missing or replaced.' }
    if (-not $state.running) { $null = Invoke-McpDocker -Arguments @('start',$Id) }
    if (-not (Get-TransitionService $Service).running) { throw 'Original rollback container did not start.' }
}

function Get-RustRuntimeJournal {
    $path = Get-TransitionPath 'rust-transition.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Rust runtime journal unavailable.' }
    $journal = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
    if ($journal.schema -ne 1 -or $journal.revision -cnotmatch '^[a-f0-9]{40}$' -or
        $journal.candidate -isnot [System.Collections.IDictionary]) { throw 'Invalid Rust runtime journal.' }
    $candidate = [ordered]@{}
    foreach ($service in @('api','pdf-ocr')) {
        $image = $journal.candidate[$service]
        if ($image -cnotmatch '^sha256:[a-f0-9]{64}$') { throw 'Invalid Rust runtime image identity.' }
        $candidate[$service] = $image
    }
    # Accept earlier journals and persist only the Rust image identities on update.
    return [ordered]@{schema=1;revision=$journal.revision;candidate=$candidate}
}

function Get-RustStoppedQueueCount {
    # Only the stopped production Rust database, no network and no payload.
    # The pinned Node image is already used by rust-init. Read-only SQLite
    # connection and volume; do not acquire the normal worker's write lock.
    $code = @'
const { DatabaseSync } = require('node:sqlite');
const fs = require('node:fs');
const path = '/state/jobs.sqlite';
if (!fs.existsSync(path)) process.exit(1);
const hasWalState = fs.existsSync(path + '-wal') || fs.existsSync(path + '-shm');
// A cleanly stopped WAL database has no companion files. SQLite otherwise
// needs a writable directory to create a shared-memory file even for reads.
const source = hasWalState ? path : 'file:/state/jobs.sqlite?mode=ro&immutable=1';
const db = new DatabaseSync(source, { readOnly: true });
const { n } = db.prepare("SELECT count(*) AS n FROM jobs WHERE status='scraping'").get();
db.close();
if (!Number.isSafeInteger(n) || n < 0) process.exit(1);
console.log(n);
'@
    $count = Invoke-McpDocker -Arguments @('run','--rm','--pull','never','--network','none','--read-only','--cap-drop','ALL','--security-opt','no-new-privileges:true','--user','65532:65532','--mount','type=volume,source=firecrawl_rust-jobs,target=/state,readonly','node:26.13.1-alpine@sha256:6bd9ab43c0ec0190ca7b2d193906cb8b7edf6e7f4afa43ddeccd6452710bffb5','node','--no-warnings','-e',$code) -TimeoutSeconds 30
    if ($count -cnotmatch '^[0-9]{1,18}$') { throw 'Invalid Rust queue count.' }
    return [int64]$count
}

function Assert-RustLocalClient([string]$ProjectRoot) {
    $authReady=$false
    for ($i=0;$i -lt 15;$i++) {
        try {
            $unauth=Invoke-WebRequest -Uri 'http://127.0.0.1:3002/health' -TimeoutSec 3 -MaximumRedirection 0 -SkipHttpErrorCheck
            if ($unauth.StatusCode -eq 401) { $authReady=$true;break }
            if ($unauth.StatusCode -eq 200) { throw 'Unexpected unauthenticated health success.' }
        } catch {
            if ($_.Exception.Message -ceq 'Unexpected unauthenticated health success.') { throw }
        }
        Start-Sleep -Seconds 1
    }
    if (-not $authReady) { throw 'Rust loopback authentication check failed.' }
    & node (Join-Path $ProjectRoot 'local-mcp/verify-rust-client.mjs')
    if ($LASTEXITCODE -ne 0) { throw 'Actual local Rust client test failed.' }
}

function Restart-RustRuntimeService([string[]]$ComposeArguments,[string]$ProjectRoot,[string]$Service,[string]$Repository,[string]$Image) {
    Set-TransitionTag -Id $Image -Tag "${Repository}:local"
    $null=Invoke-McpDocker -Arguments ($ComposeArguments+@('up','-d','--no-deps','--no-build','--pull','never','--force-recreate',$Service)) -TimeoutSeconds 120
    $state=Get-TransitionService $Service
    if ($null -eq $state -or -not $state.running -or $state.image -cne $Image) { throw 'Unexpected running Rust image.' }
    if ($Service -ceq 'api') {
        Assert-RustLocalClient -ProjectRoot $ProjectRoot
        return
    }
    $probe=@'
for(let i=0;i<8;i++){
  try{
    const r=await fetch('http://pdf-ocr:3000/health',{redirect:'error',signal:AbortSignal.timeout(1500)});
    const data=await r.json();
    if(r.status===200&&data.status==='ok'&&data.research===true){console.log('HEALTH_OK');process.exit(0);}
  }catch{}
  await new Promise(resolve=>setTimeout(resolve,500));
}
process.exit(1);
'@
    $result=Invoke-McpDocker -Arguments @('run','--rm','--pull','never','--network','firecrawl_rust_documents','--read-only','--cap-drop','ALL','--security-opt','no-new-privileges:true','--memory','64m','--memory-swap','64m','--cpus','0.25','--pids-limit','32','--user','65532:65532','node:26.13.1-alpine@sha256:6bd9ab43c0ec0190ca7b2d193906cb8b7edf6e7f4afa43ddeccd6452710bffb5','node','--input-type=module','-e',$probe) -TimeoutSeconds 27
    if ($result -cne 'HEALTH_OK') { throw 'Private PDF service health was not verified.' }
}


# The successfully promoted candidate already has its permanent local tag.
# Only remove the exact staging alias, never the active image or a container.
function Release-RustStagingAlias([string]$Repository,[string]$Image) {
    $PreviousExit=$global:LASTEXITCODE
    try {
        if ($Repository -cnotin @('firecrawl-rust-api','firecrawl-rust-document') -or $Image -cnotmatch '^sha256:[a-f0-9]{64}$') { throw 'Unexpected staging identity.' }
        $Alias="${Repository}:staged"
        if ((Get-TransitionImageId "${Repository}:local") -cne $Image -or (Get-TransitionImageId $Alias) -cne $Image) { throw 'Staging alias changed.' }
        $Users=Invoke-McpDocker -Arguments @('ps','-a','--format','{{.Image}}')
        if (@($Users -split '\r?\n' | Where-Object { $_ -cin @($Alias,"docker.io/library/$Alias","library/$Alias") }).Count) { throw 'A container still references the staging alias.' }
        $null=Invoke-McpDocker -Arguments @('image','rm','--no-prune',$Alias)
        Write-Verbose 'Promoted staging alias released.'
    } catch { Write-Warning 'Staging alias retained: cleanup not verified.' }
    finally { $global:LASTEXITCODE=$PreviousExit }
}

function Invoke-RustRuntimeUpdate([string[]]$ComposeArguments,[string]$ProjectRoot,[string]$Service,[string]$Revision,[string]$Digest) {
    $ErrorActionPreference='Stop'
    if ($Service -cnotin @('api','pdf-ocr')) { throw 'Unreviewed Rust update service.' }
    $isApi=$Service -ceq 'api'
    $repository=if($isApi){'firecrawl-rust-api'}else{'firecrawl-rust-document'}
    Assert-TransitionSource -ProjectRoot $ProjectRoot -Revision $Revision
    if ((Get-Content -LiteralPath (Get-TransitionPath 'rust-transition.lock') -Raw).Trim() -cne 'rust-active-v1') { throw 'Active Rust is required for a runtime update.' }
    $journal=Get-RustRuntimeJournal
    $baseline=Get-TransitionService $Service
    if ($null -eq $baseline -or -not $baseline.running -or $baseline.image -cne $journal.candidate[$Service] -or
        (Get-TransitionImageId "${repository}:local") -cne $baseline.image) { throw 'Rust baseline identity is unavailable.' }
    $candidate=Get-AcceptedCandidateImage "${repository}:staged" $Digest
    if ($candidate -ceq $baseline.image) { throw 'The staged image already serves production.' }
    $null=Invoke-McpDocker -Arguments ($ComposeArguments+@('config','--quiet'))
    if (-not $isApi) {
        $network=Invoke-McpDocker -Arguments @('network','inspect','--format','{{.Internal}}','firecrawl_rust_documents')
        if ($network -cne 'true') { throw 'PDF service network is not private.' }
    }
    $null=Invoke-McpDocker -Arguments @('scout','cves','--only-severity','critical,high','--only-fixed','--exit-code',"local://$candidate") -TimeoutSeconds 300
    if (-not $isApi) {
        $activity=Invoke-McpDocker -Arguments @('top','firecrawl-pdf-ocr-1','-eo','pid,comm') -TimeoutSeconds 10
        if (@($activity -split '\r?\n').Count -ne 2 -or $activity -cnotmatch 'pdf-ocr-service$') { throw 'The PDF worker appears busy.' }
    }
    Set-TransitionTag -Id $baseline.image -Tag "${repository}:staged-rollback"
    $journalPath=Get-TransitionPath 'rust-transition.json'
    $temp="$journalPath.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $journal.candidate[$Service]=$candidate
        [IO.File]::WriteAllText($temp,($journal | ConvertTo-Json -Depth 8),[Text.UTF8Encoding]::new($false))
        if ($isApi) {
            try {
                Stop-TransitionService api
                if ((Get-RustStoppedQueueCount) -ne 0) { throw 'Rust still has active durable jobs.' }
            } catch {
                Start-OriginalTransitionService -Service api -Id $baseline.id -Image $baseline.image
                throw 'Rust durable jobs were not verified idle; the original API was resumed.'
            }
        }
        $restart=@{ComposeArguments=$ComposeArguments;ProjectRoot=$ProjectRoot;Service=$Service;Repository=$repository}
        try {
            Restart-RustRuntimeService @restart -Image $candidate
            [IO.File]::Move($temp,$journalPath,$true)
        } catch {
            Restart-RustRuntimeService @restart -Image $baseline.image
            if ($isApi) { throw 'API update failed; original Rust API verified.' }
            throw 'PDF update failed; original PDF service verified.'
        }
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
    }
    $Retention = Release-FirecrawlRollbackImage -RollbackTag "${repository}:staged-rollback" -RollbackId $baseline.image
    Write-Verbose "RUST_TEMPORARY_ROLLBACK_RETENTION=$Retention"
    Release-RustStagingAlias -Repository $repository -Image $candidate
    if ($isApi) { 'RUST_API_ONLY_UPDATE_VERIFIED' } else { 'RUST_PDF_ONLY_UPDATE_VERIFIED' }
}
