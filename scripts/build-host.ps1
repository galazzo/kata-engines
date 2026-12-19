<#
.SYNOPSIS
  Builds the Kata variants of an engine that belong to THIS machine (NVIDIA: cuda12, AMD or Intel: vulkan,
  Strix Halo: llama.cpp ROCm), applies the patches, and runs a smoke test on each result.

.DESCRIPTION
  The variants come from the GPUs found on the machine, so each machine publishes its own platform and the others
  are added later from their machines (the release `<tag>-kataN` grows with each push). Records the assets in
  _work/state/<engine>.json for push.ps1. An engine with nothing to build here (no patches for this variant, or
  llama-swap) finishes successfully and only records which variants this machine pins.

.EXAMPLE
  ./scripts/build-host.ps1 -Engine audio.cpp
  ./scripts/build-host.ps1 -Engine sd.cpp -Variant vulkan -Revision 2
#>
param(
    [Parameter(Mandatory)][string]$Engine,
    [string[]]$Variant,
    # Force the N of `-kataN` (a build fix with the same patches). Default: decided from the releases.
    [int]$Revision = 0,
    [string]$CudaArchitectures,
    [switch]$SkipSmokeTest,
    # Compile even what the release of this tag and patch set already carries.
    [switch]$Rebuild,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$Engine = Resolve-EngineName $Engine

if (-not (Test-TagAligned $Engine)) { exit 4 }  # a dry run too: the real one would stop here
$tag = (Get-UpstreamInfo $Engine).tag
$state = Read-State $Engine

$targets = @(Get-HostTargets $Engine)
$Variant = @($Variant | ForEach-Object { $_ -split ',' } | Where-Object { $_ })  # -File passes 'a,b' as one string
if ($Variant) {
    $targets = @($targets | Where-Object { $_.Variant -in $Variant -or $_.Dojo -in $Variant })
    if (-not $targets) { throw "none of -Variant $($Variant -join ',') is a target of this machine" }
}
# Without patches a Kata build is the upstream release again: Dojo installs that one, so there is nothing to publish.
# (The Strix Halo ROCm build of llama.cpp is not a patch build: upstream publishes no such binary.)
$hasPatches = @(Get-ChildItem (Join-Path $script:Root "$Engine\patches\*.patch") -ErrorAction SilentlyContinue).Count -gt 0
foreach ($t in $targets) { if ($t.Script -eq 'build.ps1' -and -not $hasPatches) { $t.Build = $false } }
$toBuild = @($targets | Where-Object Build)
$hash = Get-PatchSetHash $Engine
$rev = if ($toBuild) { Get-ReleaseRevision $Engine $tag $hash $Revision } else { 0 }

# What is already published for this tag and patch set is not compiled again (nor replaced on the public release).
$reuse = @{}
$release = "$tag-kata$rev"
$repo = Get-ReleaseRepo
if ($toBuild -and -not $Rebuild -and -not $Revision -and -not $CudaArchitectures -and (Test-GhRelease $repo $release)) {
    $onRelease = @((gh release view $release -R $repo --json assets | ConvertFrom-Json).assets)
    foreach ($t in $toBuild) {
        $main = @($onRelease | Where-Object { $_.name -match "-$([regex]::Escape($t.Variant))" -and $_.name -notmatch 'cudart' })
        $runtime = @(if ($t.Variant -eq 'cuda12') { $onRelease | Where-Object { $_.name -match 'cudart' } })
        if ($main -and ($t.Variant -ne 'cuda12' -or $runtime)) { $reuse[$t.Variant] = @($main) + $runtime }
    }
}

Write-Host "$Engine $tag on $(Get-HostPlatformKey)"
foreach ($t in $targets) {
    $what = if (-not $t.Build) { 'no Kata build (upstream is installed)' } elseif ($reuse[$t.Variant]) { "already published in $release, not compiled (-Rebuild to force)" } else { "build -> $release" }
    Write-Host ("  {0,-14} {1}" -f $t.Variant, $what)
}
if ($DryRun) { Write-Host 'dry run: nothing built'; return }
if (-not $toBuild) { Write-Host 'nothing to build on this machine' }

function Test-Smoke($Engine, $Zips) {
    $main = $Zips | Where-Object { $_.Name -notmatch 'cudart' } | Select-Object -First 1
    $dir = Join-Path $script:WorkDir "smoke\$($main.BaseName)"
    Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    foreach ($z in $Zips) { Expand-Archive $z.FullName $dir -Force }
    $exe = Get-ChildItem $dir -Recurse -Filter $script:Engines[$Engine].Binary | Select-Object -First 1
    if (-not $exe) { throw "smoke test: $($script:Engines[$Engine].Binary) is not in $($main.Name)" }
    $psi = [Diagnostics.ProcessStartInfo]::new($exe.FullName, '--version')
    $psi.WorkingDirectory = $exe.DirectoryName; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    $p = [Diagnostics.Process]::Start($psi)
    if (-not $p.WaitForExit(60000)) { $p.Kill(); throw "smoke test: $($exe.Name) --version did not return" }
    if ($p.ExitCode -ne 0) { throw "smoke test: $($exe.Name) --version exited with $($p.ExitCode): $($p.StandardError.ReadToEnd())" }
    Write-Host "  smoke test ok: $((($p.StandardOutput.ReadToEnd() + $p.StandardError.ReadToEnd()) -split "`n" | Select-Object -First 1).Trim())"
}

$results = @()
if ($toBuild | Where-Object { -not $reuse[$_.Variant] }) { Import-VsDevShell }
foreach ($t in $targets) {
    $assets = @()
    if ($t.Build -and $reuse[$t.Variant]) {
        # the published files, downloaded once: what the test step runs is what users get
        $dir = Join-Path $script:WorkDir "release\$release"
        New-Item -ItemType Directory -Force $dir | Out-Null
        $assets = @(foreach ($a in $reuse[$t.Variant]) {
            $file = Join-Path $dir $a.name
            if (-not (Test-Path $file) -or (Get-Item $file).Length -ne $a.size) {
                Write-Host "  downloading $($a.name)"
                gh release download $release -R $repo -p $a.name -D $dir --clobber
                if ($LASTEXITCODE) { throw "download of $($a.name) failed" }
            }
            Get-Item $file
        })
    } elseif ($t.Build) {
        $start = (Get-Date).AddSeconds(-2)
        $buildArgs = @{ Revision = $rev }
        if ($t.Script -eq 'build.ps1') {
            $buildArgs.Engine = $Engine; $buildArgs.Variant = $t.Variant
            if ($CudaArchitectures) { $buildArgs.CudaArchitectures = $CudaArchitectures }
        } else { $buildArgs.Engine = $Engine; $buildArgs.GpuTarget = $t.Variant -replace '^rocm-', '' }
        $global:LASTEXITCODE = 0
        & (Join-Path $PSScriptRoot $t.Script) @buildArgs
        if ($LASTEXITCODE) { throw "$($t.Script) failed for $($t.Variant)" }

        if ($t.Variant -eq 'cuda12') {
            if (-not $env:CUDA_PATH) { throw 'CUDA_PATH is not set: the CUDA runtime cannot be packed' }
            $pack = Join-Path $script:WorkDir "cudart-$Engine"
            Remove-Item -Recurse -Force $pack -ErrorAction SilentlyContinue
            $dlls = @('cudart64_*.dll', 'cublas64_*.dll', 'cublasLt64_*.dll') + $(if ($Engine -eq 'audio.cpp') { 'cufft64_*.dll' } else { @() })
            robocopy (Join-Path $env:CUDA_PATH 'bin') $pack @dlls | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE" }
            $global:LASTEXITCODE = 0
            $cudart = if ($Engine -eq 'audio.cpp') { "audio-$tag-cudart-windows-x64-cuda12.8.zip" } else { 'cudart-sd-bin-win-cu12-x64.zip' }
            Compress-Archive -Path "$pack\*" -DestinationPath (Join-Path $script:DistDir $cudart) -Force
        }
        # Only the zips of THIS variant: another variant's zip may have been rewritten meanwhile (and would be published twice).
        $own = if ($t.Variant -eq 'cuda12') { 'cuda12|cu12|cudart' } else { [regex]::Escape($t.Variant) }
        $assets = @(Get-ChildItem (Join-Path $script:DistDir '*.zip') | Where-Object { $_.LastWriteTime -ge $start -and $_.Name -match $own })
        if (-not $assets) { throw "the build of $($t.Variant) produced no zip in dist/" }
        if (-not $SkipSmokeTest -and $script:Engines[$Engine].Binary) { Test-Smoke $Engine $assets }
    }
    $results += @{
        variant = $t.Variant; dojo = $t.Dojo; platform = $t.Platform; built = [bool]$t.Build; reused = [bool]$reuse[$t.Variant]
        assets = @($assets | ForEach-Object { @{ name = $_.Name; path = $_.FullName; bytes = $_.Length
            sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() } })
    }
}
# cudaArchitectures: empty = the release default (every architecture nvcc knows); anything else is a local test build.
$state.build = @{ tag = $tag; revision = $rev; patchHash = $hash; platform = (Get-HostPlatformKey); cudaArchitectures = $CudaArchitectures
    targets = $results; at = (Get-Date).ToString('o') }
$state.Remove('published')
$kata = @($results | Where-Object { $_.built })
if ($kata -and -not ($kata | Where-Object { -not $_.reused })) {
    $state.published = @{ release = $release; tag = $tag; revision = $rev; platform = (Get-HostPlatformKey); variants = @($kata | ForEach-Object { $_.dojo }); at = (Get-Date).ToString('o') }
}
Save-State $Engine $state
Write-Host "built: $(@($kata | Where-Object { -not $_.reused }).Count) variant(s), already published: $(@($kata | Where-Object { $_.reused }).Count)"
