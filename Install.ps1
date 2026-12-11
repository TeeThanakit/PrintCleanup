#Requires -RunAsAdministrator
param(
    [string]$TargetFolder = "C:\Program Files\网店管家云端版\Temp",
    [string]$InstallDir   = "C:\ProgramData\PrintCleanup",
    [int]$DebounceSeconds = 3,
    [int]$SafetyNetMinutes = 30,
    [int]$MaxAgeDays = 2,
    [switch]$AllDays,
    [int]$MinAgeSecondsBeforeStandalone = 120
)

$ErrorActionPreference = "Stop"
$sourceDir = $PSScriptRoot

if (-not (Test-Path -LiteralPath $TargetFolder)) {
    Write-Warning "Target folder does not exist yet: $TargetFolder"
    Write-Warning "Installing anyway. The watcher checks every minute and starts as soon as the folder appears."
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $InstallDir "libs") | Out-Null

Copy-Item (Join-Path $sourceDir "Engine.ps1") $InstallDir -Force
Copy-Item (Join-Path $sourceDir "Watch-PrintTemp.ps1") $InstallDir -Force
Copy-Item (Join-Path $sourceDir "libs\*.dll") (Join-Path $InstallDir "libs") -Force

$taskName = "PrintTempCleanupWatcher"
$ps1 = Join-Path $InstallDir "Watch-PrintTemp.ps1"
$argList = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ps1`" " +
           "-TargetFolder `"$TargetFolder`" -InstallDir `"$InstallDir`" " +
           "-DebounceSeconds $DebounceSeconds -SafetyNetMinutes $SafetyNetMinutes " +
           "-MaxAgeDays $MaxAgeDays $(if ($AllDays) { '-AllDays' }) " +
           "-MinAgeSecondsBeforeStandalone $MinAgeSecondsBeforeStandalone"

$action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $argList
$trigger   = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -StartWhenAvailable -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 1) `
                -ExecutionTimeLimit ([TimeSpan]::Zero)

Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal `
    -Settings $settings -Description "Watches '$TargetFolder' and removes single-page PDFs that duplicate a page already present in a combined PDF." | Out-Null

Start-ScheduledTask -TaskName $taskName

Write-Host ""
Write-Host "Installed and started." -ForegroundColor Green
Write-Host "Watching: $TargetFolder"
Write-Host "Install dir: $InstallDir"
Write-Host "Log file: $(Join-Path $InstallDir 'cleanup.log')"
Write-Host "Removed duplicates go to: $(Join-Path $InstallDir 'Removed')"
Write-Host "Scheduled task: $taskName (runs as SYSTEM, starts at boot, restarts itself if it ever stops)"
