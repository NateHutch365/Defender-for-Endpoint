# Microsoft Defender for Endpoint - non-persistent VDI diagnostics helpers
# Dot-sourced by MDE-Onboarding-Wrapper.ps1 and MDE-SelfHeal.ps1.
# Everything here is best-effort: failures are logged and never thrown to the caller.

# ---------------------------------------------------------------------------
# Configuration - edit for your MDE geography / connectivity model.
# Defaults are the EU streamlined connectivity endpoints. Use the URLs listed
# for your tenant in the MDE Client Analyzer output or Microsoft's streamlined
# connectivity URL list.
# ---------------------------------------------------------------------------
$script:MdeDnsNames = @(
    "edr-neu.eu.endpoint.security.microsoft.com",
    "edr-weu.eu.endpoint.security.microsoft.com",
    "mdav.eu.endpoint.security.microsoft.com",
    "eu-v20.events.endpoint.security.microsoft.com"
)

# Same style of URLs the MDE Client Analyzer uses for its connectivity test
$script:MdeTestUrls = @(
    "https://edr-neu.eu.endpoint.security.microsoft.com/edr/commands/test",
    "https://edr-weu.eu.endpoint.security.microsoft.com/edr/commands/test",
    "https://mdav.eu.endpoint.security.microsoft.com/mdav/wdcp.svc/heartbeat",
    "https://eu-v20.events.endpoint.security.microsoft.com/ping"
)

# Domain used to pick out Sense's MDE cloud lookups from the DNS-Client log
$script:MdeEdrDomainPattern = "*.endpoint.security.microsoft.com"

# Known third-party components to report on. Defaults cover WatchGuard TO Agent,
# the confirmed cause of the 405/12007 issue this tooling was built for.
$script:MdeWatchedDlls = @("TODriver.dll")
$script:MdeWatchedServices = @("WGTOAGENT")

# Winsock provider DLLs that ship with Windows; anything else is reported as third-party
$script:MdeKnownWinsockProviders = @("mswsock.dll", "vsocklib.dll")

# Processes belonging to the MDE sensor
$script:MdeSenseProcesses = @("MsSense.exe", "SenseCncProxy.exe", "SenseIR.exe", "SenseNdr.exe", "SenseCE.exe", "SenseTVM.exe")

# ---------------------------------------------------------------------------

function Write-MdeDiagLine {
    param ([string]$LogFile, [string]$Stage, [string]$Message)

    $Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content -Path $LogFile -Value "$Timestamp - [DIAG:$Stage] $Message"
}

function Enable-MdeDnsClientLog {
    param ([string]$LogFile)

    # Enabled before onboarding so the Sense service's own DNS lookups are captured
    try {
        & wevtutil.exe sl "Microsoft-Windows-DNS-Client/Operational" /e:true /ms:52428800 | Out-Null
        Write-MdeDiagLine $LogFile "Setup" "DNS-Client/Operational log enabled (exit code $LASTEXITCODE)."
    }
    catch {
        Write-MdeDiagLine $LogFile "Setup" "Failed to enable DNS-Client/Operational log: $($_.Exception.Message)"
    }
}

function Test-MdeHttpsUrl {
    param ([string]$Url, [int]$TimeoutMs = 10000)

    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
        $Request = [System.Net.HttpWebRequest]::Create($Url)
        $Request.Method = "GET"
        $Request.Timeout = $TimeoutMs
        $Request.AllowAutoRedirect = $false
        $Response = $Request.GetResponse()
        $Code = [int]$Response.StatusCode
        $Response.Close()
        return "HTTP $Code"
    }
    catch [System.Net.WebException] {
        # Any HTTP status (including 4xx) proves DNS + TCP + TLS worked
        if ($_.Exception.Response) {
            $Code = [int]$_.Exception.Response.StatusCode
            $_.Exception.Response.Close()
            return "HTTP $Code"
        }
        return "FAILED ($($_.Exception.Status)): $($_.Exception.Message)"
    }
    catch {
        return "FAILED: $($_.Exception.Message)"
    }
}

function Get-MdeBlockedDllLoads {
    # Code Integrity event 3033 = a protected process refused to load a DLL that does not meet its signing level.
    # Third-party DLLs injected into the MDE sensor (e.g. via a Winsock LSP) show up here.
    param ([datetime]$Since, [string]$DllName = "*")

    $Events = @(Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-CodeIntegrity/Operational"; Id = 3033; StartTime = $Since } -ErrorAction SilentlyContinue |
            Where-Object { (Split-Path -Leaf "$($_.Properties[1].Value)") -like $DllName })

    $Events | ForEach-Object {
        [pscustomobject]@{
            TimeCreated = $_.TimeCreated
            Process     = Split-Path -Leaf "$($_.Properties[3].Value)"
            Dll         = Split-Path -Leaf "$($_.Properties[1].Value)"
            File        = "$($_.Properties[1].Value)"
        }
    }
}

function Format-MdeBlockedDllSummary {
    param ([object[]]$Blocks)

    if (-not $Blocks -or $Blocks.Count -eq 0) { return "none" }
    ($Blocks | Group-Object Dll, Process | Sort-Object Count -Descending | ForEach-Object { "$($_.Group[0].Dll) in $($_.Group[0].Process)=$($_.Count)" }) -join "; "
}

function Get-MdeThirdPartyWinsockEntries {
    # Parses 'netsh winsock show catalog' and returns layered (LSP) entries and providers not shipped with Windows
    $Entries = @()
    $Current = $null
    foreach ($Line in (& netsh.exe winsock show catalog)) {
        if ($Line -match '^Winsock Catalog Provider Entry') {
            if ($Current) { $Entries += [pscustomobject]$Current }
            $Current = @{ EntryType = ""; Description = ""; ProviderPath = "" }
        }
        elseif ($Current -and $Line -match '^\s*(Entry Type|Description|Provider Path):\s*(.*)$') {
            $Current[($Matches[1] -replace ' ', '')] = $Matches[2].Trim()
        }
    }
    if ($Current) { $Entries += [pscustomobject]$Current }

    $Entries | Where-Object {
        $_.EntryType -like "Layered*" -or
        ($_.ProviderPath -and $script:MdeKnownWinsockProviders -notcontains (Split-Path -Leaf $_.ProviderPath))
    }
}

function Write-MdeDiagnostics {
    param ([string]$LogFile, [string]$Stage)

    $Log = { param($Message) Write-MdeDiagLine $LogFile $Stage $Message }

    try {
        $Os = Get-CimInstance Win32_OperatingSystem
        $Uptime = (Get-Date) - $Os.LastBootUpTime
        & $Log "OS: $($Os.Caption) build $($Os.BuildNumber). Last boot: $($Os.LastBootUpTime.ToString('yyyy-MM-dd HH:mm:ss')) (uptime $([math]::Round($Uptime.TotalSeconds)) s)"
    }
    catch { & $Log "Boot info failed: $($_.Exception.Message)" }

    try {
        Get-Volume | Where-Object { $_.DriveLetter } | Sort-Object DriveLetter | ForEach-Object {
            & $Log ("Volume {0}: label='{1}' fs={2} health={3} sizeGB={4} freeGB={5}" -f $_.DriveLetter, $_.FileSystemLabel, $_.FileSystem, $_.HealthStatus, [math]::Round($_.Size / 1GB, 1), [math]::Round($_.SizeRemaining / 1GB, 1))
        }
        $PageFiles = @(Get-CimInstance Win32_PageFileUsage)
        if ($PageFiles.Count -eq 0) { & $Log "Pagefile: none reported yet" }
        $PageFiles | ForEach-Object { & $Log "Pagefile: $($_.Name) allocatedMB=$($_.AllocatedBaseSize)" }
    }
    catch { & $Log "Disk info failed: $($_.Exception.Message)" }

    try {
        Get-NetIPConfiguration | Where-Object { $_.NetAdapter.Status -eq "Up" } | ForEach-Object {
            $Dns = (Get-DnsClientServerAddress -InterfaceIndex $_.InterfaceIndex | ForEach-Object { $_.ServerAddresses }) -join ", "
            & $Log "Adapter '$($_.InterfaceAlias)': IPv4=$($_.IPv4Address.IPAddress -join ',') IPv6=$($_.IPv6Address.IPAddress -join ',') GW=$($_.IPv4DefaultGateway.NextHop -join ',') DNS=$Dns"
        }
        $Ipv6 = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters" -Name DisabledComponents -ErrorAction SilentlyContinue).DisabledComponents
        & $Log "IPv6 DisabledComponents: $(if ($null -ne $Ipv6) { '0x{0:X}' -f $Ipv6 } else { 'not set' })"
        $Proxy = (& netsh.exe winhttp show proxy | Where-Object { $_.Trim() }) -join " "
        & $Log "WinHTTP proxy: $Proxy"
    }
    catch { & $Log "Network info failed: $($_.Exception.Message)" }

    # Uses the normal Windows resolver (cache + hosts file), unlike the -DnsOnly readiness check
    foreach ($Name in $script:MdeDnsNames) {
        foreach ($Type in "A", "AAAA") {
            try {
                $Answers = @(Resolve-DnsName -Name $Name -Type $Type -ErrorAction Stop | Where-Object { $_.IPAddress } | Select-Object -ExpandProperty IPAddress)
                & $Log "Resolve $Type $Name -> $(if ($Answers.Count) { $Answers -join ', ' } else { 'no address records' })"
            }
            catch { & $Log "Resolve $Type $Name -> FAILED: $($_.Exception.Message)" }
        }
    }

    foreach ($Url in $script:MdeTestUrls) {
        & $Log "HTTPS $Url -> $(Test-MdeHttpsUrl -Url $Url)"
    }

    try {
        $Service = Get-CimInstance Win32_Service -Filter "Name='Sense'"
        & $Log "Sense service: state=$($Service.State) startMode=$($Service.StartMode) delayed=$($Service.DelayedAutoStart) pid=$($Service.ProcessId)"

        $Values = @{}
        foreach ($Key in "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection", "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\Status") {
            $Item = Get-ItemProperty -Path $Key -ErrorAction SilentlyContinue
            if ($Item) {
                foreach ($Name in "senseGuid", "senseId", "OnboardingState", "ConfigurationVersion", "LastCncError") {
                    if ($null -ne $Item.$Name) { $Values[$Name] = $Item.$Name }
                }
            }
        }
        & $Log "Sense registry: $(($Values.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; ')"
    }
    catch { & $Log "Sense info failed: $($_.Exception.Message)" }

    try {
        $BootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
        $Blocks = @(Get-MdeBlockedDllLoads -Since $BootTime)
        & $Log "CodeIntegrity 3033 blocked DLL loads this boot: $(Format-MdeBlockedDllSummary $Blocks)"

        $Lsps = @(Get-MdeThirdPartyWinsockEntries)
        $LspSummary = if ($Lsps.Count) { ($Lsps | Group-Object ProviderPath | ForEach-Object { "$($_.Name) ($($_.Group[0].Description)) x$($_.Count)" }) -join "; " } else { "none" }
        & $Log "Third-party / layered Winsock catalog entries: $($Lsps.Count) -> $LspSummary"

        foreach ($ServiceName in $script:MdeWatchedServices) {
            $Svc = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
            & $Log "Watched service ${ServiceName}: $(if ($Svc) { "state=$($Svc.State) startMode=$($Svc.StartMode)" } else { 'not installed' })"
        }
        foreach ($Dll in $script:MdeWatchedDlls) {
            foreach ($Folder in "System32", "SysWOW64") {
                $Path = Join-Path "$env:SystemRoot\$Folder" $Dll
                & $Log "Watched file $Path present: $(Test-Path $Path)"
            }
        }
    }
    catch { & $Log "Third-party component check failed: $($_.Exception.Message)" }
}

function Export-MdeEvidence {
    param ([string]$OutputFolder, [string]$LogFile)

    try {
        New-Item -Path $OutputFolder -ItemType Directory -Force | Out-Null

        & wevtutil.exe epl "Microsoft-Windows-SENSE/Operational" (Join-Path $OutputFolder "sense.evtx") /ow:true
        & wevtutil.exe epl "Microsoft-Windows-DNS-Client/Operational" (Join-Path $OutputFolder "dns-client.evtx") /ow:true
        & wevtutil.exe epl "Microsoft-Windows-CodeIntegrity/Operational" (Join-Path $OutputFolder "codeintegrity.evtx") /ow:true
        & netsh.exe winsock show catalog | Out-File (Join-Path $OutputFolder "winsock-catalog.txt")
        foreach ($Key in "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Windows", "HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows NT\CurrentVersion\Windows") {
            & reg.exe query $Key /v AppInit_DLLs 2>&1 | Out-File (Join-Path $OutputFolder "appinit-dlls.txt") -Append
        }

        $BootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
        $Blocks = @(Get-MdeBlockedDllLoads -Since $BootTime)
        $Blocks | Export-Csv (Join-Path $OutputFolder "ci-blocked-loads.csv") -NoTypeInformation
        Write-MdeDiagLine $LogFile "Evidence" "CodeIntegrity 3033 blocked DLL loads this boot: $(Format-MdeBlockedDllSummary $Blocks)"
        & ipconfig.exe /all | Out-File (Join-Path $OutputFolder "ipconfig.txt")
        & netsh.exe winhttp show proxy | Out-File (Join-Path $OutputFolder "winhttp-proxy.txt")
        Get-DnsClientCache -ErrorAction SilentlyContinue | Export-Csv (Join-Path $OutputFolder "dns-cache.csv") -NoTypeInformation

        # DNS lookups made by the Sense processes themselves - this is what explains a 12007
        $SenseNames = $script:MdeSenseProcesses | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) }
        $SensePids = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $SenseNames -contains $_.Name } | Select-Object -ExpandProperty Id)
        $DnsEvents = @(Get-WinEvent -LogName "Microsoft-Windows-DNS-Client/Operational" -ErrorAction SilentlyContinue |
                Where-Object { $SensePids -contains $_.ProcessId })

        $DnsEvents | Select-Object TimeCreated, Id, ProcessId,
            @{ n = "QueryName"; e = { $_.Properties[0].Value } },
            @{ n = "QueryType"; e = { $_.Properties[1].Value } },
            @{ n = "Message"; e = { ($_.Message -replace '\s+', ' ') } } |
            Export-Csv (Join-Path $OutputFolder "dns-sense-queries.csv") -NoTypeInformation

        Write-MdeDiagLine $LogFile "Evidence" "Sense PIDs: $($SensePids -join ', '); DNS events from Sense: $($DnsEvents.Count)"

        # Failure signature: a DLL blocked in MsSense breaks its IPv4 stack, so Sense only issues AAAA (type 28) lookups, never A (type 1)
        $EdrQueries = @($DnsEvents | Where-Object { $_.Id -eq 3008 -and "$($_.Properties[0].Value)" -like $script:MdeEdrDomainPattern })
        $TypeA = @($EdrQueries | Where-Object { "$($_.Properties[1].Value)" -eq "1" }).Count
        $TypeAAAA = @($EdrQueries | Where-Object { "$($_.Properties[1].Value)" -eq "28" }).Count
        $Verdict = if ($EdrQueries.Count -eq 0) { "no MDE cloud lookups recorded" } elseif ($TypeA -eq 0) { "IPv6-ONLY (failure signature)" } else { "IPv4 lookups present (normal)" }
        Write-MdeDiagLine $LogFile "Evidence" "Sense MDE cloud DNS lookups: A(IPv4)=$TypeA AAAA(IPv6)=$TypeAAAA -> $Verdict"
        Write-MdeDiagLine $LogFile "Evidence" "Evidence exported to $OutputFolder"
    }
    catch {
        Write-MdeDiagLine $LogFile "Evidence" "Evidence export failed: $($_.Exception.Message)"
    }
}
