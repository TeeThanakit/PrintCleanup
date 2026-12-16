<#
.SYNOPSIS
Writes a fake print job (1 combined PDF + 1 PDF per bill) into a folder the watcher is
watching, then reports whether the per-bill files were cleaned up.

.EXAMPLE
.\Mock-PrintJob.ps1 -Order A
.\Mock-PrintJob.ps1 -Order C -GapSeconds 150 -OtherFileDuringGap
.\Mock-PrintJob.ps1 -Order A -SlowWriteSeconds 10
#>
param(
    [string]$TargetFolder = 'C:\PrintCleanupTest',
    [string]$InstallDir   = 'C:\ProgramData\PrintCleanup',
    # A: bills then combined, no gap. B: combined, gap, bills. C: bills, gap, combined.
    [ValidateSet('A', 'B', 'C')][string]$Order = 'A',
    # Number of pages in each bill.
    [ValidateRange(1, 50)][int[]]$BillPages = @(1, 2, 1, 3, 1),
    [int]$GapSeconds = 0,
    # Writes an unrelated PDF near the end of the gap, like another staff member printing.
    [switch]$OtherFileDuringGap,
    # Writes the combined PDF slowly over this many seconds, like a slow download.
    [int]$SlowWriteSeconds = 0,
    [int]$CheckAfterSeconds = 10
)

$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot 'libs'
. (Join-Path $PSScriptRoot 'Engine.ps1')
Initialize-PdfPig -LibDir $libDir
Add-Type -Path (Join-Path $libDir 'UglyToad.PdfPig.Core.dll')
Add-Type -Path (Join-Path $libDir 'UglyToad.PdfPig.Fonts.dll')

if ($Order -eq 'A' -and $GapSeconds -gt 0) { Write-Warning "Order A has no gap. -GapSeconds is ignored." }
New-Item -ItemType Directory -Force -Path $TargetFolder | Out-Null

$jobId = Get-Date -Format 'HHmmss'
$bills = @(for ($i = 1; $i -le $BillPages.Count; $i++) {
    $count = $BillPages[$i - 1]
    [pscustomobject]@{
        Name  = "mock_${jobId}_bill$i.pdf"
        Texts = @(1..$count | ForEach-Object { "Mock job $jobId bill $i page $_ of $count" })
    }
})
if ($bills.Count -lt 2) { throw "-BillPages needs at least 2 bills. With 1 bill, both files have the same pages and are kept." }
$pageTexts = @($bills | ForEach-Object { $_.Texts })
$combinedName = "mock_${jobId}_combined.pdf"

function Say([string]$Message) { Write-Host ("{0:HH:mm:ss}  {1}" -f (Get-Date), $Message) }

function New-PdfBytes([string[]]$Texts) {
    $b = New-Object UglyToad.PdfPig.Writer.PdfDocumentBuilder
    $font = $b.AddStandard14Font([UglyToad.PdfPig.Fonts.Standard14Fonts.Standard14Font]::Helvetica)
    foreach ($t in $Texts) {
        $p = $b.AddPage([UglyToad.PdfPig.Content.PageSize]::A4, $true)
        [void]$p.AddText($t, 12, (New-Object UglyToad.PdfPig.Core.PdfPoint 50, 700), $font)
    }
    , $b.Build()
}

function Write-MockPdf([string]$Name, [string[]]$Texts, [int]$OverSeconds = 0) {
    $bytes = New-PdfBytes $Texts
    $path = Join-Path $TargetFolder $Name
    if ($OverSeconds -le 0) {
        [IO.File]::WriteAllBytes($path, $bytes)
    } else {
        $fs = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
        try {
            $size = [Math]::Max(1, [Math]::Ceiling($bytes.Length / ($OverSeconds * 4)))
            for ($o = 0; $o -lt $bytes.Length; $o += $size) {
                $fs.Write($bytes, $o, [Math]::Min($size, $bytes.Length - $o))
                $fs.Flush()
                Start-Sleep -Milliseconds 250
            }
        } finally { $fs.Close() }
    }
    Say "wrote $Name"
}

function Write-Bills {
    foreach ($bill in $bills) {
        Write-MockPdf $bill.Name $bill.Texts
        Start-Sleep -Milliseconds 100
    }
}

function Wait-Gap {
    if ($GapSeconds -le 0) { return }
    Say "waiting $GapSeconds s (gap)"
    if ($OtherFileDuringGap) {
        $before = [Math]::Max(0, $GapSeconds - 10)
        Start-Sleep -Seconds $before
        Write-MockPdf "mock_${jobId}_other.pdf" @("Unrelated print $jobId")
        Start-Sleep -Seconds ($GapSeconds - $before)
    } else {
        Start-Sleep -Seconds $GapSeconds
    }
}

Say "Mock job $jobId, order $Order, $($bills.Count) bills, $($pageTexts.Count) pages, target $TargetFolder"
switch ($Order) {
    'A' { Write-Bills; Write-MockPdf $combinedName $pageTexts $SlowWriteSeconds }
    'B' { Write-MockPdf $combinedName $pageTexts $SlowWriteSeconds; Wait-Gap; Write-Bills }
    'C' { Write-Bills; Wait-Gap; Write-MockPdf $combinedName $pageTexts $SlowWriteSeconds }
}

Say "waiting $CheckAfterSeconds s for the watcher"
Start-Sleep -Seconds $CheckAfterSeconds

$removedDir = Join-Path $InstallDir ('Removed\' + (Get-Date -Format 'yyyy-MM-dd'))
$removedFiles = @(Get-ChildItem -LiteralPath $removedDir -Filter "mock_${jobId}_*.pdf" -File -ErrorAction SilentlyContinue)

function Get-FilePlace([string]$Name) {
    $base = [IO.Path]::GetFileNameWithoutExtension($Name)
    $inRemoved = $removedFiles | Where-Object { $_.Name -eq $Name -or $_.Name -match ('^' + [regex]::Escape($base) + '_\d{6}\.pdf$') }
    if ($inRemoved) { 'Removed' }
    elseif (Test-Path -LiteralPath (Join-Path $TargetFolder $Name)) { 'Target folder' }
    else { 'missing' }
}

$rows = @([pscustomobject]@{ File = $combinedName; Where = (Get-FilePlace $combinedName); Expected = 'Target folder' })
$rows += $bills | ForEach-Object { [pscustomobject]@{ File = $_.Name; Where = (Get-FilePlace $_.Name); Expected = 'Removed' } }
$rows | Format-Table -AutoSize | Out-String | Write-Host

$logFile = Join-Path $InstallDir 'cleanup.log'
if (Test-Path -LiteralPath $logFile) {
    Write-Host "Log lines for this job:"
    Select-String -LiteralPath $logFile -Pattern "mock_$jobId" -SimpleMatch | ForEach-Object { Write-Host "  $($_.Line)" }
} else {
    Write-Warning "No log at $logFile. Is the watcher installed with -InstallDir $InstallDir?"
}

$notCleaned = @($rows | Where-Object { $_.Where -ne $_.Expected })
if ($notCleaned.Count -eq 0) {
    Write-Host "RESULT: OK. Combined PDF kept, all $($bills.Count) bill files cleaned." -ForegroundColor Green
    exit 0
}
Write-Host "RESULT: NOT OK. $($notCleaned.Count) file(s) not where expected." -ForegroundColor Red
exit 1
