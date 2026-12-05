# Laptop Check - collects hardware specs (with admin + NVMe SMART), copies a JSON result to the clipboard
$ErrorActionPreference = 'SilentlyContinue'

# ---------- 1) admin check ----------
$isAdmin = $false
try {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $pr = New-Object Security.Principal.WindowsPrincipal($id)
  $isAdmin = $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { $isAdmin = $false }

if (-not $isAdmin) {
  Write-Host ''
  Write-Host 'LAPTOP CHECK NEEDS ADMINISTRATOR RIGHTS' -ForegroundColor Yellow
  Write-Host 'Without it Windows hides the SSD health data (hours and wear).' -ForegroundColor Yellow
  Write-Host 'Close this window, then double-click run-check.bat and press Yes on the Windows prompt.' -ForegroundColor Yellow
  Write-Host ''
  if ($Host.Name -eq 'ConsoleHost') { Write-Host 'Press Enter to close...'; $null = Read-Host }
  exit 1
}

# ---------- 2) NVMe SMART log reader (needs admin) ----------
$nvmeSrc = @'
using System;
using System.Runtime.InteropServices;
public static class NvmeSmart {
  [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr templ);
  [DllImport("kernel32.dll", SetLastError=true)]
  static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf, uint inSize, byte[] outBuf, uint outSize, out uint ret, IntPtr ov);
  [DllImport("kernel32.dll", SetLastError=true)]
  static extern bool CloseHandle(IntPtr h);
  public static byte[] ReadLog(uint drive, uint page) {
    IntPtr h = CreateFileW(@"\\.\PhysicalDrive" + drive, 0x80000000u | 0x40000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
    if (h == new IntPtr(-1)) return null;
    try {
      int q = 8, sp = 40, outLen = 8 + sp + 512;
      byte[] inBuf = new byte[q + sp];
      BitConverter.GetBytes(49u).CopyTo(inBuf, 0);
      BitConverter.GetBytes(0u).CopyTo(inBuf, 4);
      int o = q;
      BitConverter.GetBytes(3u).CopyTo(inBuf, o + 0);
      BitConverter.GetBytes(2u).CopyTo(inBuf, o + 4);
      BitConverter.GetBytes(page).CopyTo(inBuf, o + 8);
      BitConverter.GetBytes(0xFFFFFFFFu).CopyTo(inBuf, o + 12);
      BitConverter.GetBytes((uint)sp).CopyTo(inBuf, o + 16);
      BitConverter.GetBytes(512u).CopyTo(inBuf, o + 20);
      byte[] outBuf = new byte[outLen];
      uint ret = 0;
      if (!DeviceIoControl(h, 0x2D1400u, inBuf, (uint)inBuf.Length, outBuf, (uint)outBuf.Length, out ret, IntPtr.Zero)) return null;
      // output = 8-byte descriptor header + protocol data struct (40 bytes); ProtocolDataOffset sits at byte 8+16
      int off = 8 + (int)BitConverter.ToUInt32(outBuf, 24);
      if (off < 48 || off + 512 > outBuf.Length) off = 8 + sp;
      byte[] data = new byte[512];
      Array.Copy(outBuf, off, data, 0, 512);
      return data;
    } finally { CloseHandle(h); }
  }
}
'@

function Get-AtaSmartHours([int]$diskNumber) {
  # Fallback 3: ATA SMART attribute 9 (power-on hours) from WMI. Works on SATA drives, usually not on NVMe.
  try {
    $fp = @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictData -ErrorAction Stop)
    $idx = 0
    foreach ($f in $fp) {
      $v = $f.VendorSpecific
      if ($v -and $v.Length -ge 362) {
        for ($i = 2; $i + 11 -lt 362; $i += 12) {
          if ($v[$i] -eq 9) {
            $h = [int64]$v[$i + 5] + 256 * [int64]$v[$i + 6] + 65536 * [int64]$v[$i + 7]
            if ($h -gt 0) { return @{ hours = $h; idx = $idx } }
          }
        }
      }
      $idx++
    }
  } catch {}
  return $null
}

function Get-NvmeSmart([int]$diskNumber) {
  try {
    if (-not ('NvmeSmart' -as [type])) { Add-Type -TypeDefinition $nvmeSrc -Language CSharp -ErrorAction Stop }
    $d = [NvmeSmart]::ReadLog([uint32]$diskNumber, [uint32]2)
    if (-not $d -or $d.Length -lt 160) { return $null }
    $hours = [BitConverter]::ToUInt64($d, 128)
    if ($hours -gt 2000000) { return $null }
    $duw = [BitConverter]::ToUInt64($d, 48)
    $tK = [BitConverter]::ToUInt16($d, 1)
    $tempC = 0
    if ($tK -gt 200) { $tempC = [int][math]::Round($tK - 273.15) }
    return [ordered]@{
      hours     = [int64]$hours
      wear      = [int]$d[5]
      tempC     = $tempC
      writtenGB = [int][math]::Round(($duw * 1000 * 512) / 1GB)
      spare     = [int]$d[3]
    }
  } catch { return $null }
}

# ---------- 3) collect ----------
$cs   = Get-CimInstance Win32_ComputerSystem
$bios = Get-CimInstance Win32_BIOS
$bb   = Get-CimInstance Win32_BaseBoard
$os   = Get-CimInstance Win32_OperatingSystem
$cpu  = Get-CimInstance Win32_Processor | Select-Object -First 1
$ram  = Get-CimInstance Win32_PhysicalMemory
$gpu  = Get-CimInstance Win32_VideoController
$bat  = Get-CimInstance Win32_Battery
$full = $null; $des = $null; $cycles = $null
try { $full = (Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop).FullChargedCapacity | Select-Object -First 1 } catch {}
try { $des  = (Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop).DesignedCapacity | Select-Object -First 1 } catch {}
if ((-not $full) -or (-not $des)) {
  try {
    $bx = Join-Path $env:TEMP 'laptop-check-battery.xml'
    & powercfg.exe /batteryreport /xml /output $bx | Out-Null
    if (Test-Path $bx) {
      [xml]$bxml = Get-Content -Path $bx -Encoding UTF8
      $b0 = @($bxml.BatteryReport.Batteries.Battery) | Select-Object -First 1
      if ($b0) {
        if (-not $des  -and $b0.DesignCapacity)     { $des  = [int]$b0.DesignCapacity }
        if (-not $full -and $b0.FullChargeCapacity) { $full = [int]$b0.FullChargeCapacity }
        if ($b0.CycleCount) { $cycles = [int]$b0.CycleCount }
      }
      Remove-Item -Path $bx -Force -ErrorAction SilentlyContinue
    }
  } catch {}
}
$batHealth = $null
if ($full -and $des -and $des -gt 0) { $batHealth = [math]::Round(100 * $full / $des) }

$disks = @()
if (Get-Command Get-PhysicalDisk -ErrorAction SilentlyContinue) {
  $disks = @(Get-PhysicalDisk)
} else {
  $disks = @(Get-CimInstance Win32_DiskDrive | ForEach-Object {
    [pscustomobject]@{ FriendlyName = $_.Model; MediaType = $_.MediaType; Size = $_.Size; SerialNumber = $_.SerialNumber; DeviceId = $_.Index; BusType = ''; HealthStatus = '' }
  })
}

$smartList = @()
foreach ($dsk in $disks) {
  $rc = $null
  try { $rc = $dsk | Get-StorageReliabilityCounter } catch { $rc = $null }

  $nv = $null
  $num = -1
  if ([int]::TryParse([string]$dsk.DeviceId, [ref]$num)) { $nv = Get-NvmeSmart $num }

  $wear = $null; $hours = $null; $temp = $null; $written = $null; $srcs = @(); $why = @()

  if ($nv) {
    $srcs += 'nvme'
    if ($null -ne $nv.wear) { $wear = $nv.wear }
    if ($nv.hours -gt 0) { $hours = $nv.hours }
    if ($nv.tempC -gt 0) { $temp = $nv.tempC }
    if ($nv.writtenGB -gt 0) { $written = $nv.writtenGB }
  }
  if ($rc) {
    $srcs += 'windows'
    if ($null -ne $rc.Wear -and ($null -eq $wear -or ($wear -eq 0 -and $rc.Wear -gt 0))) { $wear = $rc.Wear }
    if ($null -ne $rc.PowerOnHours -and $rc.PowerOnHours -gt 0) { $hours = $rc.PowerOnHours }
    if ($null -ne $rc.Temperature -and ($null -eq $temp -or $temp -le 0)) { $temp = $rc.Temperature }
  }
  # Fallback 2: look the counter up again by DeviceId through Get-PhysicalDisk
  if (-not $hours -and $num -ge 0 -and (Get-Command Get-StorageReliabilityCounter -ErrorAction SilentlyContinue)) {
    try {
      $rc2 = Get-PhysicalDisk | Where-Object { [string]$_.DeviceId -eq [string]$num } | Get-StorageReliabilityCounter
      if ($rc2 -and $null -ne $rc2.PowerOnHours -and $rc2.PowerOnHours -gt 0) { $hours = $rc2.PowerOnHours; $srcs += 'windows2' }
      if ($rc2 -and $null -ne $rc2.Wear -and $null -eq $wear) { $wear = $rc2.Wear }
    } catch {}
  }
  # Fallback 3: ATA SMART attribute 9 from WMI
  if (-not $hours) {
    $ah = Get-AtaSmartHours $num
    if ($ah) { $hours = $ah.hours; $srcs += 'wmi-ata' }
  }
  if (-not $hours) {
    if (-not $nv -and -not $rc) { $why += 'the drive refused both the NVMe log and the Windows counters' }
    elseif (-not $nv) { $why += 'NVMe log not readable, Windows counter has no power-on hours' }
    else { $why += 'drive reports 0 power-on hours' }
  }

  $smartList += [ordered]@{
    name         = $dsk.FriendlyName
    wear         = $wear
    powerOnHours = $hours
    temperature  = $temp
    writtenGB    = $written
    readErrors   = $(if ($rc) { $rc.ReadErrorsTotal } else { $null })
    writeErrors  = $(if ($rc) { $rc.WriteErrorsTotal } else { $null })
    source       = ($srcs -join '+')
    hoursNote    = ($why -join '; ')
  }
}

$r = [ordered]@{
  source    = 'laptop-check-ps1'
  version   = 2
  admin     = $isAdmin
  maker     = $cs.Manufacturer; model = $cs.Model
  serial    = $bios.SerialNumber; biosVersion = $bios.SMBIOSBIOSVersion
  board     = $bb.Product
  os        = $os.Caption; osBuild = $os.BuildNumber
  cpu       = $cpu.Name.Trim(); cores = $cpu.NumberOfCores; threads = $cpu.NumberOfLogicalProcessors
  ramGB     = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
  ramSticks = @($ram | ForEach-Object { '{0}GB {1}MHz {2}' -f ([math]::Round($_.Capacity/1GB)), $_.Speed, $_.Manufacturer })
  gpus      = @($gpu | ForEach-Object { $_.Name })
  disks     = @($disks | ForEach-Object { [ordered]@{ name = $_.FriendlyName; type = [string]$_.MediaType; sizeGB = [math]::Round($_.Size/1GB); health = [string]$_.HealthStatus; serial = $_.SerialNumber } })
  smart     = @($smartList)
  batteryPercent = $bat.EstimatedChargeRemaining
  batteryHealthPercent = $batHealth
  batteryDesign = $des
  batteryFull = $full
  batteryCycles = $cycles
  date      = (Get-Date).ToString('s')
}

$json = $r | ConvertTo-Json -Depth 5 -Compress
Set-Clipboard -Value $json
$dir = [Environment]::GetFolderPath('Desktop')
if (-not $dir -or -not (Test-Path $dir)) { $dir = $env:USERPROFILE }
if (-not $dir -or -not (Test-Path $dir)) { $dir = $env:TEMP }
$path = Join-Path $dir 'laptop-check-result.txt'
$json | Out-File -FilePath $path -Encoding utf8

Write-Host ''
Write-Host "Model : $($r.maker) $($r.model)"
Write-Host "Serial: $($r.serial)"
Write-Host "CPU   : $($r.cpu)"
Write-Host "RAM   : $($r.ramGB) GB"
Write-Host "GPU   : $($r.gpus -join ' | ')"
foreach ($d in $r.disks) { Write-Host "Disk  : $($d.name) $($d.sizeGB)GB $($d.type) health=$($d.health)" }
foreach ($s in $r.smart) {
  $w = if ($null -ne $s.wear) { "$($s.wear)%" } else { 'n/a' }
  $h = if ($null -ne $s.powerOnHours) { "$($s.powerOnHours)" } else { 'N/A' }
  $t = if ($null -ne $s.temperature) { "$($s.temperature)C" } else { 'n/a' }
  $wr = if ($null -ne $s.writtenGB) { "$($s.writtenGB) GB written" } else { '' }
  Write-Host "SMART : $($s.name) wear=$w hours=$h temp=$t $wr [$($s.source)]"
  if ($null -eq $s.powerOnHours -and $s.hoursNote) { Write-Host "Hours : N/A - $($s.hoursNote)" }
}
if ($batHealth) { Write-Host "Battery: $batHealth % ($full of $des mWh)" }
elseif ($des) { Write-Host "Battery design: $des mWh (full charge not readable)" }
Write-Host ''
Write-Host "Result copied to clipboard and saved as: $path"
Write-Host 'Go back to the page and paste it (Ctrl+V).'
