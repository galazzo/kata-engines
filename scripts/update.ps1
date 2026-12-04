<#
.SYNOPSIS
  Shows the adopted tag, the one this machine is on and the newest upstream release. -Force moves this machine only to
  a newer tag (a candidate to build and test); -Decide adopts a tag for every machine.

.DESCRIPTION
  The tag in <engine>/UPSTREAM on origin/main is the adopted one. Without -Decide nothing is published. A candidate is
  an uncommitted newer tag in UPSTREAM here: build, test and push accept it, and the pin step adopts it (-Decide:
  commit <engine>/ and push, public, needs -Yes or -DryRun). Records the result in _work/state/<engine>.json.

  Exit codes: 0 done. 2: -Decide refused, a patch is already in upstream (delete it) or no longer applies (rebase it).
  4: this machine's UPSTREAM is older than the adopted tag. 10: -Plan found nothing to adopt. 11: -Offer found a newer
  release that can be tried (its tag is in the state file, check.newest).

.EXAMPLE
  ./scripts/update.ps1 -Engine sd.cpp
  ./scripts/update.ps1 -Engine llama.cpp -Tag b12977 -Force
#>
param(
    [Parameter(Mandatory)][string]$Engine,
    [string]$Tag,
    [switch]$Decide,
    [switch]$Yes,
    [switch]$DryRun,
    [switch]$Plan,
    [switch]$Offer,
    [switch]$Quiet,
    [switch]$Force,
    [switch]$AllowDirty
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$Engine = Resolve-EngineName $Engine
if ($Plan) { $DryRun = $true }

$current = (Get-UpstreamInfo $Engine).tag
$relation = Get-TagRelation $Engine
$origin = $relation.Origin
$aligned = $current -eq $origin
$found = if ($Tag) { [pscustomobject]@{ Tag = $Tag; Skipped = @() } } else { Get-LatestUpstream $Engine }
$latest = $found.Tag
if (-not (Get-TagVersion $Engine $latest)) { throw "'$latest' is not a release tag of $Engine" }

$rows = @()
function New-Row($Role, $Name, $Status) {
    $info = Get-TagInfo $Engine $Name
    [pscustomobject]@{ role = $Role; tag = $Name; commit = $info.Commit; date = $info.Date; status = $Status }
}
if ($origin) { $rows += New-Row 'adopted' $origin 'for every machine' }
if (-not $aligned) { $rows += New-Row 'here' $current $(if ($relation.Relation -eq 'candidate') { 'candidate, on this machine only' } else { 'older than adopted' }) }
$rows += New-Row $(if ($Tag) { 'asked' } else { 'newest' }) $latest $(if ($latest -eq $origin) { 'adopted' } elseif ($latest -eq $current) { 'on this machine' } else { 'not tried' })
foreach ($t in $found.Skipped) { $rows += New-Row 'skipped' $t 'no release yet' }
if (-not $Quiet) {
    Write-Host "`n$Engine upstream (commit and date as GitHub shows them for the tag)"
    Write-Host ($rows | Format-Table -AutoSize | Out-String).TrimEnd()
}

if ($Decide) {
    $toAdopt = $latest -ne $origin
    $dirty = git -C $script:Root status --porcelain -- $Engine ":(exclude)$Engine/UPSTREAM"
    if (-not $toAdopt -and -not $dirty) {
        if ($aligned) { Write-Host "result: $latest is already adopted"; if ($Plan) { exit 10 }; return }
        Write-Host "result: origin already has $latest but UPSTREAM here says ${current}: git checkout -- $Engine/UPSTREAM, then git pull"
        exit 4
    }
    if ($dirty -and -not $AllowDirty) {
        throw "$Engine/ has uncommitted changes that adopting would publish (commit or discard them, or pass -AllowDirty):`n$($dirty -join "`n")"
    }
    git -C $script:Root rev-parse --verify --quiet origin/main | Out-Null
    if ((git -C $script:Root rev-parse --abbrev-ref '@{u}') -ne 'origin/main') { throw 'adopting a tag needs the branch that tracks origin/main' }
    if ((git -C $script:Root rev-list --count 'HEAD..origin/main') -ne '0') { throw 'the branch is behind origin: git pull first' }
    if ((git -C $script:Root rev-list --count 'origin/main..HEAD') -ne '0') { throw 'there are local commits that are not on origin: push or drop them first' }
}

$src = Ensure-Source $Engine $latest
$patches = @(Test-Patches $Engine $src)
if (-not $Quiet) {
    Write-Host "`npatches"
    foreach ($p in $patches) { Write-Host ("  {0,-9} {1}" -f $p.status, $p.patch) }
    if (-not $patches) { Write-Host '  none (nothing to rebase)' }
}

$attention = @($patches | Where-Object { $_.status -ne 'applies' })
foreach ($p in $attention) {
    $hint = if ($p.status -eq 'merged') { 'already in upstream: delete the patch (and its capability, see MAINTAINING.md)' } else { 'does not apply: rebase it on the new tag' }
    Write-Host "  -> $($p.patch): $hint"
}

function Save-Check {
    $state = Read-State $Engine
    $state.engine = $Engine
    $state.check = @{ here = $current; origin = $origin; newest = $latest; aligned = $aligned; patches = $patches; at = (Get-Date).ToString('o') }
    Save-State $Engine $state
}

if (-not $Decide) {
    if ($Force -and -not $DryRun -and $latest -ne $current) {
        Set-UpstreamTag $Engine $latest
        Write-Host "result: this machine is now on the candidate $latest (nothing published). Next: build, test, push, pin."
        return
    }
    if (-not $DryRun) { Save-Check }
    if ($relation.Relation -eq 'behind') {
        $null = Test-TagAligned $Engine
        Write-Host 'result: out of sync with the adopted tag'
        exit 4
    }
    $on = if ($aligned) { "on the adopted $current" } else { "on the candidate $current (adopted: $origin)" }
    if ($latest -eq $current) { Write-Host "result: $on, nothing newer." }
    elseif ($attention.Count -gt 0) { Write-Host "result: $on. $latest is newer but its patches need work first." }
    elseif ($Offer -and -not $DryRun) { Write-Host "result: $on. $latest is newer and can be tried."; exit 11 }
    else { Write-Host "result: $on. $latest is newer (try it here with -Tag $latest -Force)." }
    return
}

if ($attention.Count -gt 0) {
    Write-Host "result: NOT adopted, UPSTREAM unchanged. Fix the patches first (-Force without -Decide moves the tag here only)."
    exit 2
}
if ($DryRun) { Write-Host "result: dry run, would publish on origin: $origin -> $latest"; return }
if (-not $Yes) { throw 'adopting a tag is public (commit and push, for every machine): pass -Yes' }

Set-UpstreamTag $Engine $latest
git -C $script:Root add -- $Engine
git -C $script:Root diff --cached --quiet -- $Engine
if ($LASTEXITCODE -ne 0) {
    git -C $script:Root commit -q -m "${Engine}: adopt upstream $latest" -- $Engine
    if ($LASTEXITCODE) { throw 'commit failed' }
    git -C $script:Root push --quiet
    if ($LASTEXITCODE) { throw 'git push failed: the commit is local, push it before any machine builds' }
}
$state = Read-State $Engine
$state.engine = $Engine
$state.update = @{ previousTag = $origin; tag = $latest; latest = $latest; patches = $patches; at = (Get-Date).ToString('o') }
# a new tag invalidates the builds and publish records of the previous one
if ($state.build -and $state.build.tag -ne $latest) { $state.Remove('build'); $state.Remove('published') }
Save-State $Engine $state
Write-Host "result: adopted $latest for every machine (was $origin). The others: git pull, then build push pin."
