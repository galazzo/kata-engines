<#
.SYNOPSIS
  Commits the engine's UPSTREAM/patches, pushes, and publishes what build-host.ps1 built on this machine as assets of
  the release `<upstream tag>-kata<N>` (created if missing, otherwise extended: another platform may already be there).

.DESCRIPTION
  A release is public and cannot be changed without republishing, so the script only publishes with -Yes (or shows the
  plan with -DryRun). Verifies that every asset is on the release with the same size, then records it in
  _work/state/<engine>.json for the pin step.

.EXAMPLE
  ./scripts/push.ps1 -Engine audio.cpp -DryRun
  ./scripts/push.ps1 -Engine audio.cpp -Yes
#>
param(
    [Parameter(Mandatory)][string]$Engine,
    [switch]$Yes,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$Engine = Resolve-EngineName $Engine

if (-not (Test-TagAligned $Engine)) { exit 4 }  # a dry run too: the real one would stop here
$tag = (Get-UpstreamInfo $Engine).tag
$state = Read-State $Engine
if (-not $state.build -and $DryRun) { Write-Host 'dry run: would publish what the build step produced'; return }
if (-not $state.build) { throw "nothing built for ${Engine}: run build-host.ps1 first" }
if ($state.build.tag -ne $tag) { throw "the build is of $($state.build.tag) but UPSTREAM says ${tag}: build again" }
if ($state.build.patchHash -ne (Get-PatchSetHash $Engine)) { throw 'patches or capabilities changed after the build: build again' }

$kata = @($state.build.targets | Where-Object { $_.built })
$built = @($kata | Where-Object { -not $_.reused })
foreach ($t in $built) { foreach ($a in $t.assets) { if (-not (Test-Path $a.path)) { throw "$($a.path) is gone: build again" } } }

if ($state.build.cudaArchitectures -and @($built | Where-Object { $_.variant -eq 'cuda12' })) {
    throw "the CUDA build is for architecture(s) $($state.build.cudaArchitectures) only (a local test build): build again without -CudaArchitectures to publish"
}

# UPSTREAM is never committed here: the pin step adopts the tag. Exit 10: there is nothing to publish.
$own = @($Engine, ":(exclude)$Engine/UPSTREAM")
$pending = git -C $script:Root status --porcelain -- @own
if (-not $built -and -not $pending -and (git -C $script:Root rev-list --count '@{u}..HEAD') -eq '0') {
    Write-Host "$Engine $tag`: nothing to publish$(if ($kata) { ' (already on the release)' })"
    exit 10
}

# A wrong state must stop here, not halfway through the upload of a public release.
$names = @($built | ForEach-Object { $_.assets } | ForEach-Object { $_.name })
$dup = @($names | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name)
if ($dup) { throw "the same asset is listed more than once: $($dup -join ', '): build again" }
$prefix = $Engine -replace '\.cpp$', ''
$foreign = @($names | Where-Object { $_ -notmatch "^($([regex]::Escape($prefix))|cudart)" })
if ($foreign) { throw "assets that do not belong to ${Engine}: $($foreign -join ', '): build again" }

$repo = Get-ReleaseRepo
$release = "$tag-kata$($state.build.revision)"
$exists = if ($built) { Test-GhRelease $repo $release } else { $false }
if ($built) { Write-Host "$Engine -> $repo release $release ($(if ($exists) { 'exists: assets are added' } else { 'new' }))" }
else { Write-Host "$Engine has no Kata build on this machine: only the repo is pushed (Dojo installs upstream)" }
foreach ($t in $built) { foreach ($a in $t.assets) { Write-Host ("  {0,-14} {1} ({2:N1} MB)" -f $t.variant, $a.name, ($a.bytes / 1MB)) } }
if ($DryRun) { Write-Host 'dry run: nothing committed or published'; return }
if (-not $Yes) { throw 'publishing is public and cannot be undone: pass -Yes' }

git -C $script:Root fetch --quiet
if ((git -C $script:Root rev-list --count 'HEAD..@{u}') -ne '0') { throw 'the branch is behind origin: git pull first' }
if ($pending) {
    git -C $script:Root add -- @own
    git -C $script:Root commit -q -m "${Engine}: patches for $tag" -- @own
    if ($LASTEXITCODE) { throw 'commit failed' }
}
git -C $script:Root push --quiet
if ($LASTEXITCODE) { throw 'git push failed' }

if (-not $built) {
    $state.published = @{ release = $(if ($kata) { $release }); tag = $tag; platform = $state.build.platform; variants = @($kata | ForEach-Object { $_.dojo }); at = (Get-Date).ToString('o') }
    Save-State $Engine $state
    Write-Host 'pushed'
    return
}
$files = @($built | ForEach-Object { $_.assets } | ForEach-Object { $_.path })
if ($exists) { gh release upload $release @files --clobber -R $repo }
else {
    $notes = "$Engine $tag with the patches in $Engine/patches`n`nkata-patches: $($state.build.patchHash)"
    $sha = (git -C $script:Root rev-parse HEAD).Trim()
    gh release create $release @files -R $repo --target $sha --title $release --notes $notes
}
if ($LASTEXITCODE) { throw 'gh release failed' }

$onRelease = (gh release view $release -R $repo --json assets | ConvertFrom-Json).assets
foreach ($t in $built) {
    foreach ($a in $t.assets) {
        $remote = $onRelease | Where-Object { $_.name -eq $a.name }
        if (-not $remote -or $remote.size -ne $a.bytes) { throw "verification failed: $($a.name) is not on $release with the same size" }
    }
}
$state.published = @{ release = $release; tag = $tag; revision = $state.build.revision; platform = $state.build.platform
    variants = @($kata | ForEach-Object { $_.dojo }); at = (Get-Date).ToString('o') }
Save-State $Engine $state
Write-Host "published $release ($(@($built).Count) variant(s)), verified"
