# Laptop Check - collects hardware specs, copies a JSON result to the clipboard
$ErrorActionPreference = 'SilentlyContinue'
$cs  = Get-CimInstance Win32_ComputerSystem
$bios= Get-CimInstance Win32_BIOS
$bb  = Get-CimInstance Win32_BaseBoard
$os  = Get-CimInstance Win32_OperatingSystem
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$ram = Get-CimInstance Win32_PhysicalMemory
$gpu = Get-CimInstance Win32_VideoController
$disks = Get-PhysicalDisk
$bat = Get-CimInstance Win32_Battery
$full = (Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity).FullChargedCapacity
$des  = (Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData).DesignedCapacity
$batHealth = $null
if ($full -and $des) { $batHealth = [math]::Round(100 * ($full | Select-Object -First 1) / ($des | Select-Object -First 1)) }
$r = [ordered]@{
  source = 'laptop-check-ps1'
  maker = $cs.Manufacturer; model = $cs.Model
  serial = $bios.SerialNumber; biosVersion = $bios.SMBIOSBIOSVersion
  board = $bb.Product
  os = $os.Caption; osBuild = $os.BuildNumber
  cpu = $cpu.Name.Trim(); cores = $cpu.NumberOfCores; threads = $cpu.NumberOfLogicalProcessors
  ramGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
  ramSticks = @($ram | ForEach-Object { '{0}GB {1}MHz {2}' -f ([math]::Round($_.Capacity/1GB)), $_.Speed, $_.Manufacturer })
  gpus = @($gpu | ForEach-Object { $_.Name })
  disks = @($disks | ForEach-Object { [ordered]@{ name = $_.FriendlyName; type = [string]$_.MediaType; sizeGB = [math]::Round($_.Size/1GB); health = [string]$_.HealthStatus; serial = $_.SerialNumber } })
  smart = @($disks | ForEach-Object { $rc = $_ | Get-StorageReliabilityCounter; if ($rc) { [ordered]@{ name = $_.FriendlyName; wear = $rc.Wear; powerOnHours = $rc.PowerOnHours; temperature = $rc.Temperature; readErrors = $rc.ReadErrorsTotal; writeErrors = $rc.WriteErrorsTotal } } })
  batteryPercent = $bat.EstimatedChargeRemaining
  batteryHealthPercent = $batHealth
  date = (Get-Date).ToString('s')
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
foreach ($s in $r.smart) { Write-Host "SMART : $($s.name) wear=$($s.wear)% hours=$($s.powerOnHours) temp=$($s.temperature)C" }
if ($batHealth) { Write-Host "Battery health: $batHealth %" }
Write-Host ''
Write-Host "Result copied to clipboard and saved as: $path"
Write-Host 'Go back to the page and paste it (Ctrl+V).'
