#Requires -RunAsAdministrator
param(
    [string]$InstallDir = "C:\ProgramData\PrintCleanup",
    [switch]$RemoveFiles
)

$taskName = "PrintTempCleanupWatcher"
Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "Scheduled task '$taskName' removed."

Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like "*Watch-PrintTemp.ps1*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

if ($RemoveFiles) {
    Remove-Item -Recurse -Force $InstallDir -ErrorAction SilentlyContinue
    Write-Host "Removed $InstallDir"
} else {
    Write-Host "Left $InstallDir in place (log and state file kept). Pass -RemoveFiles to delete it too."
}
