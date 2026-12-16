# Core cleanup engine for the print-temp duplicate problem.
# A PDF is a duplicate when all its pages are inside another PDF that has more pages.
# Duplicates get moved to a quarantine folder.
# Everything is cached by (size, LastWriteTimeUtc) so unchanged files are never re-read.

function Initialize-PdfPig {
    param([Parameter(Mandatory)][string]$LibDir)

    if ('PrintCleanup.LibResolver' -as [type]) { return }

    # Must be compiled code: a script block here calls itself without end when PowerShell
    # looks up an error message, which crashes the process.
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Reflection;
namespace PrintCleanup {
    public static class LibResolver {
        static string dir;
        public static void Register(string libDir) {
            dir = libDir;
            AppDomain.CurrentDomain.AssemblyResolve += Resolve;
        }
        static Assembly Resolve(object sender, ResolveEventArgs e) {
            string path = Path.Combine(dir, new AssemblyName(e.Name).Name + ".dll");
            return File.Exists(path) ? Assembly.LoadFrom(path) : null;
        }
    }
}
'@
    [PrintCleanup.LibResolver]::Register($LibDir)
    Add-Type -Path (Join-Path $LibDir "UglyToad.PdfPig.dll")
}

function Get-NormalizedPageHash {
    param([string]$Text)
    if (-not $Text) { $Text = '' }
    $norm = [System.Text.RegularExpressions.Regex]::Replace($Text, '\s+', ' ').Trim()
    # Image-only pages have no text and would all share one hash, so they must never match.
    if (-not $norm) { return $null }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($norm)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash($bytes)
        return [System.BitConverter]::ToString($hashBytes) -replace '-', ''
    } finally {
        $sha.Dispose()
    }
}

function Read-PdfPages {
    # Returns @{ Count = N; Hashes = @(hash per page) }. Throws if the file is locked/unreadable.
    param([string]$Path)
    $doc = [UglyToad.PdfPig.PdfDocument]::Open($Path)
    try {
        $hashes = New-Object System.Collections.Generic.List[string]
        foreach ($p in $doc.GetPages()) {
            $hashes.Add((Get-NormalizedPageHash -Text $p.Text))
        }
        return @{ Count = $doc.NumberOfPages; Hashes = $hashes }
    } finally {
        $doc.Dispose()
    }
}

function Load-State {
    param([string]$StateFile)
    $state = [pscustomobject]@{ day = $null; files = @{} }
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $raw = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
            # A state file from an older version has no "files" field, so its content is ignored.
            if ($raw.files) {
                $raw.files.PSObject.Properties | ForEach-Object { $state.files[$_.Name] = $_.Value }
                $state.day = $raw.day
            }
        } catch {
            Write-Warning "State file unreadable, starting fresh: $($_.Exception.Message)"
        }
    }
    return $state
}

function Save-State {
    param($State, [string]$StateFile)
    $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

function Write-CleanupLog {
    param([string]$LogFile, [string]$Message)
    $line = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $Message
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

function Test-FileReady {
    # True if the file is not being written to right now.
    param([string]$Path)
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'Read')
        $fs.Close()
        return $true
    } catch {
        return $false
    }
}

function Move-ToQuarantine {
    param([System.IO.FileInfo]$File, [string]$QuarantineDir)
    $dayDir = Join-Path $QuarantineDir (Get-Date).ToString('yyyy-MM-dd')
    New-Item -ItemType Directory -Force -Path $dayDir | Out-Null
    $dest = Join-Path $dayDir $File.Name
    if (Test-Path -LiteralPath $dest) {
        $dest = Join-Path $dayDir ("{0}_{1:HHmmss}{2}" -f $File.BaseName, (Get-Date), $File.Extension)
    }
    Move-Item -LiteralPath $File.FullName -Destination $dest
    return $dest
}

function Find-Container {
    # Returns the name of the largest PDF that has more pages and contains every page of $Name.
    param([string]$Name, [hashtable]$Hashes)
    $pages = $Hashes[$Name]
    # A page without text cannot be compared, so the file must be kept.
    if (@($pages | Where-Object { -not $_ }).Count -gt 0) { return $null }
    $best = $null
    foreach ($other in $Hashes.Keys) {
        $otherPages = $Hashes[$other]
        if ($otherPages.Count -le $pages.Count) { continue }
        if ($best -and $otherPages.Count -le $Hashes[$best].Count) { continue }
        if (@($pages | Where-Object { $otherPages -notcontains $_ }).Count -eq 0) { $best = $other }
    }
    return $best
}

function Invoke-PrintTempCleanup {
    param(
        [Parameter(Mandatory)][string]$TargetFolder,
        [Parameter(Mandatory)][string]$LibDir,
        [Parameter(Mandatory)][string]$QuarantineDir,
        [Parameter(Mandatory)][string]$StateFile,
        [Parameter(Mandatory)][string]$LogFile,
        [int]$MaxAgeDays = 2,
        [switch]$AllDays
    )

    Initialize-PdfPig -LibDir $LibDir
    $state = Load-State -StateFile $StateFile
    if (-not $AllDays) {
        $today = (Get-Date).ToString('yyyy-MM-dd')
        if ($state.day -ne $today) {
            if ($state.day) {
                Write-CleanupLog -LogFile $LogFile -Message "New day ($today), wiping tracked-file state from $($state.day)."
            }
            $state.files = @{}
            $state.day = $today
        }
    }

    $cutoff = if ($AllDays) { (Get-Date).AddDays(-$MaxAgeDays) } else { (Get-Date).Date }
    $files = Get-ChildItem -LiteralPath $TargetFolder -Filter *.pdf -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $cutoff }

    $present = @{}
    foreach ($f in $files) { $present[$f.Name] = $true }

    # Prune state entries for files that no longer exist, so the state file and hash table stay small.
    foreach ($key in @($state.files.Keys)) { if (-not $present.ContainsKey($key)) { $state.files.Remove($key) } }

    $hashes = @{}
    foreach ($f in $files) {
        $sig = "$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        $cached = $state.files[$f.Name]
        if (-not $cached -or $cached.sig -ne $sig) {
            if (-not (Test-FileReady -Path $f.FullName)) { continue }
            try {
                $info = Read-PdfPages -Path $f.FullName
            } catch {
                Write-CleanupLog -LogFile $LogFile -Message "SKIP (unreadable): $($f.Name) - $($_.Exception.Message)"
                continue
            }
            $cached = @{ sig = $sig; hashes = @($info.Hashes) }
            $state.files[$f.Name] = $cached
            if (@($cached.hashes | Where-Object { -not $_ }).Count -gt 0) {
                Write-CleanupLog -LogFile $LogFile -Message "KEEP (page with no text, cannot compare): $($f.Name)"
            }
        }
        $hashes[$f.Name] = @($cached.hashes)
    }

    $deleted = 0
    foreach ($f in $files) {
        if (-not $hashes.ContainsKey($f.Name)) { continue }
        $container = Find-Container -Name $f.Name -Hashes $hashes
        if (-not $container) { continue }
        if (-not (Test-FileReady -Path $f.FullName)) { continue }
        try {
            $dest = Move-ToQuarantine -File $f -QuarantineDir $QuarantineDir
        } catch {
            Write-CleanupLog -LogFile $LogFile -Message "SKIP (move failed): $($f.Name) - $($_.Exception.Message)"
            continue
        }
        Write-CleanupLog -LogFile $LogFile -Message "REMOVED (duplicate of $container): $($f.Name) -> $dest"
        $deleted++
    }

    Save-State -State $state -StateFile $StateFile
    return $deleted
}
