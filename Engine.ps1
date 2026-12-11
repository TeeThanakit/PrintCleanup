# Core cleanup engine for the print-temp duplicate problem.
# Combined PDFs (N pages) are kept; single-page PDFs whose content matches
# a page inside a combined PDF are duplicates and get moved to a quarantine folder.
# Everything is cached by (size, LastWriteTimeUtc) so unchanged files are never re-read.

$script:Resolver = $null

function Initialize-PdfPig {
    param([Parameter(Mandatory)][string]$LibDir)

    if (-not $script:Resolver) {
        $sb = {
            param($sender, $e)
            $name = ($e.Name -split ',')[0]
            $path = Join-Path $LibDir "$name.dll"
            if (Test-Path -LiteralPath $path) { return [System.Reflection.Assembly]::LoadFrom($path) }
            return $null
        }.GetNewClosure()
        $resolver = [ResolveEventHandler]$sb
        [AppDomain]::CurrentDomain.add_AssemblyResolve($resolver)
        $script:Resolver = $resolver
        Add-Type -Path (Join-Path $LibDir "UglyToad.PdfPig.dll")
    }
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
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $raw = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
            # A state file from an older version can lack some fields; add them so they can be set.
            foreach ($name in 'day', 'multis', 'singlesKeep') {
                if (-not ($raw.PSObject.Properties.Name -contains $name)) {
                    $value = if ($name -eq 'day') { $null } else { @{} }
                    $raw | Add-Member -NotePropertyName $name -NotePropertyValue $value
                }
            }
            return $raw
        } catch {
            Write-Warning "State file unreadable, starting fresh: $($_.Exception.Message)"
        }
    }
    return [pscustomobject]@{ day = $null; multis = @{}; singlesKeep = @{} }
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

function Invoke-PrintTempCleanup {
    param(
        [Parameter(Mandatory)][string]$TargetFolder,
        [Parameter(Mandatory)][string]$LibDir,
        [Parameter(Mandatory)][string]$QuarantineDir,
        [Parameter(Mandatory)][string]$StateFile,
        [Parameter(Mandatory)][string]$LogFile,
        [int]$MaxAgeDays = 2,
        [switch]$AllDays,
        [int]$MinAgeSecondsBeforeStandalone = 120
    )

    Initialize-PdfPig -LibDir $LibDir
    $state = Load-State -StateFile $StateFile
    if (-not ($state.multis -is [hashtable])) {
        $multis = @{}; $state.multis.PSObject.Properties | ForEach-Object { $multis[$_.Name] = $_.Value }
        $state.multis = $multis
    }
    if (-not ($state.singlesKeep -is [hashtable])) {
        $keep = @{}; $state.singlesKeep.PSObject.Properties | ForEach-Object { $keep[$_.Name] = $_.Value }
        $state.singlesKeep = $keep
    }

    if (-not $AllDays) {
        $today = (Get-Date).ToString('yyyy-MM-dd')
        if ($state.day -ne $today) {
            if ($state.day) {
                Write-CleanupLog -LogFile $LogFile -Message "New day ($today), wiping tracked-file state from $($state.day)."
            }
            $state.multis = @{}
            $state.singlesKeep = @{}
            $state.day = $today
        }
    }

    $cutoff = if ($AllDays) { (Get-Date).AddDays(-$MaxAgeDays) } else { (Get-Date).Date }
    $files = Get-ChildItem -LiteralPath $TargetFolder -Filter *.pdf -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $cutoff }

    $present = @{}
    foreach ($f in $files) { $present[$f.Name] = $true }

    # Prune state entries for files that no longer exist, so the state file and hash table stay small.
    foreach ($key in @($state.multis.Keys)) { if (-not $present.ContainsKey($key)) { $state.multis.Remove($key) } }
    foreach ($key in @($state.singlesKeep.Keys)) { if (-not $present.ContainsKey($key)) { $state.singlesKeep.Remove($key) } }

    # Build the hash lookup table from cached + freshly-parsed combined files.
    $hashLookup = @{}

    foreach ($f in $files) {
        $cached = $state.multis[$f.Name]
        $sig = "$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        $isCachedMulti = $cached -and $cached.sig -eq $sig
        if ($isCachedMulti) {
            foreach ($h in $cached.hashes) { if ($h) { $hashLookup[$h] = $f.Name } }
        }
    }

    # Discover NEW or CHANGED multi-page files first, so same-pass singles can match them.
    foreach ($f in $files) {
        $cachedSingle = $state.singlesKeep[$f.Name]
        $cachedMulti = $state.multis[$f.Name]
        $sig = "$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        $alreadyKnownSingle = $cachedSingle -and $cachedSingle.sig -eq $sig
        $alreadyKnownMulti = $cachedMulti -and $cachedMulti.sig -eq $sig
        if ($alreadyKnownSingle -or $alreadyKnownMulti) { continue }
        if (-not (Test-FileReady -Path $f.FullName)) { continue }

        try {
            $info = Read-PdfPages -Path $f.FullName
        } catch {
            Write-CleanupLog -LogFile $LogFile -Message "SKIP (unreadable): $($f.Name) - $($_.Exception.Message)"
            continue
        }

        if ($info.Count -gt 1) {
            $state.multis[$f.Name] = @{ sig = $sig; hashes = $info.Hashes }
            foreach ($h in $info.Hashes) { if ($h) { $hashLookup[$h] = $f.Name } }
        }
    }

    # Now resolve single-page files.
    $deleted = 0
    foreach ($f in $files) {
        if ($f.Name -in @($state.multis.Keys)) { continue }
        $cachedSingle = $state.singlesKeep[$f.Name]
        $sig = "$($f.Length)|$($f.LastWriteTimeUtc.Ticks)"
        if ($cachedSingle -and $cachedSingle.sig -eq $sig) { continue }
        if (-not (Test-FileReady -Path $f.FullName)) { continue }

        try {
            $info = Read-PdfPages -Path $f.FullName
        } catch {
            Write-CleanupLog -LogFile $LogFile -Message "SKIP (unreadable): $($f.Name) - $($_.Exception.Message)"
            continue
        }

        if ($info.Count -gt 1) {
            # Discovered to be multi-page after all (shouldn't normally hit this branch here).
            $state.multis[$f.Name] = @{ sig = $sig; hashes = $info.Hashes }
            foreach ($h in $info.Hashes) { if ($h) { $hashLookup[$h] = $f.Name } }
            continue
        }

        $hash = $info.Hashes[0]
        if (-not $hash) {
            Write-CleanupLog -LogFile $LogFile -Message "KEEP (no text, cannot compare): $($f.Name)"
            $state.singlesKeep[$f.Name] = @{ sig = $sig }
            continue
        }
        if ($hashLookup.ContainsKey($hash)) {
            try {
                $dest = Move-ToQuarantine -File $f -QuarantineDir $QuarantineDir
            } catch {
                Write-CleanupLog -LogFile $LogFile -Message "SKIP (move failed): $($f.Name) - $($_.Exception.Message)"
                continue
            }
            Write-CleanupLog -LogFile $LogFile -Message "REMOVED (duplicate of $($hashLookup[$hash])): $($f.Name) -> $dest"
            $deleted++
        } else {
            $ageSeconds = (New-TimeSpan -Start $f.LastWriteTime -End (Get-Date)).TotalSeconds
            if ($ageSeconds -ge $MinAgeSecondsBeforeStandalone) {
                $state.singlesKeep[$f.Name] = @{ sig = $sig }
            }
            # else: too young, its combined sibling may not exist yet - leave unresolved, retry next pass.
        }
    }

    Save-State -State $state -StateFile $StateFile
    return $deleted
}
