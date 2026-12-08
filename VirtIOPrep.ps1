#Requires -RunAsAdministrator
<#
    VirtIOPrep v1.2.1

    Prepares a running Windows VM (on VMware) to boot on Proxmox with VirtIO
    SCSI / VirtIO Block, without rebooting and without touching the workload.

    1. Adds the VirtIO drivers to the Driver Store (pnputil /add-driver /install).
    2. Makes vioscsi and viostor boot-start drivers: creates a temporary
       "phantom" device for each controller, installs the driver on it and
       removes the device again (same as Device Manager > Add legacy hardware
       > uninstall device, keeping the driver). Without this, Windows usually
       stops with 0x7B INACCESSIBLE_BOOT_DEVICE on the first boot in Proxmox,
       because a driver that is only in the Driver Store is not loaded at boot.
    3. Validates: driver packages in the store + boot-start services + .sys files.

    Everything is logged to C:\VirtIOPrep.log.
#>

param(
    # Skip step 2 (only stage the drivers, like v1.1)
    [switch]$SkipBootCritical
)

$ErrorActionPreference = "Stop"
$Version = "1.2.1"
$LogFile = Join-Path $env:SystemDrive "VirtIOPrep.log"

function Log {
    param([string]$Text, [string]$Color = "Gray")
    Write-Host $Text -ForegroundColor $Color
    Add-Content -Path $LogFile -Value ("{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Text)
}

# A 32-bit PowerShell on 64-bit Windows sees SysWOW64 instead of System32 and
# cannot install device drivers (SetupAPI refuses WOW64 callers). Relaunch the
# script in the native 64-bit PowerShell and pass its exit code through.
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    $ps64 = Join-Path $env:SystemRoot "Sysnative\WindowsPowerShell\v1.0\powershell.exe"
    Write-Host "32-bit PowerShell detected, relaunching in 64-bit..." -ForegroundColor Yellow
    $relaunch = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath)
    if ($SkipBootCritical) { $relaunch += "-SkipBootCritical" }
    & $ps64 @relaunch
    exit $LASTEXITCODE
}

$Sys32   = Join-Path $env:SystemRoot "System32"
$PnpUtil = Join-Path $Sys32 "pnputil.exe"

function Invoke-PnpUtil {
    param([string[]]$Arguments)
    # PowerShell 5.1 turns native stderr into a terminating error when
    # ErrorActionPreference is Stop; capture it as text instead.
    $ErrorActionPreference = "Continue"
    $out = & $PnpUtil @Arguments 2>&1 | Out-String
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out.Trim() }
}

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "              VirtIOPrep v$Version"
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""
Add-Content -Path $LogFile -Value ("`r`n===== VirtIOPrep v{0} - {1} =====" -f $Version, (Get-Date))

$DriverRoot = Join-Path $PSScriptRoot "drivers"
if (!(Test-Path $DriverRoot)) {
    Log "[ERROR] Drivers folder not found: $DriverRoot" Red
    exit 1
}

# ---------------------------------------------------------------------------
# OS detection by build number (the Caption is localized and not reliable)
# ---------------------------------------------------------------------------
$OSInfo  = Get-CimInstance Win32_OperatingSystem
$Build   = [int]$OSInfo.BuildNumber
$IsServer = $OSInfo.ProductType -ne 1

if ($IsServer) {
    if     ($Build -ge 20348) { $OS = "2k22" }   # 2022, and 2025 (no 2k25 folder in the package)
    elseif ($Build -ge 17763) { $OS = "2k19" }
    elseif ($Build -ge 14393) { $OS = "2k16" }
}
else {
    if     ($Build -ge 22000) { $OS = "w11" }
    elseif ($Build -ge 10240) { $OS = "w10" }
}

if (-not $OS) {
    Log "[ERROR] Unsupported operating system: $($OSInfo.Caption) (build $Build)" Red
    exit 1
}

Log ("Detected OS : {0} (build {1})" -f $OSInfo.Caption, $Build) Green
Log ("Driver Set  : {0}" -f $OS)
Log ("PowerShell  : {0} ({1}-bit)" -f $PSVersionTable.PSVersion, $(if ([Environment]::Is64BitProcess) { 64 } else { 32 }))
Log ("Log file    : {0}" -f $LogFile)
Write-Host ""

# ---------------------------------------------------------------------------
# Step 1 - add drivers to the Driver Store
# ---------------------------------------------------------------------------
Log "Step 1/3 - Adding drivers to the Driver Store" Cyan

$InstalledCount = 0
$FailedCount = 0
$InfPaths = @{}

foreach ($Driver in Get-ChildItem $DriverRoot -Directory) {

    $Folder = Join-Path $Driver.FullName "$OS\amd64"
    if (!(Test-Path $Folder)) {
        Log "[SKIP] $($Driver.Name) (no $OS\amd64 folder)" Yellow
        continue
    }

    foreach ($Inf in Get-ChildItem $Folder -Filter *.inf) {
        $r = Invoke-PnpUtil @("/add-driver", $Inf.FullName, "/install")
        # 0 = ok, 3010 = ok but reboot required, 259 = nothing to install on a device (staged only)
        if ($r.ExitCode -in 0, 3010, 259) {
            Log ("[ OK ] {0,-15} (pnputil exit {1})" -f $Inf.Name, $r.ExitCode) Green
            $InstalledCount++
            $InfPaths[$Inf.BaseName.ToLower()] = $Inf.FullName
        }
        else {
            Log ("[FAIL] {0,-15} (pnputil exit {1})" -f $Inf.Name, $r.ExitCode) Red
            Log $r.Output Red
            $FailedCount++
        }
    }
}
Write-Host ""

# ---------------------------------------------------------------------------
# Step 2 - make vioscsi / viostor load at boot (phantom device)
# ---------------------------------------------------------------------------
$Source = @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class VirtIOPrepDevice
{
    const int DIF_REGISTERDEVICE = 0x19;
    const int DIF_REMOVE         = 0x05;
    const int DICD_GENERATE_ID   = 0x01;
    const int SPDRP_HARDWAREID   = 0x01;
    const uint INSTALLFLAG_FORCE = 0x01;

    [StructLayout(LayoutKind.Sequential)]
    struct SP_DEVINFO_DATA { public int cbSize; public Guid ClassGuid; public int DevInst; public IntPtr Reserved; }

    [DllImport("setupapi.dll", SetLastError = true)]
    static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid ClassGuid, IntPtr hwnd);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "SetupDiCreateDeviceInfoW")]
    static extern bool SetupDiCreateDeviceInfo(IntPtr set, string name, ref Guid ClassGuid, string desc, IntPtr hwnd, int flags, ref SP_DEVINFO_DATA data);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "SetupDiSetDeviceRegistryPropertyW")]
    static extern bool SetupDiSetDeviceRegistryProperty(IntPtr set, ref SP_DEVINFO_DATA data, int prop, byte[] buf, int size);

    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiCallClassInstaller(int fn, IntPtr set, ref SP_DEVINFO_DATA data);

    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);

    [DllImport("newdev.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "UpdateDriverForPlugAndPlayDevicesW")]
    static extern bool UpdateDriverForPlugAndPlayDevices(IntPtr hwnd, string hwid, string inf, uint flags, out bool reboot);

    // Same sequence as "devcon install <inf> <hwid>" followed by "devcon remove":
    // create a root-enumerated device with the controller's hardware ID, install
    // the driver on it (this registers the boot-start service) and remove the device.
    public static string Run(string name, string hwid, string inf, string classGuid)
    {
        Guid g = new Guid(classGuid);
        IntPtr set = SetupDiCreateDeviceInfoList(ref g, IntPtr.Zero);
        if (set == new IntPtr(-1)) return "SetupDiCreateDeviceInfoList error " + Marshal.GetLastWin32Error();

        StringBuilder log = new StringBuilder();
        try
        {
            SP_DEVINFO_DATA d = new SP_DEVINFO_DATA();
            d.cbSize = Marshal.SizeOf(typeof(SP_DEVINFO_DATA));

            if (!SetupDiCreateDeviceInfo(set, name, ref g, null, IntPtr.Zero, DICD_GENERATE_ID, ref d))
                return "SetupDiCreateDeviceInfo error " + Marshal.GetLastWin32Error();

            byte[] ids = Encoding.Unicode.GetBytes(hwid + "\0\0");
            if (!SetupDiSetDeviceRegistryProperty(set, ref d, SPDRP_HARDWAREID, ids, ids.Length))
                return "SetupDiSetDeviceRegistryProperty error " + Marshal.GetLastWin32Error();

            if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, ref d))
                return "DIF_REGISTERDEVICE error " + Marshal.GetLastWin32Error();

            bool reboot;
            if (UpdateDriverForPlugAndPlayDevices(IntPtr.Zero, hwid, inf, INSTALLFLAG_FORCE, out reboot))
                log.Append("installed");
            else
                log.Append("UpdateDriverForPlugAndPlayDevices error " + Marshal.GetLastWin32Error());

            if (SetupDiCallClassInstaller(DIF_REMOVE, set, ref d))
                log.Append("; phantom device removed");
            else
                log.Append("; phantom device NOT removed (error " + Marshal.GetLastWin32Error() + ", harmless, can be removed in Device Manager)");

            return log.ToString();
        }
        finally { SetupDiDestroyDeviceInfoList(set); }
    }
}
"@

$BootDrivers = @(
    @{ Name = "vioscsi"; HwId = "PCI\VEN_1AF4&DEV_1004&SUBSYS_00081AF4&REV_00" },
    @{ Name = "viostor"; HwId = "PCI\VEN_1AF4&DEV_1001&SUBSYS_00021AF4&REV_00" }
)
$ScsiAdapterClass = "{4D36E97B-E325-11CE-BFC1-08002BE10318}"

if ($SkipBootCritical) {
    Log "Step 2/3 - Skipped (-SkipBootCritical)" Yellow
}
else {
    Log "Step 2/3 - Registering vioscsi / viostor as boot drivers" Cyan
    Add-Type -TypeDefinition $Source

    foreach ($b in $BootDrivers) {
        $inf = $InfPaths[$b.Name]
        if (-not $inf) {
            Log "[FAIL] $($b.Name): driver was not added in step 1" Red
            $FailedCount++
            continue
        }
        try {
            $res = [VirtIOPrepDevice]::Run("VirtIOPrep_$($b.Name)", $b.HwId, $inf, $ScsiAdapterClass)
            $color = if ($res -like "installed*") { "Green" } else { "Red" }
            Log ("[{0}] {1,-15} {2}" -f $(if ($color -eq "Green") { " OK " } else { "FAIL" }), $b.Name, $res) $color
            if ($color -eq "Red") { $FailedCount++ }
        }
        catch {
            Log "[FAIL] $($b.Name): $($_.Exception.Message)" Red
            $FailedCount++
        }
    }
}
Write-Host ""

# ---------------------------------------------------------------------------
# Step 3 - validation
# ---------------------------------------------------------------------------
Log "Step 3/3 - Validating" Cyan

$Validated = 0
$Checks = 0

# Driver packages in the store (pnputil output is localized, Get-WindowsDriver is not)
$StoreDrivers = Get-WindowsDriver -Online | Where-Object { $_.ProviderName -match "Red Hat" }
foreach ($name in "vioscsi", "viostor", "netkvm", "balloon") {
    $Checks++
    $m = $StoreDrivers | Where-Object { $_.OriginalFileName -like "*\$name.inf" } | Select-Object -First 1
    if ($m) {
        Log ("[ OK ] {0,-15} in Driver Store, version {1}" -f $name, $m.Version) Green
        $Validated++
    }
    else {
        Log ("[FAIL] {0,-15} not found in Driver Store" -f $name) Red
    }
}

# Boot-start services (what actually prevents 0x7B)
if (-not $SkipBootCritical) {
    foreach ($b in $BootDrivers) {
        $Checks++
        $svc = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$($b.Name)" -ErrorAction SilentlyContinue
        $sys = Join-Path $Sys32 "drivers\$($b.Name).sys"
        if ($svc -and $svc.Start -eq 0 -and (Test-Path $sys)) {
            Log ("[ OK ] {0,-15} boot-start service (Start=0), {1}" -f $b.Name, $sys) Green
            $Validated++
        }
        elseif ($svc) {
            Log ("[FAIL] {0,-15} service Start={1}, .sys present: {2}" -f $b.Name, $svc.Start, (Test-Path $sys)) Red
        }
        else {
            Log ("[FAIL] {0,-15} service not registered" -f $b.Name) Red
        }
    }
}

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Log ("Installed Packages : {0}" -f $InstalledCount)
Log ("Failed Steps       : {0}" -f $FailedCount)
Log ("Validated          : {0}/{1}" -f $Validated, $Checks)
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""

if ($Validated -eq $Checks -and $FailedCount -eq 0) {
    Log "SUCCESS: VM is ready for VMware -> Proxmox migration." Green
    Log "Next: run an incremental backup, restore in Proxmox with VirtIO SCSI single." Green
    exit 0
}
else {
    Log "ERROR: validation failed. Send $LogFile to support." Red
    exit 1
}
