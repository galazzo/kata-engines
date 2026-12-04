<#
.SYNOPSIS
  Builds llama.cpp or sd.cpp from its pinned upstream tag, with the patches of this repo, for one AMD GPU
  architecture (ROCm/HIP) and packs it with the ROCm runtime, so the machine needs no HIP SDK.

.EXAMPLE
  ./scripts/build-hip.ps1 -GpuTarget gfx1151 -Revision 1
  ./scripts/build-hip.ps1 -Engine sd.cpp -GpuTarget gfx1151

Output: dist/llama-<tag>-bin-win-rocm-<gpu target>-x64.zip or dist/sd-master-<sha>-bin-win-rocm-<gpu target>-x64.zip,
the asset Dojo's `rocm-<gpu target>` variant matches.
Run it from a Visual Studio developer shell (cl.exe for the Windows headers, Ninja, uv on PATH).
The compiler, the HIP headers and the runtime shipped in the zip all come from the AMD ROCm wheels
(`rocm[libraries,devel]`, the same recipe as upstream llama.cpp's Windows ROCm release), installed in a throwaway
environment: no HIP SDK installer is needed, locally or in CI.
#>
param(
    [ValidateSet('llama.cpp', 'sd.cpp')][string]$Engine = 'llama.cpp',
    [string]$GpuTarget = 'gfx1151',
    [string]$RocmVersion = '10.0.0',
    [string]$RocmIndex = 'https://stable.repo.amd.com/rocm/whl-next/',
    [int]$Revision = 1,
    [string]$WorkDir = (Join-Path $PSScriptRoot '..\_work'),
    [string]$DistDir = (Join-Path $PSScriptRoot '..\dist')
)
$ErrorActionPreference = 'Stop'
$root = Resolve-Path (Join-Path $PSScriptRoot '..')
if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) { throw 'run this from a Visual Studio developer shell' }

$upstream = @{}
Get-Content (Join-Path $root "$Engine\UPSTREAM") | ForEach-Object {
    if ($_ -match '^\s*(\w+)=(.+)$') { $upstream[$Matches[1]] = $Matches[2].Trim() }
}
$sd = $Engine -eq 'sd.cpp'
$src = Join-Path $WorkDir "$Engine-$($upstream.tag)"
if (-not (Test-Path $src)) {
    $submodules = if ($sd) { '--recurse-submodules', '--shallow-submodules' }
    # core.longpaths: some submodules of sd.cpp have paths over the 260 characters of Windows.
    git -c core.longpaths=true clone --depth 1 --branch $upstream.tag @submodules $upstream.repo $src
    if ($LASTEXITCODE) { Remove-Item -Recurse -Force $src -ErrorAction SilentlyContinue; throw 'clone failed' }
}
git -C $src reset --hard --quiet
git -C $src clean -fdx --quiet -e build-hip

foreach ($patch in Get-ChildItem (Join-Path $root "$Engine\patches\*.patch") -ErrorAction SilentlyContinue | Sort-Object Name) {
    git -C $src apply --check $patch.FullName
    if ($LASTEXITCODE) { throw "$($patch.Name) does not apply to $($upstream.tag)" }
    git -C $src apply $patch.FullName
    Write-Host "applied $($patch.Name)"
}

# ROCm wheels: compiler and headers (devel), runtime (core and libraries).
$rocmEnv = Join-Path $WorkDir "rocm-$RocmVersion"
$python = Join-Path $rocmEnv 'Scripts\python.exe'
if (-not (Test-Path $python)) {
    uv venv $rocmEnv
    uv pip install --python $python --index-url $RocmIndex "rocm[libraries,devel]==$RocmVersion" "rocm-sdk-device-$GpuTarget==$RocmVersion"
    if ($LASTEXITCODE) { throw 'ROCm wheels install failed' }
}
& $python -m rocm_sdk init
if ($LASTEXITCODE) { throw 'rocm-sdk init failed' }
$rocm = (& $python -m rocm_sdk path --root).Trim()
$rocmBin = (& $python -m rocm_sdk path --bin).Trim()
$llvm = Join-Path $rocm 'lib\llvm'
$env:HIP_PATH = $rocm
$env:HIP_PLATFORM = 'amd'
$env:HIP_DEVICE_LIB_PATH = Join-Path $llvm 'amdgcn\bitcode'
$env:LLVM_PATH = $llvm
$env:PATH = "$rocmBin;$env:PATH"

# The MSVC STL of VS 18 (_MSVC_STL_UPDATE 202604, toolset 14.51) defines constexpr isgreater/isless/... (float,
# double) under clang. HIP makes constexpr functions implicitly __host__ __device__, so the __device__ copies in
# clang's HIP math wrappers no longer compile ("__device__ function 'isgreater' cannot overload __host__ __device__
# function"). When that STL is in use, its versions already run on the device (__builtin_*), so the wrapper copies
# are skipped. The headers are patched in the throwaway ROCm environment only; older STLs are unaffected.
$stlGuard = '#if !(defined(_MSVC_STL_UPDATE) && _MSVC_STL_UPDATE >= 202604L) /* kata-engines: MSVC STL constexpr compare */'
$cmp = '(?:isgreater|isgreaterequal|isless|islessequal|islessgreater|isunordered)'
$wrappers = @{
    '__clang_cuda_math_forward_declares.h' = "(?m)^__DEVICE__ bool $cmp\((?:float, float|double, double)\);\r?\n"
    '__clang_hip_cmath.h' = "(?m)^__DEVICE__ __CONSTEXPR__ bool $cmp\((?:float __x, float __y|double __x, double __y)\) \{\r?\n.*\r?\n\}\r?\n"
}
foreach ($name in $wrappers.Keys) {
    $header = Get-Item (Join-Path $llvm "lib\clang\*\include\$name") -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $header) { throw "$name not found in $llvm" }
    $text = [IO.File]::ReadAllText($header.FullName)
    if ($text.Contains($stlGuard)) { continue }
    $patched = [regex]::Replace($text, $wrappers[$name], { param($m) "$stlGuard`n$($m.Value)#endif`n" })
    if ($patched -eq $text) { throw "$name changed upstream: the MSVC STL compare patch no longer applies" }
    [IO.File]::WriteAllText($header.FullName, $patched)
    Write-Host "patched $($header.Name) for the MSVC STL constexpr compare functions"
}

$engineDefines = if ($sd) {
    '-DSD_HIPBLAS=ON', '-DSD_BUILD_SHARED_LIBS=ON', '-DSD_BUILD_SHARED_GGML_LIB=ON',
    "-DCMAKE_PROJECT_LIBWEBM_INCLUDE=$((Join-Path $PSScriptRoot 'lib\libwebm-static.cmake').Replace('\', '/'))"
} else {
    '-DBUILD_SHARED_LIBS=ON', '-DLLAMA_BUILD_TESTS=OFF', '-DGGML_HIP=ON', '-DGGML_RPC=ON'
}
$targets = @(if ($sd) { 'all' } else { 'llama-server', 'llama-bench', 'llama-cli' })

$build = Join-Path $src 'build-hip'
cmake -S $src -B $build -G Ninja `
    "-DCMAKE_PREFIX_PATH=$rocm" "-DHIP_PATH=$rocm" `
    "-DCMAKE_C_COMPILER=$(Join-Path $llvm 'bin\clang.exe')" "-DCMAKE_CXX_COMPILER=$(Join-Path $llvm 'bin\clang++.exe')" `
    "-DCMAKE_HIP_COMPILER=$(Join-Path $llvm 'bin\clang.exe')" '-DCMAKE_C_FLAGS=-Wno-error=incompatible-pointer-types' `
    -DCMAKE_BUILD_TYPE=Release "-DGPU_TARGETS=$GpuTarget" "-DAMDGPU_TARGETS=$GpuTarget" `
    -DGGML_HIP_ROCWMMA_FATTN=OFF -DGGML_CUDA_FORCE_CUBLAS=OFF `
    -DGGML_OPENMP=OFF -DGGML_NATIVE=OFF -DGGML_BACKEND_DL=ON -DGGML_CPU_ALL_VARIANTS=ON @engineDefines
if ($LASTEXITCODE) { throw 'configure failed' }
cmake --build $build --target @targets
if ($LASTEXITCODE) { throw 'build failed' }

$sp = Join-Path $rocmEnv 'Lib\site-packages'
$core = Join-Path $sp '_rocm_sdk_core'
$libs = Join-Path $sp '_rocm_sdk_libraries'
$stage = Join-Path $WorkDir "stage-$Engine-$GpuTarget"
Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $stage | Out-Null
$bin = if (Test-Path (Join-Path $build 'bin\Release')) { Join-Path $build 'bin\Release' } else { Join-Path $build 'bin' }
Copy-Item (Join-Path $bin '*') $stage -Recurse
foreach ($dll in 'amd_comgr*.dll', 'amdhip64*.dll', 'rocm_kpack.dll', 'hiprtc*.dll') { Copy-Item (Join-Path $core "bin\$dll") $stage }
foreach ($dll in 'hipblas.dll', 'rocblas.dll', 'rocsolver.dll', 'libhipblaslt.dll') { Copy-Item (Join-Path $libs "bin\$dll") $stage }
# Whatever else these DLLs need from the wheels (it changes between ROCm releases, e.g. origami.dll in 10.0).
$pool = @{}
foreach ($dir in (Join-Path $core 'bin'), (Join-Path $libs 'bin')) {
    Get-ChildItem $dir -Filter *.dll -File | ForEach-Object { $pool[$_.Name.ToLower()] = $_.FullName }
}
$pending = [System.Collections.Generic.Queue[string]]::new()
Get-ChildItem $stage -Filter *.dll | ForEach-Object { $pending.Enqueue($_.FullName) }
while ($pending.Count) {
    $dll = $pending.Dequeue()
    foreach ($line in (dumpbin /dependents $dll)) {
        if ($line -notmatch '^\s+(\S+\.dll)\s*$') { continue }
        $name = $Matches[1].ToLower()
        if ($pool.ContainsKey($name) -and -not (Test-Path (Join-Path $stage $name))) {
            Copy-Item $pool[$name] $stage
            $pending.Enqueue((Join-Path $stage $name))
            Write-Host "runtime dependency: $name"
        }
    }
}
# Device code of the target architecture (the `rocm-sdk-device-<gpu target>` wheel): the .kpack archives and the
# kernel libraries of rocBLAS and hipBLASLt. Only that architecture is kept.
$kpack = Join-Path $libs '.kpack'
if (Test-Path $kpack) {
    New-Item -ItemType Directory -Force (Join-Path $stage '.kpack') | Out-Null
    Copy-Item (Join-Path $kpack "*_$GpuTarget.kpack") (Join-Path $stage '.kpack')
}
foreach ($dir in 'rocblas', 'hipblaslt') {
    $data = Join-Path $libs "bin\$dir"
    if (Test-Path $data) {
        Copy-Item $data (Join-Path $stage $dir) -Recurse
        Get-ChildItem (Join-Path $stage $dir) -Recurse -File |
            Where-Object { $_.FullName -match 'gfx\d+' -and $_.FullName -notmatch $GpuTarget } | Remove-Item
    }
}
# Visual C++ runtime next to the binaries: a machine without the redistributable still starts the engine.
$crt = Get-ChildItem (Join-Path $env:VCToolsRedistDir 'x64\Microsoft.VC*.CRT') -Directory | Select-Object -First 1
Copy-Item (Join-Path $crt.FullName '*.dll') $stage
$licenses = Join-Path $stage 'licenses'
New-Item -ItemType Directory -Force $licenses | Out-Null
$name = if ($sd) { 'stable-diffusion.cpp' } else { 'llama.cpp' }
Copy-Item (Join-Path $src 'LICENSE') (Join-Path $licenses "$name.txt")
if ($sd) {
    Copy-Item (Join-Path $src 'ggml\LICENSE') (Join-Path $licenses 'ggml.txt')
    Copy-Item (Join-Path $root 'sd.cpp\capabilities.json') (Join-Path $stage 'dojo-capabilities.json')
}
foreach ($pair in @(@($core, 'rocm-core'), @($libs, 'rocm-libraries'))) {
    $doc = Join-Path $pair[0] 'share\doc'
    if (Test-Path $doc) { Copy-Item $doc (Join-Path $licenses $pair[1]) -Recurse }
}
@"
$name $($upstream.tag) for AMD $GpuTarget (ROCm/HIP), built by kata-engines.
The ROCm runtime ($RocmVersion) is included: no HIP SDK is needed. Other GPU architectures are not supported by this build.
"@ | Set-Content (Join-Path $stage 'README.txt')

New-Item -ItemType Directory -Force $DistDir | Out-Null
$assetName = if ($sd) { "sd-master-$((git -C $src rev-parse --short=7 HEAD).Trim())" } else { "llama-$($upstream.tag)" }
$asset = Join-Path $DistDir "$assetName-bin-win-rocm-$GpuTarget-x64.zip"
Remove-Item $asset -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $asset
Write-Host "built $asset (release tag $($upstream.tag)-kata$Revision)"
