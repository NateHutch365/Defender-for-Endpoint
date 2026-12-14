# Microsoft Defender for Endpoint - non-persistent VDI first-boot health check and self-heal
# Runs once per boot as a scheduled task registered by MDE-Onboarding-Wrapper.ps1.
#
# Problem this was built for: after a VDI image reset, the MDE sensor (Sense) onboards fresh and
# every "register" call fails with WinINet 12007 (SENSE event 405) until Sense is restarted.
# Sense is a protected service, so the only practical restart is an in-OS reboot, which keeps the
# disk and lets Sense start as already onboarded.
#
# The script waits for either a cloud configuration (SENSE event 50 = healthy) or repeated
# 405/12007 failures, and exports evidence for every outcome. Unless -MonitorOnly is set, a
# failure triggers ONE in-OS reboot. A marker file on C: prevents reboot loops; it is removed
# by the next image reset.

param (
    [int]$MaxWaitMinutes = 10,
    [int]$MinObserveMinutes = 3,
    [int]$PollSeconds = 30,
    [int]$FailureThreshold = 3,
    [int]$RebootDelaySeconds = 60,
    [switch]$AllowRebootWithUserSessions,
    [switch]$MonitorOnly
)

$WorkDirectory = "C:\ProgramData\MDEOnboarding"
$LogFile = Join-Path $WorkDirectory "SelfHeal.log"
$MarkerFile = Join-Path $WorkDirectory "SelfHeal-Rebooted.marker"
$SenseLog = "Microsoft-Windows-SENSE/Operational"

New-Item -Path $WorkDirectory -ItemType Directory -Force | Out-Null

function Write-Log {
    param ([string]$Message)

    $Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content -Path $LogFile -Value "$Timestamp - $Message"
}

$DiagnosticsScript = Join-Path $PSScriptRoot "MDE-Diagnostics.ps1"
$DiagnosticsLoaded = $false
if (Test-Path $DiagnosticsScript) {
    . $DiagnosticsScript
    $DiagnosticsLoaded = $true
}

function Get-SenseState {
    param ([datetime]$Since)

    $Events = @(Get-WinEvent -FilterHashtable @{ LogName = $SenseLog; Id = 50, 405; StartTime = $Since } -ErrorAction SilentlyContinue)
    $SenseBlocks = "n/a"
    if ($DiagnosticsLoaded) {
        $SenseBlocks = @(Get-MdeBlockedDllLoads -Since $Since | Where-Object { $_.Process -eq "MsSense.exe" }).Count
    }
    [pscustomobject]@{
        ConfigReceived = @($Events | Where-Object { $_.Id -eq 50 }).Count -gt 0
        # Event 405 properties: [0] command, [1] HRESULT, [2] WinINet/HTTP error
        Failures12007  = @($Events | Where-Object { $_.Id -eq 405 -and "$($_.Properties[2].Value)" -eq "12007" }).Count
        OtherFailures  = @($Events | Where-Object { $_.Id -eq 405 -and "$($_.Properties[2].Value)" -ne "12007" }).Count
        # Third-party DLLs blocked from loading into MsSense.exe (Code Integrity 3033)
        SenseBlocks    = $SenseBlocks
    }
}

function Save-Evidence {
    param ([string]$Stage, [string]$Suffix)

    if ($DiagnosticsLoaded) {
        Write-MdeDiagnostics -LogFile $LogFile -Stage $Stage
        Export-MdeEvidence -OutputFolder (Join-Path $WorkDirectory "Evidence\$(Get-Date -Format 'yyyyMMdd-HHmmss')-$Suffix") -LogFile $LogFile
    }
    else {
        Write-Log "WARNING: $DiagnosticsScript not found; skipping evidence collection."
    }
}

$BootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime

Write-Log "=================================================="
Write-Log "MDE self-heal started. Boot time: $($BootTime.ToString('yyyy-MM-dd HH:mm:ss')). MonitorOnly=$MonitorOnly"

# Already rebooted once since the last image reset: just record whether it worked
if (Test-Path $MarkerFile) {
    Write-Log "Marker found ($(Get-Content $MarkerFile -Raw)). Self-heal reboot already performed since last reset; no further reboots."
    Start-Sleep -Seconds 120
    $State = Get-SenseState -Since $BootTime
    if ($State.ConfigReceived) {
        Write-Log "RESULT: Sense received cloud config after self-heal reboot (event 50). DLLs blocked in MsSense.exe this boot: $($State.SenseBlocks)."
        Save-Evidence -Stage "PostReboot" -Suffix "postreboot-healthy"
    }
    else {
        Write-Log "RESULT: Sense still has no cloud config after self-heal reboot. 405/12007 this boot: $($State.Failures12007); DLLs blocked in MsSense.exe: $($State.SenseBlocks). Manual investigation needed."
        Save-Evidence -Stage "PostReboot" -Suffix "postreboot-failed"
    }
    exit 0
}

$Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$Remediate = $false

while ($Stopwatch.Elapsed.TotalMinutes -lt $MaxWaitMinutes) {
    $State = Get-SenseState -Since $BootTime

    if ($State.ConfigReceived) {
        Write-Log "HEALTHY: Sense received cloud config (event 50) after $([math]::Round($Stopwatch.Elapsed.TotalSeconds)) s. DLLs blocked in MsSense.exe: $($State.SenseBlocks). No action needed."
        # Healthy-boot evidence is the baseline to compare against failed boots
        Save-Evidence -Stage "Healthy" -Suffix "healthy"
        exit 0
    }

    if ($State.Failures12007 -ge $FailureThreshold -and $Stopwatch.Elapsed.TotalMinutes -ge $MinObserveMinutes) {
        Write-Log "FAILED STATE: $($State.Failures12007) x SENSE 405/12007, $($State.SenseBlocks) x DLL blocked in MsSense.exe, no cloud config after $([math]::Round($Stopwatch.Elapsed.TotalMinutes, 1)) min."
        $Remediate = $true
        break
    }

    Start-Sleep -Seconds $PollSeconds
}

if (-not $Remediate) {
    $State = Get-SenseState -Since $BootTime
    Write-Log "INCONCLUSIVE: no cloud config and below failure threshold after $MaxWaitMinutes min (405/12007: $($State.Failures12007), other 405: $($State.OtherFailures), DLLs blocked in MsSense.exe: $($State.SenseBlocks)). No action taken."
    Save-Evidence -Stage "Inconclusive" -Suffix "inconclusive"
    exit 0
}

Save-Evidence -Stage "Failed" -Suffix "failed"

if ($MonitorOnly) {
    Write-Log "MonitorOnly set: reboot skipped."
    exit 0
}

# quser exits non-zero when nobody is logged on
$Sessions = @(& quser.exe 2>$null | Select-Object -Skip 1)
if ($LASTEXITCODE -eq 0 -and $Sessions.Count -gt 0 -and -not $AllowRebootWithUserSessions) {
    Write-Log "Reboot skipped: $($Sessions.Count) user session(s) present. Use -AllowRebootWithUserSessions to override."
    exit 2
}

Set-Content -Path $MarkerFile -Value "Self-heal reboot requested $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Log "Requesting in-OS reboot in $RebootDelaySeconds s."
& shutdown.exe /r /t $RebootDelaySeconds /d p:4:1 /c "MDE self-heal: restarting so Defender for Endpoint (Sense) can connect to the cloud."
Write-Log "shutdown.exe exit code: $LASTEXITCODE"
exit 0
