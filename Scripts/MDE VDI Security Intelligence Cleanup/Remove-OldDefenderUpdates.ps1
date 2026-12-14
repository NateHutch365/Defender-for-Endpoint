<#
.SYNOPSIS
    Removes old Microsoft Defender security intelligence update folders from a VDI shared update location.

.DESCRIPTION
    Microsoft's VDI download script creates a new folder for every download under wdav-update, named
    {00000000-0000-0000-0000-<timestamp>}. Without clean-up the share grows indefinitely.

    This script deletes GUID update folders whose last write time is older than -RetentionDays.
    The newest -KeepMinimum folders are always kept, regardless of age, so a broken download task
    can never leave the share empty while VDI hosts are loading the engine from it.

    Only folders matching the GUID naming pattern are considered; anything else in the folder is left alone.

.PARAMETER Path
    Local path to the wdav-update folder on the file server (not the UNC path).

.PARAMETER RetentionDays
    Folders last written more than this many days ago are deleted.

.PARAMETER KeepMinimum
    Number of newest update folders that are never deleted. Set to 0 to disable.

.PARAMETER LogFile
    Log file path. Rolled over to <name>.old once it exceeds 5 MB.

.EXAMPLE
    .\Remove-OldDefenderUpdates.ps1 -WhatIf
    Dry run: logs what would be deleted without deleting anything.

.EXAMPLE
    .\Remove-OldDefenderUpdates.ps1 -RetentionDays 3 -KeepMinimum 1
#>
[CmdletBinding(SupportsShouldProcess)]
param (
    [string]$Path = "C:\wdav-update",
    [ValidateRange(1, 365)]
    [int]$RetentionDays = 3,
    [ValidateRange(0, 100)]
    [int]$KeepMinimum = 1,
    [string]$LogFile = "C:\Logs\wdav-update-cleanup.log"
)

$GuidFolderPattern = '^\{00000000-0000-0000-0000-\d+\}$'
$MaxLogBytes = 5MB

function Write-Log {
    param ([string]$Message)

    $Line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Message"
    Add-Content -Path $LogFile -Value $Line -WhatIf:$false
    Write-Verbose $Line
}

# Log setup is not subject to -WhatIf
$LogFolder = Split-Path -Parent $LogFile
New-Item -Path $LogFolder -ItemType Directory -Force -WhatIf:$false | Out-Null
if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt $MaxLogBytes) {
    Move-Item -Path $LogFile -Destination "$LogFile.old" -Force -WhatIf:$false
}

$Mode = if ($WhatIfPreference) { "WHATIF (no changes)" } else { "LIVE" }
Write-Log "=================================================="
Write-Log "Clean-up started. Mode: $Mode. Path: $Path. RetentionDays: $RetentionDays. KeepMinimum: $KeepMinimum. Account: $([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)"

if (-not (Test-Path -Path $Path -PathType Container)) {
    Write-Log "ERROR: Path not found: $Path"
    exit 1
}

$ResolvedPath = (Resolve-Path $Path).ProviderPath
if ($ResolvedPath -match '^[A-Za-z]:\\?$') {
    Write-Log "ERROR: Refusing to run against a drive root: $ResolvedPath"
    exit 1
}

$Folders = @(Get-ChildItem -Path $ResolvedPath -Directory -ErrorAction Stop |
        Where-Object { $_.Name -match $GuidFolderPattern } |
        Sort-Object LastWriteTime -Descending)

$Cutoff = (Get-Date).AddDays(-$RetentionDays)
Write-Log "Found $($Folders.Count) update folder(s). Cutoff: $($Cutoff.ToString('yyyy-MM-dd HH:mm:ss'))."

if ($Folders.Count -eq 0) {
    Write-Log "Nothing to do."
    exit 0
}

$Protected = @($Folders | Select-Object -First $KeepMinimum)
$Candidates = @($Folders | Select-Object -Skip $KeepMinimum | Where-Object { $_.LastWriteTime -lt $Cutoff })

foreach ($Folder in $Protected) {
    Write-Log "KEEP (newest $KeepMinimum): $($Folder.Name) last write $($Folder.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"
}
if ($Protected.Count -gt 0 -and $Protected[0].LastWriteTime -lt $Cutoff) {
    Write-Log "WARNING: The newest update folder is older than $RetentionDays day(s). Check the security intelligence download task."
}

$Deleted = 0
$Failed = 0
$FreedBytes = 0

foreach ($Folder in $Candidates) {
    $SizeBytes = (Get-ChildItem -Path $Folder.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    $SizeMB = [math]::Round($SizeBytes / 1MB, 1)
    $Description = "$($Folder.Name) last write $($Folder.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')), $SizeMB MB"

    if ($PSCmdlet.ShouldProcess($Folder.FullName, "Delete security intelligence update folder")) {
        try {
            Remove-Item -Path $Folder.FullName -Recurse -Force -ErrorAction Stop
            $Deleted++
            $FreedBytes += $SizeBytes
            Write-Log "DELETED: $Description"
        }
        catch {
            # Files may be briefly locked if a VDI host is reading from the folder; next run will retry
            $Failed++
            Write-Log "FAILED: $Description - $($_.Exception.Message)"
        }
    }
    else {
        $FreedBytes += $SizeBytes
        Write-Log "WOULD DELETE: $Description"
    }
}

$Kept = $Folders.Count - $Candidates.Count
$Verb = if ($WhatIfPreference) { "would free" } else { "freed" }
Write-Log "Finished. Candidates: $($Candidates.Count), deleted: $Deleted, failed: $Failed, kept: $Kept, $Verb $([math]::Round($FreedBytes / 1GB, 2)) GB."

if ($Failed -gt 0) { exit 2 }
exit 0
