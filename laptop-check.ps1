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

function Get-AtaSmart([int]$diskNumber, [string]$model) {
  # SATA drives: SMART attributes from WMI (MSStorageDriver_FailurePredictData). Needs admin. Usually not available on NVMe.
  try {
    $fp = @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictData -ErrorAction Stop)
    if ($fp.Count -eq 0) { return $null }
    $pick = $null
    $toks = @(($model -split '[^A-Za-z0-9]+') | Where-Object { $_.Length -ge 3 } | ForEach-Object { $_.ToLower() })
    if ($toks.Count -gt 0) {
      $hit = @($fp | Where-Object { $nm = "$($_.InstanceName)".ToLower(); $ok = $true; foreach ($t in $toks) { if (-not $nm.Contains($t)) { $ok = $false; break } }; $ok })
      if ($hit.Count -ge 1) { $pick = $hit[0] }
    }
    if (-not $pick) {
      if ($fp.Count -eq 1) { $pick = $fp[0] }
      elseif ($diskNumber -ge 0 -and $diskNumber -lt $fp.Count) { $pick = $fp[$diskNumber] }
      else { $pick = $fp[0] }
    }
    $v = $pick.VendorSpecific
    if (-not $v -or $v.Length -lt 362) { return $null }
    $at = @{}
    for ($i = 2; $i + 11 -lt 362; $i += 12) {
      $id = [int]$v[$i]
      if ($id -eq 0) { continue }
      $raw = [int64]0
      for ($k = 5; $k -ge 0; $k--) { $raw = $raw * 256 + [int64]$v[$i + 5 + $k] }
      $at[$id] = @{ value = [int]$v[$i + 3]; raw = $raw; b0 = [int]$v[$i + 5] }
    }
    $o = [ordered]@{ hours = $null; wear = $null; tempC = $null; writtenGB = $null }
    if ($at.ContainsKey(9)) { $h = $at[9].raw -band [int64]4294967295; if ($h -gt 0 -and $h -lt 2000000) { $o.hours = [int64]$h } }
    foreach ($tid in 194, 190) { if (-not $o.tempC -and $at.ContainsKey($tid)) { $t = $at[$tid].b0; if ($t -ge 1 -and $t -le 120) { $o.tempC = [int]$t } } }
    # wear: normalized value counts down from 100 (new) on these attributes
    foreach ($wid in 177, 233, 231, 202, 169) { if ($null -eq $o.wear -and $at.ContainsKey($wid)) { $val = $at[$wid].value; if ($val -ge 1 -and $val -le 100) { $o.wear = [int](100 - $val) } } }
    foreach ($lid in 241, 246) { if (-not $o.writtenGB -and $at.ContainsKey($lid) -and $at[$lid].raw -gt 0) { $o.writtenGB = [int][math]::Round(($at[$lid].raw * 512) / 1GB) } }
    return $o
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

# ---------- 3) collect (every value has an ordered chain of methods) ----------
$script:via = [ordered]@{}      # field -> method that finally gave the value (only when it was not the first method)
$script:missing = [ordered]@{}  # field -> methods that were tried and all failed
$junk = '^(0|Default string|To Be Filled By O\.E\.M\.|System Serial Number|None|Not Specified|Not Applicable|N/A|Unknown|Chassis Serial Number|O\.E\.M\.)$'

function Test-Val($v, [bool]$allowZero) {
  if ($null -eq $v) { return $false }
  $t = "$v".Trim()
  if ($t -eq '') { return $false }
  if ($t -match $junk) { return ($allowZero -and $t -eq '0') }
  return $true
}
# $chain = ordered list of @(name, scriptblock). First usable value wins; later ones are fallbacks.
function Resolve-Field([string]$field, $chain, [bool]$allowZero = $false) {
  $failed = @(); $i = 0
  foreach ($m in $chain) {
    $v = $null
    try { $v = & $m[1] } catch { $v = $null }
    if (Test-Val $v $allowZero) {
      if ($i -gt 0) { $script:via[$field] = $m[0] }
      return $v
    }
    $failed += $m[0]; $i++
  }
  $script:missing[$field] = ($failed -join ',')
  return $null
}
function Get-RegVal([string]$path, [string]$name) {
  try { return (Get-ItemProperty -Path $path -Name $name -ErrorAction Stop).$name } catch { return $null }
}

$cs   = Get-CimInstance Win32_ComputerSystem
$bios = Get-CimInstance Win32_BIOS
$bb   = Get-CimInstance Win32_BaseBoard
$enc  = Get-CimInstance Win32_SystemEnclosure
$os   = Get-CimInstance Win32_OperatingSystem
$cpuO = Get-CimInstance Win32_Processor | Select-Object -First 1
$ram  = @(Get-CimInstance Win32_PhysicalMemory)
$gpuO = @(Get-CimInstance Win32_VideoController)
$bat  = Get-CimInstance Win32_Battery
$hwKey = 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS'
$verKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

$maker  = Resolve-Field 'maker'  @(@('cim', { $cs.Manufacturer }), @('registry', { Get-RegVal $hwKey 'SystemManufacturer' }), @('baseboard', { $bb.Manufacturer }))
$model  = Resolve-Field 'model'  @(@('cim', { $cs.Model }), @('registry', { Get-RegVal $hwKey 'SystemProductName' }), @('baseboard', { $bb.Product }))
$serial = Resolve-Field 'serial' @(@('cim', { $bios.SerialNumber }), @('baseboard', { $bb.SerialNumber }), @('enclosure', { $enc.SerialNumber }))
$biosV  = Resolve-Field 'biosVersion' @(@('cim', { $bios.SMBIOSBIOSVersion }), @('registry', { Get-RegVal $hwKey 'BIOSVersion' }))
$cpuName = Resolve-Field 'cpu' @(@('cim', { $cpuO.Name.Trim() }), @('registry', { (Get-RegVal 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' 'ProcessorNameString').Trim() }), @('env', { $env:PROCESSOR_IDENTIFIER }))
$ramGB = Resolve-Field 'ram' @(
  @('cim', { [math]::Round($cs.TotalPhysicalMemory / 1GB, 1) }),
  @('sticks', { $sum = ($ram | Measure-Object -Property Capacity -Sum).Sum; if ($sum) { [math]::Round($sum / 1GB, 1) } }),
  @('computerinfo', { [math]::Round((Get-ComputerInfo -Property CsTotalPhysicalMemory).CsTotalPhysicalMemory / 1GB, 1) }))
$gpus = Resolve-Field 'gpu' @(
  @('cim', { $n = @($gpuO | ForEach-Object { $_.Name } | Where-Object { $_ }); if ($n.Count) { ,$n } }),
  @('registry', { $n = @(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction Stop | ForEach-Object { (Get-ItemProperty $_.PSPath).DriverDesc } | Where-Object { $_ }); if ($n.Count) { ,$n } }))
$osName = Resolve-Field 'os' @(@('cim', { $os.Caption }), @('registry', { Get-RegVal $verKey 'ProductName' }))
$osBuild = Resolve-Field 'osBuild' @(@('cim', { $os.BuildNumber }), @('registry', { Get-RegVal $verKey 'CurrentBuildNumber' }))

# ---- battery: WMI -> powercfg report -> Win32 classes ----
$bx = $null
function Get-PowercfgBattery {
  if ($script:bx) { return $script:bx }
  $o = [ordered]@{ des = $null; full = $null; cycles = $null }
  try {
    $f = Join-Path $env:TEMP 'laptop-check-battery.xml'
    & powercfg.exe /batteryreport /xml /output $f | Out-Null
    if (Test-Path $f) {
      [xml]$x = Get-Content -Path $f -Encoding UTF8
      $b0 = @($x.BatteryReport.Batteries.Battery) | Select-Object -First 1
      if ($b0) {
        if ($b0.DesignCapacity) { $o.des = [int]$b0.DesignCapacity }
        if ($b0.FullChargeCapacity) { $o.full = [int]$b0.FullChargeCapacity }
        if ($b0.CycleCount) { $o.cycles = [int]$b0.CycleCount }
      }
      Remove-Item -Path $f -Force -ErrorAction SilentlyContinue
    }
  } catch {}
  if (-not $o.des -or -not $o.full) {
    # older Windows: read the HTML report instead of the XML one
    try {
      $h = Join-Path $env:TEMP 'laptop-check-battery.html'
      & powercfg.exe /batteryreport /output $h | Out-Null
      if (Test-Path $h) {
        $t = (Get-Content -Path $h -Raw) -replace '<[^>]+>', ' '
        if (-not $o.des -and $t -match 'DESIGN CAPACITY\s+([\d,\.]+)\s*mWh') { $o.des = [int]($Matches[1] -replace '[,\.]', '') }
        if (-not $o.full -and $t -match 'FULL CHARGE CAPACITY\s+([\d,\.]+)\s*mWh') { $o.full = [int]($Matches[1] -replace '[,\.]', '') }
        if (-not $o.cycles -and $t -match 'CYCLE COUNT\s+(\d+)') { $o.cycles = [int]$Matches[1] }
        Remove-Item -Path $h -Force -ErrorAction SilentlyContinue
      }
    } catch {}
  }
  $script:bx = $o
  return $o
}
$des = Resolve-Field 'batteryDesign' @(
  @('wmi', { (Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop).DesignedCapacity | Where-Object { $_ -gt 0 } | Select-Object -First 1 }),
  @('powercfg', { (Get-PowercfgBattery).des }),
  @('win32', { $bat.DesignCapacity | Where-Object { $_ -gt 0 } | Select-Object -First 1 }),
  @('portable', { (Get-CimInstance Win32_PortableBattery -ErrorAction Stop).DesignCapacity | Where-Object { $_ -gt 0 } | Select-Object -First 1 }))
$full = Resolve-Field 'batteryFull' @(
  @('wmi', { (Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop).FullChargedCapacity | Where-Object { $_ -gt 0 } | Select-Object -First 1 }),
  @('powercfg', { (Get-PowercfgBattery).full }),
  @('win32', { $bat.FullChargeCapacity | Where-Object { $_ -gt 0 } | Select-Object -First 1 }))
$cycles = Resolve-Field 'batteryCycles' @(
  @('wmi', { (Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount -ErrorAction Stop).CycleCount | Where-Object { $_ -gt 0 } | Select-Object -First 1 }),
  @('powercfg', { (Get-PowercfgBattery).cycles }))
$batHealth = $null
if ($full -and $des -and $des -gt 0) { $batHealth = [math]::Round(100 * $full / $des) }
if (-not $bat -and -not $des) { $script:missing['battery'] = 'no-battery' }

# ---- disks ----
$disks = @()
if (Get-Command Get-PhysicalDisk -ErrorAction SilentlyContinue) { $disks = @(Get-PhysicalDisk) }
if (-not $disks.Count) {
  $disks = @(Get-CimInstance Win32_DiskDrive | ForEach-Object {
    [pscustomobject]@{ FriendlyName = $_.Model; MediaType = $_.MediaType; Size = $_.Size; SerialNumber = $_.SerialNumber; DeviceId = $_.Index; BusType = ''; HealthStatus = '' }
  })
}

function Find-Smartctl {
  $c = @()
  try { $g = Get-Command smartctl.exe -ErrorAction Stop; $c += $g.Source } catch {}
  $c += (Join-Path $PSScriptRoot 'smartctl.exe')
  $c += 'C:\Program Files\smartmontools\bin\smartctl.exe'
  $c += 'C:\Program Files (x86)\smartmontools\bin\smartctl.exe'
  foreach ($p in $c) { if ($p -and (Test-Path $p)) { return $p } }
  return $null
}
function Get-SmartctlData([int]$n) {
  $exe = Find-Smartctl
  if (-not $exe) { return $null }
  try {
    $j = (& $exe -a -j "/dev/pd$n" 2>$null) -join "`n" | ConvertFrom-Json
    if (-not $j) { return $null }
    $o = [ordered]@{ hours = $null; wear = $null; tempC = $null; writtenGB = $null }
    if ($j.power_on_time -and $j.power_on_time.hours) { $o.hours = [int64]$j.power_on_time.hours }
    if ($j.temperature -and $j.temperature.current) { $o.tempC = [int]$j.temperature.current }
    $tb = $null; if ($j.ata_smart_attributes) { $tb = $j.ata_smart_attributes.table }
    if ($tb) {
      $am = @{}; foreach ($t in $tb) { $am[[int]$t.id] = $t }
      if ($am.ContainsKey(9) -and -not $o.hours) { $o.hours = [int64]($am[9].raw.value -band [int64]4294967295) }
      foreach ($tid in 194, 190) { if (-not $o.tempC -and $am.ContainsKey($tid)) { $o.tempC = [int]($am[$tid].raw.value -band 0xFF) } }
      foreach ($wid in 177, 233, 231, 202, 169) { if ($null -eq $o.wear -and $am.ContainsKey($wid)) { $val = [int]$am[$wid].value; if ($val -ge 1 -and $val -le 100) { $o.wear = 100 - $val } } }
      foreach ($lid in 241, 246) { if (-not $o.writtenGB -and $am.ContainsKey($lid) -and $am[$lid].raw.value -gt 0) { $o.writtenGB = [int][math]::Round(([double]$am[$lid].raw.value * 512) / 1GB) } }
    }
    $nl = $j.nvme_smart_health_information_log
    if ($nl) {
      if ($null -ne $nl.percentage_used) { $o.wear = [int]$nl.percentage_used }
      if ($nl.data_units_written) { $o.writtenGB = [int][math]::Round(([double]$nl.data_units_written * 512000) / 1GB) }
    }
    return $o
  } catch { return $null }
}

$smartList = @()
foreach ($dsk in $disks) {
  $num = -1
  [void][int]::TryParse([string]$dsk.DeviceId, [ref]$num)
  $dName = $dsk.FriendlyName
  $dVia = [ordered]@{}; $dMiss = [ordered]@{}
  $cache = @{}
  function Get-Cached([string]$k, [scriptblock]$fn) {
    if (-not $cache.ContainsKey($k)) { $v = $null; try { $v = & $fn } catch {}; $cache[$k] = $v }
    return $cache[$k]
  }
  $nvF   = { Get-Cached 'nvme' { if ($num -ge 0) { Get-NvmeSmart $num } } }
  $rcF   = { Get-Cached 'rc'   { $dsk | Get-StorageReliabilityCounter } }
  $rc2F  = { Get-Cached 'rc2'  { if ($num -ge 0) { Get-PhysicalDisk | Where-Object { [string]$_.DeviceId -eq [string]$num } | Get-StorageReliabilityCounter } } }
  $ataF  = { Get-Cached 'ata'  { Get-AtaSmart $num $dName } }
  $sctlF = { Get-Cached 'sctl' { if ($num -ge 0) { Get-SmartctlData $num } } }

  $chains = [ordered]@{
    hours = @(
      @('nvme',     { $x = & $nvF; if ($x -and $x.hours -gt 0) { $x.hours } }),
      @('windows',  { $x = & $rcF; if ($x -and $x.PowerOnHours -gt 0) { $x.PowerOnHours } }),
      @('windows2', { $x = & $rc2F; if ($x -and $x.PowerOnHours -gt 0) { $x.PowerOnHours } }),
      @('wmi-ata',  { $x = & $ataF; if ($x) { $x.hours } }),
      @('smartctl', { $x = & $sctlF; if ($x) { $x.hours } }))
    wear = @(
      @('nvme',     { $x = & $nvF; if ($x -and ($x.hours -gt 0 -or $x.wear -gt 0)) { $x.wear } }),
      @('wmi-ata',  { $x = & $ataF; if ($x) { $x.wear } }),
      @('windows',  { $x = & $rcF; if ($x -and $x.Wear -gt 0) { $x.Wear } }),
      @('windows2', { $x = & $rc2F; if ($x -and $x.Wear -gt 0) { $x.Wear } }),
      @('smartctl', { $x = & $sctlF; if ($x) { $x.wear } }),
      @('nvme-raw', { $x = & $nvF; if ($x) { $x.wear } }))
    temp = @(
      @('nvme',     { $x = & $nvF; if ($x -and $x.tempC -gt 0) { $x.tempC } }),
      @('wmi-ata',  { $x = & $ataF; if ($x) { $x.tempC } }),
      @('windows',  { $x = & $rcF; if ($x -and $x.Temperature -gt 0) { $x.Temperature } }),
      @('windows2', { $x = & $rc2F; if ($x -and $x.Temperature -gt 0) { $x.Temperature } }),
      @('smartctl', { $x = & $sctlF; if ($x) { $x.tempC } }))
    written = @(
      @('nvme',     { $x = & $nvF; if ($x -and $x.writtenGB -gt 0) { $x.writtenGB } }),
      @('wmi-ata',  { $x = & $ataF; if ($x) { $x.writtenGB } }),
      @('smartctl', { $x = & $sctlF; if ($x) { $x.writtenGB } }))
  }
  $vals = @{}
  foreach ($f in $chains.Keys) {
    $failed = @(); $i = 0; $got = $null
    foreach ($m in $chains[$f]) {
      $v = $null
      try { $v = & $m[1] } catch { $v = $null }
      if ($null -ne $v -and "$v" -ne '') {
        # zero is a valid wear value only when the drive also answered other fields
        $got = $v
        if ($i -gt 0) { $dVia[$f] = $m[0] }
        break
      }
      $failed += $m[0]; $i++
    }
    if ($null -eq $got) { $dMiss[$f] = ($failed -join ',') }
    $vals[$f] = $got
  }
  $srcs = @()
  if (& $nvF) { $srcs += 'nvme' }
  if ((& $rcF) -or (& $rc2F)) { $srcs += 'windows' }
  foreach ($k in $dVia.Keys) { if ($srcs -notcontains $dVia[$k]) { $srcs += $dVia[$k] } }

  $smartList += [ordered]@{
    name         = $dName
    wear         = $vals['wear']
    powerOnHours = $vals['hours']
    temperature  = $vals['temp']
    writtenGB    = $vals['written']
    readErrors   = $(if (& $rcF) { (& $rcF).ReadErrorsTotal } else { $null })
    writeErrors  = $(if (& $rcF) { (& $rcF).WriteErrorsTotal } else { $null })
    source       = ($srcs -join '+')
    via          = $dVia
    missing      = $dMiss
  }
}

$r = [ordered]@{
  source    = 'laptop-check-ps1'
  version   = 3
  admin     = $isAdmin
  maker     = $maker; model = $model
  serial    = $serial; biosVersion = $biosV
  board     = $bb.Product
  os        = $osName; osBuild = $osBuild
  cpu       = $cpuName; cores = $cpuO.NumberOfCores; threads = $cpuO.NumberOfLogicalProcessors
  ramGB     = $ramGB
  ramSticks = @($ram | ForEach-Object { '{0}GB {1}MHz {2}' -f ([math]::Round($_.Capacity/1GB)), $_.Speed, $_.Manufacturer })
  gpus      = @($gpus)
  disks     = @($disks | ForEach-Object { [ordered]@{ name = $_.FriendlyName; type = [string]$_.MediaType; sizeGB = [math]::Round($_.Size/1GB); health = [string]$_.HealthStatus; serial = $_.SerialNumber } })
  smart     = @($smartList)
  batteryPercent = $bat.EstimatedChargeRemaining
  batteryHealthPercent = $batHealth
  batteryDesign = $des
  batteryFull = $full
  batteryCycles = $cycles
  via       = $script:via
  missing   = $script:missing
  date      = (Get-Date).ToString('s')
}

$json = $r | ConvertTo-Json -Depth 6 -Compress
Set-Clipboard -Value $json
$dir = [Environment]::GetFolderPath('Desktop')
if (-not $dir -or -not (Test-Path $dir)) { $dir = $env:USERPROFILE }
if (-not $dir -or -not (Test-Path $dir)) { $dir = $env:TEMP }
$path = Join-Path $dir 'laptop-check-result.txt'
$json | Out-File -FilePath $path -Encoding utf8

Write-Host ''
Write-Host "Model : $($r.maker) $($r.model)"
Write-Host "Serial: $($r.serial)"
Write-Host "OS    : $($r.os) (build $($r.osBuild))"
Write-Host "CPU   : $($r.cpu)"
Write-Host "RAM   : $($r.ramGB) GB"
Write-Host "GPU   : $($r.gpus -join ' | ')"
foreach ($d in $r.disks) { Write-Host "Disk  : $($d.name) $($d.sizeGB)GB $($d.type) health=$($d.health)" }
$allVia = [ordered]@{}; foreach ($k in $script:via.Keys) { $allVia[$k] = $script:via[$k] }
$allMiss = [ordered]@{}; foreach ($k in $script:missing.Keys) { $allMiss[$k] = $script:missing[$k] }
foreach ($s in $r.smart) {
  $w = if ($null -ne $s.wear) { "$($s.wear)%" } else { 'n/a' }
  $h = if ($null -ne $s.powerOnHours) { "$($s.powerOnHours)" } else { 'N/A' }
  $t = if ($null -ne $s.temperature) { "$($s.temperature)C" } else { 'n/a' }
  $wr = if ($null -ne $s.writtenGB) { "$($s.writtenGB) GB written" } else { '' }
  Write-Host "SMART : $($s.name) wear=$w hours=$h temp=$t $wr [$($s.source)]"
  foreach ($k in $s.via.Keys) { $allVia["disk-$k"] = $s.via[$k] }
  foreach ($k in $s.missing.Keys) { $allMiss["disk-$k"] = $s.missing[$k] }
}
if ($batHealth) { Write-Host "Battery: $batHealth % ($full of $des mWh)" }
elseif ($des) { Write-Host "Battery design: $des mWh (full charge not readable)" }
if ($cycles) { Write-Host "Cycles: $cycles" }
if ($allVia.Count) { Write-Host ('Via   : ' + (($allVia.Keys | ForEach-Object { "$_=$($allVia[$_])" }) -join '; ')) }
if ($allMiss.Count) { Write-Host ('Missing: ' + (($allMiss.Keys | ForEach-Object { "$_=$($allMiss[$_])" }) -join '; ')) }
Write-Host ''
Write-Host "Result copied to clipboard and saved as: $path"
Write-Host 'Go back to the page and paste it (Ctrl+V).'
