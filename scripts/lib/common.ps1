# Shared helpers of the maintenance scripts (update.ps1, build-host.ps1, push.ps1). Dot-source it:
#   . (Join-Path $PSScriptRoot 'lib\common.ps1')

$script:Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$script:WorkDir = Join-Path $script:Root '_work'
$script:DistDir = Join-Path $script:Root 'dist'
$script:StateDir = Join-Path $script:WorkDir 'state'

# Per engine: where upstream lives, which tags count as a release (the same rule as `tag_regex` in Dojo's
# data/engines/<engine>.yaml), whether the checkout needs submodules, and what a Kata build can be made of.
$script:Engines = @{
    'llama.cpp'  = @{ Github = 'ggml-org/llama.cpp';           TagRegex = '^b(\d+)$';                      Submodules = $false; Binary = 'llama-server.exe' }
    'sd.cpp'     = @{ Github = 'leejet/stable-diffusion.cpp'; TagRegex = '^master-(\d+)-[0-9a-f]+$';      Submodules = $true;  Binary = 'sd-cli.exe' }
    'audio.cpp'  = @{ Github = '0xShug0/audio.cpp';            TagRegex = '^v(\d+)\.(\d+)\.(\d+)$';        Submodules = $true;  Binary = 'audiocpp_server.exe' }
    'llama-swap' = @{ Github = 'mostlygeek/llama-swap';        TagRegex = '^v(\d+)$';                      Submodules = $false; Binary = $null }
}

function Resolve-EngineName([string]$Name) {
    $n = $Name.Trim().ToLowerInvariant()
    $alias = @{ 'stable-diffusion.cpp' = 'sd.cpp'; 'sd' = 'sd.cpp'; 'llama' = 'llama.cpp'; 'audio' = 'audio.cpp'; 'llamaswap' = 'llama-swap' }
    if ($alias.ContainsKey($n)) { $n = $alias[$n] }
    if (-not $script:Engines.ContainsKey($n)) { throw "unknown engine '$Name' (known: $($script:Engines.Keys -join ', '))" }
    $n
}

function Get-UpstreamInfo([string]$Engine) {
    $file = Join-Path $script:Root "$Engine\UPSTREAM"
    if (-not (Test-Path $file)) { throw "$Engine\UPSTREAM is missing" }
    $info = @{}
    Get-Content $file | ForEach-Object { if ($_ -match '^\s*(\w+)=(.+)$') { $info[$Matches[1]] = $Matches[2].Trim() } }
    $info
}

function Set-UpstreamTag([string]$Engine, [string]$Tag) {
    $file = Join-Path $script:Root "$Engine\UPSTREAM"
    $text = [IO.File]::ReadAllText($file)
    [IO.File]::WriteAllText($file, ($text -replace '(?m)^tag=.*$', "tag=$Tag"))
}

function Get-TagVersion([string]$Engine, [string]$Tag) {
    $m = [regex]::Match($Tag, $script:Engines[$Engine].TagRegex)
    if (-not $m.Success) { return $null }
    $parts = @($m.Groups | Select-Object -Skip 1 | ForEach-Object { $_.Value })
    while ($parts.Count -lt 2) { $parts += '0' }
    [version]($parts -join '.')
}

function Test-GhRelease([string]$Repo, [string]$Tag) {
    gh release view $Tag -R $Repo --json tagName 2>$null | Out-Null
    $LASTEXITCODE -eq 0
}

# The tag origin/main has in <engine>/UPSTREAM: the one every machine builds. Only `update.ps1 -Decide` changes it.
# Throws when origin cannot be read; $null for an engine origin does not know yet.
function Get-OriginTag([string]$Engine) {
    git -C $script:Root fetch --quiet origin main 2>$null
    if ($LASTEXITCODE) { throw 'cannot read origin (git fetch failed): the tag every machine builds is unknown' }
    $text = git -C $script:Root show "origin/main:$Engine/UPSTREAM" 2>$null
    if ($LASTEXITCODE) { $global:LASTEXITCODE = 0; return $null }
    $m = [regex]::Match(($text -join "`n"), '(?m)^tag=(\S+)')
    if ($m.Success) { $m.Groups[1].Value } else { $null }
}

# How this machine's UPSTREAM relates to origin's (the adopted tag): same | candidate (newer, tried here before pin
# adopts it for every machine) | behind (older: this machine is stale).
function Get-TagRelation([string]$Engine) {
    $local = (Get-UpstreamInfo $Engine).tag
    $origin = Get-OriginTag $Engine
    $here = Get-TagVersion $Engine $local
    $relation = if ($local -eq $origin) { 'same' } elseif ($here -and (-not $origin -or $here -gt (Get-TagVersion $Engine $origin))) { 'candidate' } else { 'behind' }
    [pscustomobject]@{ Relation = $relation; Here = $local; Origin = $origin }
}

# Build and publish the adopted tag or a newer candidate, never an older one. Returns $false (and says what to do) then.
function Test-TagAligned([string]$Engine) {
    $t = Get-TagRelation $Engine
    if ($t.Relation -eq 'same') { return $true }
    if ($t.Relation -eq 'candidate') {
        Write-Host "candidate: $($t.Here) is tried on this machine only (adopted: $($t.Origin)); pin adopts it for every machine."
        return $true
    }
    Write-Host "out of sync: $Engine/UPSTREAM here is $($t.Here), older than the adopted $($t.Origin)."
    Write-Host "  to take it:  git pull   (drop a local change first: git checkout -- $Engine/UPSTREAM)"
    return $false
}

# Newest upstream tag that matches the engine's release rule and has a published GitHub release. Newer tags without a
# release (the project's CI has not published it, or failed) are skipped; Skipped lists them so they are not a surprise.
function Get-LatestUpstream([string]$Engine) {
    $info = $script:Engines[$Engine]
    $up = Get-UpstreamInfo $Engine
    $tags = git ls-remote --tags --refs $up.repo
    if ($LASTEXITCODE) { throw "cannot list the tags of $($up.repo)" }
    $candidates = $tags | ForEach-Object { ($_ -split "`t")[1] -replace '^refs/tags/', '' } |
        Where-Object { Get-TagVersion $Engine $_ } |
        Sort-Object { Get-TagVersion $Engine $_ } -Descending | Select-Object -First 6
    $skipped = @()
    foreach ($tag in $candidates) {
        if (Test-GhRelease $info.Github $tag) { return [pscustomobject]@{ Tag = $tag; Skipped = $skipped } }
        $skipped += $tag
    }
    throw "no published upstream release found for $Engine"
}

# The commit a tag points to (the one a git client shows for that tag): short sha and local date. '?' when GitHub
# does not answer.
function Get-TagInfo([string]$Engine, [string]$Tag) {
    $line = gh api "repos/$($script:Engines[$Engine].Github)/commits/$Tag" --jq '[.sha[0:7], .commit.committer.date] | @tsv' 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $line) { return [pscustomobject]@{ Commit = '?'; Date = '?' } }
    $sha, $date = $line -split "`t"
    [pscustomobject]@{ Commit = $sha; Date = ([datetimeoffset]$date).ToLocalTime().ToString('yyyy-MM-dd HH:mm') }
}

# Same clone as build.ps1 / build-hip.ps1 make, so the build reuses it.
function Ensure-Source([string]$Engine, [string]$Tag) {
    $up = Get-UpstreamInfo $Engine
    $src = Join-Path $script:WorkDir "$Engine-$Tag"
    if (Test-Path $src) { return $src }
    $cloneArgs = @('-c', 'core.longpaths=true', 'clone', '--quiet', '--depth', '1', '--branch', $Tag, '--config', 'advice.detachedHead=false')
    if ($script:Engines[$Engine].Submodules) { $cloneArgs += @('--recurse-submodules', '--shallow-submodules') }
    git @cloneArgs $up.repo $src
    if ($LASTEXITCODE) { Remove-Item -Recurse -Force $src -ErrorAction SilentlyContinue; throw "clone of $Engine $Tag failed" }
    git -C $src config core.longpaths true
    $src
}

# applies | merged (already in upstream: delete the patch) | conflict (the code moved: rebase the patch)
function Test-Patches([string]$Engine, [string]$Src) {
    $result = @()
    $patches = Get-ChildItem (Join-Path $script:Root "$Engine\patches\*.patch") -ErrorAction SilentlyContinue | Sort-Object Name
    # --cached checks against the index (the clean upstream tag), never the working tree: a build may be compiling that
    # tree with the patches applied, and this check must neither see them nor touch them.
    foreach ($patch in $patches) {
        git -C $Src apply --cached --check $patch.FullName 2>$null
        if ($LASTEXITCODE -eq 0) { $status = 'applies' }
        else {
            git -C $Src apply --cached --check --reverse $patch.FullName 2>$null
            $status = if ($LASTEXITCODE -eq 0) { 'merged' } else { 'conflict' }
        }
        $result += [pscustomobject]@{ patch = $patch.Name; status = $status }
    }
    $result
}

# What makes a Kata build different from upstream: patches, capabilities and the files they pin.
# Line endings are normalised so two machines hash the same.
function Get-PatchSetHash([string]$Engine) {
    $dir = Join-Path $script:Root $Engine
    $files = Get-ChildItem $dir -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notin @('README.md', 'UPSTREAM', 'UPSTREAM-ISSUE.md') } | Sort-Object FullName
    $sb = New-Object Text.StringBuilder
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($dir.Length).Replace('\', '/')
        [void]$sb.Append($rel).Append("`n").Append(([IO.File]::ReadAllText($f.FullName) -replace "`r`n", "`n")).Append("`n")
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($sb.ToString())
    $hash = [Security.Cryptography.SHA256]::Create().ComputeHash($bytes)
    (($hash | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 12)
}

function Get-ReleaseRepo {
    $url = (git -C $script:Root remote get-url origin).Trim()
    if ($url -notmatch 'github\.com[:/](.+?)(\.git)?$') { throw "origin is not a GitHub remote: $url" }
    $Matches[1]
}

# `<tag>-kataN`: 1 for a new tag; the same N while the patch set is the one of that release (another platform adds its
# assets to it); N+1 when the patch set changed. Pass -Override to force a number (a build fix with the same patches).
function Get-ReleaseRevision([string]$Engine, [string]$Tag, [string]$Hash, [int]$Override = 0) {
    if ($Override -gt 0) { return $Override }
    $repo = Get-ReleaseRepo
    $names = gh release list -R $repo --limit 200 --json tagName --jq '.[].tagName' 2>$null
    if ($LASTEXITCODE) { throw 'gh release list failed (is gh installed and logged in?)' }
    $best = 0
    foreach ($n in $names) { if ($n -match "^$([regex]::Escape($Tag))-kata(\d+)$") { $best = [Math]::Max($best, [int]$Matches[1]) } }
    if ($best -eq 0) { return 1 }
    $body = gh release view "$Tag-kata$best" -R $repo --json body --jq '.body'
    if ($body -match "kata-patches: $Hash") { return $best }
    $best + 1
}

function Get-HostPlatformKey {
    if ($env:OS -eq 'Windows_NT') { return 'windows-x64' }
    throw 'the build scripts need MSVC: only Windows (windows-x64) is supported so far'
}

function Get-HostGpus {
    Get-CimInstance Win32_VideoController | ForEach-Object { $_.Name }
}

# What this machine publishes for an engine. Build=$false: there is no Kata build for it (upstream is installed), but
# the variant can still be pinned. Script/Variant are the arguments of the build script, Dojo is the variant name Dojo uses.
function Get-HostTargets([string]$Engine) {
    $platform = Get-HostPlatformKey
    if ($Engine -eq 'llama-swap') {
        return @([pscustomobject]@{ Platform = $platform; Variant = 'default'; Dojo = 'default'; Build = $false; Script = $null })
    }
    $gpus = @(Get-HostGpus)
    $nvidia = $gpus -match 'NVIDIA'
    $amd = $gpus -match 'AMD|Radeon'
    $intel = $gpus -match 'Intel'
    $strix = $gpus -match 'Radeon.*(8060S|8050S|8040S)'
    $t = @()
    if ($Engine -eq 'llama.cpp') {
        if ($nvidia) { $t += [pscustomobject]@{ Platform = $platform; Variant = 'cuda12'; Dojo = 'cuda'; Build = $false; Script = $null } }
        if ($strix) { $t += [pscustomobject]@{ Platform = $platform; Variant = 'rocm-gfx1151'; Dojo = 'rocm-gfx1151'; Build = $true; Script = 'build-hip.ps1' } }
        if (($amd -and -not $strix) -or $intel) { $t += [pscustomobject]@{ Platform = $platform; Variant = 'vulkan'; Dojo = 'vulkan'; Build = $false; Script = $null } }
    } else {
        if ($nvidia) { $t += [pscustomobject]@{ Platform = $platform; Variant = 'cuda12'; Dojo = 'cuda'; Build = $true; Script = 'build.ps1' } }
        if ($amd -or $intel) { $t += [pscustomobject]@{ Platform = $platform; Variant = 'vulkan'; Dojo = 'vulkan'; Build = $true; Script = 'build.ps1' } }
        if ($Engine -eq 'sd.cpp' -and $strix) { $t += [pscustomobject]@{ Platform = $platform; Variant = 'rocm-gfx1151'; Dojo = 'rocm-gfx1151'; Build = $true; Script = 'build-hip.ps1' } }
    }
    if (-not $t) { throw "no GPU of a supported vendor found on this machine ($($gpus -join ', ')); pass -Variant" }
    $t
}

function Read-State([string]$Engine) {
    $file = Join-Path $script:StateDir "$Engine.json"
    if (Test-Path $file) { Get-Content $file -Raw | ConvertFrom-Json -AsHashtable } else { @{ engine = $Engine } }
}

function Save-State([string]$Engine, [hashtable]$State) {
    New-Item -ItemType Directory -Force $script:StateDir | Out-Null
    $State | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $script:StateDir "$Engine.json") -Encoding utf8
}

function Import-VsDevShell {
    if (Get-Command cl.exe -ErrorAction SilentlyContinue) { return }
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) { throw 'Visual Studio with the C++ tools is not installed' }
    $found = @(& $vswhere -all -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -format json | ConvertFrom-Json)
    # nvcc before CUDA 13 rejects a host compiler newer than Visual Studio 2022 (17.x): with it installed, skip VS 2026.
    if ((Get-Command nvcc -ErrorAction SilentlyContinue) -and ((nvcc --version | Out-String) -match 'release (\d+)\.') -and [int]$Matches[1] -lt 13) {
        $found = @($found | Where-Object { [version]$_.installationVersion -lt [version]'18.0' })
        if (-not $found) { throw 'CUDA 12 needs Visual Studio 2017-2022 (C++ tools) and only a newer one is installed' }
    }
    if (-not $found) { throw 'Visual Studio with the C++ tools is not installed' }
    $vs = ($found | Sort-Object { [version]$_.installationVersion } -Descending | Select-Object -First 1).installationPath
    Write-Host "Visual Studio: $vs"
    & "$vs\Common7\Tools\Launch-VsDevShell.ps1" -Arch amd64 -HostArch amd64 -SkipAutomaticLocation
}
