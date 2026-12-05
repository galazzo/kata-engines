<#
.SYNOPSIS
  Runs the test cases of tests/<engine>/*.json against one binary of the engine, on this machine.

.DESCRIPTION
  A case names a model of this machine's Dojo; the server is started with the command Dojo generated for that model
  (<DOJO_HOME>/generated/llama-swap.yaml), with only the engine binary replaced. See tests/README.md.
  The binary is, in this order: -BinaryDir; the Kata build of the adopted tag recorded by build-host.ps1; the install
  of that tag in Dojo; else, for an engine without patches, the upstream release downloaded to _work (Dojo is not
  touched). Results go to _work/state/<engine>.json, next to those of the previously tested tag (not with -BinaryDir).

  A case runs on an installed Dojo model chosen by its `select` (its preferred `model` first); a case no installed
  model fits is skipped, which is not a failure.

  Exit codes: 0 every case that ran passed (or there is none). 5: a model is loaded in Dojo, nothing was run.
  6: a case failed. 7: nothing was tested, this machine's Dojo has no model any case can run on.

.EXAMPLE
  ./scripts/test.ps1 -Engine audio.cpp
  ./scripts/test.ps1 -Engine sd.cpp -BinaryDir D:\builds\sd -Case image
#>
param(
    [Parameter(Mandatory)][string]$Engine,
    [string]$BinaryDir,
    [string]$Case,
    [switch]$Force,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$Engine = Resolve-EngineName $Engine
$tag = (Get-UpstreamInfo $Engine).tag
$binaryName = if ($Engine -eq 'llama-swap') { 'llama-swap.exe' } elseif ($Engine -eq 'sd.cpp') { 'sd-server.exe' } else { $script:Engines[$Engine].Binary }
$dojoHome = if ($env:DOJO_HOME) { $env:DOJO_HOME } else { Join-Path $env:LOCALAPPDATA 'kata-dojo' }
$swapConfig = Join-Path $dojoHome 'generated\llama-swap.yaml'
$swapPort = if ($env:DOJO_LLAMA_SWAP_PORT) { $env:DOJO_LLAMA_SWAP_PORT } else { 8508 }

$cases = @(Get-ChildItem (Join-Path $script:Root "tests\$Engine\*.json") -ErrorAction SilentlyContinue | Sort-Object Name |
    ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } | Where-Object { -not $Case -or $_.name -like "*$Case*" })
if (-not $cases) { Write-Host "$Engine has no test case$(if ($Case) { " matching '$Case'" })"; return }

# The upstream release of an engine without patches, downloaded to _work so it can be tried before Dojo installs it.
# The patterns mirror the Windows ones of Dojo's data/engines/<engine>.yaml.
function Get-UpstreamBinary {
    if (Get-ChildItem (Join-Path $script:Root "$Engine\patches\*.patch") -ErrorAction SilentlyContinue) { return $null }
    $variant = (@(Get-HostTargets $Engine)[0]).Dojo
    $patterns = @{
        'llama.cpp/cuda'     = '^llama-b\d+-bin-win-cuda-12\.4-x64\.zip$', '^cudart-llama-bin-win-cuda-12\.4-x64\.zip$'
        'llama.cpp/vulkan'   = , '^llama-b\d+-bin-win-vulkan-x64\.zip$'
        'sd.cpp/cuda'        = '^sd-master-[0-9a-f]+-bin-win-cuda12-x64\.zip$', '^cudart-sd-bin-win-cu12-x64\.zip$'
        'sd.cpp/vulkan'      = , '^sd-master-[0-9a-f]+-bin-win-vulkan-x64\.zip$'
        'llama-swap/default' = , '^llama-swap_\d+_windows_amd64\.zip$'
    }["$Engine/$variant"]
    if (-not $patterns) { return $null }
    $dir = Join-Path $script:WorkDir "upstream\$Engine-$tag-$variant"
    $done = Join-Path $dir 'complete'
    if (-not (Test-Path $done)) {
        if ($DryRun) { return "the upstream release of $tag (would be downloaded)" }
        $repo = $script:Engines[$Engine].Github
        $names = @(gh release view $tag -R $repo --json assets --jq '.assets[].name')
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force "$dir\zip" | Out-Null
        foreach ($pattern in $patterns) {
            $name = $names | Where-Object { $_ -match $pattern } | Select-Object -First 1
            if (-not $name) { if ($pattern -like '^cudart*') { continue }; throw "the upstream release $tag has no asset for $variant" }
            Write-Host "  downloading $name"
            gh release download $tag -R $repo -p $name -D "$dir\zip"
            if ($LASTEXITCODE) { throw "download of $name failed" }
            Expand-Archive "$dir\zip\$name" "$dir\bin" -Force
        }
        Set-Content $done $tag
    }
    (Get-ChildItem "$dir\bin" -Recurse -Filter $binaryName | Select-Object -First 1).FullName
}

function Find-Binary {
    if ($BinaryDir) { $dirs = @($BinaryDir) }
    else {
        $state = Read-State $Engine
        $assets = @(if ($state.build -and $state.build.tag -eq $tag) { $state.build.targets | Where-Object { $_.built } | Select-Object -First 1 | ForEach-Object { $_.assets } })
        if ($assets) {
            $dir = Join-Path $script:WorkDir "test\$Engine-$tag"
            if (-not $DryRun) {
                Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
                foreach ($a in $assets) { Expand-Archive $a.path $dir -Force }
            } else { return "the Kata build of $tag ($($assets[0].name))" }
            $dirs = @($dir)
        } else {
            $dirs = @(Get-ChildItem (Join-Path $dojoHome "engines\$Engine") -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match "^$([regex]::Escape($tag))(-kata\d+)?-" } | Sort-Object LastWriteTime -Descending | ForEach-Object FullName)
        }
    }
    foreach ($d in $dirs) {
        $exe = Get-ChildItem $d -Recurse -Filter $binaryName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($exe) { return $exe.FullName }
    }
    if (-not $BinaryDir) { $upstream = Get-UpstreamBinary; if ($upstream) { return $upstream } }
    throw "no $binaryName of $tag on this machine: build it, install that version from Dojo, or pass -BinaryDir"
}

# Every model of the llama-swap config Dojo generated: its yaml block, the command as one line, the capabilities and,
# for a server started with --config (audio.cpp), that config too, so a case can select on its task or family.
function Get-DojoModels {
    if (-not (Test-Path $swapConfig)) { throw "$swapConfig is missing: start Dojo once" }
    $text = (Get-Content $swapConfig -Raw) -replace "`r", ''
    foreach ($block in [regex]::Matches($text, "(?ms)^  (\S+):\n(.*?)(?=^  \S|^\S|\z)")) {
        $cmd = [regex]::Match($block.Value, "(?s)\n    cmd: '((?:[^']|'')*)'")
        if (-not $cmd.Success) { continue }
        $command = (($cmd.Groups[1].Value -replace "''", "'") -split "`n" | ForEach-Object Trim | Where-Object { $_ }) -join ' '
        $health = [regex]::Match($block.Value, '(?m)^    checkEndpoint: (\S+)')
        $caps = @{}
        foreach ($side in 'in', 'out') {
            $list = [regex]::Match($block.Value, "(?ms)^      ${side}:\n((?:      - \S+\n?)+)")
            $caps[$side] = @(if ($list.Success) { [regex]::Matches($list.Groups[1].Value, '- (\S+)') | ForEach-Object { $_.Groups[1].Value } })
        }
        $config = [regex]::Match($command, '--config (\S+\.json)')
        $extra = if ($config.Success -and (Test-Path $config.Groups[1].Value)) { Get-Content $config.Groups[1].Value -Raw } else { '' }
        [pscustomobject]@{
            Id = $block.Groups[1].Value
            Block = $block.Value
            Command = $command
            Health = if ($health.Success) { $health.Groups[1].Value } else { '/health' }
            In = $caps['in']; Out = $caps['out']
            Text = "$command`n$extra"
        }
    }
}

# The Dojo model a case runs on: its preferred `model` when installed and suitable, else the first installed model
# that fits `select` (see tests/README.md). $null when this machine has none.
function Select-Model($Test, $Models) {
    $s = $Test.select
    $runs = if ($s -and $s.runs) { $s.runs } elseif ($Engine -eq 'llama-swap') { $null } else { $binaryName }
    $fits = @(foreach ($m in $Models) {
        if ($runs -and $m.Command -notmatch "\\$([regex]::Escape($runs))(\s|$)") { continue }
        if ($s) {
            if (@(@($s.in) | Where-Object { $_ -and $_ -notin $m.In }).Count) { continue }
            if (@(@($s.out) | Where-Object { $_ -and $_ -notin $m.Out }).Count) { continue }
            if ($s.match -and $m.Text -notmatch $s.match) { continue }
            if ($s.exclude -and $m.Text -match $s.exclude) { continue }
        }
        $m
    })
    $preferred = $fits | Where-Object { $_.Id -eq $Test.model } | Select-Object -First 1
    if ($preferred) { $preferred } else { $fits | Select-Object -First 1 }
}

function Get-FreePort {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start()
    $port = $l.LocalEndpoint.Port; $l.Stop(); $port
}

function Get-Field($Object, [string]$Path) {
    foreach ($part in $Path -split '\.') {
        if ($null -eq $Object) { return $null }
        $Object = if ($part -match '^\d+$') { @($Object)[[int]$part] } else { $Object.$part }
    }
    $Object
}

function Invoke-Case($Test, $Entry, [string]$Exe, [string]$LogDir) {
    $entry = $Entry
    $port = Get-FreePort
    if ($Engine -eq 'llama-swap') {
        $config = Join-Path $LogDir 'llama-swap.yaml'
        Set-Content $config "healthCheckTimeout: 300`nmodels:`n$($entry.Block)"
        $arguments = "--config `"$config`" --listen 127.0.0.1:$port"
        $health = '/v1/models'
    } else {
        $m = [regex]::Match($entry.Command, "^(.*?$([regex]::Escape($binaryName)))\s+(.*)$")
        if (-not $m.Success) { throw "'$($entry.Id)' does not run $binaryName" }
        $arguments = $m.Groups[2].Value.Replace('${PORT}', "$port")
        $health = $entry.Health
    }
    $slug = $Test.name -replace '[^A-Za-z0-9._-]+', '-'
    $log = Join-Path $LogDir "$slug.log"
    $limit = if ($Test.loadTimeoutSeconds) { $Test.loadTimeoutSeconds } else { 300 }
    $server = Start-Process $Exe -ArgumentList $arguments -WorkingDirectory (Split-Path $Exe) -NoNewWindow -PassThru -RedirectStandardOutput $log -RedirectStandardError "$log.err"
    try {
        $base = "http://127.0.0.1:$port"
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            if ($server.HasExited) { throw "the server exited with $($server.ExitCode) while loading, see $log.err" }
            try { if ((Invoke-WebRequest "$base$health" -TimeoutSec 5 -SkipHttpErrorCheck).StatusCode -eq 200) { break } } catch { }
            if ($clock.Elapsed.TotalSeconds -gt $limit) { throw "the server was not ready after $limit s, see $log.err" }
            Start-Sleep -Milliseconds 500
        }
        $load = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
        $max = if ($Test.expect.maxSeconds) { [int]$Test.expect.maxSeconds } else { 600 }
        $out = Join-Path $LogDir "$slug.response"
        $clock.Restart()
        $request = @{ Uri = "$base$($Test.request.path)"; Method = 'Post'; TimeoutSec = $max; SkipHttpErrorCheck = $true; OutFile = $out; PassThru = $true
            ContentType = 'application/json; charset=utf-8'
            Body = [Text.Encoding]::UTF8.GetBytes(($Test.request.body | ConvertTo-Json -Depth 20).Replace('{model}', $entry.Id)) }
        try { $response = Invoke-WebRequest @request }
        catch { throw "no answer within $max s: $($_.Exception.Message)" }
        $seconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
        $status = if ($Test.expect.status) { [int]$Test.expect.status } else { 200 }
        if ($response.StatusCode -ne $status) { throw "HTTP $($response.StatusCode) instead of $status, see $out" }
        if ($Test.expect.minBytes -and (Get-Item $out).Length -lt $Test.expect.minBytes) { throw "the answer is $((Get-Item $out).Length) bytes, expected at least $($Test.expect.minBytes), see $out" }
        if ($Test.expect.field) {
            $value = [string](Get-Field (Get-Content $out -Raw | ConvertFrom-Json) $Test.expect.field)
            if (-not $value) { throw "the answer has no $($Test.expect.field), see $out" }
            if ($Test.expect.contains -and -not $value.Contains([string]$Test.expect.contains)) { throw "$($Test.expect.field) does not contain '$($Test.expect.contains)', see $out" }
            if ($Test.expect.minLength -and $value.Length -lt $Test.expect.minLength) { throw "$($Test.expect.field) has $($value.Length) characters, expected at least $($Test.expect.minLength)" }
        }
        @{ load = $load; seconds = $seconds }
    } finally {
        if (-not $server.HasExited) { $server.Kill($true); $null = $server.WaitForExit(30000) }
    }
}

try { $exe = Find-Binary }
catch { Write-Host "not run: $($_.Exception.Message)"; exit 1 }
Write-Host "$Engine $(if ($BinaryDir) { '(binary given by hand)' } else { $tag }), binary: $exe"
try { $models = @(Get-DojoModels) }
catch { Write-Host "not run: $($_.Exception.Message)"; exit 7 }
# What a case needs, in words, for the message shown when no installed model fits it.
function Get-Need($Test) { if ($Test.needs) { $Test.needs } else { "a model like '$($Test.model)'" } }
if ($DryRun) {
    foreach ($c in $cases) {
        $pick = Select-Model $c $models
        Write-Host "  would run: $($c.name) $(if ($pick) { "($($pick.Id))" } else { "- skipped: no model installed in Dojo for it, needs $(Get-Need $c)" })"
    }
    return
}

if (-not $Force) {
    $running = @()
    try { $running = @((Invoke-RestMethod "http://127.0.0.1:$swapPort/running" -TimeoutSec 5).running) } catch { }
    if ($running) {
        Write-Host "not run: Dojo has a model loaded ($(($running | ForEach-Object model) -join ', ')). Unload it, or pass -Force to run next to it."
        exit 5
    }
}

$logDir = Join-Path $script:WorkDir "test\logs\$Engine-$(if ($BinaryDir) { 'by-hand' } else { $tag })"
New-Item -ItemType Directory -Force $logDir | Out-Null
$state = Read-State $Engine
$before = if ($state.test -and $state.test.tag -ne $tag) { $state.test } else { $state.testBefore }
$results = @()
foreach ($c in $cases) {
    $pick = Select-Model $c $models
    $r = @{ name = $c.name; model = $pick.Id; passed = $true; skipped = $false; load = $null; seconds = $null; error = $null }
    if (-not $pick) {
        # Not an engine failure: this machine's Dojo has no model the case can run on.
        $r.passed = $false; $r.skipped = $true
        $r.error = "skipped: no model installed in Dojo can run it; install $(Get-Need $c) in Dojo (Models page) and run the test again"
        Write-Host "  skipped: $($c.name) (no suitable model installed in Dojo)"
    } else {
        Write-Host "  running: $($c.name) ($($pick.Id))"
        try { $timing = Invoke-Case $c $pick $exe $logDir; $r.load = $timing.load; $r.seconds = $timing.seconds }
        catch { $r.passed = $false; $r.error = $_.Exception.Message }
    }
    $results += $r
}

$rows = foreach ($r in $results) {
    $old = if ($before) { @($before.results) | Where-Object { $_.name -eq $r.name } | Select-Object -First 1 }
    [pscustomobject]@{ case = $r.name; model = $(if ($r.model) { $r.model } else { '-' })
        result = $(if ($r.skipped) { 'skipped' } elseif ($r.passed) { 'passed' } else { 'FAILED' }); load = $r.load; seconds = $r.seconds
        before = $(if ($old) { "$($old.seconds) ($($before.tag))" } else { '-' }) }
}
Write-Host ($rows | Format-Table -AutoSize | Out-String).TrimEnd()
foreach ($r in $results | Where-Object { -not $_.passed }) { Write-Host "  $($r.name): $($r.error)" }

# a binary given by hand is not known to be the adopted tag: its results are shown, never recorded
if (-not $BinaryDir) {
    if ($before) { $state.testBefore = $before }
    $state.engine = $Engine
    $state.test = @{ tag = $tag; binary = $exe; results = $results; at = (Get-Date).ToString('o') }
    Save-State $Engine $state
}
$skipped = @($results | Where-Object { $_.skipped }).Count
$ran = $results.Count - $skipped
$failed = @($results | Where-Object { -not $_.passed -and -not $_.skipped }).Count
Write-Host "result: $($ran - $failed) of $ran passed on $(if ($BinaryDir) { "the binary of $BinaryDir (not recorded)" } else { $tag })$(if ($skipped) { ", $skipped skipped (no suitable model installed in Dojo)" })"
if ($failed) { exit 6 }
if (-not $ran) {
    Write-Host "NOTHING WAS TESTED: this machine's Dojo has no model that $Engine's test cases can run on. This is not an engine error."
    Write-Host "Install one of the models listed above in Dojo (Models page), then run the test again."
    exit 7
}
