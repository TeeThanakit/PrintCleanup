# Print Temp Cleanup

Watches a folder where a printing tool saves duplicate PDFs (one combined
file plus one file per bill) and automatically removes the per-bill
duplicates, keeping only the combined file. A bill can have any number of
pages. A print job of n bills makes n + 1 files; after cleanup, only the
combined file is left.

Matching is done by comparing actual page text, not filenames or sizes. A PDF
is removed only when **all** its pages are inside another PDF that has **more
pages**. Any other PDF is left alone. A page with no text (for example, an image-only scan) can't be
compared, so it is always kept. Removed files are moved to
`C:\ProgramData\PrintCleanup\Removed\<date>\`, never deleted permanently.
To get a file back, copy it from there.

## Files

| File | Purpose |
|---|---|
| `Install.ps1` | Run once, as Administrator, on each PC. Sets everything up. |
| `Uninstall.ps1` | Removes the scheduled task. |
| `Engine.ps1` | The matching/deletion logic. |
| `Watch-PrintTemp.ps1` | The background watcher that calls the engine. |
| `Mock-PrintJob.ps1` | Test only. Writes a fake print job into a watched folder and reports whether it was cleaned up. Not copied by `Install.ps1`. |
| `libs\*.dll` | Bundled PDF-reading library ([PdfPig](https://github.com/UglyToad/PdfPig), Apache-2.0) and its dependencies. Just files, nothing to install. |

## Install (one-time, per PC)

Copy this whole `PrintCleanup` folder to the machine, open PowerShell **as
Administrator**, then:

```powershell
cd path\to\PrintCleanup
Set-ExecutionPolicy -Scope Process Bypass -Force
Get-ChildItem -Recurse -File | Unblock-File
.\Install.ps1
```

- `Set-ExecutionPolicy` allows the scripts to run, in this PowerShell window only.
- `Unblock-File` removes the Windows block on downloaded files. Without it, the PDF
  library may not load and nothing is cleaned up.

If an older version is already installed, run `.\Uninstall.ps1` before `.\Install.ps1`.

This copies the files to `C:\ProgramData\PrintCleanup` and registers a
Scheduled Task (`PrintTempCleanupWatcher`) that:

- starts the watcher at every boot, running as SYSTEM (no one needs to log in)
- restarts it if it fails, up to 5 times, 1 minute apart
- keeps running silently from then on, with nothing for staff to open or run

You only re-run `Install.ps1` if you want to change a setting below, and
`Uninstall.ps1` if you want to remove it.

### Options

```powershell
.\Install.ps1 -TargetFolder "C:\Program Files\网店管家云端版\Temp" `
              -DebounceSeconds 3 -SafetyNetMinutes 30
```

| Parameter | Default | Meaning |
|---|---|---|
| `-TargetFolder` | `C:\Program Files\网店管家云端版\Temp` | The folder to watch. |
| `-InstallDir` | `C:\ProgramData\PrintCleanup` | Where the scripts, log, state file and `Removed` folder go. |
| `-DebounceSeconds` | `3` | After files stop appearing, wait this long before cleaning up, so one print batch triggers one pass instead of one per file. It can't react on the very first file of a batch: the combined PDF is usually written last, so an instant reaction would run before it exists. 3 seconds is close to instant while still safely catching the whole batch. |
| `-SafetyNetMinutes` | `30` | If no file activity happens for this many minutes, run a pass anyway, as a fallback in case a filesystem event was missed. |
| `-AllDays` | off | By default only today's files are checked (keeps things fast and bounded). Pass this switch to instead check a rolling window of `-MaxAgeDays` days. |
| `-MaxAgeDays` | `2` | Only used when `-AllDays` is passed. |

## How a cleanup is triggered

1. At boot (or when `Install.ps1` runs), Task Scheduler starts `Watch-PrintTemp.ps1`.
2. The watcher waits for a PDF to be created, changed or renamed in the target folder.
3. When one appears, it waits until no new PDF event has arrived for `-DebounceSeconds`.
4. It runs one cleanup pass (`Invoke-PrintTempCleanup` in `Engine.ps1`), then waits again.

A 20-page job is cleaned about 4 seconds after its last file is saved.

## Save order

The order in which the printing app saves the files does not matter, as long
as they are saved on the same day. Each pass compares all of today's files again,
using saved results, so a combined PDF that arrives late still matches.

| Order | What the app does |
|---|---|
| A | Bill files, then the combined PDF at once (seen in the real app) |
| B | Combined PDF first, bill files later |
| C | Bill files first, combined PDF later |

## Testing

### Mock test (any PC)

Install the watcher on a test folder, then run the mock script from this folder:

```powershell
.\Install.ps1 -TargetFolder 'C:\PrintCleanupTest'
.\Mock-PrintJob.ps1 -Order A
.\Mock-PrintJob.ps1 -Order C -GapSeconds 150 -OtherFileDuringGap
.\Mock-PrintJob.ps1 -Order A -SlowWriteSeconds 10
```

`-Order` is `A`, `B` or `C` as in [Save order](#save-order). Other options:

| Option | Default | Meaning |
|---|---|---|
| `-BillPages` | `1,2,1,3,1` | Number of pages in each bill. Needs at least 2 bills. |
| `-GapSeconds` | `0` | Wait between the two groups of files (orders B and C). |
| `-OtherFileDuringGap` | off | Writes an unrelated PDF 10 s before the end of the gap, like another print job. |
| `-SlowWriteSeconds` | `0` | Writes the combined PDF slowly over this many seconds, like a slow download. |
| `-CheckAfterSeconds` | `10` | Wait after the last file before checking the result. |
| `-TargetFolder` | `C:\PrintCleanupTest` | Must match the watcher's `-TargetFolder`. |
| `-InstallDir` | `C:\ProgramData\PrintCleanup` | Must match the watcher's `-InstallDir`. |

The script prints where each file ended up and the log lines for the job, then
`RESULT: OK` or `RESULT: NOT OK`. Expected results:

| Command | Expected |
|---|---|
| `-Order A` | OK |
| `-Order B -GapSeconds 20` | OK |
| `-Order C -GapSeconds 20` | OK |
| `-Order A -SlowWriteSeconds 10` | OK |
| `-Order C -GapSeconds 150 -OtherFileDuringGap` | OK |

The mock files (`mock_<time>_*.pdf`) are left in the test folder and in
`Removed`. Delete them when you are done, and run `.\Uninstall.ps1 -RemoveFiles`
if the test install is no longer needed.

### On the employee's computer

1. Copy the `PrintCleanup` folder to the PC.
2. Follow the [Install](#install-one-time-per-pc) steps.
3. Ask the employee to work as normal: download from the ERP and print a job of
   **3 or more bills**. (A job with 1 bill is never cleaned, so it proves nothing.)
4. Open `C:\ProgramData\PrintCleanup\cleanup.log`. There should be one
   `REMOVED (duplicate of ...)` line per bill.
5. Find the save order. This lists today's PDFs in the target folder and in
   `Removed`, oldest first (moving a file on the same drive keeps its times):

   ```powershell
   $dirs = 'C:\Program Files\网店管家云端版\Temp', "C:\ProgramData\PrintCleanup\Removed\$(Get-Date -Format yyyy-MM-dd)"
   Get-ChildItem -LiteralPath $dirs -Filter *.pdf -ErrorAction SilentlyContinue |
       Sort-Object CreationTime |
       Select-Object Name, @{n='Folder';e={$_.Directory.Name}}, CreationTime, LastWriteTime |
       Format-Table -AutoSize
   ```

6. If the log shows `KEEP` lines or nothing for a job with several bills, the real
   files do not match. Keep one combined PDF and one of its bill files for
   investigation.

To undo everything, run `.\Uninstall.ps1`. Moved files stay in
`C:\ProgramData\PrintCleanup\Removed\<date>\`.

## How it stays light on CPU

- Event-driven: idle, it blocks on the OS file-change notification, using
  ~0 CPU, rather than polling the folder on a timer.
- A whole print batch is debounced into a single pass.
- Every file's result is cached by (size, last-modified time). A
  PDF's pages are only read and hashed once; later passes compare the saved
  hashes without opening the file again.
- By default only today's files are in scope, so the folder listing and
  cache stay small no matter how long the machine has been running.
- The tracking state (`state.json`) is tagged with the date it was built.
  The moment the date rolls over, it's wiped and rebuilt from scratch for
  the new day, so it never accumulates stale entries across days.

## Logs and troubleshooting

- Log file: `C:\ProgramData\PrintCleanup\cleanup.log`. It records `REMOVED`,
  `KEEP (page with no text ...)` and `SKIP` lines.
- Removed duplicates: `C:\ProgramData\PrintCleanup\Removed\` (not cleared automatically)
- If the target folder doesn't exist, the watcher checks again every minute.
- State/cache file: `C:\ProgramData\PrintCleanup\state.json`
- Check the scheduled task: `Get-ScheduledTask -TaskName PrintTempCleanupWatcher`
- Start it manually if needed: `Start-ScheduledTask -TaskName PrintTempCleanupWatcher`
- `ProgramData` is a hidden folder. Type the path in the File Explorer address bar to open it.

## Uninstall

```powershell
.\Uninstall.ps1            # stops and removes the scheduled task
.\Uninstall.ps1 -RemoveFiles # also deletes C:\ProgramData\PrintCleanup (log and Removed folder included)
```

## Known limitations

- **Text must match exactly.** If the printing software ever puts different
  text on each copy (for example, a timestamp), duplicates stop matching and
  are not cleaned up. This fails safe (nothing is wrongly removed), but
  duplicates would start to build up again. Check the log first if that happens.
- **Jobs with 1 bill are never cleaned.** Both files have the same number of
  pages, so neither one is the larger combined file.
- **Reprints can keep both combined PDFs.** If staff print the same job twice, both
  combined PDFs have the same number of pages and are kept. If a later job contains
  all pages of an earlier job and more, the earlier combined PDF is removed.
- **A damaged PDF fills the log.** Each pass writes 1 `SKIP (unreadable)` line
  for it, for as long as it stays in the folder.
