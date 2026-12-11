param(
    [string]$TargetFolder = "C:\Program Files\网店管家云端版\Temp",
    [string]$InstallDir   = "C:\ProgramData\PrintCleanup",
    [int]$DebounceSeconds = 3,
    [int]$SafetyNetMinutes = 30,
    [int]$MaxAgeDays = 2,
    [switch]$AllDays,
    [int]$MinAgeSecondsBeforeStandalone = 120
)

$libDir    = Join-Path $InstallDir "libs"
$stateFile = Join-Path $InstallDir "state.json"
$logFile   = Join-Path $InstallDir "cleanup.log"
$quarantineDir = Join-Path $InstallDir "Removed"
. (Join-Path $InstallDir "Engine.ps1")

if (-not (Test-Path -LiteralPath $TargetFolder)) {
    Write-CleanupLog -LogFile $logFile -Message "Target folder not found, waiting for it to appear: $TargetFolder"
    while (-not (Test-Path -LiteralPath $TargetFolder)) { Start-Sleep -Seconds 60 }
}

Write-CleanupLog -LogFile $logFile -Message "Watcher started. Target: $TargetFolder"

$watcher = New-Object System.IO.FileSystemWatcher
$watcher.Path = $TargetFolder
$watcher.Filter = "*.pdf"
$watcher.IncludeSubdirectories = $false
$watcher.NotifyFilter = [System.IO.NotifyFilters]'FileName, LastWrite, Size'

# No -Action blocks: those run with their own scope and are unreliable for sharing state
# back into this loop. Instead, events are queued and drained here with Wait-Event, which
# is the standard, dependable way to debounce a FileSystemWatcher in PowerShell.
$subs = @()
$subs += Register-ObjectEvent -InputObject $watcher -EventName Created -SourceIdentifier "PCU_Created"
$subs += Register-ObjectEvent -InputObject $watcher -EventName Changed -SourceIdentifier "PCU_Changed"
$subs += Register-ObjectEvent -InputObject $watcher -EventName Renamed -SourceIdentifier "PCU_Renamed"
$watcher.EnableRaisingEvents = $true

try {
    while ($true) {
        # Idle: block here doing ~0 CPU until a file changes, or until the safety-net
        # interval elapses (a periodic health-check in case an event was ever missed).
        $gotEvent = Wait-Event -Timeout ($SafetyNetMinutes * 60)
        if ($gotEvent) {
            Get-Event | Remove-Event
            # A batch just started landing. Keep draining until the folder goes quiet
            # for $DebounceSeconds, so one print job (N files) triggers one pass, not N.
            do {
                $more = Wait-Event -Timeout $DebounceSeconds
                if ($more) { Get-Event | Remove-Event }
            } while ($more)
        }

        try {
            $n = Invoke-PrintTempCleanup -TargetFolder $TargetFolder -LibDir $libDir -QuarantineDir $quarantineDir -StateFile $stateFile `
                -LogFile $logFile -MaxAgeDays $MaxAgeDays -AllDays:$AllDays `
                -MinAgeSecondsBeforeStandalone $MinAgeSecondsBeforeStandalone
            if ($n -gt 0) { Write-CleanupLog -LogFile $logFile -Message "Pass complete, removed $n duplicate(s)." }
        } catch {
            Write-CleanupLog -LogFile $logFile -Message "ERROR during cleanup pass: $($_.Exception.Message)"
        }
    }
} finally {
    $subs | Unregister-Event -ErrorAction SilentlyContinue
    $watcher.Dispose()
}
