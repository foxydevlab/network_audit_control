@echo off
:: ==============================================================================
:: NETGUARD FOR WINDOWS 11 (Portable Cross-Device Edition)
:: ==============================================================================
:: PURPOSE & ARCHITECTURAL DESIGN NOTES (For User & Future AI Sessions):
::   1. TARGET ENVIRONMENT: Designed specifically for customized / stripped /
::      debloated Windows 11 builds (e.g., Ghost Spectre, LTSC, Tiny11) where
::      Windows Defender (WinDefend), Windows Firewall (mpssvc), and WMIC
::      may be disabled or removed.
::   2. STRICT NON-RESURRECTION POLICY: This script NEVER starts, enables, or
::      depends on Windows Defender Firewall (mpssvc), Windows Defender, or BFE.
::      Stripped services remain completely untouched.
::   3. ENFORCEMENT LAYERS USED (Zero Firewall/Defender Dependency):
::      - System-wide 'hosts' DNS Sinkholes (0.0.0.0 & ::0) inside managed
::        # NETGUARD_START / # NETGUARD_END markers with automatic backups.
::      - Selective Windows Service & Scheduled Task lockdown (user-approved
::        only—never auto-disables unknown services so modified apps keep working).
::      - IPv4/IPv6 Routing-Table Null-Routes ('route add ... 0.0.0.0') for
::        direct IP/subnet blocking without Windows Firewall.
::      - Live Process Control via Win32 P/Invoke (NtSuspendProcess /
::        NtResumeProcess) & taskkill (zero wmic.exe dependency).
::   4. 100% PORTABLE & SANDBOXED (%~dp0): All configs (netguard_targets.txt),
::      backups (backups\), and audit reports (snapshots\) stay strictly inside
::      the folder containing NetGuard.bat. Works across different devices,
::      usernames, drive letters, and relocated user profile layouts.
::   5. TWO STRICTLY SEPARATED MODES:
::      - MODE 1 (Targeted App & Background Shield): Scans user-selected apps,
::        folders, background services, and scheduled tasks that run even when
::        apps are closed, plus applies dynamic target domain lists.
::      - MODE 2 (General NetGuard): Full live IPv4/IPv6 TCP/UDP socket audit
::        (spawns a new console window per scan so main menu is never wiped),
::        process freeze/unfreeze/kill, IP null-routes, and hosts manager.
::   6. ZERO CMD.EXE PARSING BUGS: Uses a thin .bat launcher that invokes an
::      embedded PowerShell engine from this same file, eliminating (x86) path
::      and parentheses syntax crashes.
:: ==============================================================================

setlocal EnableExtensions
title NetGuard Windows 11 - Portable Network Audit & Control

:: --- Verify Administrator Privileges (Required for hosts, routes, services) ---
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo.
    echo [!] Administrator privileges are required for hosts, routing, and service control.
    echo [*] Requesting elevation...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

:: --- Resolve Portable Base Directory (No trailing backslash) ---
set "NG_BASE=%~dp0"
if "%NG_BASE:~-1%"=="\" set "NG_BASE=%NG_BASE:~0,-1%"

:: --- Launch Embedded PowerShell Engine from Marker Below ---
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
    "$base = $env:NG_BASE;" ^
    "$raw = Get-Content -LiteralPath '%~f0' -Raw;" ^
    "$marker = '###__NETGUARD_PS_PAYLOAD__###';" ^
    "$idx = $raw.IndexOf($marker);" ^
    "if ($idx -lt 0) { Write-Host '[FATAL] Payload marker missing.' -ForegroundColor Red; pause; exit 1 };" ^
    "$code = $raw.Substring($idx + $marker.Length);" ^
    "& ([ScriptBlock]::Create($code)) -BaseDir $base"

exit /b

###__NETGUARD_PS_PAYLOAD__###
param([Parameter(Mandatory=$true)][string]$BaseDir)

$ErrorActionPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ==============================================================================
# SECTION 1: PORTABLE SANDBOX PATHS & DYNAMIC TARGET FILE INITIALIZATION
# ==============================================================================
# Every internal file stays inside $BaseDir (%~dp0) regardless of device/user.
$BackupDir   = Join-Path $BaseDir 'backups'
$SnapDir     = Join-Path $BaseDir 'snapshots'
$TargetsFile = Join-Path $BaseDir 'netguard_targets.txt'
$HostsPath   = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'

foreach ($d in @($BackupDir, $SnapDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# Create dynamic target domain file next to script if not present yet
if (-not (Test-Path -LiteralPath $TargetsFile)) {
    @"
# ==============================================================================
# NETGUARD DYNAMIC TARGET DOMAINS (Portable Profile)
# ==============================================================================
# Format: [GroupName] header followed by one domain per line.
# Nothing is blocked automatically; you choose which group/domain to apply
# inside Mode 1 (Targeted App & Background Shield).
# ==============================================================================

[Accounting_Shield]
intuit.com
://intuit.com
://intuit.com
://intuit.com
://intuit.com
://intuit.com
://intuit.com
://intuit.com
://intuit.com
://intuit.com
://intuit.com
sage.com
://sage.com
://sage.com
://sage.com
tallysolutions.com
"@ | Set-Content -LiteralPath $TargetsFile -Encoding UTF8
}
# ==============================================================================
# SECTION 2: WIN32 PROCESS CONTROL, MULTI-WINDOW SNAPSHOTS & CORE HELPERS
# ==============================================================================
# Native NTDLL wrapper for true process freeze/unfreeze (like Linux SIGSTOP/CONT)
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class NetGuardProc {
    [DllImport("ntdll.dll", SetLastError = true)]
    public static extern int NtSuspendProcess(IntPtr processHandle);
    [DllImport("ntdll.dll", SetLastError = true)]
    public static extern int NtResumeProcess(IntPtr processHandle);
}
"@ -ErrorAction SilentlyContinue

$script:SnapSeq = 0
$script:SuspendedPids = New-Object System.Collections.Generic.List[int]
$script:NullRoutes = New-Object System.Collections.Generic.List[string]
$HostsStartMark = '# NETGUARD_START'
$HostsEndMark   = '# NETGUARD_END'

function Pause-Prompt {
    Write-Host ""
    Read-Host "Press [Enter] to continue" | Out-Null
}

# Spawns each audit report in a brand-new standalone console window so the main
# control menu is never wiped and previous reports are never overwritten.
function Open-SnapshotWindow {
    param(
        [string]$Title,
        [string]$Content
    )
    $script:SnapSeq++
    $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
    $snapFile = Join-Path $SnapDir ("snap_{0}_{1}_{2}.txt" -f $ts, $PID, $script:SnapSeq)
    $Content | Set-Content -LiteralPath $snapFile -Encoding UTF8

    $viewerCmd = "`$Host.UI.RawUI.WindowTitle = '$Title'; Get-Content -LiteralPath '$snapFile' -Encoding UTF8; Write-Host ''; Write-Host '================================================================' -ForegroundColor DarkGray; Write-Host 'Saved: $snapFile' -ForegroundColor Cyan; Read-Host 'Press [Enter] or close window when done'"
    Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $viewerCmd) | Out-Null
    Write-Host "[NEW WINDOW OPENED] '$Title' spawned in its own window." -ForegroundColor Green
}

function Backup-HostsFile {
    if (Test-Path -LiteralPath $HostsPath) {
        $bak = Join-Path $BackupDir ("hosts_{0}.bak" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
        Copy-Item -LiteralPath $HostsPath -Destination $bak -Force
        return $bak
    }
    return $null
}

function Add-HostsDomains {
    param([string[]]$Domains)
    if (-not $Domains -or $Domains.Count -eq 0) { return }
    $bak = Backup-HostsFile
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $HostsPath) {
        foreach ($l in (Get-Content -LiteralPath $HostsPath -Encoding UTF8)) { $lines.Add($l) }
    }
    if (-not $lines.Contains($HostsStartMark)) {
        $lines.Add("")
        $lines.Add($HostsStartMark)
        $lines.Add($HostsEndMark)
    }

    $added = 0
    foreach ($rawDom in $Domains) {
        $dom = $rawDom.Trim().ToLower()
        if ([string]::IsNullOrWhiteSpace($dom) -or $dom.StartsWith('#')) { continue }
        $already = $false
        foreach ($existing in $lines) {
            if ($existing -match "^\s*(0\.0\.0\.0|::0|127\.0\.0\.1)\s+$([regex]::Escape($dom))\s*$") {
                $already = $true; break
            }
        }
        if (-not $already) {
            $endIdx = $lines.IndexOf($HostsEndMark)
            $lines.Insert($endIdx, "0.0.0.0 $dom")
            $lines.Insert($endIdx + 1, "::0 $dom")
            $added++
        }
    }

    $lines | Set-Content -LiteralPath $HostsPath -Encoding ASCII
    ipconfig /flushdns | Out-Null
    Write-Host "[OK] Added $added domain(s) to hosts sinkhole (Backup: $bak)." -ForegroundColor Green
}

function Remove-HostsDomains {
    param([string[]]$Domains)
    if (-not (Test-Path -LiteralPath $HostsPath)) { return }
    $bak = Backup-HostsFile
    $targetSet = @{}
    foreach ($d in $Domains) { $targetSet[$d.Trim().ToLower()] = $true }

    $out = New-Object System.Collections.Generic.List[string]
    $inBlock = $false
    $removed = 0
    foreach ($line in (Get-Content -LiteralPath $HostsPath -Encoding UTF8)) {
        if ($line -eq $HostsStartMark) { $inBlock = $true; $out.Add($line); continue }
        if ($line -eq $HostsEndMark)   { $inBlock = $false; $out.Add($line); continue }
        if ($inBlock -and ($line -match '^\s*(0\.0\.0\.0|::0)\s+(\S+)\s*$')) {
            $dom = $Matches[2].ToLower()
            if ($targetSet.ContainsKey($dom)) { $removed++; continue }
        }
        $out.Add($line)
    }

    $out | Set-Content -LiteralPath $HostsPath -Encoding ASCII
    ipconfig /flushdns | Out-Null
    Write-Host "[OK] Removed $removed sinkhole line(s) from hosts (Backup: $bak)." -ForegroundColor Green
}

function Get-TargetGroups {
    $groups = [ordered]@{}
    $curr = 'General'
    if (Test-Path -LiteralPath $TargetsFile) {
        foreach ($raw in (Get-Content -LiteralPath $TargetsFile -Encoding UTF8)) {
            $line = $raw.Trim()
            if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) { continue }
            if ($line -match '^\[(.+)\]$') {
                $curr = $Matches[1].Trim()
                if (-not $groups.Contains($curr)) { $groups[$curr] = New-Object System.Collections.Generic.List[string] }
            } else {
                if (-not $groups.Contains($curr)) { $groups[$curr] = New-Object System.Collections.Generic.List[string] }
                $groups[$curr].Add($line.ToLower())
            }
        }
    }
    return $groups
}

function Get-TelemetrySummary {
    $hostsCount = 0
    if (Test-Path -LiteralPath $HostsPath) {
        $inBlock = $false
        foreach ($l in (Get-Content -LiteralPath $HostsPath -Encoding UTF8)) {
            if ($l -eq $HostsStartMark) { $inBlock = $true; continue }
            if ($l -eq $HostsEndMark)   { $inBlock = $false; continue }
            if ($inBlock -and ($l -match '^\s*0\.0\.0\.0\s+')) { $hostsCount++ }
        }
    }
    $mpsState = (Get-Service -Name 'mpssvc' -ErrorAction SilentlyContinue).Status
    if (-not $mpsState) { $mpsState = 'Stripped/Off' }
    return "Hosts Sinkholes: $hostsCount | Session Null-Routes: $($script:NullRoutes.Count) | Frozen PIDs: $($script:SuspendedPids.Count) | WinFirewall: $mpsState (Untouched)"
}
# ==============================================================================
# SECTION 3: MODE 1 - TARGETED APP & BACKGROUND AUDIT (USER-CONTROLLED)
# ==============================================================================
# Discovers executables, Windows Services, and Scheduled Tasks tied to a user-
# chosen keyword or folder across all local drives/profiles. Never disables
# anything automatically; presents clear telemetry so YOU decide what to lock.

function Invoke-AppBackgroundDiscovery {
    Clear-Host
    Write-Host "=== MODE 1: APP & BACKGROUND SERVICE / TASK DISCOVERY ===" -ForegroundColor Cyan
    Write-Host "Finds hidden background updaters, services, and scheduled tasks that run" -ForegroundColor DarkGray
    Write-Host "even when the main application is closed. Nothing is changed automatically." -ForegroundColor DarkGray
    Write-Host ""
    $query = Read-Host "Enter App/Vendor keyword or Folder path (e.g., QuickBooks, Intuit, Sage, D:\Apps\ERP) [0=Back]"
    if ([string]::IsNullOrWhiteSpace($query) -or $query -eq '0') { return }

    Write-Host "`n[*] Scanning services, scheduled tasks, and directories for '$query'..." -ForegroundColor Yellow

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("=== NETGUARD BACKGROUND AUDIT REPORT: '$query' ($(Get-Date -Format 'HH:mm:ss')) ===")
    [void]$sb.AppendLine("Scan Scope: Windows Services, Scheduled Tasks, Running Processes & Installed Folders`n")

    # 1. Matching Windows Services
    $matchedSvcs = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like "*$query*" -or $_.DisplayName -like "*$query*" -or $_.PathName -like "*$query*"
    })
    [void]$sb.AppendLine("[ 1. WINDOWS SERVICES ($($matchedSvcs.Count)) ]")
    if ($matchedSvcs.Count -eq 0) {
        [void]$sb.AppendLine("  None found.")
    } else {
        foreach ($s in $matchedSvcs) {
            [void]$sb.AppendLine(("  Name: {0} | State: {1} | StartMode: {2} | Display: {3}" -f $s.Name, $s.State, $s.StartMode, $s.DisplayName))
            [void]$sb.AppendLine(("    Binary: {0}" -f $s.PathName))
        }
    }

    # 2. Matching Scheduled Tasks
    $matchedTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        $_.TaskName -like "*$query*" -or $_.TaskPath -like "*$query*" -or
        (($_.Actions | ForEach-Object { $_.Execute }) -join ' ') -like "*$query*"
    })
    [void]$sb.AppendLine("`n[ 2. SCHEDULED TASKS ($($matchedTasks.Count)) ]")
    if ($matchedTasks.Count -eq 0) {
        [void]$sb.AppendLine("  None found.")
    } else {
        foreach ($t in $matchedTasks) {
            $execs = ($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join '; '
            [void]$sb.AppendLine(("  Task: {0}{1} | State: {2}" -f $t.TaskPath, $t.TaskName, $t.State))
            [void]$sb.AppendLine(("    Action: {0}" -f $execs))
        }
    }

    # 3. Matching Executables across Dynamic User/System Paths or Explicit Folder
    $exeList = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $query) {
        Get-ChildItem -LiteralPath $query -Filter '*.exe' -Recurse -ErrorAction SilentlyContinue |
            ForEach-Object { $exeList.Add($_.FullName) }
    } else {
        $searchRoots = @(
            $env:ProgramFiles,
            ${env:ProgramFiles(x86)},
            $env:ProgramData,
            $env:LOCALAPPDATA,
            $env:APPDATA
        ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique

        foreach ($root in $searchRoots) {
            Get-ChildItem -LiteralPath $root -Directory -Filter "*$query*" -ErrorAction SilentlyContinue | ForEach-Object {
                Get-ChildItem -LiteralPath $_.FullName -Filter '*.exe' -Recurse -ErrorAction SilentlyContinue |
                    ForEach-Object { $exeList.Add($_.FullName) }
            }
        }
    }

    [void]$sb.AppendLine("`n[ 3. DISCOVERED EXECUTABLES ($($exeList.Count)) ]")
    if ($exeList.Count -eq 0) {
        [void]$sb.AppendLine("  None found on disk yet (Pre-Install State).")
    } else {
        foreach ($exe in $exeList) { [void]$sb.AppendLine("  $exe") }
    }

    Open-SnapshotWindow -Title "NetGuard Target Audit [$query]" -Content $sb.ToString()

    # Interactive User Selection to Disable Specific Discovered Services or Tasks
    if ($matchedSvcs.Count -gt 0 -or $matchedTasks.Count -gt 0) {
        Write-Host ""
        $act = Read-Host "Do you want to selectively DISABLE any discovered Services/Tasks now? (Y/N)"
        if ($act -match '^[Yy]') {
            # Save restore snapshot before touching any service/task
            $stateBak = Join-Path $BackupDir ("svc_task_state_{0}.txt" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            $sb.ToString() | Set-Content -LiteralPath $stateBak -Encoding UTF8

            foreach ($s in $matchedSvcs) {
                $ans = Read-Host "  Disable Service '$($s.Name)' ($($s.DisplayName)) [Current: $($s.StartMode)/$($s.State)]? (Y/N)"
                if ($ans -match '^[Yy]') {
                    Stop-Service -Name $s.Name -Force -ErrorAction SilentlyContinue
                    sc.exe config "$($s.Name)" start= disabled | Out-Null
                    Write-Host "    [DISABLED] Service '$($s.Name)' stopped & set to Disabled." -ForegroundColor Yellow
                }
            }
            foreach ($t in $matchedTasks) {
                $fullTask = "$($t.TaskPath)$($t.TaskName)"
                $ans = Read-Host "  Disable Scheduled Task '$fullTask' [Current: $($t.State)]? (Y/N)"
                if ($ans -match '^[Yy]') {
                    schtasks.exe /Change /TN "$fullTask" /Disable | Out-Null
                    Write-Host "    [DISABLED] Scheduled Task '$fullTask' disabled." -ForegroundColor Yellow
                }
            }
            Write-Host "[OK] Restore reference saved to: $stateBak" -ForegroundColor Green
            Pause-Prompt
        }
    } else {
        Pause-Prompt
    }
}
# ==============================================================================
# SECTION 4: MODE 1 CONTINUED - DYNAMIC TARGET DOMAIN SHIELD & SUB-MENU
# ==============================================================================
# Lets you inspect, apply, un-apply, or expand dynamic domain lists stored in
# netguard_targets.txt (kept inside %~dp0) so accounting/offline apps cannot
# phone home even before installation or while closed.

function Invoke-TargetDomainManager {
    while ($true) {
        Clear-Host
        $groups = Get-TargetGroups
        Write-Host "=== MODE 1: DYNAMIC TARGET DOMAIN SHIELD (netguard_targets.txt) ===" -ForegroundColor Cyan
        Write-Host "Pre-arms OS-level DNS sinkholes (0.0.0.0 & ::0) so target apps stay offline" -ForegroundColor DarkGray
        Write-Host "even before installation or when background helpers wake up." -ForegroundColor DarkGray
        Write-Host ""

        $gNames = @($groups.Keys)
        if ($gNames.Count -eq 0) {
            Write-Host "  No target groups defined in netguard_targets.txt." -ForegroundColor Yellow
        } else {
            for ($i = 0; $i -lt $gNames.Count; $i++) {
                $gn = $gNames[$i]
                $cnt = $groups[$gn].Count
                Write-Host ("  [{0}] Group: {1} ({2} domain(s))" -f ($i + 1), $gn, $cnt) -ForegroundColor White
            }
        }

        Write-Host ""
        Write-Host "  1) Inspect Domains Inside a Target Group (New Window)"
        Write-Host "  2) APPLY / ARM a Target Group to System 'hosts' Now"
        Write-Host "  3) REMOVE / UNARM a Target Group from System 'hosts'"
        Write-Host "  4) Add a New Domain to a Target Group (Saves to netguard_targets.txt)"
        Write-Host "  0) Back to Mode 1 Menu"
        Write-Host ""
        $opt = Read-Host "Select action"

        switch ($opt) {
            '0' { return }
            ''  { return }
            '1' {
                $pick = Read-Host "Enter Group Name or Number to inspect"
                $targetGroup = $null
                if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $gNames.Count) {
                    $targetGroup = $gNames[[int]$pick - 1]
                } elseif ($groups.Contains($pick)) {
                    $targetGroup = $pick
                }
                if (-not $targetGroup) { Write-Host "[!] Group not found." -ForegroundColor Red; Pause-Prompt; continue }

                $sb = New-Object System.Text.StringBuilder
                [void]$sb.AppendLine("=== TARGET GROUP: [$targetGroup] ($($groups[$targetGroup].Count) domains) ===`n")
                foreach ($d in $groups[$targetGroup]) { [void]$sb.AppendLine("  0.0.0.0  $d`n  ::0      $d") }
                Open-SnapshotWindow -Title "Target Group [$targetGroup]" -Content $sb.ToString()
            }
            '2' {
                $pick = Read-Host "Enter Group Name or Number to ARM (Block in hosts)"
                $targetGroup = $null
                if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $gNames.Count) {
                    $targetGroup = $gNames[[int]$pick - 1]
                } elseif ($groups.Contains($pick)) {
                    $targetGroup = $pick
                }
                if (-not $targetGroup) { Write-Host "[!] Group not found." -ForegroundColor Red; Pause-Prompt; continue }

                Add-HostsDomains -Domains $groups[$targetGroup]
                Pause-Prompt
            }
            '3' {
                $pick = Read-Host "Enter Group Name or Number to UNARM (Remove from hosts)"
                $targetGroup = $null
                if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $gNames.Count) {
                    $targetGroup = $gNames[[int]$pick - 1]
                } elseif ($groups.Contains($pick)) {
                    $targetGroup = $pick
                }
                if (-not $targetGroup) { Write-Host "[!] Group not found." -ForegroundColor Red; Pause-Prompt; continue }

                Remove-HostsDomains -Domains $groups[$targetGroup]
                Pause-Prompt
            }
            '4' {
                $grpInput = Read-Host "Target Group Name (e.g., Accounting_Shield or Custom_ERP)"
                $domInput = Read-Host "Domain to add (e.g., ://vendor.com)"
                if ([string]::IsNullOrWhiteSpace($grpInput) -or [string]::IsNullOrWhiteSpace($domInput)) { continue }

                $grpClean = $grpInput.Trim()
                $domClean = $domInput.Trim().ToLower()
                $rawLines = New-Object System.Collections.Generic.List[string]
                if (Test-Path -LiteralPath $TargetsFile) {
                    foreach ($l in (Get-Content -LiteralPath $TargetsFile -Encoding UTF8)) { $rawLines.Add($l) }
                }

                $header = "[$grpClean]"
                $hdrIdx = $rawLines.IndexOf($header)
                if ($hdrIdx -lt 0) {
                    $rawLines.Add("")
                    $rawLines.Add($header)
                    $rawLines.Add($domClean)
                } else {
                    $rawLines.Insert($hdrIdx + 1, $domClean)
                }
                $rawLines | Set-Content -LiteralPath $TargetsFile -Encoding UTF8
                Write-Host "[SAVED] Added '$domClean' under [$grpClean] in netguard_targets.txt." -ForegroundColor Green

                $applyNow = Read-Host "Apply '$domClean' to system 'hosts' right now? (Y/N)"
                if ($applyNow -match '^[Yy]') { Add-HostsDomains -Domains @($domClean) }
                Pause-Prompt
            }
        }
    }
}

function Invoke-Mode1Menu {
    while ($true) {
        Clear-Host
        Write-Host "================================================================" -ForegroundColor Cyan
        Write-Host "   MODE 1: TARGETED APP & BACKGROUND SHIELD (User-Selected)" -ForegroundColor White
        Write-Host "================================================================" -ForegroundColor Cyan
        Write-Host "  $(Get-TelemetrySummary)" -ForegroundColor DarkGray
        Write-Host "----------------------------------------------------------------`n" -ForegroundColor Cyan

        Write-Host "  1) Scan App / Folder for Background Services, Tasks & EXEs"
        Write-Host "  2) Dynamic Target Domain Shield (Pre-Arm Accounting / Custom Lists)"
        Write-Host "  3) Browse All Non-Microsoft Background Services & Tasks (New Window)"
        Write-Host "  4) Re-Enable a Previously Disabled Service or Scheduled Task"
        Write-Host ""
        Write-Host "  0) Return to Mode Selection"
        Write-Host ""
        $m1 = Read-Host "Choose an option"

        switch ($m1) {
            '0' { return }
            ''  { return }
            '1' { Invoke-AppBackgroundDiscovery }
            '2' { Invoke-TargetDomainManager }
            '3' {
                $sb = New-Object System.Text.StringBuilder
                [void]$sb.AppendLine("=== NON-MICROSOFT AUTO-START SERVICES & ENABLED TASKS ($(Get-Date -Format 'HH:mm:ss')) ===`n")
                [void]$sb.AppendLine("[ AUTO-START SERVICES (Non-Windows System32) ]")
                Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object {
                    $_.StartMode -eq 'Auto' -and $_.PathName -and ($_.PathName -notmatch '^[\\"]*C:\\Windows\\System32\\svchost\.exe')
                } | ForEach-Object {
                    [void]$sb.AppendLine(("  {0,-28} | State: {1,-8} | {2}" -f $_.Name, $_.State, $_.PathName))
                }

                [void]$sb.AppendLine("`n[ ENABLED NON-MICROSOFT SCHEDULED TASKS ]")
                Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
                    $_.State -ne 'Disabled' -and $_.TaskPath -notlike '\Microsoft\*'
                } | ForEach-Object {
                    $act = ($_.Actions | ForEach-Object { $_.Execute }) -join '; '
                    [void]$sb.AppendLine(("  {0}{1} -> {2}" -f $_.TaskPath, $_.TaskName, $act))
                }
                Open-SnapshotWindow -Title "Non-Microsoft Background Services & Tasks" -Content $sb.ToString()
            }
            '4' {
                $kind = Read-Host "Restore 1) Windows Service or 2) Scheduled Task? [0=Cancel]"
                if ($kind -eq '1') {
                    $svcName = Read-Host "Enter exact Service Name to set back to Manual/Auto"
                    if (-not [string]::IsNullOrWhiteSpace($svcName)) {
                        sc.exe config "$svcName" start= demand | Out-Null
                        Write-Host "[OK] Service '$svcName' set to Manual (demand)." -ForegroundColor Green
                    }
                    Pause-Prompt
                } elseif ($kind -eq '2') {
                    $tn = Read-Host "Enter full Scheduled Task path\name (e.g., \VendorTask)"
                    if (-not [string]::IsNullOrWhiteSpace($tn)) {
                        schtasks.exe /Change /TN "$tn" /Enable | Out-Null
                        Write-Host "[OK] Scheduled Task '$tn' re-enabled." -ForegroundColor Green
                    }
                    Pause-Prompt
                }
            }
        }
    }
}
# ==============================================================================
# SECTION 5: MODE 2 - GENERAL NETGUARD (LIVE AUDIT & PROCESS/ROUTE CONTROL)
# ==============================================================================
# Provides system-wide visibility and direct control without relying on Windows
# Firewall or WMIC:
#   - Full IPv4 + IPv6 TCP/UDP socket snapshot in its own standalone window
#   - True Process Suspend / Resume via NTDLL (NtSuspendProcess / NtResumeProcess)
#   - IP/Subnet Blackhole via Windows TCP/IP routing table (route add 0.0.0.0)

function Test-LocalWinAddr {
    param([string]$Addr)
    if ([string]::IsNullOrWhiteSpace($Addr)) { return $true }
    $clean = $Addr.Trim('[', ']')
    if ($clean -match '^(0\.0\.0\.0|::|::1|\*|127\.|10\.|192\.168\.|169\.254\.|fe80:|fc|fd)') { return $true }
    if ($clean -match '^172\.(1[6-9]|2[0-9]|3[0-1])\.') { return $true }
    return $false
}

function Invoke-LiveConnectionsSnapshot {
    # Map all running PIDs to Process Name & Full Executable Path (Zero WMIC)
    $procMap = @{}
    Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
        $exePath = ''
        try { $exePath = $_.MainModule.FileName } catch { $exePath = '[System / Protected]' }
        $procMap[$_.Id] = [PSCustomObject]@{
            Name = $_.ProcessName
            Path = $exePath
        }
    }

    $wanActive    = [ordered]@{}
    $wanLingering = [ordered]@{}
    $lanList      = New-Object System.Collections.Generic.List[string]

    # 1. TCP Connections (IPv4 + IPv6)
    Get-NetTCPConnection -ErrorAction SilentlyContinue | ForEach-Object {
        $pidVal = [int]$_.OwningProcess
        $pInfo  = if ($procMap.ContainsKey($pidVal)) { $procMap[$pidVal] } else { [PSCustomObject]@{ Name = 'System'; Path = '[Kernel]' } }
        $lEp    = "{0}:{1}" -f $_.LocalAddress, $_.LocalPort
        $rEp    = "{0}:{1}" -f $_.RemoteAddress, $_.RemotePort
        $state  = $_.State.ToString()

        if ((Test-LocalWinAddr $_.RemoteAddress) -and ((Test-LocalWinAddr $_.LocalAddress) -or $state -eq 'Listen')) {
            $lanList.Add(("TCP   {0,-11} {1,-7} {2,-32} -> {3,-32} {4}" -f $state, $pidVal, $lEp, $rEp, $pInfo.Name))
        } else {
            $gKey = "TCP|$state|$pidVal|$($_.RemoteAddress)|$($pInfo.Name)"
            $row  = [PSCustomObject]@{
                Proto = 'TCP'; State = $state; Pid = $pidVal; Local = $lEp; Remote = $rEp
                App = $pInfo.Name; Path = $pInfo.Path; Count = 1
            }
            if ($state -in @('TimeWait', 'FinWait1', 'FinWait2', 'CloseWait', 'Closing', 'LastAck')) {
                if ($wanLingering.Contains($gKey)) { $wanLingering[$gKey].Count++ } else { $wanLingering[$gKey] = $row }
            } else {
                if ($wanActive.Contains($gKey)) { $wanActive[$gKey].Count++ } else { $wanActive[$gKey] = $row }
            }
        }
    }

    # 2. UDP Endpoints (IPv4 + IPv6, e.g., HTTP/3 QUIC, DNS, Telemetry)
    Get-NetUDPEndpoint -ErrorAction SilentlyContinue | ForEach-Object {
        $pidVal = [int]$_.OwningProcess
        $pInfo  = if ($procMap.ContainsKey($pidVal)) { $procMap[$pidVal] } else { [PSCustomObject]@{ Name = 'System'; Path = '[Kernel]' } }
        $lEp    = "{0}:{1}" -f $_.LocalAddress, $_.LocalPort
        $lanList.Add(("UDP   UNCONN      {0,-7} {1,-32} -> {2,-32} {3}" -f $pidVal, $lEp, '*:*', $pInfo.Name))
    }

    $ts = Get-Date -Format 'HH:mm:ss'
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("=== NETGUARD LIVE CONNECTIONS SNAPSHOT ($ts) ===")
    [void]$sb.AppendLine("Full IPv4/IPv6 TCP & UDP Audit | $(Get-TelemetrySummary)`n")

    [void]$sb.AppendLine("[ ACTIVE EXTERNAL / WAN CONNECTIONS ($($wanActive.Count) unique flows) ]")
    [void]$sb.AppendLine(("{0,-5} {1,-11} {2,-7} {3,-32}    {4,-32} {5}" -f 'PROTO', 'STATE', 'PID', 'LOCAL', 'REMOTE', 'APPLICATION & PATH'))
    if ($wanActive.Count -eq 0) {
        [void]$sb.AppendLine("  None — zero active external WAN connections.")
    } else {
        foreach ($item in $wanActive.Values) {
            $cntTag = if ($item.Count -gt 1) { " (x$($item.Count))" } else { "" }
            [void]$sb.AppendLine(("  {0,-5} {1,-11} {2,-7} {3,-32} -> {4,-32} {5}{6} | {7}" -f `
                $item.Proto, $item.State, $item.Pid, $item.Local, $item.Remote, $item.App, $cntTag, $item.Path))
        }
    }

    if ($wanLingering.Count -gt 0) {
        [void]$sb.AppendLine("`n[ CLOSING / LINGERING EXTERNAL SOCKETS ($($wanLingering.Count) unique) ]")
        foreach ($item in $wanLingering.Values) {
            $cntTag = if ($item.Count -gt 1) { " (x$($item.Count))" } else { "" }
            [void]$sb.AppendLine(("  {0,-5} {1,-11} {2,-7} {3,-32} -> {4,-32} {5}{6}" -f `
                $item.Proto, $item.State, $item.Pid, $item.Local, $item.Remote, $item.App, $cntTag))
        }
    }

    [void]$sb.AppendLine("`n[ LOCAL / LOOPBACK / LAN & LISTENING SOCKETS ($($lanList.Count)) ]")
    [void]$sb.AppendLine(("{0,-5} {1,-11} {2,-7} {3,-32}    {4,-32} {5}" -f 'PROTO', 'STATE', 'PID', 'LOCAL', 'PEER', 'APPLICATION'))
    foreach ($l in $lanList) { [void]$sb.AppendLine("  $l") }

    Open-SnapshotWindow -Title "NetGuard Live Audit [$ts]" -Content $sb.ToString()
}

function Invoke-ProcessLiveControl {
    while ($true) {
        Clear-Host
        Write-Host "=== MODE 2: LIVE PROCESS CONTROL (FREEZE / UNFREEZE / KILL) ===" -ForegroundColor Red
        Write-Host "Currently Frozen PIDs: $($script:SuspendedPids -join ', ')" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  1) Freeze (Suspend) Process by PID"
        Write-Host "  2) Unfreeze (Resume) Process by PID"
        Write-Host "  3) Kill (Terminate) Process by PID"
        Write-Host "  C) Open Fresh Live Connections Window"
        Write-Host "  0) Back"
        Write-Host ""
        $act = Read-Host "Select action"

        switch ($act.ToUpper()) {
            '0' { return }
            ''  { return }
            'C' { Invoke-LiveConnectionsSnapshot }
            '1' {
                $pidIn = Read-Host "Enter PID to FREEZE"
                if ($pidIn -match '^\d+$') {
                    $p = Get-Process -Id ([int]$pidIn) -ErrorAction SilentlyContinue
                    if ($p) {
                        [NetGuardProc]::NtSuspendProcess($p.Handle) | Out-Null
                        if (-not $script:SuspendedPids.Contains([int]$pidIn)) { $script:SuspendedPids.Add([int]$pidIn) }
                        Write-Host "[FROZEN] PID $pidIn ($($p.ProcessName)) suspended." -ForegroundColor Yellow
                    } else { Write-Host "[!] PID not found." -ForegroundColor Red }
                }
                Pause-Prompt
            }
            '2' {
                $pidIn = Read-Host "Enter PID to UNFREEZE"
                if ($pidIn -match '^\d+$') {
                    $p = Get-Process -Id ([int]$pidIn) -ErrorAction SilentlyContinue
                    if ($p) {
                        [NetGuardProc]::NtResumeProcess($p.Handle) | Out-Null
                        $script:SuspendedPids.Remove([int]$pidIn) | Out-Null
                        Write-Host "[RESUMED] PID $pidIn ($($p.ProcessName)) running again." -ForegroundColor Green
                    } else { Write-Host "[!] PID not found." -ForegroundColor Red }
                }
                Pause-Prompt
            }
            '3' {
                $pidIn = Read-Host "Enter PID to KILL"
                if ($pidIn -match '^\d+$') {
                    taskkill.exe /PID $pidIn /F | Out-Null
                    $script:SuspendedPids.Remove([int]$pidIn) | Out-Null
                    Write-Host "[KILLED] Terminated PID $pidIn." -ForegroundColor Red
                }
                Pause-Prompt
            }
        }
    }
}

function Invoke-IpNullRouteManager {
    while ($true) {
        Clear-Host
        Write-Host "=== MODE 2: IP / SUBNET NULL-ROUTE BLACKHOLE (Zero-Firewall Block) ===" -ForegroundColor Red
        Write-Host "Blocks specific IPv4 addresses/subnets at the TCP/IP routing table level." -ForegroundColor DarkGray
        Write-Host "Active Null-Routes: $($script:NullRoutes -join ', ')" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  1) Block an IPv4 Address (e.g., 34.107.243.93)"
        Write-Host "  2) Unblock an IPv4 Address"
        Write-Host "  3) View Current Routing Table (New Window)"
        Write-Host "  0) Back"
        Write-Host ""
        $ro = Read-Host "Select action"

        switch ($ro) {
            '0' { return }
            ''  { return }
            '1' {
                $ip = Read-Host "Enter IPv4 address to blackhole"
                if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') {
                    route.exe ADD $ip MASK 255.255.255.255 0.0.0.0 METRIC 1 | Out-Null
                    if (-not $script:NullRoutes.Contains($ip)) { $script:NullRoutes.Add($ip) }
                    Write-Host "[BLOCKED] Null-routed $ip -> 0.0.0.0." -ForegroundColor Red
                } else { Write-Host "[!] Invalid IPv4 format." -ForegroundColor Red }
                Pause-Prompt
            }
            '2' {
                $ip = Read-Host "Enter IPv4 address to unblock"
                if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') {
                    route.exe DELETE $ip | Out-Null
                    $script:NullRoutes.Remove($ip) | Out-Null
                    Write-Host "[UNBLOCKED] Removed null-route for $ip." -ForegroundColor Green
                }
                Pause-Prompt
            }
            '3' {
                $rt = (route.exe PRINT) -join "`r`n"
                Open-SnapshotWindow -Title "Windows Routing Table" -Content $rt
            }
        }
    }
}
# ==============================================================================
# SECTION 6: SYSTEM-WIDE HOSTS MANAGER, MODE 2 MENU & MAIN ENTRY LOOP
# ==============================================================================
function Invoke-GeneralHostsManager {
    while ($true) {
        Clear-Host
        Write-Host "=== MODE 2: SYSTEM-WIDE 'hosts' DNS SINKHOLE MANAGER ===" -ForegroundColor Cyan
        Write-Host "Manages 0.0.0.0 & ::0 entries inside # NETGUARD_START / # NETGUARD_END." -ForegroundColor DarkGray
        Write-Host ""
        Write-Host "  1) View All 'hosts' Entries in New Window ([NETGUARD] vs [MANUAL])"
        Write-Host "  2) Block a Domain (0.0.0.0 & ::0)"
        Write-Host "  3) Unblock a NetGuard Domain"
        Write-Host "  4) Restore Latest 'hosts' Backup from backups\"
        Write-Host "  0) Back"
        Write-Host ""
        $ho = Read-Host "Select action"

        switch ($ho) {
            '0' { return }
            ''  { return }
            '1' {
                $sb = New-Object System.Text.StringBuilder
                [void]$sb.AppendLine("=== SYSTEM 'hosts' AUDIT SNAPSHOT ($(Get-Date -Format 'HH:mm:ss')) ===`n")
                $inNg = $false
                if (Test-Path -LiteralPath $HostsPath) {
                    foreach ($line in (Get-Content -LiteralPath $HostsPath -Encoding UTF8)) {
                        if ($line -eq $HostsStartMark) { $inNg = $true; continue }
                        if ($line -eq $HostsEndMark)   { $inNg = $false; continue }
                        if ([string]::IsNullOrWhiteSpace($line) -or $line.TrimStart().StartsWith('#')) { continue }
                        if ($inNg) {
                            [void]$sb.AppendLine("  [NETGUARD] $line")
                        } else {
                            [void]$sb.AppendLine("  [MANUAL]   $line")
                        }
                    }
                }
                Open-SnapshotWindow -Title "System hosts Audit" -Content $sb.ToString()
            }
            '2' {
                $dom = Read-Host "Enter domain to block (e.g., ://vendor.com)"
                if (-not [string]::IsNullOrWhiteSpace($dom)) {
                    Add-HostsDomains -Domains @($dom)
                }
                Pause-Prompt
            }
            '3' {
                $dom = Read-Host "Enter domain to unblock"
                if (-not [string]::IsNullOrWhiteSpace($dom)) {
                    Remove-HostsDomains -Domains @($dom)
                }
                Pause-Prompt
            }
            '4' {
                $latest = Get-ChildItem -LiteralPath $BackupDir -Filter 'hosts_*.bak' -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending | Select-Object -First 1
                if (-not $latest) {
                    Write-Host "[!] No NetGuard backups found in $BackupDir." -ForegroundColor Yellow
                } else {
                    Copy-Item -LiteralPath $latest.FullName -Destination $HostsPath -Force
                    ipconfig /flushdns | Out-Null
                    Write-Host "[RESTORED] Reverted 'hosts' from $($latest.Name)." -ForegroundColor Green
                }
                Pause-Prompt
            }
        }
    }
}

function Invoke-Mode2Menu {
    while ($true) {
        Clear-Host
        Write-Host "================================================================" -ForegroundColor Cyan
        Write-Host "   MODE 2: GENERAL NETGUARD (System-Wide Audit & Control)" -ForegroundColor White
        Write-Host "================================================================" -ForegroundColor Cyan
        Write-Host "  $(Get-TelemetrySummary)" -ForegroundColor DarkGray
        Write-Host "----------------------------------------------------------------`n" -ForegroundColor Cyan

        Write-Host "  1) See All Live Connections (Full IPv4/IPv6 TCP+UDP in New Window)"
        Write-Host "  2) Live Process Control (Freeze / Unfreeze / Kill by PID)"
        Write-Host "  3) IP / Subnet Null-Route Blocker (Zero-Firewall TCP/IP Block)"
        Write-Host "  4) System-Wide 'hosts' DNS Sinkhole Manager"
        Write-Host ""
        Write-Host "  0) Return to Mode Selection"
        Write-Host ""
        $m2 = Read-Host "Choose an option"

        switch ($m2) {
            '0' { return }
            ''  { return }
            '1' { Invoke-LiveConnectionsSnapshot }
            '2' { Invoke-ProcessLiveControl }
            '3' { Invoke-IpNullRouteManager }
            '4' { Invoke-GeneralHostsManager }
        }
    }
}

function Invoke-SessionCleanup {
    $didCleanup = $false
    foreach ($pidVal in @($script:SuspendedPids)) {
        $p = Get-Process -Id $pidVal -ErrorAction SilentlyContinue
        if ($p) {
            [NetGuardProc]::NtResumeProcess($p.Handle) | Out-Null
            $didCleanup = $true
        }
    }
    foreach ($ip in @($script:NullRoutes)) {
        route.exe DELETE $ip | Out-Null
        $didCleanup = $true
    }
    if ($didCleanup) {
        Write-Host "`n[NetGuard] Session state restored (unfroze suspended PIDs & cleared temporary null-routes)." -ForegroundColor Green
    }
}

# ==============================================================================
# MAIN TOP-LEVEL 2-MODE SELECTOR LOOP
# ==============================================================================
try {
    while ($true) {
        Clear-Host
        Write-Host "================================================================" -ForegroundColor Cyan
        Write-Host "   NETGUARD FOR WINDOWS 11 — Portable Cross-Device Edition" -ForegroundColor White
        Write-Host "================================================================" -ForegroundColor Cyan
        Write-Host "  Sandbox Folder : $BaseDir" -ForegroundColor DarkGray
        Write-Host "  Telemetry      : $(Get-TelemetrySummary)" -ForegroundColor DarkGray
        Write-Host "----------------------------------------------------------------`n" -ForegroundColor Cyan

        Write-Host "  1) MODE 1 — Targeted App & Background Shield" -ForegroundColor Yellow
        Write-Host "     (Scan apps/folders for hidden background services & tasks," -ForegroundColor DarkGray
        Write-Host "      pre-arm accounting/custom domain lists; user-approved only)`n" -ForegroundColor DarkGray

        Write-Host "  2) MODE 2 — General NetGuard (Live Audit & Control)" -ForegroundColor Green
        Write-Host "     (Full IPv4/IPv6 TCP+UDP monitor in new window, freeze/kill PID," -ForegroundColor DarkGray
        Write-Host "      IP null-route blackhole & system 'hosts' manager)`n" -ForegroundColor DarkGray

        Write-Host "  Q) Quit & Restore Session (Unfreeze PIDs & Clear Session Routes)"
        Write-Host ""
        $choice = Read-Host "Select Mode [1 / 2 / Q]"

        switch ($choice.ToUpper()) {
            '1' { Invoke-Mode1Menu }
            '2' { Invoke-Mode2Menu }
            'Q' { return }
            '0' { return }
        }
    }
} finally {
    Invoke-SessionCleanup
}
