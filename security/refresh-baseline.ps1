# Shared baseline handling for the one-service refresh scripts.
# The running image is the baseline: it is read before the candidate is built, must
# not change while the candidate is built and scanned, and is kept under a rollback
# tag BEFORE any build or pull replaces its original tag, when available.
# Stateless refreshes may explicitly allow a missing image; stateful defaults stay strict.
function Get-FirecrawlRunningImage {
    param([Parameter(Mandatory)][string]$Container)
    $Id = [string](& docker inspect --format '{{.Image}}' $Container)
    if ($LASTEXITCODE -ne 0 -or $Id -cnotmatch '^sha256:[a-f0-9]{64}$') {
        throw "Cannot verify the running image of $Container."
    }
    return $Id
}

function Save-FirecrawlRollbackImage {
    param(
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$BaselineId,
        [Parameter(Mandatory)][string]$Repository,
        [switch]$AllowMissing
    )
    if ((Get-FirecrawlRunningImage -Container $Container) -cne $BaselineId) {
        throw "$Container changed while its candidate was staged; deployment aborted."
    }
    $Tag = "${Repository}:rollback-$($BaselineId.Substring(7, 12))"
    if ($AllowMissing) {
        $Available = @(& docker image ls --all --no-trunc --format '{{.ID}}')
        if ($LASTEXITCODE -ne 0) { throw 'Cannot enumerate local images; deployment aborted.' }
        if ($BaselineId -cnotin $Available) {
            Write-Warning 'Previous stateless image unavailable; no fast image rollback. Recover via a reviewed source revision.'
            return 'unavailable'
        }
    }
    & docker tag $BaselineId $Tag
    if ($LASTEXITCODE -ne 0) { throw "Cannot keep rollback image $Tag; deployment aborted." }
    $Retained = [string](& docker image inspect --format '{{.Id}}' $Tag)
    if ($LASTEXITCODE -ne 0 -or $Retained -cne $BaselineId) { throw 'Rollback tag verification failed.' }
    return $Tag
}

# Returns the reviewed Node version (vX.Y.Z) of a digest-pinned, npm-free Alpine Dockerfile.
function Get-FirecrawlPinnedNodeVersion {
    param([Parameter(Mandatory)][string]$Dockerfile)
    $Source = Get-Content -LiteralPath $Dockerfile -Raw
    $Pin = [regex]::Match($Source, '(?m)^FROM node:([0-9]+[.][0-9]+[.][0-9]+)-alpine(?:[0-9]+[.][0-9]+)?@sha256:[a-f0-9]{64}\s*$')
    if (-not $Pin.Success -or $Source -notmatch 'rm -rf /usr/local/lib/node_modules/npm') {
        throw "$Dockerfile is not a digest-pinned, npm-free Node Alpine image."
    }
    return "v$($Pin.Groups[1].Value)"
}


# Recheck both the running service and retained image after staging.
function Assert-FirecrawlRollbackImage {
    param(
        [Parameter(Mandatory)][string]$Container,
        [Parameter(Mandatory)][string]$BaselineId,
        [Parameter(Mandatory)][string]$RollbackTag,
        [Parameter(Mandatory)][string]$RollbackId
    )
    if ((Get-FirecrawlRunningImage -Container $Container) -cne $BaselineId) {
        throw 'Running service changed during staging; deployment aborted.'
    }
    if ($RollbackTag -ceq 'unavailable') { return }
    $Actual = [string](& docker image inspect --format '{{.Id}}' $RollbackTag)
    if ($LASTEXITCODE -ne 0 -or $Actual -cne $RollbackId) {
        throw 'Retained rollback image changed or disappeared; deployment aborted.'
    }
}

# Release only the exact transaction's rollback tag after successful readiness
# checks. No global pruning, force removal, volumes or migration backups.
# If another running/stopped container uses it, or inventory is uncertain,
# retain it and report that fact without undoing a healthy deployment.
function Release-FirecrawlRollbackImage {
    param(
        [Parameter(Mandatory)][string]$RollbackTag,
        [Parameter(Mandatory)][string]$RollbackId,
        [switch]$SharedNodeAlias
    )
    if ($RollbackTag -ceq 'unavailable') { return 'unavailable' }
    $PreviousExit = $global:LASTEXITCODE
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        if ($RollbackId -cnotmatch '^sha256:[a-f0-9]{64}$' -or
            ($RollbackTag -cnotmatch '^[a-z0-9][a-z0-9./_-]*:rollback-[a-f0-9]{12}$' -and
             $RollbackTag -cnotin @('firecrawl-rust-api:staged-rollback','firecrawl-rust-document:staged-rollback')) -or
            ($RollbackTag -cmatch ':rollback-' -and -not $RollbackTag.EndsWith($RollbackId.Substring(7,12)))) {
            Write-Warning 'Unexpected rollback tag; retained for local review.'
            return 'retained'
        }
        $Actual = [string](& docker image inspect --format '{{.Id}}' $RollbackTag 2>$null)
        if ($LASTEXITCODE -ne 0 -or $Actual -cne $RollbackId) {
            Write-Warning 'Rollback tag identity unavailable or changed; no image removed.'
            return 'retained'
        }
        $SameActiveNodeImage=$false
        if ($SharedNodeAlias -and $RollbackTag -cmatch '^firecrawl-node-runtime:rollback-[a-f0-9]{12}$') {
            $Local=[string](& docker image inspect --format '{{.Id}}' 'firecrawl-node-runtime:local' 2>$null)
            if ($LASTEXITCODE -ne 0) { return 'retained' }
            $SameActiveNodeImage=$Local -ceq $RollbackId
        }
        if ($SameActiveNodeImage) {
            # The live shared image stays tagged local; remove only its redundant alias.
            $Users=@(& docker ps -a --format '{{.Image}}' 2>$null)
            if ($LASTEXITCODE -ne 0 -or @($Users | Where-Object { $_ -cin @($RollbackTag,"docker.io/library/$RollbackTag","library/$RollbackTag") }).Count) {
                Write-Warning 'Shared Node rollback alias usage is unverified or referenced; retained.'
                return 'retained'
            }
        } else {
            $Users = @(& docker ps -a --filter "ancestor=$RollbackId" --format '{{.ID}}' 2>$null)
            if ($LASTEXITCODE -ne 0 -or @($Users | Where-Object { $_ }).Count -gt 0) {
                Write-Warning 'Rollback image is referenced by a container or usage is unverified; retained.'
                return 'retained'
            }
        }
        # The non-forced, exact-tag operation also lets Docker reject races.
        & docker image rm --no-prune $RollbackTag 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning 'Rollback image could not be released; retained for local review.'
            return 'retained'
        }
        return 'released'
    } catch {
        Write-Warning 'Rollback cleanup could not be verified; healthy deployment retained.'
        return 'retained'
    } finally {
        $global:LASTEXITCODE = $PreviousExit
    }
}

# fc.ps1 supplies RustMode only after checking active production identity.
function Get-FirecrawlQueueGuardContainers {
    param([switch]$RustMode)
    if ($RustMode) { return 'firecrawl-pdf-ocr-1' }
    return @('firecrawl-redis-1','firecrawl-rabbitmq-1','firecrawl-nuq-postgres-1')
}
