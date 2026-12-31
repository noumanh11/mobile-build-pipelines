<#
.SYNOPSIS
    Checks an Expo app's iOS build in a Linux container, compiles it on an EAS Mac, and proves what
    came back.

.DESCRIPTION
    Xcode runs only on macOS, and Apple's licence allows macOS only on Apple hardware, so no
    container compiles an iOS app. This pipeline does everything else in one: it generates and checks
    the iOS project, builds the JavaScript bundle, lists what would be uploaded, sends the compile to
    an EAS Build macOS worker, then downloads the .app or .ipa and verifies it, signature included.

    -VerifyOnly stops before the upload: no account, no upload, no build quota, no binary.

    pipeline.config.json says which project to build and how. Each run writes
    <output>\<yyyyMMdd-HHmmss>\ with the artifact, build.log and build-info.json, and mirrors the
    newest successful run to <output>\latest\.

    Run with no parameters for a menu. Works in Windows PowerShell 5.1 and from cmd through
    build.cmd. See README.md.

.EXAMPLE
    build.cmd -VerifyOnly -Yes
    Check the iOS project, bundle and upload here. No account, nothing uploaded.

.EXAMPLE
    build.cmd -Profile simulator -Yes
    A build for the iOS Simulator, compiled on EAS. Needs EXPO_TOKEN.

.EXAMPLE
    build.cmd -Profile store -AscKey C:\secrets\AuthKey_XXXXXXXXXX.p8 -Submit -Yes
    An App Store build, sent to TestFlight.
#>
[CmdletBinding()]
param(
    # The app's repository. Overrides "projectRoot" in pipeline.config.json.
    [string]$Project,

    # simulator (.app for the iOS Simulator, unsigned), device (ad hoc .ipa for registered iPhones)
    # or store (.ipa for TestFlight and the App Store). device and store need -AscKey.
    [ValidateSet('simulator', 'device', 'store')]
    [string]$Profile,

    # The local checks alone. No Expo account, no upload, no build quota, no binary.
    [switch]$VerifyOnly,

    # The API address frozen into the app. Overrides "apiBaseUrl"; '' builds with none.
    [string]$ApiBaseUrl,

    # store only: submit the build to App Store Connect for TestFlight. Needs ASC_APP_ID.
    [switch]$Submit,

    # simulator only: open the build in a cloud iOS Simulator on EAS.
    [switch]$Run,

    # Build on EAS even when a finished build with the same inputs exists.
    [switch]$Force,

    # device and store: the App Store Connect API key (.p8). Its key id and issuer id are read from
    # EXPO_ASC_KEY_ID and EXPO_ASC_ISSUER_ID, the team from EXPO_APPLE_TEAM_ID.
    [string]$AscKey,

    # Test the pipeline itself, with no account and no quota. Run it after changing docker\.
    [switch]$SelfTest,

    # Regenerate the iOS project before checking it.
    [switch]$Clean,

    # Rebuild the toolchain image from scratch (--no-cache --pull) even if it exists.
    [switch]$RebuildImage,

    # Open bash in the build container with every mount, for debugging. Run mb-build inside it.
    [switch]$Shell,

    # Overrides "outputRoot"; the default is output\ beside this script.
    [string]$OutputRoot,

    # Run folders to keep. 0 keeps all.
    [ValidateRange(0, 1000)]
    [int]$KeepRuns = 5,

    # Non-interactive: no menu, no confirmation, defaults for anything not given.
    [switch]$Yes
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:Bound = $PSBoundParameters
$script:Verbose = $PSBoundParameters.ContainsKey('Verbose')
$script:PipelineRoot = $PSScriptRoot
$script:StartedAt = Get-Date

# Addresses that mean "this PC". A cloud-built app runs on a phone, a cloud simulator or an EAS
# worker, none of which can reach them.
$script:LocalHostPattern = '^https?://(localhost|127\.[0-9.]+|0\.0\.0\.0|10\.0\.2\.2|\[::1\])(:|/|$)'

. (Join-Path $PSScriptRoot 'lib\host.ps1')

# =================================================================================================
# Options
# =================================================================================================

function Resolve-Options {
    $script:Interactive = Test-InteractiveConsole
    if (-not $Yes -and -not $script:Interactive) {
        throw 'This console is not interactive, so there is no menu to show. Pass -Yes to build with the given options and the defaults.'
    }
    if ($Shell -and -not $script:Interactive) { throw '-Shell needs an interactive console.' }
    if ($SelfTest -and $Shell) { throw '-SelfTest and -Shell cannot be combined.' }
    $prompt = (-not $Yes) -and (-not $Shell) -and (-not $SelfTest)

    $o = @{
        Profile    = $Profile
        VerifyOnly = [bool]$VerifyOnly
        Submit     = [bool]$Submit
        Run        = [bool]$Run
        Force      = [bool]$Force
        Clean      = [bool]$Clean
        AscKey     = $null
        ApiBaseUrl = ''
    }
    if (-not $o.Profile -and -not $o.VerifyOnly -and $prompt) {
        $pick = Read-Choice 'What kind of iOS build?' @(
            'verify      local checks only: no account, no upload, no binary',
            'simulator   .app for the iOS Simulator, built on an EAS Mac',
            'device      .ipa for registered iPhones (ad hoc), signs with your Apple account',
            'store       .ipa for TestFlight and the App Store, signs with your Apple account')
        if ($pick -eq 0) { $o.VerifyOnly = $true } else { $o.Profile = @('', 'simulator', 'device', 'store')[$pick] }
    }
    if (-not $o.Profile) { $o.Profile = 'simulator' }

    if (-not $SelfTest) {
        $o.ApiBaseUrl = Resolve-ApiBaseUrl $ApiBaseUrl $prompt
        if ($prompt -and $o.Profile -eq 'store' -and -not $o.VerifyOnly -and -not $script:Bound.ContainsKey('Submit')) {
            $o.Submit = Read-YesNo 'Submit to App Store Connect for TestFlight afterwards?' $false
        }
        if ($prompt -and $o.Profile -eq 'simulator' -and -not $o.VerifyOnly -and -not $script:Bound.ContainsKey('Run')) {
            $o.Run = Read-YesNo 'Open it in a cloud iOS Simulator afterwards? (needs EAS Simulator on the account)' $false
        }
        # A shell is for looking around, so it runs with whatever is set; mb-build inside it still
        # enforces every rule.
        if (-not $Shell) { Assert-IosOptions $o }
        if ($prompt -and -not $script:Bound.ContainsKey('Clean')) {
            $o.Clean = Read-YesNo 'Clean build? (slower: regenerates the iOS project)' $false
        }
    }

    $o.OutputRoot = Resolve-OutputRoot $OutputRoot
    Show-Plan $o
    if ($prompt -and -not (Read-YesNo 'Start?' $true)) {
        Write-Host 'Cancelled.'
        exit 0
    }
    return $o
}

# Everything about a run that can be checked on this PC, before Docker starts: the same rules
# docker/build.sh enforces, failing in seconds rather than after a sync and an install.
function Assert-IosOptions($o) {
    if ($o.VerifyOnly) {
        foreach ($p in @('Submit', 'Run', 'Force', 'AscKey')) {
            if ($script:Bound.ContainsKey($p)) { Write-Warn "-$p does nothing with -VerifyOnly: nothing is built in the cloud." }
        }
        $o.Submit = $false
        $o.Run = $false
        return
    }
    if (-not [Environment]::GetEnvironmentVariable('EXPO_TOKEN')) {
        throw 'A cloud build needs an Expo access token in EXPO_TOKEN (expo.dev, Account settings, Access tokens). README.md, One-time setup. To check without an account: -VerifyOnly.'
    }
    if ($o.ApiBaseUrl -match $script:LocalHostPattern) {
        throw "The API URL $($o.ApiBaseUrl) means this PC, which no iPhone, cloud simulator or EAS worker can reach. Pass -ApiBaseUrl with an address the device can reach (a test server, a tunnel, or this PC's LAN address for a phone on the same Wi-Fi), or use -VerifyOnly."
    }
    if ($o.Profile -eq 'store' -and $o.ApiBaseUrl -like 'http://*') {
        throw "A store build must use an https:// API; $($o.ApiBaseUrl) would be refused by App Transport Security and by App Review."
    }
    if ($o.Submit -and $o.Profile -ne 'store') { throw '-Submit needs -Profile store: only a store build goes to TestFlight.' }
    if ($o.Submit -and -not [Environment]::GetEnvironmentVariable('ASC_APP_ID')) {
        throw "-Submit needs ASC_APP_ID: the app's Apple ID, from App Store Connect, App Information."
    }
    if ($o.Run -and $o.Profile -ne 'simulator') { throw '-Run needs -Profile simulator: a cloud simulator runs simulator builds.' }
    if ($o.Profile -ne 'simulator') {
        if (-not $AscKey) { throw "A $($o.Profile) build signs with your Apple Developer account: pass -AscKey <AuthKey_XXXXXXXXXX.p8>, an App Store Connect API key." }
        if (-not (Test-Path -LiteralPath $AscKey -PathType Leaf)) { throw "App Store Connect key not found: $AscKey" }
        $o.AscKey = (Resolve-Path -LiteralPath $AscKey).ProviderPath
        if ($o.AscKey -match ',') { throw 'The -AscKey path must not contain a comma (docker --mount syntax).' }
        foreach ($v in @('EXPO_ASC_KEY_ID', 'EXPO_ASC_ISSUER_ID')) {
            if (-not [Environment]::GetEnvironmentVariable($v)) { throw "-AscKey needs $v in the environment (App Store Connect, Users and Access, Integrations)." }
        }
    }
    elseif ($AscKey) {
        Write-Warn '-AscKey is not needed for a simulator build, which is unsigned; it is ignored.'
    }
}

function Show-Plan($o) {
    Write-Host ''
    Write-Rule 'Plan' '' Magenta
    Write-ProjectPlan $o
    if ($SelfTest) {
        Write-Kv 'ios' 'self-test: synthetic signed apps, and the cloud stages against a stand-in eas'
        Write-Kv 'output' (Join-Path $o.OutputRoot 'selftest')
        return
    }
    if ($o.VerifyOnly) {
        Write-Kv 'ios' 'verify only: iOS project, JavaScript bundle and upload checked here; nothing uploaded'
    }
    else {
        $what = @{ simulator = '.app for the iOS Simulator (unsigned)'; device = 'ad hoc .ipa for registered iPhones'; store = '.ipa for TestFlight and the App Store' }[$o.Profile]
        Write-Kv 'ios' "$($o.Profile): $what, compiled on an EAS macOS worker"
        $reuse = 'reuse a finished build with identical inputs'
        if ($o.Force) { $reuse = 'no: -Force builds again' }
        Write-Kv 'reuse' $reuse
        if ($o.AscKey) { Write-Kv 'signing' "App Store Connect key $($o.AscKey)" }
        if ($o.Submit) { Write-Kv 'submit' 'yes, to App Store Connect for TestFlight' }
        if ($o.Run) { Write-Kv 'run' 'yes, in a cloud iOS Simulator' }
    }
    Write-RunPlan $o
}

# =================================================================================================
# The build
# =================================================================================================

function Get-IosArgs($Ctx) {
    $volumes = [ordered]@{
        "$($script:Slug)-ios-workspace" = '/workspace'
        "$($script:Slug)-ios-packages"  = '/cache/packages'
    }
    $o = $Ctx.Options
    $flag = { param($b) if ($b) { '1' } else { '0' } }
    $vars = [ordered]@{
        MB_IOS_PROFILE = $o.Profile
        MB_VERIFY_ONLY = & $flag $o.VerifyOnly
        MB_SUBMIT      = & $flag $o.Submit
        MB_RUN         = & $flag $o.Run
        MB_FORCE       = & $flag $o.Force
    }
    $extra = New-Object System.Collections.Generic.List[string]
    if ($o.AscKey) {
        # The key file read-only; eas-cli reads its path from EXPO_ASC_API_KEY_PATH.
        $inContainer = '/signing/' + (Split-Path -Leaf $o.AscKey)
        $vars['EXPO_ASC_API_KEY_PATH'] = $inContainer
        $extra.AddRange([string[]]@('--mount', "type=bind,source=$($o.AscKey),target=$inContainer,readonly"))
    }
    if (-not $o.VerifyOnly -and -not $SelfTest) {
        # By name only: docker copies each value from this process's environment when it is set, so no
        # secret appears on a command line or in a log.
        foreach ($n in @('EXPO_TOKEN', 'EXPO_ASC_KEY_ID', 'EXPO_ASC_ISSUER_ID', 'EXPO_APPLE_TEAM_ID', 'EXPO_APPLE_TEAM_TYPE', 'ASC_APP_ID')) {
            $extra.AddRange([string[]]@('-e', $n))
        }
    }
    $a = Get-CommonContainerArgs $Ctx $volumes $vars
    if ($extra.Count -gt 0) { $a.AddRange($extra) }
    return , $a
}

function Invoke-SelfTest($Ctx, [string]$Container) {
    Reset-Stages 2 ''
    Start-Stage 'Toolchain image'
    $Ctx.Docker = Test-Docker 3
    $Ctx.RunDir = Join-Path $Ctx.TargetRoot 'selftest'
    if (Test-Path -LiteralPath $Ctx.RunDir) { Remove-Item -LiteralPath $Ctx.RunDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $Ctx.RunDir | Out-Null
    $Ctx.Image = Use-ToolchainImage 'ios' $Ctx.RunDir

    Start-Stage 'Self-test'
    Write-Info 'verify.sh against synthetic signed apps, then the cloud stages against a stand-in eas'
    Write-Note 'no Expo account, no upload, no build quota; it runs the real mb-build four times'
    Remove-StaleContainer $Container
    $dockerArgs = New-Object System.Collections.Generic.List[string]
    $dockerArgs.AddRange([string[]]@('run', '--rm', '--init', '--name', $Container, '--entrypoint', 'mb-selftest'))
    if ($script:Interactive) { $dockerArgs.Add('-it') }
    # The test makes its own copy of the project at /src, so the real one is mounted at /repo.
    foreach ($x in (Get-IosArgs $Ctx)) { $dockerArgs.Add(($x -replace ',target=/src,readonly$', ',target=/repo,readonly')) }
    $dockerArgs.AddRange([string[]]@('--mount', "type=bind,source=$(Join-Path $script:PipelineRoot 'app-template'),target=/app-template,readonly",
            '-e', 'MB_SELFTEST_CLOUD=1'))
    $dockerArgs.Add($Ctx.Image.Tag)
    Invoke-Passthrough docker $dockerArgs.ToArray()
    if ($LASTEXITCODE -ne 0) { throw "The self-test failed (exit code $LASTEXITCODE). The last cloud run's log is $(Join-Path $Ctx.RunDir 'build.log')." }
    Complete-Stage
    Write-Ok 'self-test passed'
}

try {
    Write-Banner 'iOS build'
    Initialize-Project $Project
    $script:Git = Get-GitInfo
    $options = Resolve-Options
    # Every key read later is created here: under StrictMode a missing hashtable key read with dot
    # notation throws rather than returning $null.
    $ctx = @{ Options = $options; Git = $script:Git; TargetRoot = $options.OutputRoot }
    $container = "$($script:Slug)-build-ios"

    if ($SelfTest) {
        Invoke-SelfTest $ctx "$container-selftest"
        exit 0
    }
    if ($Shell) {
        Reset-Stages 2 ''
        Start-Stage 'Toolchain image'
        $ctx.Docker = Test-Docker 3
        $ctx.RunDir = Join-Path $ctx.TargetRoot 'shell'
        New-Item -ItemType Directory -Force -Path $ctx.RunDir | Out-Null
        $ctx.Image = Use-ToolchainImage 'ios' $ctx.RunDir
        Start-Stage 'Shell'
        Invoke-ContainerShell "$container-shell" (Get-IosArgs $ctx) $ctx
        Complete-Stage
        exit 0
    }

    Reset-Stages 4 ''
    Start-Stage 'Preflight'
    $ctx.Docker = Test-Docker 3
    $ctx.RunDir = New-RunDir $ctx.TargetRoot
    Write-Note "run folder $($ctx.RunDir)"

    Start-Stage 'Toolchain image'
    $ctx.Image = Use-ToolchainImage 'ios' $ctx.RunDir

    Start-Stage 'Build'
    Invoke-ContainerBuild $container (Get-IosArgs $ctx) $ctx

    Start-Stage 'Artifacts'
    $done = Complete-Run $ctx
    Complete-Stage

    # What a person opens next: the cloud simulator, or the build's page, which on a registered
    # iPhone installs an ad hoc build.
    $links = New-Object System.Collections.Generic.List[string]
    $session = Get-JsonValue $done.Info 'simulatorSession'
    $page = Get-JsonValue $done.Info 'eas.url'
    if ($session) { $links.Add("cloud simulator   $session") }
    if ($page) {
        $label = 'EAS build page'
        if ($options.Profile -eq 'device') { $label = 'install (iPhone)' }
        $links.Add(('{0,-17} {1}' -f $label, $page))
    }
    Write-Success $done '' $links
    exit 0
}
catch {
    Write-Failure $_
    exit 1
}
