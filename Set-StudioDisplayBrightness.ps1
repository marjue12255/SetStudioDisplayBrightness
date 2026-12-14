<#
.SYNOPSIS
    Setzt die Helligkeit eines Apple Studio Display (VID 05AC, PID 1114) unter Windows
    ohne zusaetzliche Software - nur PowerShell + .NET Framework (Add-Type / P-Invoke).

.DESCRIPTION
    Das Studio Display stellt mehrere HID-Collections bereit. Die Helligkeit liegt auf der
    Collection mit UsagePage 0x80 (Monitor), ueblicherweise USB-Interface 7 (mi_07).
    Das Script identifiziert Geraete ueber HidD_GetAttributes (nicht nur ueber den Pfad),
    liest die HID-Caps aus und probiert passende Collections der Reihe nach.

.USAGE
    .\Set-StudioDisplayBrightness.ps1 -List              # alle Apple-HID-Collections anzeigen
    .\Set-StudioDisplayBrightness.ps1 -Percent 50
    .\Set-StudioDisplayBrightness.ps1 -Percent 50 -ProductId 1114 -Verbose
#>

[CmdletBinding(DefaultParameterSetName = 'Set')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Set')]
    [ValidateRange(0, 100)]
    [int]$Percent,

    [Parameter(Mandatory = $true, ParameterSetName = 'List')]
    [switch]$List,

    [ValidatePattern('^(0x)?[0-9A-Fa-f]{1,4}$')]
    [string]$ProductId = '1114'
)

$ErrorActionPreference = 'Stop'

# --- Win32 / HID P-Invoke Definitionen -------------------------------------
if (-not ('HidNative.Api' -as [type])) {
Add-Type -Namespace HidNative -Name Api -MemberDefinition @'
[DllImport("hid.dll", SetLastError = true)]
public static extern void HidD_GetHidGuid(out Guid HidGuid);

[DllImport("hid.dll", SetLastError = true)]
public static extern bool HidD_SetFeature(IntPtr HidDeviceObject, byte[] ReportBuffer, uint ReportBufferLength);

[DllImport("hid.dll", SetLastError = true)]
public static extern bool HidD_GetAttributes(IntPtr HidDeviceObject, ref HIDD_ATTRIBUTES Attributes);

[DllImport("hid.dll", SetLastError = true)]
public static extern bool HidD_GetPreparsedData(IntPtr HidDeviceObject, out IntPtr PreparsedData);

[DllImport("hid.dll", SetLastError = true)]
public static extern bool HidD_FreePreparsedData(IntPtr PreparsedData);

[DllImport("hid.dll")]
public static extern int HidP_GetCaps(IntPtr PreparsedData, [Out] byte[] Capabilities);

[StructLayout(LayoutKind.Sequential)]
public struct HIDD_ATTRIBUTES {
    public int Size;
    public ushort VendorID;
    public ushort ProductID;
    public ushort VersionNumber;
}

[DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SetupDiGetClassDevs(ref Guid ClassGuid, IntPtr Enumerator, IntPtr hwndParent, uint Flags);

[DllImport("setupapi.dll", SetLastError = true)]
public static extern bool SetupDiEnumDeviceInterfaces(IntPtr DeviceInfoSet, IntPtr DeviceInfoData, ref Guid InterfaceClassGuid, uint MemberIndex, ref SP_DEVICE_INTERFACE_DATA DeviceInterfaceData);

[DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern bool SetupDiGetDeviceInterfaceDetail(IntPtr DeviceInfoSet, ref SP_DEVICE_INTERFACE_DATA DeviceInterfaceData, IntPtr DeviceInterfaceDetailData, uint DeviceInterfaceDetailDataSize, ref uint RequiredSize, IntPtr DeviceInfoData);

[DllImport("setupapi.dll", SetLastError = true)]
public static extern bool SetupDiDestroyDeviceInfoList(IntPtr DeviceInfoSet);

[StructLayout(LayoutKind.Sequential)]
public struct SP_DEVICE_INTERFACE_DATA {
    public int cbSize;
    public Guid InterfaceClassGuid;
    public int Flags;
    public IntPtr Reserved;
}

[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool CloseHandle(IntPtr hObject);
'@
}

$DIGCF_PRESENT         = [uint32]0x2
$DIGCF_DEVICEINTERFACE = [uint32]0x10
$GENERIC_READ          = [uint32]2147483648   # 0x80000000 (als Literal waere es in PS 5.1 negativ)
$GENERIC_WRITE         = [uint32]0x40000000
$FILE_SHARE_RW         = [uint32]0x3
$OPEN_EXISTING         = [uint32]0x3
$INVALID_HANDLE        = [IntPtr]::new(-1)
$HIDP_STATUS_SUCCESS   = 0x00110000
$APPLE_VID             = 0x05AC
$wantPid               = [Convert]::ToUInt16(($ProductId -replace '^0x', ''), 16)

function Get-LastErr { [System.Runtime.InteropServices.Marshal]::GetLastWin32Error() }

function Open-HidPath([string]$Path, [uint32]$Access) {
    [HidNative.Api]::CreateFile($Path, $Access, $FILE_SHARE_RW, [IntPtr]::Zero, $OPEN_EXISTING, 0, [IntPtr]::Zero)
}

# --- 1) Alle HID-Interface-Pfade aufzaehlen ---------------------------------
function Get-HidDevicePaths {
    [Guid]$hidGuid = [Guid]::Empty
    [HidNative.Api]::HidD_GetHidGuid([ref]$hidGuid)

    $set = [HidNative.Api]::SetupDiGetClassDevs([ref]$hidGuid, [IntPtr]::Zero, [IntPtr]::Zero, ($DIGCF_PRESENT -bor $DIGCF_DEVICEINTERFACE))
    if ($set -eq $INVALID_HANDLE) { throw "SetupDiGetClassDevs fehlgeschlagen (Fehlercode $(Get-LastErr))." }

    $paths = New-Object System.Collections.Generic.List[string]
    try {
        for ([uint32]$i = 0; ; $i++) {
            $ifData = New-Object HidNative.Api+SP_DEVICE_INTERFACE_DATA
            $ifData.cbSize = [System.Runtime.InteropServices.Marshal]::SizeOf($ifData)
            if (-not [HidNative.Api]::SetupDiEnumDeviceInterfaces($set, [IntPtr]::Zero, [ref]$hidGuid, $i, [ref]$ifData)) { break }

            [uint32]$req = 0
            [HidNative.Api]::SetupDiGetDeviceInterfaceDetail($set, [ref]$ifData, [IntPtr]::Zero, 0, [ref]$req, [IntPtr]::Zero) | Out-Null
            if ($req -eq 0) { continue }

            $buf = [System.Runtime.InteropServices.Marshal]::AllocHGlobal([int]$req)
            try {
                # cbSize von SP_DEVICE_INTERFACE_DETAIL_DATA_W: 8 (x64) bzw. 6 (x86)
                $cb = if ([IntPtr]::Size -eq 8) { 8 } else { 4 + [System.Runtime.InteropServices.Marshal]::SystemDefaultCharSize }
                [System.Runtime.InteropServices.Marshal]::WriteInt32($buf, $cb)
                [uint32]$req2 = $req
                if ([HidNative.Api]::SetupDiGetDeviceInterfaceDetail($set, [ref]$ifData, $buf, $req, [ref]$req2, [IntPtr]::Zero)) {
                    $paths.Add([System.Runtime.InteropServices.Marshal]::PtrToStringAuto([IntPtr]::Add($buf, 4)))
                } else {
                    Write-Verbose "SetupDiGetDeviceInterfaceDetail Index $i fehlgeschlagen (Fehlercode $(Get-LastErr))."
                }
            }
            finally { [System.Runtime.InteropServices.Marshal]::FreeHGlobal($buf) }
        }
    }
    finally { [HidNative.Api]::SetupDiDestroyDeviceInfoList($set) | Out-Null }

    return ,$paths
}

# --- 2) Pro Pfad VID/PID und HID-Caps auslesen ------------------------------
function Get-HidInfo([string]$Path) {
    # Zugriff 0 = nur Abfrage; klappt auch bei exklusiv gehaltenen Geraeten
    $h = Open-HidPath $Path 0
    if ($h -eq $INVALID_HANDLE) {
        Write-Verbose "Kann nicht oeffnen ($(Get-LastErr)): $Path"
        return $null
    }
    try {
        $attr = New-Object HidNative.Api+HIDD_ATTRIBUTES
        $attr.Size = [System.Runtime.InteropServices.Marshal]::SizeOf($attr)
        if (-not [HidNative.Api]::HidD_GetAttributes($h, [ref]$attr)) { return $null }

        $usagePage = 0; $usage = 0; $featLen = 0
        $pp = [IntPtr]::Zero
        if ([HidNative.Api]::HidD_GetPreparsedData($h, [ref]$pp)) {
            try {
                $caps = New-Object byte[] 64      # sizeof(HIDP_CAPS)
                if ([HidNative.Api]::HidP_GetCaps($pp, $caps) -eq $HIDP_STATUS_SUCCESS) {
                    $usage     = [BitConverter]::ToUInt16($caps, 0)
                    $usagePage = [BitConverter]::ToUInt16($caps, 2)
                    $featLen   = [BitConverter]::ToUInt16($caps, 8)
                }
            }
            finally { [HidNative.Api]::HidD_FreePreparsedData($pp) | Out-Null }
        }

        $mi = if ($Path -match 'mi_([0-9a-f]{2})') { $Matches[1] } else { '--' }

        [pscustomobject]@{
            VID        = [int]$attr.VendorID
            PID        = [int]$attr.ProductID
            Interface  = $mi
            UsagePage  = $usagePage
            Usage      = $usage
            FeatureLen = $featLen
            Path       = $Path
        }
    }
    finally { [HidNative.Api]::CloseHandle($h) | Out-Null }
}

$paths = Get-HidDevicePaths
Write-Verbose "$($paths.Count) HID-Interfaces gefunden."

$apple = @(foreach ($p in $paths) {
    $info = Get-HidInfo $p
    if ($info -and $info.VID -eq $APPLE_VID) { $info }
})

$fmt = @{ Property = @(
    @{ n = 'VID';       e = { '{0:X4}' -f $_.VID } },
    @{ n = 'PID';       e = { '{0:X4}' -f $_.PID } },
    'Interface',
    @{ n = 'UsagePage'; e = { '0x{0:X2}' -f $_.UsagePage } },
    @{ n = 'Usage';     e = { '0x{0:X2}' -f $_.Usage } },
    'FeatureLen',
    'Path') }

if ($List) {
    if ($apple.Count -eq 0) { Write-Host "Keine Apple-HID-Geraete (VID 05AC) gefunden." }
    else { $apple | Select-Object @fmt | Format-Table -AutoSize -Wrap }
    return
}

# --- 3) Kandidaten waehlen: Monitor-UsagePage 0x80 zuerst, dann mi_07 -------
$candidates = @($apple |
    Where-Object { $_.PID -eq $wantPid -and $_.FeatureLen -gt 0 } |
    Sort-Object @{ e = { if ($_.UsagePage -eq 0x80) { 0 } elseif ($_.Interface -eq '07') { 1 } else { 2 } } })

if ($candidates.Count -eq 0) {
    Write-Host ("Kein passendes Studio Display (VID_05AC / PID_{0:X4}) mit Feature-Reports gefunden." -f $wantPid) -ForegroundColor Yellow
    if ($apple.Count -gt 0) {
        Write-Host "Gefundene Apple-HID-Collections:"
        $apple | Select-Object @fmt | Format-Table -AutoSize -Wrap
        Write-Host "Falls das Display eine andere PID meldet: -ProductId <hex> angeben."
    } else {
        Write-Host "Windows sieht ueberhaupt kein Apple-HID-Geraet. Pruefen mit:"
        Write-Host "  Get-PnpDevice | Where-Object InstanceId -match 'VID_05AC' | Format-Table Status,Class,FriendlyName,InstanceId -AutoSize"
        Write-Host "Haeufigste Ursache: keine USB-Datenverbindung zum Display (HDMI-/DisplayPort-Adapter"
        Write-Host "oder USB-C-Port ohne Daten). Noetig ist Thunderbolt bzw. USB-C mit DP-Alt-Mode + USB."
    }
    exit 1
}

# --- 4) Helligkeit setzen ---------------------------------------------------
# Rohwert-Bereich laut HID-Report-Descriptor: 400 (min) .. 60000 (max)
$rawMin = 400
$rawMax = 60000
$raw = [int][math]::Round($rawMin + ($rawMax - $rawMin) * ($Percent / 100.0))

foreach ($c in $candidates) {
    Write-Verbose ("Versuche Interface {0}, UsagePage 0x{1:X2}, FeatureLen {2}: {3}" -f $c.Interface, $c.UsagePage, $c.FeatureLen, $c.Path)

    $h = $INVALID_HANDLE
    foreach ($acc in @(($GENERIC_READ -bor $GENERIC_WRITE), $GENERIC_WRITE, [uint32]0)) {
        $h = Open-HidPath $c.Path $acc
        if ($h -ne $INVALID_HANDLE) { break }
    }
    if ($h -eq $INVALID_HANDLE) {
        Write-Verbose "CreateFile fehlgeschlagen (Fehlercode $(Get-LastErr))."
        continue
    }

    try {
        # Feature Report: [ReportID=1, LSB, MSB, 0...], Laenge = FeatureReportByteLength
        $len = [math]::Max(7, [int]$c.FeatureLen)
        $report = New-Object byte[] $len
        $report[0] = 0x01
        $report[1] = [byte]($raw -band 0xFF)
        $report[2] = [byte](($raw -shr 8) -band 0xFF)

        if ([HidNative.Api]::HidD_SetFeature($h, $report, [uint32]$report.Length)) {
            Write-Host "Helligkeit auf $Percent% gesetzt (Rohwert $raw, Interface $($c.Interface))."
            exit 0
        }
        Write-Verbose "HidD_SetFeature fehlgeschlagen (Fehlercode $(Get-LastErr))."
    }
    finally { [HidNative.Api]::CloseHandle($h) | Out-Null }
}

Write-Host "Studio Display gefunden, aber keine Collection hat den Feature-Report angenommen." -ForegroundColor Yellow
Write-Host "Bitte mit -Verbose und -List erneut ausfuehren und die Ausgabe schicken."
$candidates | Select-Object @fmt | Format-Table -AutoSize -Wrap
exit 1
