# Microsoft Defender Antivirus – VDI Security Intelligence Share Clean-up

![PowerShell](https://img.shields.io/badge/PowerShell-5.1-blue)
![Platform](https://img.shields.io/badge/Platform-Windows-blue)
![MDAV](https://img.shields.io/badge/Microsoft-Defender%20Antivirus-0078D4)

A PowerShell script that removes old security intelligence update folders from the shared `wdav-update` location used by non-persistent VDI hosts. It always keeps the newest update, whatever its age.

## Table of contents

- [Background](#background)
- [What the script does](#what-the-script-does)
- [Prerequisites](#prerequisites)
- [Parameters](#parameters)
- [Deployment](#deployment)
- [Logging and validation](#logging-and-validation)
- [Troubleshooting](#troubleshooting)
- [Limitations](#limitations)
- [References](#references)

## Background

For VDI, Microsoft recommends that a management server downloads Defender security intelligence (signature) updates to a file share, and VDI hosts load updates from that share instead of each downloading their own. See [Set up a dedicated VDI file share for security intelligence](https://learn.microsoft.com/en-us/defender-endpoint/deployment-vdi-microsoft-defender-antivirus#set-up-a-dedicated-vdi-file-share-for-security-intelligence).

Microsoft's sample download script (`vdmdlunpack.ps1`) creates a **new folder for every download**, named after the download time:

```text
wdav-update\
├── {00000000-0000-0000-0000-261211093007}\
├── {00000000-0000-0000-0000-261212093005}\
├── {00000000-0000-0000-0000-261213093008}\
└── ...
```

Each folder holds the downloaded `mpam-fe.exe` plus the extracted update files, a few hundred MB per folder. Nothing deletes old folders, so on a daily schedule the share grows by several GB a month.

VDI hosts load the Defender engine directly from the newest folder on the share. A clean-up that deleted every folder older than a set age could leave the share empty, and hosts without an update, if the download task had silently stopped working. This script always keeps the newest folder(s).

## What the script does

1. Lists the folders in `wdav-update` named `{00000000-0000-0000-0000-<digits>}`. **Anything else is ignored.**
2. Sorts them by last-modified date, newest first.
3. Always keeps the newest `-KeepMinimum` folders (default 1). If even the newest folder is older than the retention period, it logs a warning that the download task needs checking.
4. Deletes the remaining folders last modified more than `-RetentionDays` ago (default 3).
5. Logs each folder kept or deleted, its size, and the total space freed.

Safety checks:

- `-WhatIf` support: a dry run logs what *would* be deleted and changes nothing.
- Refuses to run if the path doesn't exist or is a drive root.
- If a folder can't be deleted (for example a VDI host is reading from it), the failure is logged and the next run tries again.
- Exit codes: `0` success, `1` invalid path, `2` one or more deletions failed.
- The log is renamed to `.old` once it exceeds 5 MB.

## Prerequisites

- Runs on the file server or management server that hosts the `wdav-update` folder, against its **local path**. Don't use the UNC path or a mapped drive: the scheduled task runs as SYSTEM and can't see mapped drives.
- Windows PowerShell 5.1.
- Permission to delete folders under `wdav-update`. SYSTEM has this by default.

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `-Path` | `C:\wdav-update` | Local path to the `wdav-update` folder. This default matches Microsoft's sample script; change it if your share lives elsewhere. |
| `-RetentionDays` | `3` | Delete update folders last modified more than this many days ago (1–365). |
| `-KeepMinimum` | `1` | Number of newest update folders that are never deleted (0–100). `0` removes the safety net and isn't recommended. |
| `-LogFile` | `C:\Logs\wdav-update-cleanup.log` | Log file. The folder is created if needed. |
| `-WhatIf` | Off | Dry run. |
| `-Verbose` | Off | Also prints log lines to the console. |

You can change the defaults at the top of the script, or pass parameters in the scheduled task's arguments.

## Deployment

### 1. Copy the script to the server

Put `Remove-OldDefenderUpdates.ps1` in a **local folder on the server that only administrators can write to**, for example next to `vdmdlunpack.ps1`. The scheduled task runs the script from this path every time, so keep it there for as long as the task exists.

> [!IMPORTANT]
> The task runs as SYSTEM. Anyone who can modify the script can run code as SYSTEM, so check its permissions:
>
> ```powershell
> (Get-Acl 'C:\wdav-update\Remove-OldDefenderUpdates.ps1').Access |
>     Format-Table IdentityReference, FileSystemRights, IsInherited -AutoSize
> ```
>
> If the script sits inside the shared folder, it can also be read over the share. It contains no secrets, but you can use a non-shared folder such as `C:\Scripts` instead.

The script never deletes itself or anything else outside the GUID-named update folders, so it's safe to keep it in the same folder as `wdav-update` or `vdmdlunpack.ps1`.

### 2. Dry run

From an elevated PowerShell prompt:

```powershell
& 'C:\wdav-update\Remove-OldDefenderUpdates.ps1' -Path 'C:\wdav-update' -WhatIf
Get-Content 'C:\Logs\wdav-update-cleanup.log' -Tail 30
```

Check that the `KEEP` and `WOULD DELETE` lines are what you expect.

### 3. Create the scheduled task

Edit the variables at the top, then run this from an elevated PowerShell prompt on the server:

```powershell
# --- Edit these ---
$ScriptPath    = 'C:\wdav-update\Remove-OldDefenderUpdates.ps1'
$UpdatePath    = 'C:\wdav-update'
$RetentionDays = 3
$KeepMinimum   = 1
$RunAt         = '03:00'   # schedule after the security intelligence download task
$TaskName      = 'Security intelligence clean-up'
# ------------------

if (-not (Test-Path $ScriptPath)) { throw "Script not found: $ScriptPath" }

$Action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`" -Path `"$UpdatePath`" -RetentionDays $RetentionDays -KeepMinimum $KeepMinimum"
$Trigger   = New-ScheduledTaskTrigger -Daily -At $RunAt
$Principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$Settings  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 1) -StartWhenAvailable

Register-ScheduledTask -TaskName $TaskName -Action $Action -Trigger $Trigger -Principal $Principal -Settings $Settings `
    -Description "Deletes $UpdatePath update folders older than $RetentionDays day(s), always keeping the newest $KeepMinimum." -Force

# Run once now and show the result
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 15
Get-ScheduledTaskInfo -TaskName $TaskName | Select-Object LastRunTime, LastTaskResult
```

- Schedule it **after** the download task, so there's a fresh folder to keep.
- `-Force` overwrites an existing task with the same name. Re-run the block to change the path, retention or schedule.
- If you later move the script, re-run the block with the new `$ScriptPath`.

To remove the task:

```powershell
Unregister-ScheduledTask -TaskName 'Security intelligence clean-up' -Confirm:$false
```

## Logging and validation

Example log (illustrative):

```text
2026-12-14 03:00:01 - ==================================================
2026-12-14 03:00:01 - Clean-up started. Mode: LIVE. Path: C:\wdav-update. RetentionDays: 3. KeepMinimum: 1. Account: NT AUTHORITY\SYSTEM
2026-12-14 03:00:01 - Found 6 update folder(s). Cutoff: 2026-12-11 03:00:01.
2026-12-14 03:00:01 - KEEP (newest 1): {00000000-0000-0000-0000-261214020005} last write 2026-12-14 02:00:41
2026-12-14 03:00:02 - DELETED: {00000000-0000-0000-0000-261210020004} last write 2026-12-10 02:00:39, 412.6 MB
2026-12-14 03:00:02 - DELETED: {00000000-0000-0000-0000-261209020003} last write 2026-12-09 02:00:37, 411.9 MB
2026-12-14 03:00:02 - Finished. Candidates: 2, deleted: 2, failed: 0, kept: 4, freed 0.81 GB.
```

If the download task has stopped working:

```text
2026-12-14 03:00:01 - WARNING: The newest update folder is older than 3 day(s). Check the security intelligence download task.
```

Scheduled task "Last Run Result" values:

| Result | Meaning |
| --- | --- |
| `0x0` | Success |
| `0x1` | Path not found, or a drive root was given |
| `0x2` | One or more folders couldn't be deleted (see the log); the next run retries |

To confirm VDI hosts are still loading updates from the share, run this on a host:

```powershell
Get-MpComputerStatus | Select-Object AntivirusSignatureVersion, AntivirusSignatureLastUpdated
```

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| No log file | Task "Last Run Result"; the script exists at `$ScriptPath`; execution policy (a policy set through Group Policy overrides `-ExecutionPolicy Bypass`) |
| `ERROR: Path not found` | `-Path` is the local path on this server, not a UNC path or mapped drive, and the volume is online when the task runs |
| `Found 0 update folder(s)` | Folders aren't named `{00000000-0000-0000-0000-<digits>}`; the download script may use a different naming scheme |
| `FAILED:` lines | Files locked by a VDI host or antivirus scan; usually clears on the next run |
| Folders older than the retention period remain | They're within the newest `-KeepMinimum`, or their last-modified date was refreshed (for example by re-extracting, copying or restoring) |
| Share still large after clean-up | Other content outside `wdav-update`, or `-RetentionDays` too high for the download frequency |

## Limitations

- Age is based on each folder's **last-modified** date, not the timestamp in its name. Copying, restoring or re-extracting into a folder resets this date, so that folder is kept longer.
- Only folders matching Microsoft's sample naming pattern are cleaned up. If you changed the download script to reuse a single folder, this script isn't needed.
- It doesn't check whether a VDI host is currently loading a given folder. With a daily download task and a 3-day retention, older folders shouldn't be in use. Hosts switch to the newest folder within minutes of it appearing.

This is a community-developed utility. It isn't an official Microsoft product.

## References

- [Configure Microsoft Defender Antivirus in a VDI environment](https://learn.microsoft.com/en-us/defender-endpoint/deployment-vdi-microsoft-defender-antivirus)
- [Set up a dedicated VDI file share for security intelligence](https://learn.microsoft.com/en-us/defender-endpoint/deployment-vdi-microsoft-defender-antivirus#set-up-a-dedicated-vdi-file-share-for-security-intelligence)
- [Register-ScheduledTask](https://learn.microsoft.com/en-us/powershell/module/scheduledtasks/register-scheduledtask)

## Author

Nathan Hutchinson

- GitHub: [NateHutch365](https://github.com/NateHutch365)
- Blog: [natehutchinson.co.uk](https://natehutchinson.co.uk)
