# Synthetic boundaries. No real Docker, credentials, or production state.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../research/rust-transition.ps1')
$script:mockId='sha256:'+('a'*64)
$script:mockDigest='sha256:'+('b'*64)
function Invoke-McpDocker {
    param([string[]]$Arguments,[int]$TimeoutSeconds=1800)
    if ($Arguments[0] -ceq 'image' -and $Arguments[1] -ceq 'inspect') {
        if ($Arguments[3] -ceq '{{.Id}}|{{json .RepoDigests}}') { return "$script:mockId|[""firecrawl-rust-canary-rust-api@$script:mockDigest""]" }
        return $script:mockId
    }
    if ($Arguments[0] -ceq 'run') {
        if ($Arguments -cnotcontains 'type=volume,source=firecrawl_rust-jobs,target=/state,readonly' -or $Arguments -cnotcontains 'none' -or $Arguments -cnotcontains '--read-only') { throw 'Unsafe queue inspection.' }
        return '0'
    }
    throw 'Unexpected synthetic Docker operation.'
}
if ((Get-AcceptedCandidateImage 'firecrawl-rust-canary-rust-api:latest' $script:mockDigest) -cne $script:mockId) { throw 'Accepted digest not resolved.' }
try { Get-AcceptedCandidateImage 'firecrawl-rust-canary-rust-api:latest' ('sha256:'+('c'*64));throw 'Wrong digest accepted.' }
catch { if ($_.Exception.Message -cne 'Candidate differs from accepted image.') { throw } }
if ((Get-RustStoppedQueueCount) -ne 0) { throw 'Queue fixture failed.' }
$source=Get-Content -LiteralPath (Join-Path $PSScriptRoot '../research/rust-transition.ps1') -Raw
if ($source -match '--remove-orphans|--volumes|volume\s+rm|compose.+down') { throw 'Destructive transition command.' }
'RUST_UPDATE_BOUNDARY_FIXTURE_PASS'

# Exercise scoped Rust updates and same-engine rollback against synthetic identities.
$root=Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
$script:events=[Collections.Generic.List[string]]::new()
$script:states=@{}
$script:tags=@{}
$script:jobs=1
$candidate=@{api=('sha256:'+('a'*64));'pdf-ocr'=('sha256:'+('c'*64))}
$journal=@{schema=1;revision=('e'*40);legacy=@{synthetic=$true};candidate=$candidate + @{mcp=('sha256:'+('b'*64))}}
function Get-TransitionPath([string]$Name) { Join-Path $root $Name }
function Get-TransitionService([string]$Service) { return $script:states[$Service] }
function Stop-TransitionService([string]$Service) {
    $script:events.Add("stop:$Service")
    if ($null -ne $script:states[$Service]) { $script:states[$Service].running=$false }
}
function Start-OriginalTransitionService([string]$Service,[string]$Id,[string]$Image) {
    $state=$script:states[$Service]
    if ($state.id -cne $Id -or $state.image -cne $Image) { throw 'Synthetic identity mismatch.' }
    $script:events.Add("original:$Service")
    $state.running=$true
}
function Get-TransitionImageId([string]$Image) { return $script:tags[$Image] }
function Set-TransitionTag([string]$Id,[string]$Tag) { $script:events.Add("tag:$Tag");$script:tags[$Tag]=$Id }
function Get-RustStoppedQueueCount {
    $script:events.Add('rust-queue-count')
    return $script:jobs
}
try {
    & {
        $baseImage=$candidate['pdf-ocr']
        $newImage='sha256:'+('7'*64)
        $repository='firecrawl-rust-document'
        $script:states['pdf-ocr']=@{id=('c'*64);image=$baseImage;running=$true}
        $script:tags['firecrawl-rust-document:local']=$baseImage
        Set-Content -LiteralPath (Get-TransitionPath 'rust-transition.lock') -Value 'rust-active-v1'
        $journal | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Get-TransitionPath 'rust-transition.json')
        function Assert-TransitionSource {
            param($ProjectRoot,$Revision)
            if ($ProjectRoot -cne 'synthetic' -or $Revision -cne $journal.revision) { throw 'Incorrect release source.' }
        }
        function Get-AcceptedCandidateImage([string]$Image,[string]$Digest) {
            if ($Image -cne "${repository}:staged" -or $Digest -cne $newImage) { throw 'Wrong accepted image.' }
            return $newImage
        }
        function Invoke-McpDocker {
            param([string[]]$Arguments,[int]$TimeoutSeconds=1800)
            $script:events.Add($Arguments[0])
            switch ($Arguments[0]) {
                'compose' { if ($Arguments[-1] -cne '--quiet') { throw 'Unexpected Compose call.' }; return '' }
                'network' { return 'true' }
                'scout' { if ($Arguments[-1] -cne "local://$newImage") { throw 'Wrong scanned image.' }; return '' }
                'top' { return "PID COMMAND`n123 pdf-ocr-service" }
                default { throw 'Unreviewed PDF operation.' }
            }
        }
        function Release-FirecrawlRollbackImage {
            param([string]$RollbackTag,[string]$RollbackId)
            if ($RollbackTag -cne "${repository}:staged-rollback" -or $RollbackId -cne $baseImage) { throw 'Incorrect release scope.' }
            $service = if ($repository -ceq 'firecrawl-rust-api') { 'api' } else { 'pdf-ocr' }
            if ((Get-RustRuntimeJournal).candidate[$service] -cne $newImage) { throw 'Released before journal commit.' }
            $script:events.Add("release:$RollbackTag")
            return 'released'
        }
        function Release-RustStagingAlias {
            param([string]$Repository,[string]$Image)
            if ($Repository -cne $repository -or $Image -cne $newImage) { throw 'Incorrect staging release scope.' }
            $service=if ($Repository -ceq 'firecrawl-rust-api') { 'api' } else { 'pdf-ocr' }
            if ((Get-RustRuntimeJournal).candidate[$service] -cne $newImage) { throw 'Staging released before journal commit.' }
            $script:events.Add("unstage:$Repository")
        }
        function Restart-RustRuntimeService {
            param($ComposeArguments,$ProjectRoot,$Service,$Repository,[string]$Image)
            $script:events.Add("restart:$Image")
            if ($Service -cnotin @('api','pdf-ocr')) { throw 'Wrong update service.' }
            if ($failHealth -and $Image -ceq $newImage) { throw 'Synthetic health failure.' }
        }
        $script:events.Clear()
        $failHealth=$true
        try {
            Invoke-RustRuntimeUpdate -ComposeArguments @('compose') -ProjectRoot synthetic -Service pdf-ocr -Revision $journal.revision -Digest $newImage
            throw 'Unhealthy OCR update accepted.'
        } catch { if ($_.Exception.Message -cne 'PDF update failed; original PDF service verified.') { throw } }
        if ((Get-RustRuntimeJournal).candidate['pdf-ocr'] -cne $baseImage -or
            ($script:events -join ',') -cne "compose,network,scout,top,tag:firecrawl-rust-document:staged-rollback,restart:$newImage,restart:$baseImage") {
            throw 'Failed PDF update did not preserve the original service and journal.'
        }
        $script:events.Clear()
        $failHealth=$false
        $receipt=Invoke-RustRuntimeUpdate -ComposeArguments @('compose') -ProjectRoot synthetic -Service pdf-ocr -Revision $journal.revision -Digest $newImage
        if ($receipt -cne 'RUST_PDF_ONLY_UPDATE_VERIFIED' -or (Get-RustRuntimeJournal).candidate['pdf-ocr'] -cne $newImage -or
            ($script:events -join ',') -cne "compose,network,scout,top,tag:firecrawl-rust-document:staged-rollback,restart:$newImage,release:firecrawl-rust-document:staged-rollback,unstage:firecrawl-rust-document") {
            throw 'PDF update verification or journal commit failed.'
        }
        $written=Get-Content -LiteralPath (Get-TransitionPath 'rust-transition.json') -Raw | ConvertFrom-Json -AsHashtable
        if ($written.Contains('legacy') -or $written.candidate.Contains('mcp')) { throw 'Retired journal data survived a successful update.' }
        'RUST_DOCUMENT_UPDATE_FIXTURE_PASS'

        $script:events.Clear()
        $repository='firecrawl-rust-api'
        $newImage='sha256:'+('8'*64)
        $baseImage=$candidate.api
        $script:states.api=@{id=('a'*64);image=$baseImage;running=$true}
        $script:tags['firecrawl-rust-api:local']=$baseImage
        $script:jobs=1
        try {
            Invoke-RustRuntimeUpdate -ComposeArguments @('compose') -ProjectRoot synthetic -Service api -Revision $journal.revision -Digest $newImage
            throw 'API updated with active jobs.'
        } catch { if ($_.Exception.Message -cne 'Rust durable jobs were not verified idle; the original API was resumed.') { throw } }
        if (-not $script:states.api.running -or (Get-RustRuntimeJournal).candidate.api -cne $baseImage -or
            ($script:events -join ',') -cne 'compose,scout,tag:firecrawl-rust-api:staged-rollback,stop:api,rust-queue-count,original:api') {
            throw 'API update did not preserve active jobs.'
        }
        $script:events.Clear()
        $script:jobs=0
        $receipt=Invoke-RustRuntimeUpdate -ComposeArguments @('compose') -ProjectRoot synthetic -Service api -Revision $journal.revision -Digest $newImage
        if ($receipt -cne 'RUST_API_ONLY_UPDATE_VERIFIED' -or (Get-RustRuntimeJournal).candidate.api -cne $newImage -or
            ($script:events -join ',') -cne "compose,scout,tag:firecrawl-rust-api:staged-rollback,stop:api,rust-queue-count,restart:$newImage,release:firecrawl-rust-api:staged-rollback,unstage:firecrawl-rust-api") {
            throw 'API update verification or journal commit failed.'
        }
        'RUST_API_UPDATE_FIXTURE_PASS'
    }
} finally { Remove-Item -LiteralPath $root -Recurse -Force }

& {
    $Source=Join-Path (Split-Path $PSScriptRoot -Parent) 'research/rust-transition.ps1'
    $Ast=[System.Management.Automation.Language.Parser]::ParseFile($Source,[ref]$null,[ref]$null)
    $Fn=$Ast.Find({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Release-RustStagingAlias'},$true)
    if (-not $Fn) { throw 'Missing staging cleanup function.' }
    . ([scriptblock]::Create($Fn.Extent.Text))
$global:LASTEXITCODE=0
    $script:TestImage='sha256:'+('a'*64)
    $script:AliasImage=$script:TestImage
    $script:RefUsers=''
    $script:Removed=0
    function Get-TransitionImageId([string]$Tag) {
        if ($Tag -ceq 'firecrawl-rust-document:local') { return $script:TestImage }
        if ($Tag -ceq 'firecrawl-rust-document:staged') { return $script:AliasImage }
        throw 'Unexpected alias'
    }
    function Invoke-McpDocker {
        param([string[]]$Arguments)
        if ($Arguments[0] -ceq 'ps') { return $script:RefUsers }
        if (($Arguments -join ' ') -cne 'image rm --no-prune firecrawl-rust-document:staged') { throw 'Unsafe alias removal.' }
        $script:Removed++
    }
    $script:AliasImage='sha256:'+('b'*64)
    Release-RustStagingAlias firecrawl-rust-document $script:TestImage
    $script:AliasImage=$script:TestImage
    $script:RefUsers='firecrawl-rust-document:staged'
    Release-RustStagingAlias firecrawl-rust-document $script:TestImage
    if ($script:Removed -ne 0) { throw 'Changed or referenced alias removed.' }
    $script:RefUsers='firecrawl-rust-document:local'
    Release-RustStagingAlias firecrawl-rust-document $script:TestImage
    if ($script:Removed -ne 1) { throw 'Promoted staging alias not released.' }
}
