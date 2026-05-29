#Requires -Version 5.1
<#
.WindowsApplicationUpdater
    Assists in patching a windows system.
 
.DESCRIPTION
    Ensures winget is present and current, installs/updates PowerShell 7,
    and upgrades all installed applications via winget.
 
    Behavior:
      1. Self-elevates via UAC if not run as administrator.
      2. Detects unsupported environments (Server 2022 and earlier, Server Core).
      3. Installs or repairs winget using the Microsoft.WinGet.Client PowerShell
         module's Repair-WinGetPackageManager cmdlet.
      4. Installs or upgrades PowerShell 7 via winget.
      5. Runs `winget upgrade --all` silently.
      6. Logs everything to a timestamped file in the script's directory.
 
.PARAMETER ForceIncludePinned
    Include pinned packages in the upgrade pass. By default, pinned packages
    are respected (not upgraded).
 
.PARAMETER SkipPowerShell7
    Skip the PowerShell 7 install/upgrade step.
 
.EXAMPLE
    .\Update-WindowsBaseline.ps1
 
.EXAMPLE
    .\Update-WindowsBaseline.ps1 -ForceIncludePinned
 
.NOTES
    Author : Jonathan Olson
    Tested : Windows 10 22H2, Windows 11 23H2/24H2, Windows Server 2025
    Notes  : Winget is unavailable on Windows Server 2022 and earlier.
             The script will detect and exit cleanly on those.
#>
 
[CmdletBinding()]
param(
    [switch]$ForceIncludePinned,
    [switch]$SkipPowerShell7
)
 
# -----------------------------------------------------------------------------
# Setup
# -----------------------------------------------------------------------------
 
$ErrorActionPreference = 'Stop'

# Powershell uses legacy encoding and winget outputs UTF-8 code. This Ensure the console reads winget's UTF-8 output as UTF-8.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
 
# Resolve script directory whether invoked by path, by dot-source, or via ISE.
$ScriptDir = if ($PSScriptRoot) {
    $PSScriptRoot
} elseif ($MyInvocation.MyCommand.Path) {
    Split-Path -Parent $MyInvocation.MyCommand.Path
} else {
    (Get-Location).Path
}
 
$Timestamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$LogFile   = Join-Path $ScriptDir "Update-WindowsBaseline_$Timestamp.log"
 
# -----------------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------------
 
function Write-Log {
    param(
        [Parameter(Mandatory)] [string]$Message,
        [ValidateSet('INFO','WARN','ERROR','OK')] [string]$Level = 'INFO'
    )
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line  = "[$stamp] [$Level] $Message"
 
    # Console with color
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'OK'    { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line }
    }
 
    # File (always append, UTF-8 without BOM)
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}
 
# -----------------------------------------------------------------------------
# Self-elevation
# -----------------------------------------------------------------------------
 
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
 
function Invoke-SelfElevate {
    # Relaunch the script elevated, then exit the current (unelevated) instance.
    $scriptPath = $MyInvocation.ScriptName
    if (-not $scriptPath) { $scriptPath = $PSCommandPath }
 
    if (-not $scriptPath) {
        Write-Log -Level ERROR "Cannot self-elevate: script path is unknown (was the script piped or run from memory?)."
        exit 1
    }
 
    # Forward original switches to the elevated process.
    $argList = @(
        '-NoProfile'
        '-ExecutionPolicy', 'Bypass'
        '-File', "`"$scriptPath`""
    )
    if ($ForceIncludePinned) { $argList += '-ForceIncludePinned' }
    if ($SkipPowerShell7)    { $argList += '-SkipPowerShell7' }
 
    Write-Host "Not running as administrator. Requesting elevation..."
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -ErrorAction Stop
    }
    catch {
        Write-Host "Elevation denied or failed: $_" -ForegroundColor Red
        exit 1
    }
    exit 0
}
 
if (-not (Test-IsAdmin)) {
    Invoke-SelfElevate
}
 
# -----------------------------------------------------------------------------
# Header
# -----------------------------------------------------------------------------
 
Write-Log "================================================================"
Write-Log "Update-WindowsBaseline starting"
Write-Log "  Script dir : $ScriptDir"
Write-Log "  Log file   : $LogFile"
Write-Log "  User       : $env:USERDOMAIN\$env:USERNAME (elevated)"
Write-Log "  Host       : $env:COMPUTERNAME"
Write-Log "  PowerShell : $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
Write-Log "  Params     : ForceIncludePinned=$ForceIncludePinned SkipPowerShell7=$SkipPowerShell7"
Write-Log "================================================================"
 
# -----------------------------------------------------------------------------
# Environment detection
# -----------------------------------------------------------------------------
 
function Test-WingetSupported {
    <#
    Winget is unavailable on:
      - Windows Server 2022 and earlier (any SKU)
      - Server Core (any version, no App Installer surface)
    It IS available on Server 2025 with Desktop Experience.
    #>
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $caption = $os.Caption
    $build   = [int]$os.BuildNumber
    Write-Log "  OS         : $caption (build $build)"
 
    # Server Core check: InstallationType registry value
    $installType = (Get-ItemProperty `
        -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' `
        -Name InstallationType -ErrorAction SilentlyContinue).InstallationType
    Write-Log "  InstallType: $installType"
 
    if ($installType -eq 'Server Core') {
        Write-Log -Level ERROR "Server Core is not supported (no App Installer surface)."
        return $false
    }
 
    # Is this a Server SKU? ProductType 1 = workstation, 2 = DC, 3 = server.
    $productType = $os.ProductType
    if ($productType -ne 1) {
        # Server 2025 = build 26100+. Earlier server builds lack winget.
        if ($build -lt 26100) {
            Write-Log -Level ERROR "Windows Server 2022 and earlier do not support winget."
            return $false
        }
    }
    else {
        # Workstation: winget requires Windows 10 1809 (build 17763) or later.
        if ($build -lt 17763) {
            Write-Log -Level ERROR "Windows 10 1809 (build 17763) or later is required."
            return $false
        }
    }
 
    return $true
}
 
if (-not (Test-WingetSupported)) {
    Write-Log -Level ERROR "Environment check failed. Exiting."
    exit 2
}
 
# -----------------------------------------------------------------------------
# Winget installation / repair
# -----------------------------------------------------------------------------
 
function Test-WingetPresent {
    $cmd = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $cmd) { return $false }
    # Confirm it actually runs (the alias can exist while AppInstaller is broken).
    try {
        $null = & winget --version 2>$null
        return $LASTEXITCODE -eq 0
    }
    catch {
        return $false
    }
}
 
function Install-WingetViaModule {
    <#
    Microsoft's current recommended programmatic install path:
      Install-Module Microsoft.WinGet.Client -Force
      Repair-WinGetPackageManager -AllUsers -Force -Latest
    The Repair cmdlet handles the dependency chain (VCLibs, UI.Xaml,
    App Installer / msixbundle) without us hand-rolling Add-AppxPackage calls.
    #>
    Write-Log "Installing winget via Microsoft.WinGet.Client module..."
 
    # Ensure PSGallery is available and trusted enough to install from.
    try {
        $null = Get-PSRepository -Name PSGallery -ErrorAction Stop
    }
    catch {
        Write-Log -Level WARN "PSGallery not registered; registering default."
        Register-PSRepository -Default
    }
 
    # NuGet provider is required by Install-Module on stock PowerShell 5.1.
    $nuget = Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue |
             Where-Object { $_.Version -ge [version]'2.8.5.201' }
    if (-not $nuget) {
        Write-Log "Installing NuGet package provider..."
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope AllUsers | Out-Null
    }
 
    # Install the module if missing.
    $mod = Get-Module -ListAvailable -Name Microsoft.WinGet.Client |
           Sort-Object Version -Descending | Select-Object -First 1
    if (-not $mod) {
        Write-Log "Installing Microsoft.WinGet.Client from PSGallery..."
        # -Force needed because PSGallery is Untrusted by default.
        Install-Module -Name Microsoft.WinGet.Client -Scope AllUsers -Force -AllowClobber `
                       -Repository PSGallery
    }
    else {
        Write-Log "Microsoft.WinGet.Client already installed (v$($mod.Version))."
    }
 
    Import-Module Microsoft.WinGet.Client -ErrorAction Stop
 
    Write-Log "Running Repair-WinGetPackageManager -AllUsers -Force -Latest..."
    Repair-WinGetPackageManager -AllUsers -Force -Latest
    Write-Log -Level OK "Repair-WinGetPackageManager completed."
}
 
if (Test-WingetPresent) {
    $wgVersion = (& winget --version).Trim()
    Write-Log -Level OK "winget already present ($wgVersion). Repairing/updating to latest anyway..."
    try {
        Install-WingetViaModule
    }
    catch {
        Write-Log -Level WARN "Repair pass failed: $_  (continuing with existing winget)"
    }
}
else {
    Write-Log -Level WARN "winget not found. Installing..."
    Install-WingetViaModule
}
 
# Re-check after install/repair.
if (-not (Test-WingetPresent)) {
    Write-Log -Level ERROR "winget still not callable after install attempt. Exiting."
    exit 3
}
 
# -----------------------------------------------------------------------------
# Update winget sources
# -----------------------------------------------------------------------------
 
Write-Log "Updating winget sources..."
try {
    & winget source update 2>&1 | ForEach-Object { Write-Log "  $_" }
}
catch {
    Write-Log -Level WARN "winget source update returned an error: $_"
}
 
# -----------------------------------------------------------------------------
# PowerShell 7 install / upgrade
# -----------------------------------------------------------------------------
 
function Install-PowerShell7 {
    Write-Log "Checking PowerShell 7 status..."
 
    # `winget list` exit codes:
    #   0  = found
    #   -1978335212 (0x8A150014) = no installed package matched
    & winget list --id Microsoft.PowerShell --exact `
        --accept-source-agreements --disable-interactivity 2>&1 |
        ForEach-Object { Write-Log "  $_" }
    $listExit = $LASTEXITCODE
 
    if ($listExit -eq 0) {
        Write-Log "PowerShell 7 is installed. Checking for upgrade..."
        & winget upgrade --id Microsoft.PowerShell --exact --silent `
            --accept-source-agreements --accept-package-agreements `
            --disable-interactivity 2>&1 |
            ForEach-Object { Write-Log "  $_" }
        $upExit = $LASTEXITCODE
        # 0 = upgraded; -1978335189 (0x8A15002B) = no applicable upgrade
        if ($upExit -eq 0) {
            Write-Log -Level OK "PowerShell 7 upgraded."
        }
        elseif ($upExit -eq -1978335189) {
            Write-Log -Level OK "PowerShell 7 already at latest version."
        }
        else {
            Write-Log -Level WARN "winget upgrade for PowerShell returned exit code $upExit."
        }
    }
    else {
        Write-Log "PowerShell 7 not installed. Installing..."
        & winget install --id Microsoft.PowerShell --exact --silent `
            --accept-source-agreements --accept-package-agreements `
            --disable-interactivity 2>&1 |
            ForEach-Object { Write-Log "  $_" }
        if ($LASTEXITCODE -eq 0) {
            Write-Log -Level OK "PowerShell 7 installed."
        }
        else {
            Write-Log -Level WARN "winget install for PowerShell returned exit code $LASTEXITCODE."
        }
    }
}
 
if ($SkipPowerShell7) {
    Write-Log "Skipping PowerShell 7 step (-SkipPowerShell7 specified)."
}
else {
    Install-PowerShell7
}
 
# -----------------------------------------------------------------------------
# Upgrade all applications
# -----------------------------------------------------------------------------
 
Write-Log "================================================================"
Write-Log "Starting full system app upgrade pass"
Write-Log "================================================================"
 
# Show what's available first so the log has a "before" snapshot.
Write-Log "Listing available upgrades:"
& winget upgrade --include-unknown `
    --accept-source-agreements --disable-interactivity 2>&1 |
    ForEach-Object { Write-Log "  $_" }
 
# Build the upgrade arg list.
$upgradeArgs = @(
    'upgrade'
    '--all'
    '--include-unknown'
    '--silent'
    '--accept-source-agreements'
    '--accept-package-agreements'
    '--disable-interactivity'
)
if ($ForceIncludePinned) {
    Write-Log -Level WARN "ForceIncludePinned: pinned packages WILL be upgraded."
    $upgradeArgs += '--include-pinned'
}
else {
    Write-Log "Respecting pinned packages (not upgrading them)."
}
 
Write-Log "Running: winget $($upgradeArgs -join ' ')"
& winget @upgradeArgs 2>&1 | ForEach-Object { Write-Log "  $_" }
$upgradeExit = $LASTEXITCODE
 
if ($upgradeExit -eq 0) {
    Write-Log -Level OK "winget upgrade --all completed successfully."
}
else {
    # Common non-zero codes from winget upgrade --all are not always failures
    # (e.g., some packages couldn't be upgraded). Log but don't crash.
    Write-Log -Level WARN "winget upgrade --all exited with code $upgradeExit."
}
 
# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
 
Write-Log "================================================================"
Write-Log -Level OK "Update-WindowsBaseline finished"
Write-Log "  Log file: $LogFile"
Write-Log "================================================================"
 
# Hold the elevated window open so the user can see results.
Write-Host ""
Write-Host "Press Enter to close..." -ForegroundColor Cyan
$null = Read-Host