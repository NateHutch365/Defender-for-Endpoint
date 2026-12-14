# Microsoft Defender for Endpoint – Non-Persistent VDI Onboarding Wrapper

![PowerShell](https://img.shields.io/badge/PowerShell-5.1-blue)
![Platform](https://img.shields.io/badge/Platform-Windows-blue)
![MDE](https://img.shields.io/badge/Microsoft-Defender%20for%20Endpoint-0078D4)

A set of PowerShell startup scripts for onboarding non-persistent VDI hosts to Microsoft Defender for Endpoint (MDE). They:

1. wait for the MDE cloud to resolve in DNS before running Microsoft's non-persistent onboarding script;
2. record network, sensor and third-party component diagnostics at every boot;
3. confirm the MDE sensor actually connected, collect evidence if it didn't, and optionally perform a single in-OS reboot to recover.

The scripts are VDI platform-agnostic. They use only standard Windows PowerShell and do not depend on Citrix, Azure Virtual Desktop, Omnissa Horizon or any other VDI tooling.

They were built while investigating session hosts that never connected to MDE after a platform reboot or image reset. The root cause turned out to be a third-party Winsock layered service provider (LSP), the **WatchGuard Terminal Services (TO) Agent**, being blocked from loading into the protected MDE sensor process. See [Root cause](#root-cause).

## Table of contents

- [Background](#background)
- [Root cause](#root-cause)
- [The scripts](#the-scripts)
- [How it works](#how-it-works)
- [Prerequisites](#prerequisites)
- [Deployment via Group Policy](#deployment-via-group-policy)
- [Configuration](#configuration)
- [Logging, evidence and validation](#logging-evidence-and-validation)
- [Troubleshooting](#troubleshooting)
- [Testing and limitations](#testing-and-limitations)
- [Rollback](#rollback)
- [References](#references)

## Background

The affected environment used non-persistent Windows Server 2022 session hosts onboarded with Microsoft's `Onboard-NonPersistentMachine.ps1` script via a Group Policy startup script. The master image was not onboarded.

After every reboot through the VDI platform, which resets the OS disk:

- the device did not check in to the Microsoft Defender portal and never received its cloud configuration (SENSE event 50);
- the SENSE operational log recorded event 405 every 1–2 minutes, indefinitely;
- a restart from within Windows usually fixed it until the next platform reboot.

The error recorded was:

```text
Failed to communicate with authentication service.
Register request failed, hresult: 0x8000FFFF, HTTP error code: 12007.
```

WinINet error `12007` means a server name could not be resolved. Yet, at the same moment, the same host resolved every MDE endpoint and got HTTP 200 from them when tested as SYSTEM, including with the MDE Client Analyzer. Flushing DNS, changing IPv6 settings and delaying onboarding until DNS was ready made no difference.

The original version of this wrapper (DNS readiness check only) was written to test a startup-timing theory suggested by Microsoft Support. It ruled timing out: DNS resolved on the first attempt, in under a second, on both failing and working boots. The diagnostics and self-heal scripts were added to capture what the sensor was actually doing.

## Root cause

The **WatchGuard TO Agent** (tested version 12.11.2) identifies users on shared session hosts by installing `TODriver.dll` as a **Winsock layered service provider (LSP)** ("WG LSP over MSAFD Tcpip"). An LSP is loaded into every process that uses the IPv4 TCP/UDP stack.

On the first boot after an image reset:

1. Windows tries to load `TODriver.dll` into `MsSense.exe`, the MDE sensor.
2. `MsSense.exe` is a protected process, so Code Integrity blocks the load (event 3033 in `Microsoft-Windows-CodeIntegrity/Operational`).
3. With the layer it depends on blocked, the sensor loses its IPv4 networking. It asks DNS for **IPv6 (AAAA) addresses only** and never for IPv4 (A).
4. The MDE endpoints have no IPv6 addresses, so the lookup returns nothing and the sensor reports `12007`.

Evidence from the same host:

| | First boot after reset (TO Agent installed) | After in-OS restart (TO Agent installed) | First boot after reset (TO Agent removed) |
| --- | --- | --- | --- |
| MDE sensor | 405/12007, no cloud config | Connected (event 50) | **Connected (event 50)** |
| `TODriver.dll` blocked in `MsSense.exe` (CI 3033) | 96 | 0 | 0 |
| Sensor DNS lookups for MDE endpoints | **IPv4 = 0**, IPv6 = 23 | IPv4 = 47, IPv6 = 22 | IPv4 = 45, IPv6 = 16 |
| Winsock catalogue entries for `TODriver.dll` | 8 | 8 (identical) | 0 |

**Removing the TO Agent from the master image fixed the issue.** Hosts now connect on the first boot after every reset, with no manual restart, including a host running only the original DNS-check wrapper.

`TODriver.dll` was not loaded through `AppInit_DLLs` (both values were empty), and disabling the `WGTOAGENT` service did not help: the LSP is registered in the Winsock catalogue independently of the service. `TODriver.dll` was also blocked in other protected processes, such as `MpDefenderCoreService.exe`, without visible impact.

> [!NOTE]
> Still unexplained: why the LSP is only loaded into `MsSense.exe` on the first boot after a reset. After an in-OS restart the Winsock catalogue and the Winsock `AppId_Catalog` registry key are identical, but the sensor doesn't attempt the load. This has been raised with Microsoft and WatchGuard.

**This is not WatchGuard-specific.** Any third-party Winsock LSP, or other DLL injected into the MDE sensor, could produce the same symptoms. The diagnostics report all layered or non-Microsoft Winsock entries and every Code Integrity block, not just `TODriver.dll`.

## The scripts

| Script | Runs as | Purpose |
| --- | --- | --- |
| `MDE-Onboarding-Wrapper.ps1` | GPO computer startup script (SYSTEM) | Waits until the configured MDE endpoint resolves, enables the DNS-Client operational log, logs a pre-onboarding diagnostics snapshot, runs Microsoft's `Onboard-NonPersistentMachine.ps1` unchanged, then registers the self-heal task. |
| `MDE-Diagnostics.ps1` | Dot-sourced by the other two | Shared functions: diagnostics snapshot, Code Integrity and Winsock checks, and evidence export, including the DNS lookups made by the sensor processes themselves. All best-effort; failures are logged and never block onboarding. |
| `MDE-SelfHeal.ps1` | One-off scheduled task (SYSTEM), 1 minute after onboarding | Watches the SENSE log for event 50 (healthy) or repeated 405/12007 (failed), and exports evidence for every outcome. Unless `-MonitorOnly` is set, a failure triggers **one** in-OS reboot. |

Only `MDE-Onboarding-Wrapper.ps1` is configured in Group Policy. The other two must sit in the same folder; the wrapper copies them to `C:\ProgramData\MDEOnboarding\Scripts` so the scheduled task doesn't depend on SYSVOL.

> [!IMPORTANT]
> The self-heal reboot is a **workaround**, not a fix. It ships in monitor-only mode. Use the evidence to find and remove the cause, such as an injected third-party DLL.

## How it works

```mermaid
flowchart TD
    A[VDI startup / platform reboot / image reset] --> B[GPO computer startup]
    B --> C[MDE-Onboarding-Wrapper.ps1]
    C --> D[Enable DNS-Client operational log]
    D --> E{MDE endpoint resolves?}
    E -- No --> F{Timeout reached?}
    F -- No --> G[Wait and retry] --> E
    F -- Yes --> X[Log error and exit without onboarding]
    E -- Yes --> H[Log PreOnboarding diagnostics]
    H --> I[Run Onboard-NonPersistentMachine.ps1]
    I --> J[Register one-off self-heal task]
    J --> K[MDE-SelfHeal.ps1 after 1 minute]
    K --> L{SENSE event 50?}
    L -- Yes --> M[HEALTHY: export evidence, exit]
    L -- No --> N{Repeated 405/12007 after 3+ min?}
    N -- No, 10 min elapsed --> O[INCONCLUSIVE: export evidence, exit]
    N -- Yes --> P[FAILED: export evidence]
    P --> Q{MonitorOnly or users logged on?}
    Q -- Yes --> R[Log and exit, no reboot]
    Q -- No --> S[Write marker file, single in-OS reboot]
    S --> T[Next boot: marker found, record result only]
```

The marker file lives on `C:`, so the next image reset removes it. This limits the self-heal to one reboot per reset.

## Prerequisites

- An appropriately licensed and configured Microsoft Defender for Endpoint tenant.
- Windows (client or server) with Windows PowerShell 5.1, `Resolve-DnsName` and the ScheduledTasks module.
- Microsoft's non-persistent VDI onboarding package from your own Defender portal: **Settings > Endpoints > Onboarding**, choosing the VDI onboarding scripts for non-persistent endpoints.
- Permission to configure Group Policy computer startup scripts.
- Execution and application control policies that allow the scripts to run as SYSTEM. The self-heal task runs PowerShell with `-ExecutionPolicy Bypass`, but an execution policy set through Group Policy takes precedence, so sign the scripts if you enforce one.

> [!IMPORTANT]
> Follow Microsoft's guidance for preparing non-persistent golden images: do not onboard the master image. Uninstall or exclude any third-party networking component (LSP, network filter, traffic-tagging agent) you suspect, and verify the Winsock catalogue before sealing.

## Deployment via Group Policy

### 1. Open the onboarding GPO

Edit your MDE onboarding GPO, or a dedicated pilot GPO, and go to:

```text
Computer Configuration
  Policies
    Windows Settings
      Scripts (Startup/Shutdown)
        Startup
```

Open the **PowerShell Scripts** tab and select **Show Files**.

### 2. Copy the scripts

```text
Startup/
├── MDE-Onboarding-Wrapper.ps1           (this project)
├── MDE-Diagnostics.ps1                  (this project)
├── MDE-SelfHeal.ps1                     (this project)
├── Onboard-NonPersistentMachine.ps1     (Microsoft)
└── WindowsDefenderATPOnboardingScript.cmd (Microsoft)
```

Keep the filenames as they are; the wrapper locates the other scripts by name in its own folder.

### 3. Configure the startup script

Remove any existing `Onboard-NonPersistentMachine.ps1` entry from the startup script list, but **don't delete the file**. Then add the wrapper:

| Setting | Value |
| --- | --- |
| Script name | `MDE-Onboarding-Wrapper.ps1` |
| Script parameters | None |
| Script type | PowerShell computer startup script |
| Execution context | Local System (`NT AUTHORITY\SYSTEM`) |

> [!IMPORTANT]
> The wrapper must be the only entry that launches MDE onboarding, and only one onboarding GPO should apply to each host. Use `gpresult /h` on a pilot host to confirm.

### 4. Check the Group Policy script timeout

`Computer Configuration > Policies > Administrative Templates > System > Scripts > Specify maximum wait time for Group Policy scripts` defaults to 600 seconds. Allow for the DNS retry window, the diagnostics snapshot (typically under 30 seconds) and the onboarding script. The self-heal runs as a separate task and doesn't count towards this timeout.

### 5. Replicate and test

Wait for SYSVOL replication to every domain controller your hosts may use; different hosts can authenticate against different DCs. Then reboot or reset a pilot host **through your VDI management platform**. A `gpupdate` doesn't run startup scripts, and an in-OS restart may not reproduce first-boot behaviour.

## Configuration

### MDE-Onboarding-Wrapper.ps1

| Variable | Default | Description |
| --- | --- | --- |
| `$DnsName` | `edr-neu.eu.endpoint.security.microsoft.com` | MDE endpoint that must resolve before onboarding. Set it for your geography. |
| `$RetryInterval` | `10` | Seconds between DNS attempts. |
| `$TimeoutSeconds` | `300` | Approximate DNS retry window. If it expires, onboarding is skipped for that boot. |
| `$OnboardingScript` | `Onboard-NonPersistentMachine.ps1` next to the wrapper | Microsoft onboarding script. |
| `$LogDirectory` | `C:\ProgramData\MDEOnboarding` | Logs, local script copies and evidence. |
| `$EnableSelfHeal` | `$true` | Register the self-heal task after onboarding. |
| `$SelfHealArguments` | `-MonitorOnly` | Arguments passed to `MDE-SelfHeal.ps1`. Set to `""` to allow the automatic reboot. |
| `$SelfHealTaskName` | `MDE Onboarding Self-Heal` | Scheduled task name. |

### MDE-Diagnostics.ps1 (configuration block at the top)

| Variable | Default | Description |
| --- | --- | --- |
| `$MdeDnsNames` | EU EDR, MDAV and events endpoints | Names resolved (A and AAAA) in each snapshot. |
| `$MdeTestUrls` | EU Client Analyzer-style test URLs | HTTPS tests; any HTTP status proves DNS, TCP and TLS worked. |
| `$MdeEdrDomainPattern` | `*.endpoint.security.microsoft.com` | Picks the sensor's MDE lookups out of the DNS-Client log. Assumes streamlined connectivity; adjust if you use the legacy URL set. |
| `$MdeWatchedDlls` | `TODriver.dll` | DLLs checked for in `System32` and `SysWOW64`. |
| `$MdeWatchedServices` | `WGTOAGENT` | Services whose state is logged. |
| `$MdeKnownWinsockProviders` | `mswsock.dll`, `vsocklib.dll` | Built-in Winsock providers; anything else, or any layered entry, is reported. |
| `$MdeSenseProcesses` | `MsSense.exe`, `SenseCncProxy.exe`, etc. | Processes treated as the MDE sensor when extracting DNS lookups. |

> [!TIP]
> Take the endpoint list for your tenant from the **Connectivity test** section of the [MDE Client Analyzer](https://learn.microsoft.com/en-us/defender-endpoint/overview-client-analyzer) output.

### MDE-SelfHeal.ps1 parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `-MaxWaitMinutes` | `10` | How long to wait for event 50 before declaring the result inconclusive. |
| `-MinObserveMinutes` | `3` | Minimum time to observe before declaring a failure. |
| `-FailureThreshold` | `3` | Number of 405/12007 events that counts as failed. |
| `-PollSeconds` | `30` | Polling interval. |
| `-RebootDelaySeconds` | `60` | Delay passed to `shutdown /r`. |
| `-MonitorOnly` | Off (on via the wrapper default) | Collect evidence, never reboot. |
| `-AllowRebootWithUserSessions` | Off | Reboot even if users are logged on. By default the reboot is skipped and the task exits with code 2. |

> [!WARNING]
> Before enabling the automatic reboot, make sure hosts can't accept user sessions during the first few minutes after a reset, for example by using maintenance/drain mode or delaying VDA or agent registration. Otherwise the reboot is skipped, or users are disconnected if you allow it.

## Logging, evidence and validation

Everything is written under `C:\ProgramData\MDEOnboarding`:

| Path | Contents |
| --- | --- |
| `Onboarding-Wrapper.log` | DNS readiness check, `[DIAG:PreOnboarding]` snapshot, onboarding exit code, task registration |
| `SelfHeal.log` | `HEALTHY`, `FAILED STATE`, `INCONCLUSIVE` or post-reboot `RESULT` line, plus a diagnostics snapshot |
| `Evidence\<timestamp>-<outcome>\` | Evidence export for that boot |
| `Scripts\` | Local copies used by the scheduled task |

Each evidence folder contains:

| File | Why it matters |
| --- | --- |
| `sense.evtx` | SENSE operational log (events 50, 405, 406) |
| `codeintegrity.evtx`, `ci-blocked-loads.csv` | Code Integrity 3033: DLLs blocked from loading into protected processes |
| `dns-client.evtx`, `dns-sense-queries.csv` | DNS lookups made by the sensor processes themselves, including the query type (1 = A/IPv4, 28 = AAAA/IPv6) |
| `winsock-catalog.txt` | Full Winsock catalogue; look for "Layered Chain Entry" and non-Microsoft provider paths |
| `appinit-dlls.txt` | `AppInit_DLLs` (64-bit and WOW64) |
| `ipconfig.txt`, `winhttp-proxy.txt`, `dns-cache.csv` | Network context |

### Key log lines

Failing boot (third-party LSP present):

```text
FAILED STATE: 5 x SENSE 405/12007, 96 x DLL blocked in MsSense.exe, no cloud config after 3 min.
[DIAG:Failed] CodeIntegrity 3033 blocked DLL loads this boot: TODriver.dll in MsSense.exe=96; TODriver.dll in MpDefenderCoreService.exe=24; ...
[DIAG:Failed] Third-party / layered Winsock catalog entries: 8 -> C:\Windows\system32\TODriver.dll (WG LSP over MSAFD Tcpip [TCP/IP]) x4; ...
[DIAG:Evidence] Sense MDE cloud DNS lookups: A(IPv4)=0 AAAA(IPv6)=23 -> IPv6-ONLY (failure signature)
```

Healthy boot:

```text
HEALTHY: Sense received cloud config (event 50) after 0 s. DLLs blocked in MsSense.exe: 0. No action needed.
[DIAG:Healthy] Third-party / layered Winsock catalog entries: 0 -> none
[DIAG:Evidence] Sense MDE cloud DNS lookups: A(IPv4)=45 AAAA(IPv6)=16 -> IPv4 lookups present (normal)
```

### Quick checks

```powershell
Get-Content 'C:\ProgramData\MDEOnboarding\SelfHeal.log' -Tail 20

$LastBoot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-SENSE/Operational'; StartTime = $LastBoot; Id = 50, 405 } -ErrorAction SilentlyContinue |
    Sort-Object TimeCreated | Format-Table TimeCreated, Id, @{ n = 'Detail'; e = { $_.Properties.Value -join ' | ' } } -AutoSize

netsh winsock show catalog | Select-String 'Layered Chain Entry|Provider Path' | Select-String -NotMatch 'mswsock.dll|vsocklib.dll'
```

To capture evidence on demand, for example on a working boot to compare against a failing one:

```powershell
. C:\ProgramData\MDEOnboarding\Scripts\MDE-Diagnostics.ps1
Export-MdeEvidence -OutputFolder C:\ProgramData\MDEOnboarding\Evidence\manual -LogFile C:\ProgramData\MDEOnboarding\SelfHeal.log
```

> [!WARNING]
> On non-persistent hosts, `C:\ProgramData\MDEOnboarding` is lost at the next image reset. Copy logs and evidence off the host before resetting it, or add central collection.
>
> The evidence contains internal hostnames, IP addresses and DNS cache entries. Review it before sharing outside your organisation.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| No `Onboarding-Wrapper.log` | GPO scope, SYSVOL access, startup script configuration, execution policy |
| `Onboarding script not found` | Microsoft script missing from the wrapper's folder, or renamed |
| DNS readiness check times out | DNS servers, network readiness at startup, `$DnsName` correct for your geography |
| No `SelfHeal.log` | `MDE-SelfHeal.ps1` missing from the GPO folder; check the `Self-heal task ... registered` line and Task Scheduler |
| `FAILED STATE` with DLLs blocked in `MsSense.exe` | A third-party DLL (often a Winsock LSP) is being injected into the sensor. Identify it from `ci-blocked-loads.csv` and `winsock-catalog.txt`, then remove it from the image or ask the vendor for an exclusion. |
| `IPv6-ONLY (failure signature)` | Sensor has lost IPv4. Look for blocked DLLs and layered Winsock entries as above. |
| `FAILED STATE` with no blocked DLLs, and IPv4 lookups present | A different issue. Check HTTPS, proxy, TLS inspection and firewall using the Client Analyzer, and the SENSE event detail. |
| `INCONCLUSIVE` | The sensor neither connected nor failed repeatedly within 10 minutes. Review `sense.evtx` in the evidence folder. |
| Uninstalled the component but the issue persists | Check `winsock-catalog.txt` for leftover entries. If the uninstaller left its LSP behind, run `netsh winsock reset` on the master image (this removes **all** third-party Winsock entries), reboot and reseal. |
| `Reboot skipped: user session(s) present` | Hosts accept users before the check completes; see the warning under [Configuration](#configuration). |

## Testing and limitations

- Tested on Citrix DaaS (MCS) with non-persistent Windows Server 2022 session hosts. Other platforms (Azure Virtual Desktop, Omnissa Horizon, etc.) and operating systems are expected to work, as nothing here is platform-specific, but haven't been tested.
- The default endpoints are for the **EU** geography with streamlined connectivity. Update them for other geographies.
- The DNS readiness check confirms name resolution only, not HTTPS reachability or MDE service health.
- An exit code of 0 from the onboarding script doesn't confirm the sensor connected; that's what the self-heal check is for.
- The self-heal reboot hides the underlying problem. Keep `-MonitorOnly` until you understand the cause.
- The scripts don't modify the Microsoft onboarding package, the sensor configuration, firewall rules or the Winsock catalogue. The only system changes are enabling the DNS-Client operational log (50 MB), registering a scheduled task, and an optional reboot.

This is a community-developed utility. It is not an official Microsoft, WatchGuard or VDI vendor product and carries no vendor endorsement.

## Rollback

1. Replace the wrapper in the GPO startup scripts with `Onboard-NonPersistentMachine.ps1`, or set `$EnableSelfHeal = $false` to keep only the DNS check and diagnostics.
2. Leave Microsoft's onboarding files in place.
3. Allow SYSVOL replication, then reset the hosts through your VDI platform. The scheduled task and `C:\ProgramData\MDEOnboarding` are removed by the reset on non-persistent hosts.

Removing the wrapper doesn't offboard devices from MDE.

## References

- [Onboard non-persistent VDI devices to Microsoft Defender for Endpoint](https://learn.microsoft.com/en-us/defender-endpoint/configure-endpoints-vdi)
- [Troubleshoot Microsoft Defender for Endpoint onboarding issues](https://learn.microsoft.com/en-us/defender-endpoint/troubleshoot-onboarding)
- [Onboard devices using streamlined connectivity](https://learn.microsoft.com/en-us/defender-endpoint/configure-device-connectivity)
- [Microsoft Defender for Endpoint Client Analyzer](https://learn.microsoft.com/en-us/defender-endpoint/overview-client-analyzer)
- [Categorizing Layered Service Providers and Applications](https://learn.microsoft.com/en-us/windows/win32/winsock/categorizing-layered-service-providers-and-applications)
- [Code Integrity event IDs](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/operations/event-id-explanations)
- [WinINet error messages](https://learn.microsoft.com/en-us/windows/win32/wininet/wininet-errors)

## Author

Nathan Hutchinson

- GitHub: [NateHutch365](https://github.com/NateHutch365)
- Blog: [natehutchinson.co.uk](https://natehutchinson.co.uk)
