# FixDrivesProg

FixDrivesProg is a Windows PowerShell command-line app for finding and attempting to repair filesystem corruption on a drive without forcing a dismount. It was built for the live `F:` drive workflow where the drive must stay mounted and the user needs real-time progress plus a final report of what Windows found or fixed.

The app wraps native Windows tooling instead of reimplementing filesystem repair logic. It streams `chkdsk` output, refuses unsafe prompts, writes a timestamped text log, and writes a JSON report for later inspection.

## Features

- Streams native `chkdsk` progress from start to finish.
- Runs a no-dismount read-only scan first on FAT/FAT32/exFAT volumes so corruption can be identified even when repair is blocked by open handles.
- Uses NTFS online scan mode (`/scan /perf`) for NTFS volumes.
- Attempts the fastest safe no-dismount repair command for FAT/FAT32/exFAT (`/f`, without `/x`).
- Automatically answers `N` to dismount or offline scheduling prompts.
- Optionally stops and restarts restartable processes that are running from, or directly referencing scripts on, the target drive.
- Saves a text log and JSON summary under `%TEMP%\FixDrivesProgReports` by default.

## Safety Boundaries

FixDrivesProg deliberately does not pass these flags:

- `chkdsk /x`, because it forces a dismount.
- `chkdsk /spotfix`, because it is an NTFS spot-fix/offline-style repair path.
- `chkdsk /offlinescanandfix`, because the app is explicitly no-dismount/no-offline.

If Windows cannot lock the drive without dismounting it, the app reports that as `NeedsAttention` and leaves the drive mounted.

## Requirements

- Windows with Windows PowerShell 5.1 or PowerShell 7.
- Administrator shell for repair attempts.
- Local drive letter such as `F:`.
- Native Windows `chkdsk.exe` and Storage cmdlets.

macOS and Linux can read the source, but cannot run the repair workflow because it depends on Windows drive letters and `chkdsk`.

## Usage

Run the normal no-dismount scan and repair attempt:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-FDriveRepair.ps1 -DriveLetter F
```

Run the same no-dismount workflow for the Windows `C:` drive:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-CDriveRepair.ps1
```

The C-drive wrapper enables and starts the Windows VSS services (`VSS` and `swprv`) when they are disabled, because NTFS online scan requires snapshot support.

By default, if Windows reports that the volume is in use, FixDrivesProg temporarily stops restartable processes that are running from the target drive or directly referencing scripts on it, retries once, then restarts them. Disable that behavior with:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-FDriveRepair.ps1 -DriveLetter F -NoReleaseDriveUsers
```

Preview the exact plan without running repair:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-FDriveRepair.ps1 -DriveLetter F -WhatIfPlan
```

Use a custom report directory:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-FDriveRepair.ps1 -DriveLetter F -ReportDirectory C:\Temp\FixDrivesProgReports
```

## Output

The final console summary includes:

- Drive health before and after the run.
- Corruption found by the no-dismount scan.
- Lines indicating what Windows fixed, if anything.
- Remaining blockers such as `Cannot lock the drive`.
- Any automatic safety answers, such as refusing a dismount prompt.
- Paths to the text log and JSON report.

## Test

Run the unit test suite:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-UnitTests.ps1
```

There is no build step and no package restore step. This repo is plain PowerShell.

## Project Structure

```text
.
├── Invoke-FDriveRepair.ps1      # CLI entry point
├── Invoke-CDriveRepair.ps1      # C: wrapper entry point with VSS prerequisite repair
├── src/
│   └── FixDrivesProg.psm1       # Core scan, repair, parser, and process-release logic
├── tests/
│   └── Run-UnitTests.ps1        # Lightweight PowerShell test runner
├── README.md
└── .gitignore
```

## Notes

FixDrivesProg can report a real blocker when Windows repair requires exclusive volume access. That is expected and safer than secretly dismounting the drive. To fully repair a busy exFAT drive, all open handles must be released or the no-dismount requirement must be relaxed for that repair pass.
