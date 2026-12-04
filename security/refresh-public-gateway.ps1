# Docker Desktop may report a Windows bind as its Linux VM alias.
# Accept only the exact normalized reviewed host path, never a substring match.
function ConvertTo-FirecrawlGatewayBindPath {
    param([Parameter(Mandatory)][string]$Path)
    $Value = $Path.Replace('\','/')
    if ($Value -match '^/run/desktop/mnt/host/([a-zA-Z])/(.+)$') {
        $Value = $Matches[1] + ':/' + $Matches[2]
    }
    if ($Value -notmatch '^[a-zA-Z]:/.+' -or $Value -match '(?:^|/)\.\.?(?:/|$)') {
        throw 'Unexpected gateway host bind path.'
    }
    return $Value.TrimEnd('/').ToLowerInvariant()
}

# Secure one-service promotion for the public Firecrawl gateway.
# Secrets stay in Docker's env_file and Cloudflare Access; never print their values.
function Invoke-FirecrawlPublicGatewayRefresh {
    param(
        [Parameter(Mandatory)][string[]]$ComposeArguments,
        [Parameter(Mandatory)][string]$ProjectRoot
    )
    $Container = 'firecrawl-gateway-1'
    $TargetImage = 'firecrawl-gateway:local'
    $Unrelated = [ordered]@{}
    foreach ($Name in @('firecrawl-api-1','firecrawl-redis-1','firecrawl-rabbitmq-1',
                        'firecrawl-nuq-postgres-1','firecrawl-searxng-1','firecrawl-searxng-proxy-1',
                        'firecrawl-mcp-1')) {
        $Id = (& docker inspect --format '{{.Id}}' $Name)
        if ($LASTEXITCODE -ne 0 -or [string]$Id -cnotmatch '^[a-f0-9]{64}$') {
            throw "Unrelated service unavailable: $Name"
        }
        $Unrelated[$Name] = [string]$Id
    }
    $OldId = Get-FirecrawlRunningImage -Container $Container
    $null = Get-FirecrawlPinnedNodeVersion -Dockerfile (Join-Path $ProjectRoot 'public\Dockerfile.gateway')
    # Compare effective gateway environment against the live gateway *locally*.
    # Do not emit effective Compose config: it contains ignored OAuth/Access values.
    $EffectiveJson = (& docker @ComposeArguments config --format json | Out-String)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve reviewed gateway Compose config.' }
    $Effective = $EffectiveJson | ConvertFrom-Json -Depth 80
    $GatewayCfg = $Effective.services.gateway
    if ($null -eq $GatewayCfg -or
        $null -eq $GatewayCfg.environment -or
        $null -eq $GatewayCfg.networks.edge) {
        throw 'Expected public gateway env and edge networking missing from Compose config.'
    }
    $ExistingJson = (& docker inspect --format '{{json .Config.Env}}' $Container | Out-String)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect live public gateway environment.' }
    $RunningEnvItems = ConvertFrom-Json -InputObject $ExistingJson -Depth 10
    $RunningEnv = @{}
    foreach ($Item in @($RunningEnvItems)) {
        $Parts = ([string]$Item).Split('=',2)
        if ($Parts.Count -eq 2) { $RunningEnv[[string]$Parts[0]] = [string]$Parts[1] }
    }
    $EnvProperties = @($GatewayCfg.environment.PSObject.Properties)
    if ($EnvProperties.Count -lt 5) { throw 'Expected gateway env configuration missing.' }
    foreach ($Property in $EnvProperties) {
        $Key = [string]$Property.Name
        # The sole authorized change is the addition of the metadata-only report.
        # Preserve all other tools, credential values, upstream and policy settings.
        if ($Key -ceq 'ALLOWED_TOOLS' -and $RunningEnv.ContainsKey($Key)) {
            $Before = @(([string]$RunningEnv[$Key]).Split(','))
            $After = @(([string]$Property.Value).Split(','))
            if ('tool_usage' -cnotin $Before -and
                $After.Count -eq ($Before.Count + 1) -and
                @($After | Where-Object { $_ -ceq 'tool_usage' }).Count -eq 1 -and
                ((@($After | Where-Object { $_ -cne 'tool_usage' }) -join ',') -ceq ($Before -join ','))) {
                continue
            }
        }
        if (-not $RunningEnv.ContainsKey($Key) -or
            [string]$RunningEnv[$Key] -cne [string]$Property.Value) {
            # Key names only. Neither secret values nor JSON contents are logged.
            throw "Gateway environment is not unchanged at key $Key. Refusing deployment."
        }
    }
    $ExistingBind = (& docker inspect --format '{{range .Mounts}}{{if eq .Destination "/app"}}{{.Source}}{{end}}{{end}}' $Container)
    $ExpectedBind = ConvertTo-FirecrawlGatewayBindPath -Path (Join-Path $ProjectRoot 'public\gateway')
    if ($LASTEXITCODE -ne 0 -or (ConvertTo-FirecrawlGatewayBindPath -Path ([string]$ExistingBind)) -cne $ExpectedBind) {
        throw 'Existing gateway source bind does not match the reviewed location.'
    }
    $Rollback = Save-FirecrawlRollbackImage -Container $Container -BaselineId $OldId -Repository 'firecrawl-gateway' -AllowMissing
    & docker @ComposeArguments build gateway
    if ($LASTEXITCODE -ne 0) { throw 'Gateway image build failed; existing gateway remains untouched.' }
    $CandidateId = (& docker image inspect --format '{{.Id}}' $TargetImage)
    if ($LASTEXITCODE -ne 0 -or [string]$CandidateId -cnotmatch '^sha256:[a-f0-9]{64}$') {
        throw 'Cannot inspect candidate gateway image.'
    }
    & docker scout cves --only-severity critical,high --only-fixed --exit-code --vex-location (Join-Path $PSScriptRoot 'vex/firecrawl-mcp.openvex.json') --vex-author 'firecrawl-local-mcp maintainers' ("local://" + $CandidateId) | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Scout rejected candidate gateway; old runtime untouched.' }
    $AfterScan = (& docker image inspect --format '{{.Id}}' $TargetImage)
    if ($LASTEXITCODE -ne 0 -or [string]$AfterScan -cne [string]$CandidateId) {
        throw 'Gateway candidate identity changed after scan.'
    }
    Assert-FirecrawlRollbackImage -Container $Container -BaselineId $OldId -RollbackTag $Rollback -RollbackId $OldId
    & docker @ComposeArguments up -d --no-deps --no-build --force-recreate gateway
    if ($LASTEXITCODE -ne 0) { throw 'Public gateway scoped deploy failed.' }
    $NewImage = (& docker inspect --format '{{.Image}}' $Container)
    if ($LASTEXITCODE -ne 0 -or [string]$NewImage -cne [string]$CandidateId) {
        throw 'Public gateway did not start reviewed candidate.'
    }
    $ActualBind = (& docker inspect --format '{{range .Mounts}}{{if eq .Destination "/app"}}{{.Source}}{{end}}{{end}}' $Container)
    if ($LASTEXITCODE -ne 0 -or (ConvertTo-FirecrawlGatewayBindPath -Path ([string]$ActualBind)) -cne $ExpectedBind) {
        throw 'Public gateway source mount changed during update.'
    }
    foreach ($Name in $Unrelated.Keys) {
        $AfterId = (& docker inspect --format '{{.Id}}' $Name)
        if ($LASTEXITCODE -ne 0 -or [string]$AfterId -cne [string]$Unrelated[$Name]) {
            throw "Unrelated container was recreated: $Name"
        }
    }
    # Authenticate is intentionally NOT exercised: Cloudflare Access must still
    # reject anonymous requests and expose its normal public discovery metadata.
    $SmokePassed = $false
    for ($Attempt = 0; $Attempt -lt 12; $Attempt++) {
        & node (Join-Path $ProjectRoot 'public\selftest.mjs') (Get-PublicUrl)
        if ($LASTEXITCODE -eq 0) { $SmokePassed = $true; break }
        Start-Sleep -Seconds 3
    }
    if (-not $SmokePassed) { throw 'Public gateway Access/OAuth self-test failed.' }
    $Retention = Release-FirecrawlRollbackImage -RollbackTag $Rollback -RollbackId $OldId
    "PUBLIC_GATEWAY_REFRESH_OK image=$CandidateId rollback=$Retention cloudflare_access_selftest=pass unrelated_container_ids_unchanged=true"
}
