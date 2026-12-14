# Microsoft Defender for Endpoint - non-persistent VDI onboarding wrapper
# Waits for DNS resolution of the MDE cloud before running Microsoft's non-persistent onboarding script,
# records diagnostics, then hands over to MDE-SelfHeal.ps1 to confirm the sensor connected.

# Configuration
# Set to the EDR endpoint for your MDE geography (see the MDE Client Analyzer connectivity output)
$DnsName = "edr-neu.eu.endpoint.security.microsoft.com"
$RetryInterval = 10
$TimeoutSeconds = 300
$OnboardingScript = Join-Path $PSScriptRoot "Onboard-NonPersistentMachine.ps1"
$LogDirectory = "C:\ProgramData\MDEOnboarding"
$LogFile = Join-Path $LogDirectory "Onboarding-Wrapper.log"

# Diagnostics and first-boot self-heal
$DiagnosticsScript = Join-Path $PSScriptRoot "MDE-Diagnostics.ps1"
$SelfHealScript = Join-Path $PSScriptRoot "MDE-SelfHeal.ps1"
$LocalScriptDirectory = Join-Path $LogDirectory "Scripts"
$EnableSelfHeal = $true
# Arguments for MDE-SelfHeal.ps1. "-MonitorOnly" collects evidence but never reboots.
# Set to "" to allow one automatic in-OS reboot when the sensor is stuck.
$SelfHealArguments = "-MonitorOnly"
$SelfHealTaskName = "MDE Onboarding Self-Heal"

# Create log directory
New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null

# Logging function
function Write-Log {
    param ([string]$Message)

    $Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content -Path $LogFile -Value "$Timestamp - $Message"
}

Write-Log "=================================================="
Write-Log "MDE onboarding wrapper started."
Write-Log "Computer name: $env:COMPUTERNAME"
Write-Log "Execution account: $([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)"
Write-Log "DNS target: $DnsName"

# Check that the onboarding script exists
if (-not (Test-Path $OnboardingScript)) {
    Write-Log "ERROR: Onboarding script not found: $OnboardingScript"
    exit 1
}

# Diagnostics are best-effort and must never block onboarding
$DiagnosticsLoaded = $false
if (Test-Path $DiagnosticsScript) {
    try {
        . $DiagnosticsScript
        $DiagnosticsLoaded = $true
        Enable-MdeDnsClientLog -LogFile $LogFile
    }
    catch {
        Write-Log "WARNING: Diagnostics failed: $($_.Exception.Message)"
    }
}
else {
    Write-Log "WARNING: Diagnostics script not found: $DiagnosticsScript"
}

# Start DNS readiness checks
$Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$DnsResolved = $false
$Attempt = 0

while ($Stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {

    $Attempt++

    try {
        $Result = Resolve-DnsName -Name $DnsName `
            -DnsOnly -QuickTimeout -ErrorAction Stop

        $IPAddresses = @(
            $Result | Where-Object { $_.IPAddress } |
                Select-Object -ExpandProperty IPAddress
        )

        if ($IPAddresses.Count -eq 0) {
            throw "No IP addresses returned."
        }

        $DnsResolved = $true
        Write-Log "DNS resolution successful on attempt $Attempt."
        Write-Log "Resolved IP addresses: $($IPAddresses -join ', ')"
        break
    }
    catch {
        Write-Log "DNS attempt $Attempt failed: $($_.Exception.Message)"
        Start-Sleep -Seconds $RetryInterval
    }
}

$ElapsedSeconds = [math]::Round($Stopwatch.Elapsed.TotalSeconds, 2)
$Stopwatch.Stop()

# Stop if DNS resolution was unsuccessful
if (-not $DnsResolved) {
    Write-Log "ERROR: DNS resolution failed after $ElapsedSeconds seconds."
    Write-Log "MDE onboarding script will not be executed."
    exit 1
}

Write-Log "DNS became available after $ElapsedSeconds seconds."

if ($DiagnosticsLoaded) {
    try {
        Write-MdeDiagnostics -LogFile $LogFile -Stage "PreOnboarding"
    }
    catch {
        Write-Log "WARNING: Diagnostics failed: $($_.Exception.Message)"
    }
}

Write-Log "Starting Microsoft MDE onboarding script."

# Execute the original Microsoft onboarding script
try {
    $PowerShellExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

    $Process = Start-Process `
        -FilePath $PowerShellExe `
        -ArgumentList "-NoProfile -NonInteractive -File `"$OnboardingScript`"" `
        -WorkingDirectory $PSScriptRoot `
        -Wait `
        -PassThru `
        -ErrorAction Stop

    Write-Log "Onboarding script exited with code: $($Process.ExitCode)"

    if ($Process.ExitCode -ne 0) {
        Write-Log "ERROR: Onboarding script returned a non-zero exit code."
        exit $Process.ExitCode
    }
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}

Write-Log "MDE onboarding script execution completed."

# Hand over to the self-heal check via a scheduled task so this startup script is not held up.
# Scripts are copied locally so the task does not depend on the network share.
if ($EnableSelfHeal) {
    try {
        if (-not (Test-Path $SelfHealScript)) {
            throw "Self-heal script not found: $SelfHealScript"
        }

        New-Item -Path $LocalScriptDirectory -ItemType Directory -Force | Out-Null
        Copy-Item -Path $SelfHealScript -Destination $LocalScriptDirectory -Force
        if (Test-Path $DiagnosticsScript) {
            Copy-Item -Path $DiagnosticsScript -Destination $LocalScriptDirectory -Force
        }

        $LocalSelfHeal = Join-Path $LocalScriptDirectory "MDE-SelfHeal.ps1"
        $Action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
            -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$LocalSelfHeal`" $SelfHealArguments"
        $Trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1)
        $Principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        $Settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -StartWhenAvailable `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

        Register-ScheduledTask -TaskName $SelfHealTaskName -Action $Action -Trigger $Trigger `
            -Principal $Principal -Settings $Settings -Force -ErrorAction Stop | Out-Null

        Write-Log "Self-heal task '$SelfHealTaskName' registered to run in 1 minute (arguments: '$SelfHealArguments')."
    }
    catch {
        Write-Log "WARNING: Failed to register self-heal task: $($_.Exception.Message)"
    }
}

Write-Log "MDE onboarding wrapper finished."
exit 0