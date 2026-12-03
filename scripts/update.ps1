<#
.SYNOPSIS
  Moves an engine to the newest upstream release and checks that every patch of this repo still applies.

.DESCRIPTION
  Writes the new tag in <engine>/UPSTREAM only when no patch conflicts (-Force writes it anyway, to start the
  rebase of a patch by hand). Exit code 0: ready to build. 2: a patch is already in upstream (delete it) or no longer
  applies (rebase it). Records the result in _work/state/<engine>.json for build-host.ps1 and push.ps1.

.EXAMPLE
  ./scripts/update.ps1 -Engine sd.cpp
  ./scripts/update.ps1 -Engine llama.cpp -DryRun
#>
param(
    [Parameter(Mandatory)][string]$Engine,
    [string]$Tag,
    [switch]$DryRun,
    [switch]$Force,
    [switch]$AllowDirty
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$Engine = Resolve-EngineName $Engine

$current = (Get-UpstreamInfo $Engine).tag
$found = if ($Tag) { [pscustomobject]@{ Tag = $Tag; Skipped = @() } } else { Get-LatestUpstream $Engine }
$latest = $found.Tag
if (-not (Get-TagVersion $Engine $latest)) { throw "'$latest' is not a release tag of $Engine" }
Write-Host "$Engine upstream: pinned $current ($(Get-TagDate $Engine $current)), target $latest ($(Get-TagDate $Engine $latest))"
foreach ($t in $found.Skipped) { Write-Host "  newer tag $t ($(Get-TagDate $Engine $t)) has no published release: skipped" }

# Only a run that moves the tag needs a clean folder: a check of the patches on disk (a dry run, or the tag already
# at the target) is how a patch is tried before it is committed. UPSTREAM is left out because this script rewrites it.
if ($latest -ne $current -and -not $DryRun -and -not $AllowDirty) {
    $dirty = git -C $script:Root status --porcelain -- $Engine ":(exclude)$Engine/UPSTREAM"
    if ($dirty) { throw "$Engine/ has uncommitted changes (commit or discard them, or pass -AllowDirty):`n$($dirty -join "`n")" }
}

$src = Ensure-Source $Engine $latest
$patches = @(Test-Patches $Engine $src)
foreach ($p in $patches) { Write-Host ("  {0,-9} {1}" -f $p.status, $p.patch) }
if (-not $patches) { Write-Host '  no patches' }

$attention = @($patches | Where-Object { $_.status -ne 'applies' })
if ($attention.Count -gt 0 -and -not $Force) {
    foreach ($p in $attention) {
        $hint = if ($p.status -eq 'merged') { 'already in upstream: delete the patch (and its capability, see MAINTAINING.md)' } else { 'does not apply: rebase it on the new tag' }
        Write-Host "  -> $($p.patch): $hint"
    }
    Write-Host "UPSTREAM left at $current. Fix the patches, then run again (or -Force to move the tag first)."
}
$write = ($attention.Count -eq 0 -or $Force) -and $latest -ne $current

if ($DryRun) { Write-Host "dry run: nothing written$(if ($write) { " ($current -> $latest)" })" }
else {
    if ($write) { Set-UpstreamTag $Engine $latest }
    $state = Read-State $Engine
    $state.engine = $Engine
    $state.update = @{ previousTag = $current; tag = $(if ($write -or $latest -eq $current) { $latest } else { $current }); latest = $latest
        patches = $patches; at = (Get-Date).ToString('o') }
    # a new update invalidates the builds and publish records of the previous tag
    if ($state.build -and $state.build.tag -ne $state.update.tag) { $state.Remove('build'); $state.Remove('published') }
    Save-State $Engine $state
    if ($write) { Write-Host "UPSTREAM: $current -> $latest" } elseif ($latest -eq $current) { Write-Host 'already up to date' }
}
if ($attention.Count -gt 0 -and -not $Force) { exit 2 }
