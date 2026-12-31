# What every pipeline does on this PC, whichever platform it builds: console output, native commands,
# prompts, reading pipeline.config.json, checking Docker, building the toolchain image, and saving
# and pruning runs. Dot-sourced by build.ps1, which owns the options and the platform's own steps.
#
# Keep this file ASCII: Windows PowerShell 5.1 reads a file without a BOM in the system code page.

# =================================================================================================
# Console output
# =================================================================================================

try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)

# One visual language with the container's renderer (docker/pretty.js), in a different colour: host
# stages are magenta and say HOST, container stages are cyan. Glyphs are built from code points so
# this file stays ASCII.
$script:G = @{
    Heavy   = [string][char]0x2501
    Light   = [string][char]0x2500
    Check   = [string][char]0x2714
    Cross   = [string][char]0x2716
    Arrow   = [string][char]0x25B8
    Diamond = [string][char]0x25C6
    Warn    = [string][char]0x26A0
    Dot     = [string][char]0x00B7
}
$script:Width = 100
try { if ([Console]::WindowWidth -gt 0) { $script:Width = [Math]::Max(72, [Math]::Min([Console]::WindowWidth - 1, 110)) } } catch { }


function Write-Info([string]$Text) { Write-Host "  $($script:G.Arrow) " -ForegroundColor Magenta -NoNewline; Write-Host $Text }
function Write-Note([string]$Text) { Write-Host "    $Text" -ForegroundColor DarkGray }
function Write-Ok([string]$Text) { Write-Host "  $($script:G.Check) " -ForegroundColor Green -NoNewline; Write-Host $Text }
function Write-Warn([string]$Text) { Write-Host "  $($script:G.Warn) " -ForegroundColor Yellow -NoNewline; Write-Host $Text -ForegroundColor Yellow }
function Write-Kv([string]$Key, [string]$Value) {
    Write-Host ('    {0,-14} ' -f $Key) -ForegroundColor DarkGray -NoNewline
    Write-Host $Value
}

# A full-width rule with an optional title on the left and text on the right.
function Write-Rule([string]$Title, [string]$Right, [ConsoleColor]$Color, [switch]$Heavy) {
    $ch = $script:G.Light
    if ($Heavy) { $ch = $script:G.Heavy }
    if (-not $Title) {
        Write-Host ($ch * $script:Width) -ForegroundColor $Color
        return
    }
    $left = "$ch$ch $Title "
    $tail = ''
    if ($Right) { $tail = " $Right" }
    $fill = [Math]::Max(4, $script:Width - $left.Length - $tail.Length)
    Write-Host ($left + ($ch * $fill)) -ForegroundColor $Color -NoNewline
    Write-Host $tail -ForegroundColor DarkGray
}

function Get-Clock {
    $s = [int]((Get-Date) - $script:StartedAt).TotalSeconds
    return ('{0:00}:{1:00}' -f [int][Math]::Floor($s / 60), ($s % 60))
}

function Format-Duration([double]$Seconds) {
    $s = [int][math]::Round($Seconds)
    return ('{0}m{1:00}s' -f [int][math]::Floor($s / 60), ($s % 60))
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    return ('{0:N1} MB' -f ($Bytes / 1MB))
}

$script:Stage = @{ Num = 0; Total = 0; Name = ''; Started = $null; Prefix = '' }

function Start-Stage([string]$Name) {
    Complete-Stage
    $script:Stage.Num++
    $script:Stage.Name = $Name
    $script:Stage.Started = Get-Date
    Write-Host ''
    Write-Rule ('HOST {0}{1}/{2}  {3}' -f $script:Stage.Prefix, $script:Stage.Num, $script:Stage.Total, $Name) "+$(Get-Clock)" Magenta
}

function Complete-Stage {
    if ($script:Stage.Name) {
        $took = ((Get-Date) - $script:Stage.Started).TotalSeconds
        Write-Host "  $($script:G.Check) " -ForegroundColor Green -NoNewline
        Write-Host $script:Stage.Name -NoNewline
        Write-Host (' ' + (Format-Duration $took)) -ForegroundColor DarkGray
        $script:Stage.Name = ''
    }
}

function Reset-Stages([int]$Total, [string]$Prefix) {
    $script:Stage.Num = 0
    $script:Stage.Total = $Total
    $script:Stage.Name = ''
    $script:Stage.Prefix = $Prefix
}

# =================================================================================================
# Native commands
#
# Windows PowerShell 5.1 turns native stderr into ErrorRecords, which $ErrorActionPreference =
# 'Stop' makes terminating, and prints an empty stderr line as
# "System.Management.Automation.RemoteException". Every native call goes through one of these two.
# =================================================================================================

function Remove-Ansi([string]$Text) { return ($Text -replace "\x1B\[[0-9;?]*[ -/]*[@-~]", '') }

# Captures and/or logs output. Returns @{ ExitCode; Output }.
function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$LogPath,
        [switch]$Quiet,
        # 'docker': BuildKit --progress=plain output. Step headers, DONE and CACHED, and errors are
        # shown; RUN output goes to the log only, unless -Verbose.
        [string]$Style = 'plain'
    )
    $lines = New-Object System.Collections.Generic.List[string]
    $writer = $null
    if ($LogPath) {
        $writer = New-Object System.IO.StreamWriter($LogPath, $true, (New-Object System.Text.UTF8Encoding($false)))
        $writer.AutoFlush = $true
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $FilePath @Arguments 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $line = $_.Exception.Message } else { $line = [string]$_ }
            if ($line -eq 'System.Management.Automation.RemoteException') { $line = '' }
            $lines.Add($line)
            if ($writer) { $writer.WriteLine((Remove-Ansi $line)) }
            if (-not $Quiet) { Write-StyledLine $line $Style }
        }
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
        if ($writer) { $writer.Dispose() }
    }
    return @{ ExitCode = $code; Output = $lines }
}

function Write-StyledLine([string]$Line, [string]$Style) {
    if ($Style -ne 'docker') {
        Write-Host "    $Line" -ForegroundColor DarkGray
        return
    }
    if ($Line -match '^#\d+ \[[^\]]+\] ' -or $Line -match '^#\d+ exporting to image$') {
        Write-Host "  $($script:G.Diamond) " -ForegroundColor Magenta -NoNewline
        Write-Host (($Line -replace '^#\d+ ', '') -replace '\s{2,}', ' ')
    }
    elseif ($Line -match '^#\d+ (DONE|CACHED)') {
        Write-Host "      $($Line -replace '^#\d+ ', '')" -ForegroundColor DarkGreen
    }
    elseif ($Line -match '(?i)^#\d+ ERROR|\berror\b|failed to') {
        Write-Host "    $Line" -ForegroundColor Red
    }
    elseif ($script:Verbose) {
        Write-Host "    $Line" -ForegroundColor DarkGray
    }
}

# Lets the process write straight to this console, keeping its TTY and colours. Returns nothing:
# read $LASTEXITCODE afterwards. Must be called as a statement, never assigned, or PowerShell
# captures the output instead of showing it.
function Invoke-Passthrough([string]$FilePath, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $FilePath @Arguments }
    finally { $ErrorActionPreference = $previous }
}

# =================================================================================================
# Prompts
# =================================================================================================

function Test-InteractiveConsole {
    try { return (-not [Console]::IsInputRedirected) -and (-not [Console]::IsOutputRedirected) }
    catch { return $false }
}

function Read-Choice([string]$Title, [string[]]$Options, [int]$Default = 0) {
    Write-Host ''
    Write-Host $Title -ForegroundColor Cyan
    for ($i = 0; $i -lt $Options.Count; $i++) {
        $marker = ' '
        if ($i -eq $Default) { $marker = '*' }
        Write-Host ('  {0} {1}) {2}' -f $marker, ($i + 1), $Options[$i])
    }
    while ($true) {
        $answer = Read-Host ('Choose 1-{0} [{1}]' -f $Options.Count, ($Default + 1))
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        $n = 0
        if ([int]::TryParse($answer.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return ($n - 1) }
        Write-Host "Enter a number from 1 to $($Options.Count)." -ForegroundColor Yellow
    }
}

function Read-YesNo([string]$Question, [bool]$Default) {
    $hint = '[y/N]'
    if ($Default) { $hint = '[Y/n]' }
    while ($true) {
        $answer = Read-Host "$Question $hint"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
        switch -Regex ($answer.Trim()) {
            '^(y|yes)$' { return $true }
            '^(n|no)$' { return $false }
        }
        Write-Host 'Answer y or n.' -ForegroundColor Yellow
    }
}

function Read-Text([string]$Question, [string]$Default) {
    $answer = Read-Host "$Question [$Default]"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return $answer.Trim()
}

# =================================================================================================
# Options
# =================================================================================================

function Get-JsonValue($Object, [string]$Path) {
    $node = $Object
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $node) { return $null }
        $prop = $node.PSObject.Properties[$part]
        if ($null -eq $prop) { return $null }
        $node = $prop.Value
    }
    return $node
}

# =================================================================================================
# The project: pipeline.config.json, and what the app's own files say
# =================================================================================================

function Get-ConfigValue([string]$Path, $Default) {
    $v = Get-JsonValue $script:Config $Path
    if ($null -eq $v -or ($v -is [string] -and -not $v.Trim())) { return $Default }
    return $v
}

function Read-JsonFile([string]$Path) {
    try { return (Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json) }
    catch { throw "$Path is not valid JSON: $($_.Exception.Message)" }
}

# A name Docker accepts for a container, a volume and an image: lower case letters, digits and -.
function ConvertTo-Slug([string]$Text) {
    return (($Text.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-'))
}

# Reads the config and the app, and sets the $script: values the rest of the pipeline uses:
# Config, ProjectRoot, MobileDir, MobilePath, Slug, AppName, PackageManager, BuildArgs.
function Initialize-Project([string]$ProjectOverride) {
    $script:ConfigPath = Join-Path $script:PipelineRoot 'pipeline.config.json'
    if (-not (Test-Path -LiteralPath $script:ConfigPath -PathType Leaf)) { throw "$($script:ConfigPath) is missing." }
    $script:Config = Read-JsonFile $script:ConfigPath

    $root = $ProjectOverride
    $base = (Get-Location).ProviderPath
    if (-not $root) {
        $root = Get-ConfigValue 'projectRoot' ''
        $base = $script:PipelineRoot
    }
    if (-not $root) {
        throw 'No project to build. Set "projectRoot" in pipeline.config.json to the folder of your app repository, or pass -Project <folder>.'
    }
    if (-not [System.IO.Path]::IsPathRooted($root)) { $root = Join-Path $base $root }
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw "The project folder $root does not exist." }
    $script:ProjectRoot = (Resolve-Path -LiteralPath $root).ProviderPath.TrimEnd('\')
    foreach ($p in @($script:ProjectRoot, $script:PipelineRoot)) {
        if ($p -match ',') { throw "The path $p contains a comma, which docker --mount cannot take." }
    }

    $mobile = ([string](Get-ConfigValue 'mobileDir' '.')).Replace('\', '/').Trim('/')
    if ($mobile -like './*') { $mobile = $mobile.Substring(2) }
    if (-not $mobile) { $mobile = '.' }
    $script:MobileDir = $mobile
    $script:MobilePath = $script:ProjectRoot
    if ($mobile -ne '.') { $script:MobilePath = Join-Path $script:ProjectRoot $mobile.Replace('/', '\') }

    $manifest = Join-Path $script:MobilePath 'package.json'
    if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
        throw "No package.json in $($script:MobilePath). Check `"projectRoot`" and `"mobileDir`" in pipeline.config.json."
    }
    if (-not (Get-JsonValue (Read-JsonFile $manifest) 'dependencies.expo')) {
        throw "$manifest does not depend on expo. This pipeline builds Expo apps (expo prebuild generates the native project). In a monorepo, `"mobileDir`" must name the app's own folder."
    }

    $script:PackageManager = ''
    if (Test-Path -LiteralPath (Join-Path $script:ProjectRoot 'pnpm-lock.yaml')) { $script:PackageManager = 'pnpm' }
    elseif (Test-Path -LiteralPath (Join-Path $script:ProjectRoot 'package-lock.json')) { $script:PackageManager = 'npm' }
    else {
        throw "No pnpm-lock.yaml or package-lock.json in $($script:ProjectRoot). The pipeline installs from a lockfile and supports pnpm and npm; for a monorepo, `"projectRoot`" is the folder that holds the lockfile."
    }

    # app.json is optional: an app may be configured in app.config.js or .ts alone, which only the
    # container can evaluate. Here it only names things.
    $appJson = Join-Path $script:MobilePath 'app.json'
    $app = $null
    if (Test-Path -LiteralPath $appJson) { $app = Read-JsonFile $appJson }
    $folder = Split-Path -Leaf $script:ProjectRoot
    $appSlug = Get-JsonValue $app 'expo.slug'
    if (-not $appSlug) { $appSlug = $folder }
    $script:Slug = ConvertTo-Slug ([string](Get-ConfigValue 'slug' $appSlug))
    if (-not $script:Slug) { throw 'Set "slug" in pipeline.config.json: a short name of letters, digits and hyphens.' }
    $script:AppName = Get-JsonValue $app 'expo.name'
    if (-not $script:AppName) { $script:AppName = $script:Slug }

    # Dockerfile ARG overrides. pnpm follows the project's own packageManager field unless the config
    # says otherwise, so the image always carries the version the lockfile was written with.
    $script:BuildArgs = New-Object System.Collections.Generic.List[string]
    $named = @()
    $overrides = Get-JsonValue $script:Config 'docker.buildArgs'
    if ($overrides) {
        foreach ($p in ($overrides.PSObject.Properties | Sort-Object Name)) {
            if ("$($p.Value)" -match '"') { throw "docker.buildArgs.$($p.Name) must not contain a double quote." }
            $script:BuildArgs.Add("$($p.Name)=$($p.Value)")
            $named += $p.Name
        }
    }
    if ($script:PackageManager -eq 'pnpm' -and $named -notcontains 'PNPM_VERSION') {
        $rootManifest = Join-Path $script:ProjectRoot 'package.json'
        $pin = ''
        if (Test-Path -LiteralPath $rootManifest) { $pin = [string](Get-JsonValue (Read-JsonFile $rootManifest) 'packageManager') }
        if ($pin -match '^pnpm@([0-9][^+]*)') { $script:BuildArgs.Add("PNPM_VERSION=$($Matches[1])") }
    }

    foreach ($n in @(Get-ConfigValue 'passEnv' @())) {
        if ($n -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "`"passEnv`" lists '$n', which is not an environment variable name." }
    }
}

# -OutputRoot, then "outputRoot" in the config, then output\ beside build.ps1.
function Resolve-OutputRoot([string]$Override) {
    $root = $Override
    $base = (Get-Location).ProviderPath
    if (-not $root) {
        $root = [string](Get-ConfigValue 'outputRoot' 'output')
        $base = $script:PipelineRoot
    }
    if (-not [System.IO.Path]::IsPathRooted($root)) { $root = Join-Path $base $root }
    $full = [System.IO.Path]::GetFullPath($root).TrimEnd('\')
    if ($full -match ',') { throw "The output path $full contains a comma, which docker --mount cannot take." }
    if ($full -ieq $script:ProjectRoot) { throw 'The output folder cannot be the project folder itself.' }
    $drive = [System.IO.Path]::GetPathRoot($full)
    if (-not (Test-Path -LiteralPath $drive)) { throw "Drive $drive does not exist. Change `"outputRoot`" in pipeline.config.json or pass -OutputRoot." }
    New-Item -ItemType Directory -Force -Path $full | Out-Null
    return $full
}

# The API address: -ApiBaseUrl, then "apiBaseUrl" in the config, then none. An empty address means
# the app has no API, or takes its address some other way.
function Resolve-ApiBaseUrl([string]$Given, [bool]$Prompt) {
    $url = $Given
    if (-not $url -and -not $script:Bound.ContainsKey('ApiBaseUrl')) {
        $url = [string](Get-ConfigValue 'apiBaseUrl' '')
        if ($Prompt) {
            $shown = $url
            if (-not $shown) { $shown = 'none' }
            $url = Read-Text "API base URL, frozen into the build as $(Get-ConfigValue 'apiUrlVariable' 'EXPO_PUBLIC_API_BASE_URL')" $shown
            if ($url -eq 'none') { $url = '' }
        }
    }
    $url = "$url".Trim().TrimEnd('/')
    if ($url -and $url -notmatch '^https?://[^\s"]+$') { throw "The API base URL must be an http:// or https:// address, got '$url'." }
    return $url
}

function Write-ProjectPlan($o) {
    Write-Kv 'project' "$($script:AppName)   $($script:ProjectRoot)"
    if ($script:MobileDir -ne '.') { Write-Kv 'app folder' $script:MobileDir }
    Write-Kv 'packages' "$($script:PackageManager), from its lockfile"
    if ($o.ApiBaseUrl) { Write-Kv 'API base URL' "$($o.ApiBaseUrl) (frozen into the build)" }
    else { Write-Kv 'API base URL' 'none set' }
}

function Write-RunPlan($o) {
    Write-Kv 'clean build' ($(if ($o.Clean) { 'yes' } else { 'no, incremental' }))
    Write-Kv 'output' $o.OutputRoot
    $gitText = $script:Git.Sha
    if ($script:Git.Dirty) { $gitText = "$($script:Git.Sha), with uncommitted changes (tagged $($script:Git.Tag))" }
    Write-Kv 'git' $gitText
    if ($script:Verbose) { Write-Kv 'log detail' 'verbose: every tool line is printed' }
}

# =================================================================================================
# Preflight
# =================================================================================================

# $WantGb is the memory the platform's build is comfortable with; below it, a warning.
function Test-Docker([double]$WantGb) {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw 'The docker CLI is not on PATH. Install Docker Desktop, then open a new cmd window.'
    }
    $r = Invoke-Native docker @('info', '--format', '{{.OSType}}|{{.MemTotal}}|{{.NCPU}}|{{.ServerVersion}}') -Quiet
    if ($r.ExitCode -ne 0) {
        throw ("The Docker engine is not reachable. Start Docker Desktop and wait for 'Engine running'. " + (($r.Output | Where-Object { $_ }) -join ' '))
    }
    $parts = ($r.Output | Where-Object { $_ } | Select-Object -Last 1).Split('|')
    if ($parts[0] -ne 'linux') { throw "Docker is running $($parts[0]) containers. Switch Docker Desktop to Linux containers." }
    $memGb = [double]$parts[1] / 1GB
    Write-Note ('Docker {0}, Linux engine, {1:N1} GB memory, {2} CPUs' -f $parts[3], $memGb, $parts[2])
    if ($memGb -lt $WantGb) {
        Write-Warn ('Docker has {0:N1} GB of memory and this build is comfortable with {1:N0} GB. Raise memory= in %USERPROFILE%\.wslconfig, or see README.md for building with less.' -f $memGb, $WantGb)
    }
    return @{ Version = $parts[3]; MemoryGb = $memGb }
}

function Get-GitInfo {
    $sha = 'nogit'
    $dirty = $false
    if (Get-Command git -ErrorAction SilentlyContinue) {
        $r = Invoke-Native git @('-C', $script:ProjectRoot, 'rev-parse', '--short=7', 'HEAD') -Quiet
        if ($r.ExitCode -eq 0) { $sha = ($r.Output | Where-Object { $_ } | Select-Object -First 1).Trim() }
        $s = Invoke-Native git @('-C', $script:ProjectRoot, 'status', '--porcelain', '--untracked-files=no') -Quiet
        if ($s.ExitCode -eq 0) { $dirty = @($s.Output | Where-Object { $_ }).Count -gt 0 }
    }
    $tag = $sha
    if ($dirty) { $tag = "$sha-dirty" }
    return @{ Sha = $sha; Dirty = $dirty; Tag = $tag }
}

# =================================================================================================
# Toolchain images
# =================================================================================================

# Short hash of everything that goes into the image: every file under docker/, and the Dockerfile ARG
# overrides. CR is ignored so a CRLF checkout hashes like an LF one.
function Get-ToolchainHash {
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $script:PipelineRoot 'docker') -Recurse -File)) {
        $rel = $f.FullName.Substring($script:PipelineRoot.Length + 1).Replace('\', '/')
        $entries.Add(@{ Rel = $rel; Path = $f.FullName })
    }
    $sorted = @($entries | Sort-Object { $_.Rel } -CaseSensitive)
    $stream = New-Object System.IO.MemoryStream
    foreach ($e in $sorted) {
        $head = [System.Text.Encoding]::UTF8.GetBytes($e.Rel + "`n")
        $stream.Write($head, 0, $head.Length)
        $bytes = [System.IO.File]::ReadAllBytes($e.Path)
        $clean = New-Object System.Collections.Generic.List[byte] ($bytes.Length)
        foreach ($b in $bytes) { if ($b -ne 13) { $clean.Add($b) } }
        $arr = $clean.ToArray()
        $stream.Write($arr, 0, $arr.Length)
    }
    $tail = [System.Text.Encoding]::UTF8.GetBytes(($script:BuildArgs -join "`n"))
    $stream.Write($tail, 0, $tail.Length)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash($stream.ToArray()) } finally { $sha.Dispose() }
    return (($digest | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 12)
}

function Test-ImageExists([string]$Tag) {
    return ((Invoke-Native docker @('image', 'inspect', '--format', '{{.Id}}', $Tag) -Quiet).ExitCode -eq 0)
}

function Test-ImageRuns([string]$Tag) {
    return ((Invoke-Native docker @('run', '--rm', '--entrypoint', 'true', $Tag) -Quiet).ExitCode -eq 0)
}

# docker build with a Docker Desktop pitfall handled: it can drop the client
# connection ("failed to receive status: rpc error ... EOF") while unpacking a multi-GB image even
# though the build completed. So a failed build is judged by whether the image actually runs.
function Invoke-ImageBuild([string]$Tag, [string[]]$BuildArgs, [string[]]$RetryArgs, [string]$LogPath) {
    $r = Invoke-Native docker $BuildArgs -LogPath $LogPath -Style docker
    if ($r.ExitCode -eq 0) { return }
    if (Test-ImageRuns $Tag) {
        Write-Warn "docker build exited with $($r.ExitCode), but $Tag exists and runs, so the build completed and the client lost its connection. Continuing; see $LogPath."
        return
    }
    Write-Warn "docker build exited with $($r.ExitCode). Retrying once with the layer cache."
    $r = Invoke-Native docker $RetryArgs -LogPath $LogPath -Style docker
    if ($r.ExitCode -eq 0) { return }
    if (Test-ImageRuns $Tag) {
        Write-Warn "docker build exited with $($r.ExitCode), but $Tag exists and runs. Continuing."
        return
    }
    Write-Host '    last lines of the image build:' -ForegroundColor DarkGray
    foreach ($l in ($r.Output | Select-Object -Last 30)) { Write-Host "    | $l" -ForegroundColor DarkGray }
    throw "docker build failed twice (exit code $($r.ExitCode)). See $LogPath."
}

# The image is named after the project as well as the platform, so two projects with different
# buildArgs never remove each other's. Docker's layer cache still shares identical layers.
function Use-ToolchainImage([string]$Platform, [string]$RunDir) {
    $hash = Get-ToolchainHash
    $repo = "$($script:Slug)-build-$Platform"
    $tag = "${repo}:$hash"

    if ((Test-ImageExists $tag) -and -not $RebuildImage) {
        Write-Info "reusing $tag (docker/ and its build arguments are unchanged)"
        return @{ Tag = $tag; Built = $false; Seconds = 0 }
    }

    $log = Join-Path $RunDir 'image-build.log'
    $context = Join-Path $script:PipelineRoot 'docker'
    $base = @('build', '--progress=plain', '--label', "mobile-build.toolchain=$Platform", '-t', $tag, '-f', (Join-Path $context 'Dockerfile'))
    foreach ($b in $script:BuildArgs) { $base += @('--build-arg', $b) }
    $first = $base
    if ($RebuildImage) { $first = $base + @('--no-cache', '--pull') }
    Write-Info "building $tag (first time only; it takes several minutes)"
    Write-Note "log: $log"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-ImageBuild $tag ($first + $context) ($base + $context) $log
    $sw.Stop()

    $old = Invoke-Native docker @('image', 'ls', $repo, '--format', '{{.Tag}}') -Quiet
    foreach ($t in $old.Output) {
        if ($t -and $t -ne $hash -and $t -ne '<none>') {
            $rm = Invoke-Native docker @('image', 'rm', "${repo}:$t") -Quiet
            if ($rm.ExitCode -eq 0) { Write-Note "removed old toolchain image ${repo}:$t" }
        }
    }
    return @{ Tag = $tag; Built = $true; Seconds = [int]$sw.Elapsed.TotalSeconds }
}

# =================================================================================================
# Runs
# =================================================================================================

function New-RunDir([string]$TargetRoot) {
    New-Item -ItemType Directory -Force -Path $TargetRoot | Out-Null
    while ($true) {
        $dir = Join-Path $TargetRoot (Get-Date -Format 'yyyyMMdd-HHmmss')
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir | Out-Null
            return $dir
        }
        Start-Sleep -Seconds 1
    }
}

function Remove-StaleContainer([string]$Name) {
    $r = Invoke-Native docker @('container', 'inspect', '--format', '{{.State.Status}}', $Name) -Quiet
    if ($r.ExitCode -ne 0) { return }
    $state = ($r.Output | Where-Object { $_ } | Select-Object -First 1)
    if ($state -eq 'running') {
        throw "Container $Name is already running, so another build of this target is in progress. If it is stuck: docker rm -f $Name"
    }
    Invoke-Native docker @('rm', '-f', $Name) -Quiet | Out-Null
    Write-Note "removed stale container $Name ($state)"
}

# Every mount and variable both pipelines pass. build.ps1 passes the platform's own MB_* values in
# $Vars and appends any further docker arguments.
function Get-CommonContainerArgs($Ctx, $Volumes, $Vars) {
    $a = New-Object System.Collections.Generic.List[string]
    $a.AddRange([string[]]@('--mount', "type=bind,source=$($script:ProjectRoot),target=/src,readonly"))
    $a.AddRange([string[]]@('--mount', "type=bind,source=$($script:ConfigPath),target=/pipeline/config.json,readonly"))
    $a.AddRange([string[]]@('--mount', "type=bind,source=$($Ctx.RunDir),target=/output"))
    foreach ($volume in $Volumes.Keys) {
        $a.AddRange([string[]]@('--mount', "type=volume,source=$volume,target=$($Volumes[$volume])"))
    }
    $memory = [string](Get-ConfigValue 'docker.memory' '')
    if ($memory) { $a.AddRange([string[]]@('--memory', $memory)) }

    # An output folder inside the project must not be copied into every later build.
    $exclude = ''
    if ($Ctx.Options.OutputRoot.StartsWith($script:ProjectRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        $exclude = '/' + $Ctx.Options.OutputRoot.Substring($script:ProjectRoot.Length + 1).Replace('\', '/') + '/'
    }
    $all = [ordered]@{
        MB_SLUG                = $script:Slug
        MB_MOBILE_REL          = $script:MobileDir
        MB_SYNC_EXCLUDE        = $exclude
        MB_API_BASE_URL        = $Ctx.Options.ApiBaseUrl
        MB_GIT_SHA             = $Ctx.Git.Sha
        MB_GIT_DIRTY           = $Ctx.Git.Dirty.ToString().ToLower()
        MB_CLEAN               = $(if ($Ctx.Options.Clean) { '1' } else { '0' })
        MB_IMAGE_TAG           = $Ctx.Image.Tag
        MB_IMAGE_BUILT         = $Ctx.Image.Built.ToString().ToLower()
        MB_IMAGE_BUILD_SECONDS = [string]$Ctx.Image.Seconds
    }
    if ($script:Verbose) { $all['MB_VERBOSE'] = '1' }
    foreach ($k in $Vars.Keys) { $all[$k] = $Vars[$k] }
    foreach ($k in $all.Keys) { $a.AddRange([string[]]@('-e', "$k=$($all[$k])")) }

    # By name only: docker copies each value from this process's environment when it is set, so no
    # secret appears on a command line or in a log.
    foreach ($n in @(Get-ConfigValue 'passEnv' @())) { $a.AddRange([string[]]@('-e', $n)) }
    return , $a
}

function Invoke-ContainerBuild([string]$Container, $ContainerArgs, $Ctx) {
    Remove-StaleContainer $Container
    $dockerArgs = New-Object System.Collections.Generic.List[string]
    $dockerArgs.AddRange([string[]]@('run', '--rm', '--init', '--name', $Container))
    if ($script:Interactive) { $dockerArgs.Add('-it') }
    $dockerArgs.AddRange($ContainerArgs)
    $dockerArgs.Add($Ctx.Image.Tag)
    Write-Info "docker run $($Ctx.Image.Tag) as container $Container"
    Write-Note "log: $(Join-Path $Ctx.RunDir 'build.log')"
    Invoke-Passthrough docker $dockerArgs.ToArray()
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        throw "The build failed with exit code $code. Full log: $(Join-Path $Ctx.RunDir 'build.log')"
    }
}

function Invoke-ContainerShell([string]$Container, $ContainerArgs, $Ctx) {
    Remove-StaleContainer $Container
    Write-Info "bash in $($Ctx.Image.Tag), with every build mount. /output is $($Ctx.RunDir)"
    Write-Note 'mb-build runs the build with these settings; exit leaves the shell.'
    $dockerArgs = New-Object System.Collections.Generic.List[string]
    $dockerArgs.AddRange([string[]]@('run', '--rm', '--init', '-it', '--name', $Container, '--entrypoint', 'bash'))
    $dockerArgs.AddRange($ContainerArgs)
    $dockerArgs.Add($Ctx.Image.Tag)
    Invoke-Passthrough docker $dockerArgs.ToArray()
}

function Complete-Run($Ctx) {
    $infoPath = Join-Path $Ctx.RunDir 'build-info.json'
    if (-not (Test-Path -LiteralPath $infoPath)) { throw "The build reported success but wrote no build-info.json in $($Ctx.RunDir)." }
    $info = Get-Content -Raw -LiteralPath $infoPath | ConvertFrom-Json
    $artifacts = @($info.artifacts)
    if ($artifacts.Count -eq 0) { throw 'The build reported success but produced no artifact.' }

    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($a in $artifacts) {
        $path = Join-Path $Ctx.RunDir $a.name
        if (-not (Test-Path -LiteralPath $path)) { throw "Artifact $($a.name) is listed in build-info.json but missing." }
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLower()
        if ($hash -ne $a.sha256) { throw "Artifact $($a.name) does not match the SHA-256 in build-info.json." }
        Write-Host "  $path" -ForegroundColor Green
        Write-Note "$(Format-Size $a.sizeBytes)   sha256 $hash"
        $paths.Add($path)
    }
    Write-Note "build log  $(Join-Path $Ctx.RunDir 'build.log')"
    if (Test-Path -LiteralPath (Join-Path $Ctx.RunDir 'image-build.log')) {
        Write-Note "image log  $(Join-Path $Ctx.RunDir 'image-build.log')"
    }

    $latest = Join-Path $Ctx.TargetRoot 'latest'
    if (Test-Path -LiteralPath $latest) { Remove-Item -LiteralPath $latest -Recurse -Force }
    Copy-Item -LiteralPath $Ctx.RunDir -Destination $latest -Recurse
    Write-Note "copied to  $latest"

    if ($KeepRuns -gt 0) {
        $runs = @(Get-ChildItem -LiteralPath $Ctx.TargetRoot -Directory |
                Where-Object { $_.Name -match '^\d{8}-\d{6}$' } |
                Sort-Object Name -Descending)
        foreach ($old in ($runs | Select-Object -Skip $KeepRuns)) {
            # Only ever a timestamped folder directly inside this target's output folder.
            if ($old.Parent.FullName -ieq $Ctx.TargetRoot) {
                Remove-Item -LiteralPath $old.FullName -Recurse -Force
                Write-Note "pruned old run $($old.Name)"
            }
        }
    }
    return @{ Info = $info; Paths = $paths; Latest = $latest }
}

# =================================================================================================
# The first and last things a run prints
# =================================================================================================

function Write-Banner([string]$Title) {
    Write-Host ''
    Write-Rule '' '' Magenta -Heavy
    Write-Host "  $Title " -ForegroundColor Magenta -NoNewline
    Write-Host ("$($script:G.Dot) the toolchain runs in a Linux container, never on this PC   {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm')) -ForegroundColor DarkGray
    Write-Rule '' '' Magenta -Heavy
}

function Write-Success($Done, [string]$Installed, $Links) {
    Write-Host ''
    Write-Rule '' '' Green -Heavy
    Write-Host "  $($script:G.Check) ALL DONE" -ForegroundColor Green -NoNewline
    Write-Host "  in $(Format-Duration ((Get-Date) - $script:StartedAt).TotalSeconds)" -ForegroundColor White
    Write-Rule '' '' Green -Heavy
    if ($Installed) { Write-Host "  installed and running on $Installed" -ForegroundColor Green }
    foreach ($p in $Done.Paths) { Write-Host "  $(Join-Path $Done.Latest (Split-Path -Leaf $p))" -ForegroundColor Cyan }
    foreach ($l in $Links) { Write-Host "  $l" -ForegroundColor Green }
    Write-Rule '' '' Green -Heavy
}

function Write-Failure($ErrorRecord) {
    Write-Host ''
    Write-Rule '' '' Red -Heavy
    Write-Host ("  $($script:G.Cross) BUILD FAILED after {0}" -f (Format-Duration ((Get-Date) - $script:StartedAt).TotalSeconds)) -ForegroundColor Red
    Write-Rule '' '' Red -Heavy
    if ($script:Stage.Name) { Write-Kv 'stage' "HOST $($script:Stage.Num)/$($script:Stage.Total) $($script:Stage.Name)" }
    Write-Kv 'reason' $ErrorRecord.Exception.Message
}
