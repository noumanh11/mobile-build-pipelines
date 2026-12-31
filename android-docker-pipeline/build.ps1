<#
.SYNOPSIS
    Builds an Expo app's Android APK or AAB inside a Linux container.

.DESCRIPTION
    Java, Gradle, the Android SDK and the NDK live in the container; this PC needs only Docker
    Desktop, and adb if you want the build installed on a device. The app's repository is mounted
    read-only and never written to.

    pipeline.config.json says which project to build and how. Each run writes
    <output>\<yyyyMMdd-HHmmss>\ with the APK or AAB, build.log and build-info.json, and mirrors the
    newest successful run to <output>\latest\.

    Run with no parameters for a menu. Works in Windows PowerShell 5.1 and from cmd through
    build.cmd. See README.md.

.EXAMPLE
    build.cmd
    Interactive menu.

.EXAMPLE
    build.cmd -Install -Yes
    Build an arm64 APK with the defaults, install it on the connected phone and launch it.

.EXAMPLE
    build.cmd -Abis arm64-v8a,x86_64 -Install -Yes
    The same for an emulator.

.EXAMPLE
    build.cmd -Project C:\code\another-app -Yes
    Build a different project with the same settings.
#>
[CmdletBinding()]
param(
    # The app's repository. Overrides "projectRoot" in pipeline.config.json.
    [string]$Project,

    # apk (installable) or aab (Google Play).
    [ValidateSet('apk', 'aab')]
    [string]$Format,

    # Comma-separated ABIs. arm64-v8a covers every phone from 2017 on; emulators need x86_64.
    [string]$Abis,

    # The API address frozen into the app. Overrides "apiBaseUrl"; '' builds with none.
    [string]$ApiBaseUrl,

    # Regenerate the native project and delete native build output.
    [switch]$Clean,

    # Rebuild the toolchain image from scratch (--no-cache --pull) even if it exists.
    [switch]$RebuildImage,

    # Open bash in the build container with every mount, for debugging. Run mb-build inside it.
    [switch]$Shell,

    # APK only: adb install -r the result and launch it.
    [switch]$Install,

    # adb serial of the device to install on. Needed only when several are connected.
    [string]$Device,

    # Parallel Gradle workers. Overrides "gradle.maxWorkers".
    [ValidateRange(1, 64)]
    [int]$MaxWorkers,

    # Overrides "outputRoot"; the default is output\ beside this script.
    [string]$OutputRoot,

    # Run folders to keep. 0 keeps all.
    [ValidateRange(0, 1000)]
    [int]$KeepRuns = 5,

    # Release signing: keystore file on this machine. Passwords are read from
    # ANDROID_KEYSTORE_PASSWORD and ANDROID_KEY_PASSWORD, never from the command line.
    [string]$Keystore,
    [string]$KeyAlias,

    # Non-interactive: no menu, no confirmation, defaults for anything not given.
    [switch]$Yes
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:Bound = $PSBoundParameters
$script:Verbose = $PSBoundParameters.ContainsKey('Verbose')
$script:PipelineRoot = $PSScriptRoot
$script:StartedAt = Get-Date
$script:AllAbis = @('arm64-v8a', 'armeabi-v7a', 'x86', 'x86_64')

. (Join-Path $PSScriptRoot 'lib\host.ps1')

# =================================================================================================
# Options
# =================================================================================================

function ConvertTo-AbiList([string]$Text) {
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($a in $Text.Split(',')) {
        $abi = $a.Trim()
        if (-not $abi) { continue }
        if ($script:AllAbis -notcontains $abi) { throw "Unknown ABI '$abi'. Use any of: $($script:AllAbis -join ', ')." }
        if (-not $list.Contains($abi)) { $list.Add($abi) }
    }
    if ($list.Count -eq 0) { throw 'No ABI given.' }
    return ($list -join ',')
}

function Resolve-Options {
    $script:Interactive = Test-InteractiveConsole
    if (-not $Yes -and -not $script:Interactive) {
        throw 'This console is not interactive, so there is no menu to show. Pass -Yes to build with the given options and the defaults.'
    }
    if ($Shell -and -not $script:Interactive) { throw '-Shell needs an interactive console.' }
    $prompt = (-not $Yes) -and (-not $Shell)

    $o = @{
        Format   = $Format
        Abis     = $Abis
        Clean    = [bool]$Clean
        Install  = [bool]$Install
        Device   = $Device
        Keystore = $null
        KeyAlias = $KeyAlias
    }

    if (-not $o.Format) {
        $o.Format = 'apk'
        if ($prompt) {
            $pick = Read-Choice 'Android package format' @(
                'apk   installs on a phone or emulator',
                'aab   Android App Bundle, for Google Play upload')
            $o.Format = @('apk', 'aab')[$pick]
        }
    }
    if (-not $o.Abis) {
        $o.Abis = 'arm64-v8a'
        if ($prompt) {
            $pick = Read-Choice 'CPU architectures (ABIs)' @(
                'arm64-v8a                           every phone from 2017 on, fastest build',
                'arm64-v8a,x86_64                    phones and x86_64 emulators',
                'arm64-v8a,armeabi-v7a,x86,x86_64    universal, slowest build')
            $o.Abis = @('arm64-v8a', 'arm64-v8a,x86_64', 'arm64-v8a,armeabi-v7a,x86,x86_64')[$pick]
        }
    }
    $o.Abis = ConvertTo-AbiList $o.Abis
    $o.ApiBaseUrl = Resolve-ApiBaseUrl $ApiBaseUrl $prompt

    if ($prompt -and -not $script:Bound.ContainsKey('Clean')) {
        $o.Clean = Read-YesNo 'Clean build? (slower: regenerates native and build output)' $false
    }
    if ($o.Format -eq 'apk' -and $prompt -and -not $script:Bound.ContainsKey('Install')) {
        $o.Install = Read-YesNo 'Install on a connected Android device afterwards?' $false
    }
    if ($o.Install -and $o.Format -ne 'apk') { throw '-Install needs -Format apk: adb cannot install an .aab.' }
    if ($o.Device -and -not $o.Install) { Write-Warn '-Device is used only with -Install and is ignored.' }

    if ($Keystore) {
        if (-not (Test-Path -LiteralPath $Keystore -PathType Leaf)) { throw "Keystore not found: $Keystore" }
        $o.Keystore = (Resolve-Path -LiteralPath $Keystore).ProviderPath
        if ($o.Keystore -match ',') { throw 'The keystore path must not contain a comma (docker --mount syntax).' }
        if (-not $o.KeyAlias) { throw '-Keystore needs -KeyAlias.' }
        if (-not [Environment]::GetEnvironmentVariable('ANDROID_KEYSTORE_PASSWORD')) {
            throw '-Keystore needs the keystore password in the ANDROID_KEYSTORE_PASSWORD environment variable (and ANDROID_KEY_PASSWORD if the key has its own).'
        }
    }
    elseif ($o.KeyAlias) {
        throw '-KeyAlias needs -Keystore.'
    }

    $o.OutputRoot = Resolve-OutputRoot $OutputRoot
    Show-Plan $o
    if ($prompt -and -not (Read-YesNo 'Start the build?' $true)) {
        Write-Host 'Cancelled.'
        exit 0
    }
    return $o
}

function Show-Plan($o) {
    Write-Host ''
    Write-Rule 'Build plan' '' Magenta
    Write-ProjectPlan $o
    Write-Kv 'android' ("$($o.Format) $($script:G.Dot) " + ($o.Abis -replace ',', ' + '))
    $signing = 'debug keystore (installs and runs; Google Play rejects it)'
    if ($o.Keystore) { $signing = "$($o.Keystore), alias $($o.KeyAlias)" }
    Write-Kv 'signing' $signing
    $install = 'no'
    if ($o.Install) {
        $install = 'yes, then launch it'
        if ($o.Device) { $install = "yes, on $($o.Device), then launch it" }
    }
    Write-Kv 'install' $install
    Write-RunPlan $o
}

# =================================================================================================
# adb
# =================================================================================================

function Find-Adb {
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($v in @('ANDROID_HOME', 'ANDROID_SDK_ROOT')) {
        $root = [Environment]::GetEnvironmentVariable($v)
        if ($root) { $candidates.Add((Join-Path $root 'platform-tools\adb.exe')) }
    }
    if ($env:LOCALAPPDATA) { $candidates.Add((Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe')) }
    $props = Join-Path $script:MobilePath 'android\local.properties'
    if (Test-Path -LiteralPath $props) {
        $line = Get-Content -LiteralPath $props | Where-Object { $_ -match '^\s*sdk\.dir\s*=' } | Select-Object -First 1
        if ($line) {
            $sdk = ($line -replace '^\s*sdk\.dir\s*=\s*', '') -replace '\\:', ':' -replace '\\\\', '\'
            $candidates.Add((Join-Path $sdk 'platform-tools\adb.exe'))
        }
    }
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    return $null
}

function Get-AdbDevices([string]$Adb) {
    $r = Invoke-Native $Adb @('devices') -Quiet
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($line in $r.Output) {
        if ($line -match '^(\S+)\s+(device|unauthorized|offline|no permissions.*)$') {
            $list.Add(@{ Serial = $Matches[1]; State = $Matches[2] })
        }
    }
    return , $list
}

function Get-DeviceProp([string]$Adb, [string]$Serial, [string]$Prop) {
    $r = Invoke-Native $Adb @('-s', $Serial, 'shell', 'getprop', $Prop) -Quiet
    return (($r.Output | Where-Object { $_ }) -join '').Trim()
}

function Select-Device([string]$Adb, [string]$Requested, [string]$Abis) {
    $all = Get-AdbDevices $Adb
    $ready = @($all | Where-Object { $_.State -eq 'device' })
    foreach ($d in ($all | Where-Object { $_.State -ne 'device' })) {
        Write-Warn "$($d.Serial) is $($d.State). Unlock it and accept the USB debugging prompt."
    }

    if ($Requested) {
        $match = @($ready | Where-Object { $_.Serial -eq $Requested })
        if ($match.Count -eq 0) { throw "Device $Requested is not connected and authorised. adb devices lists: $((@($all | ForEach-Object { $_.Serial + ' ' + $_.State })) -join ', ')" }
        $serial = $Requested
    }
    elseif ($ready.Count -eq 0) {
        throw 'No Android device or emulator is connected. Plug in a phone with USB debugging on (adb devices must list it as "device") or start an emulator.'
    }
    elseif ($ready.Count -eq 1) {
        $serial = $ready[0].Serial
    }
    elseif ((-not $Yes) -and $script:Interactive) {
        $labels = @($ready | ForEach-Object { '{0}   {1}' -f $_.Serial, (Get-DeviceProp $Adb $_.Serial 'ro.product.model') })
        $serial = $ready[(Read-Choice 'Several devices are connected. Install on which?' $labels 0)].Serial
    }
    else {
        $emulator = @($ready | Where-Object { $_.Serial -like 'emulator-*' })
        if ($emulator.Count -eq 0) { throw "Several devices are connected ($((@($ready | ForEach-Object { $_.Serial })) -join ', ')). Pass -Device <serial>." }
        $serial = $emulator[0].Serial
    }

    $model = Get-DeviceProp $Adb $serial 'ro.product.model'
    $deviceAbis = @((Get-DeviceProp $Adb $serial 'ro.product.cpu.abilist').Split(',') | Where-Object { $_ })
    # The device's own ABI is the first one it lists. An x86_64 emulator also lists arm64-v8a,
    # which it runs only through binary translation, and React Native cannot load its native
    # libraries that way: an arm64-only APK installs, then crashes at start with "couldn't find
    # DSO to load: libreactnative.so". So the primary ABI must be in the build, not just any ABI.
    $primary = $deviceAbis[0]
    if (@($Abis.Split(',')) -notcontains $primary) {
        throw "$serial ($model) runs $primary (it lists $($deviceAbis -join ', ')), but the build would contain only $Abis. Other ABIs run only through translation, where React Native cannot load its native libraries and the app crashes at start. Add it: -Abis $Abis,$primary"
    }
    Write-Note "device $serial ($model), ABIs $($deviceAbis -join ', ')"
    return @{ Serial = $serial; Model = $model }
}

function Install-Apk($Ctx, [string]$ApkPath, [string]$package) {
    $adb = $Ctx.Adb
    $serial = $Ctx.Device.Serial

    Write-Info "adb -s $serial install -r $(Split-Path -Leaf $ApkPath)"
    $r = Invoke-Native $adb @('-s', $serial, 'install', '-r', $ApkPath)
    $text = ($r.Output -join "`n")
    if ($r.ExitCode -ne 0 -or $text -notmatch 'Success') {
        if ($text -match 'INSTALL_FAILED_UPDATE_INCOMPATIBLE') {
            if ($Yes -or -not $script:Interactive) {
                throw "The $package already on $serial is signed with a different key. Uninstalling it deletes the app's data, so -Yes never does it. To do it yourself: adb -s $serial uninstall $package"
            }
            Write-Warn "The $package already on $serial is signed with a different key, so Android refuses the update."
            if (-not (Read-YesNo "Uninstall it first? This DELETES the app's data on the device." $false)) {
                throw 'Install cancelled; the existing app was left alone.'
            }
            $u = Invoke-Native $adb @('-s', $serial, 'uninstall', $package)
            if ($u.ExitCode -ne 0) { throw 'adb uninstall failed.' }
            $r = Invoke-Native $adb @('-s', $serial, 'install', '-r', $ApkPath)
            if ($r.ExitCode -ne 0 -or ($r.Output -join "`n") -notmatch 'Success') { throw 'adb install failed after uninstalling.' }
        }
        else {
            throw "adb install failed: $text"
        }
    }
    Write-Ok "installed on $serial ($($Ctx.Device.Model))"

    # An APK built against http://localhost reaches this PC's API over USB through adb reverse.
    if ($Ctx.Options.ApiBaseUrl -match '^http://(localhost|127\.0\.0\.1):(\d+)') {
        $port = $Matches[2]
        $rev = Invoke-Native $adb @('-s', $serial, 'reverse', "tcp:$port", "tcp:$port") -Quiet
        if ($rev.ExitCode -eq 0) { Write-Ok "adb reverse tcp:$port, so the app reaches the API on this PC" }
        else { Write-Warn "adb reverse tcp:$port failed; the app cannot reach $($Ctx.Options.ApiBaseUrl)." }
    }

    Write-Info "launching $package"
    # Clear the crash log first, so anything in it afterwards came from this launch.
    Invoke-Native $adb @('-s', $serial, 'logcat', '-b', 'crash', '-c') -Quiet | Out-Null
    $launch = Invoke-Native $adb @('-s', $serial, 'shell', 'monkey', '-p', $package, '-c', 'android.intent.category.LAUNCHER', '1') -Quiet
    if ($launch.ExitCode -ne 0 -or ($launch.Output -join ' ') -notmatch 'Events injected: 1') {
        throw "Could not launch $package. $($launch.Output -join ' ')"
    }
    Start-Sleep -Seconds 5
    # A process ID alone proves nothing: Android restarts an app that crashes at start, so a
    # crashing app can still have a process five seconds later. The crash log is the evidence.
    $crashLog = @((Invoke-Native $adb @('-s', $serial, 'logcat', '-b', 'crash', '-d') -Quiet).Output)
    $at = -1
    for ($i = 0; $i -lt $crashLog.Count; $i++) { if ($crashLog[$i] -match "Process: $([regex]::Escape($package))") { $at = $i; break } }
    if ($at -ge 0) {
        $reason = ''
        if ($at + 1 -lt $crashLog.Count) { $reason = ($crashLog[$at + 1] -replace '^.*AndroidRuntime:\s*', '').Trim() }
        throw "$package crashed on launch: $reason. Full trace: adb -s $serial logcat -b crash -d"
    }
    $running = Invoke-Native $adb @('-s', $serial, 'shell', 'pidof', $package) -Quiet
    if (($running.Output -join '').Trim()) {
        Write-Ok "$package launched and running"
        $Ctx.InstalledOn = "$serial ($($Ctx.Device.Model))"
    }
    else {
        Write-Warn "$package is not running 5 seconds after launch. Check: adb -s $serial logcat -b crash -d"
    }
}

# =================================================================================================
# The build
# =================================================================================================

function Get-AndroidArgs($Ctx) {
    $volumes = [ordered]@{
        "$($script:Slug)-android-workspace" = '/workspace'
        "$($script:Slug)-android-gradle"    = '/cache/gradle'
        "$($script:Slug)-android-ccache"    = '/cache/ccache'
        "$($script:Slug)-android-packages"  = '/cache/packages'
    }
    $o = $Ctx.Options
    $vars = [ordered]@{ MB_FORMAT = $o.Format; MB_ABIS = $o.Abis }
    if ($MaxWorkers) { $vars['MB_MAX_WORKERS'] = [string]$MaxWorkers }
    $extra = @()
    if ($o.Keystore) {
        $inContainer = '/signing/' + (Split-Path -Leaf $o.Keystore)
        $vars['MB_KEYSTORE_FILE'] = $inContainer
        $vars['MB_KEY_ALIAS'] = $o.KeyAlias
        # Name only: docker copies the value from this process's environment, so no password appears
        # on a command line or in a log.
        $extra = @('--mount', "type=bind,source=$($o.Keystore),target=$inContainer,readonly",
            '-e', 'ANDROID_KEYSTORE_PASSWORD', '-e', 'ANDROID_KEY_PASSWORD')
    }
    $a = Get-CommonContainerArgs $Ctx $volumes $vars
    if ($extra.Count -gt 0) { $a.AddRange([string[]]$extra) }
    return , $a
}

try {
    Write-Banner 'Android build'
    Initialize-Project $Project
    $script:Git = Get-GitInfo
    $options = Resolve-Options
    # Every key read later is created here: under StrictMode a missing hashtable key read with dot
    # notation throws rather than returning $null.
    $ctx = @{ Options = $options; Git = $script:Git; InstalledOn = $null; Adb = $null; Device = $null; TargetRoot = $options.OutputRoot }
    $container = "$($script:Slug)-build-android"

    if ($Shell) {
        Reset-Stages 2 ''
        Start-Stage 'Toolchain image'
        $ctx.Docker = Test-Docker 6
        $ctx.RunDir = Join-Path $ctx.TargetRoot 'shell'
        New-Item -ItemType Directory -Force -Path $ctx.RunDir | Out-Null
        $ctx.Image = Use-ToolchainImage 'android' $ctx.RunDir
        Start-Stage 'Shell'
        Invoke-ContainerShell "$container-shell" (Get-AndroidArgs $ctx) $ctx
        Complete-Stage
        exit 0
    }

    Reset-Stages $(if ($options.Install) { 5 } else { 4 }) ''
    Start-Stage 'Preflight'
    $ctx.Docker = Test-Docker 6
    if ($options.Install) {
        $ctx.Adb = Find-Adb
        if (-not $ctx.Adb) { throw 'adb was not found on PATH, in ANDROID_HOME or in %LOCALAPPDATA%\Android\Sdk. Install Android platform-tools.' }
        Write-Note "adb $($ctx.Adb)"
        $ctx.Device = Select-Device $ctx.Adb $options.Device $options.Abis
    }
    $ctx.RunDir = New-RunDir $ctx.TargetRoot
    Write-Note "run folder $($ctx.RunDir)"

    Start-Stage 'Toolchain image'
    $ctx.Image = Use-ToolchainImage 'android' $ctx.RunDir

    Start-Stage 'Build'
    Invoke-ContainerBuild $container (Get-AndroidArgs $ctx) $ctx

    Start-Stage 'Artifacts'
    $done = Complete-Run $ctx

    if ($options.Install) {
        Start-Stage 'Install'
        # The id the APK itself declares, read from it in the container.
        Install-Apk $ctx $done.Paths[0] $done.Info.applicationId
    }
    Complete-Stage
    Write-Success $done $ctx.InstalledOn @()
    exit 0
}
catch {
    Write-Failure $_
    exit 1
}
