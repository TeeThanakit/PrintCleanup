# Print Temp Cleanup

Watches a folder where a printing tool saves duplicate PDFs (one combined
file plus one file per page) and automatically removes the single-page
duplicates, keeping only the combined file. A print job of n pages makes
n + 1 files; after cleanup, only the combined file is left.

Matching is done by comparing actual page text, not filenames or sizes, so
it only ever removes a single-page file when its content exactly matches a
page already inside a combined PDF. A genuine standalone single-page print
is left alone. A page with no text (for example, an image-only scan) can't be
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
.\Install.ps1
```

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
              -DebounceSeconds 3 -SafetyNetMinutes 30 -MinAgeSecondsBeforeStandalone 120
```

| Parameter | Default | Meaning |
|---|---|---|
| `-TargetFolder` | `C:\Program Files\网店管家云端版\Temp` | The folder to watch. |
| `-InstallDir` | `C:\ProgramData\PrintCleanup` | Where the scripts, log, state file and `Removed` folder go. |
| `-DebounceSeconds` | `3` | After files stop appearing, wait this long before cleaning up, so one print batch triggers one pass instead of one per file. It can't react on the very first file of a batch: the combined PDF is usually written last, so an instant reaction would run before it exists. 3 seconds is close to instant while still safely catching the whole batch. |
| `-SafetyNetMinutes` | `30` | If no file activity happens for this many minutes, run a pass anyway, as a fallback in case a filesystem event was missed. |
| `-AllDays` | off | By default only today's files are checked (keeps things fast and bounded). Pass this switch to instead check a rolling window of `-MaxAgeDays` days. |
| `-MaxAgeDays` | `2` | Only used when `-AllDays` is passed. |
| `-MinAgeSecondsBeforeStandalone` | `120` | A single-page file with no match yet isn't immediately assumed to be a standalone page, because its combined PDF might not be written yet. Once it is at least this old, the next pass marks it "keep, not a duplicate" and it is not checked again that day. See [Save order](#save-order). |

## How a cleanup is triggered

1. At boot (or when `Install.ps1` runs), Task Scheduler starts `Watch-PrintTemp.ps1`.
2. The watcher waits for a PDF to be created, changed or renamed in the target folder.
3. When one appears, it waits until no new PDF event has arrived for `-DebounceSeconds`.
4. It runs one cleanup pass (`Invoke-PrintTempCleanup` in `Engine.ps1`), then waits again.

A 20-page job is cleaned about 4 seconds after its last file is saved.

## Save order

The tool can only remove a single-page file after it has seen the combined PDF
that contains the same page. So the order in which the printing app saves the
files matters:

| Order | What the app does | Result |
|---|---|---|
| A | All files at once: single-page files, then the combined PDF | Works. |
| B | Combined PDF first, single-page files later (any gap) | Works. |
| C | Single-page files first, combined PDF later | Works if the gap is under `-MinAgeSecondsBeforeStandalone` (120 s). With a longer gap, it fails if any other PDF activity starts a pass during the gap: the single-page files are marked standalone and stay in the folder. |

We do not yet know which order the real app uses. Check it during the test
(see below). If it is order C with a long gap, re-install with a larger value,
for example:

```powershell
.\Install.ps1 -MinAgeSecondsBeforeStandalone 600
```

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
| `-Pages` | `5` | Pages in the fake job. |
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
| `-Order C -GapSeconds 150 -OtherFileDuringGap` | NOT OK with the default 120 s; OK after re-installing with `-MinAgeSecondsBeforeStandalone 600` |

The mock files (`mock_<time>_*.pdf`) are left in the test folder and in
`Removed`. Delete them when you are done, and run `.\Uninstall.ps1 -RemoveFiles`
if the test install is no longer needed.

### On the employee's computer

1. Copy the `PrintCleanup` folder to the PC.
2. Open PowerShell as Administrator, `cd` to the folder and run `.\Install.ps1`.
3. Ask the employee to work as normal: download from the ERP and print a job of
   **3 or more pages**. (A 1-page job is never cleaned, so it proves nothing.)
4. Open `C:\ProgramData\PrintCleanup\cleanup.log`. There should be one
   `REMOVED (duplicate of ...)` line per page.
5. Find the save order. This lists today's PDFs in the target folder and in
   `Removed`, oldest first (moving a file on the same drive keeps its times):

   ```powershell
   $dirs = 'C:\Program Files\网店管家云端版\Temp', "C:\ProgramData\PrintCleanup\Removed\$(Get-Date -Format yyyy-MM-dd)"
   Get-ChildItem -LiteralPath $dirs -Filter *.pdf -ErrorAction SilentlyContinue |
       Sort-Object CreationTime |
       Select-Object Name, @{n='Folder';e={$_.Directory.Name}}, CreationTime, LastWriteTime |
       Format-Table -AutoSize
   ```

6. List the files the tool marked as standalone today. Standalone decisions
   are not written to the log, so this is the only place to see them:

   ```powershell
   (Get-Content 'C:\ProgramData\PrintCleanup\state.json' -Raw | ConvertFrom-Json).singlesKeep.PSObject.Properties.Name
   ```

   If pages of a multi-page job are in this list, the app uses order C with a
   long gap. Re-install with a larger `-MinAgeSecondsBeforeStandalone`.
7. Test a slow case: download, wait 3 to 5 minutes, then print. Repeat steps 4 to 6.
8. If the log shows `KEEP` lines or nothing for a multi-page job, the real files
   do not match. Keep one combined PDF and one of its single-page files for
   investigation.

To undo everything, run `.\Uninstall.ps1`. Moved files stay in
`C:\ProgramData\PrintCleanup\Removed\<date>\`.

## How it stays light on CPU

- Event-driven: idle, it blocks on the OS file-change notification, using
  ~0 CPU, rather than polling the folder on a timer.
- A whole print batch is debounced into a single pass.
- Every file's result is cached by (size, last-modified time). A combined
  PDF's pages are only read and hashed once; a confirmed standalone
  single-page file is never re-opened again.
- By default only today's files are in scope, so the folder listing and
  cache stay small no matter how long the machine has been running.
- The tracking state (`state.json`) is tagged with the date it was built.
  The moment the date rolls over, it's wiped and rebuilt from scratch for
  the new day, so it never accumulates stale entries across days.

## Logs and troubleshooting

- Log file: `C:\ProgramData\PrintCleanup\cleanup.log`. It records `REMOVED`,
  `KEEP (no text ...)` and `SKIP` lines, but not standalone decisions (see step 6 above).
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
- **1-page jobs are never cleaned.** Both copies have 1 page, and the tool only
  treats PDFs with more than 1 page as combined files.
- **Save order C with a long gap** can leave duplicates. See [Save order](#save-order).
- **Reprints keep both combined PDFs.** If staff print the same document twice,
  the second set of single-page files is removed, but a combined PDF is never removed.
- **A damaged PDF fills the log.** Each pass writes 2 `SKIP (unreadable)` lines
  for it, for as long as it stays in the folder.
