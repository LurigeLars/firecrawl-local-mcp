# Behavior test: the three Playwright services share one fresh build, and a shared old image
# is released once the last service moves off it. Fake Docker; no real images are touched.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Repo = Split-Path $PSScriptRoot -Parent
$TempRoot = Join-Path ([IO.Path]::GetTempPath()) ('playwright-stage-' + [guid]::NewGuid().ToString('N'))
$OldLocal = $env:LOCALAPPDATA
try {
    New-Item -ItemType Directory -Path $TempRoot -Force | Out-Null
    $env:LOCALAPPDATA = $TempRoot
    . (Join-Path $Repo 'security/staged-playwright-image.ps1')
    foreach ($File in @('fc.ps1','security/staged-mcp-image.ps1','security/staged-playwright-image.ps1',
            'security/Dockerfile.playwright-security','compose.local.yaml','compose.public.yaml','upstream/firecrawl.json')) {
        $Path = Join-Path $TempRoot $File
        New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
        Set-Content -LiteralPath $Path -Value ('fixture:' + $File)
    }
    $Services = @('playwright-service','browser-session-service','playwright-public-proxy-service')
    $script:Tags = @{}
    $script:Running = @{}
    $script:Next = 0
    $script:Builds = 0
    function New-FakeId { $script:Next++; 'sha256:' + $script:Next.ToString('x64') }
    foreach ($S in $Services) { $Id = New-FakeId; $script:Tags["firecrawl-${S}:latest"] = $Id; $script:Running["firecrawl-$S-1"] = $Id }

    function Start-Sleep { }
    function Import-PublicProxyRuntimeSecrets { }
    function Invoke-PublicProxySmokeTest { }
    function Release-FirecrawlRollbackImage {
        param([string]$RollbackTag, [string]$RollbackId)
        if ($script:Tags[$RollbackTag] -cne $RollbackId) { throw 'Unexpected rollback identity.' }
        if (@($script:Running.Values) -ccontains $RollbackId) { return 'retained' }
        $script:Tags.Remove($RollbackTag); 'released'
    }
    function Invoke-McpDocker {
        param([string[]]$Arguments, [int]$TimeoutSeconds = 1800)
        $Last = [string]$Arguments[-1]
        if ($Arguments[0] -ceq 'inspect') {
            if ($Arguments -contains '{{.State.Running}}') { return 'true' }
            return $script:Running[$Last]
        }
        if ($Arguments[0] -ceq 'image' -and $Arguments[1] -ceq 'ls') {
            if ($Arguments -contains '--quiet') { if ($script:Tags.ContainsKey($Last)) { return $script:Tags[$Last] }; return '' }
            return (@($script:Tags.Values) + @($script:Running.Values) | Sort-Object -Unique) -join "`n"
        }
        if ($Arguments[0] -ceq 'image' -and $Arguments[1] -ceq 'tag') { $script:Tags[$Last] = [string]$Arguments[2]; return '' }
        if ($Arguments[0] -ceq 'image' -and $Arguments[1] -ceq 'inspect') { return $script:Tags[$Last] }
        if ($Arguments[0] -ceq 'scout') { return '' }
        if ($Arguments -contains 'build') {
            if ($Arguments -cnotcontains '--no-cache') { throw 'Fresh build must not use cache.' }
            $script:Builds++; $script:Tags["firecrawl-${Last}:latest"] = New-FakeId; return ''
        }
        if ($Arguments -contains '--force-recreate') { $script:Running["firecrawl-$Last-1"] = $script:Tags["firecrawl-${Last}:latest"]; return '' }
        throw "Unexpected fake Docker call: $($Arguments -join ' ')"
    }
    function Invoke-Cycle {
        foreach ($S in $Services) {
            $null = Invoke-PlaywrightStage -Action stage -Service $S -ComposeArguments @('compose') -ProjectRoot $TempRoot
            $null = Invoke-PlaywrightStage -Action deploy -Service $S -ComposeArguments @('compose') -ProjectRoot $TempRoot
        }
    }
    $Fresh = Join-Path $TempRoot 'FirecrawlLocal\staging\playwright-fresh-build.json'

    # Cycle 1: one build, three services on the same image, every old image released.
    Invoke-Cycle
    if ($script:Builds -ne 1) { throw "Expected one shared build, got $script:Builds." }
    if (@($script:Running.Values | Sort-Object -Unique).Count -ne 1) { throw 'Services do not share one image.' }
    if (@($script:Tags.Keys | Where-Object { $_ -match ':rollback-' }).Count -ne 0) { throw 'Cycle 1 rollback tags left behind.' }

    # Cycle 2 after the fresh window: rebuild once; the shared old image is released by the last service.
    $Old = (Get-Content -LiteralPath $Fresh -Raw | ConvertFrom-Json)
    $Old.built_utc = [DateTimeOffset]::UtcNow.AddHours(-7).ToString('o')
    Set-Content -LiteralPath $Fresh -Value ($Old | ConvertTo-Json -Depth 9)
    Invoke-Cycle
    if ($script:Builds -ne 2) { throw 'Expired fresh build was reused.' }
    if (@($script:Running.Values | Sort-Object -Unique).Count -ne 1) { throw 'Cycle 2 services do not share one image.' }
    if (@($script:Tags.Keys | Where-Object { $_ -match ':rollback-' }).Count -ne 0) { throw 'Shared old image not released.' }

    # Changed sources are never served from a previous build.
    Set-Content -LiteralPath (Join-Path $TempRoot 'compose.local.yaml') -Value 'fixture:changed'
    $null = Invoke-PlaywrightStage -Action stage -Service 'browser-session-service' -ComposeArguments @('compose') -ProjectRoot $TempRoot
    if ($script:Builds -ne 3) { throw 'Build with different sources was reused.' }
    'PLAYWRIGHT_SHARED_IMAGE_FIXTURE_PASS'
} finally {
    $env:LOCALAPPDATA = $OldLocal
    Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
