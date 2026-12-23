<#
  Update-Windows.ps1
  Installs Windows updates, restarting as needed, until none are left.

  HOW TO RUN: right-click this file > Run with PowerShell > click Yes.
  Progress opens in its own window. To reopen it, use the desktop shortcut
  "Windows Update Progress" or run this file again.

  Previews are never installed. Drivers are asked about on first run.
  Firmware/BIOS updates are never installed (BitLocker recovery risk).
#>
param([string]$Mode = '')   # used internally; you never need to type it

$ErrorActionPreference = 'Stop'

$Root       = Join-Path $env:ProgramData 'FreshUpdate'
$Script     = Join-Path $Root 'Update-Windows.ps1'
$StateFile  = Join-Path $Root 'state.json'
$LogFile    = Join-Path $Root 'update.log'
$StopFile   = Join-Path $Root 'stop.flag'
$WorkerTask = 'FreshUpdate-Worker'
$ViewerTask = 'FreshUpdate-Viewer'
$Shortcut   = Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'Windows Update Progress.lnk'
$PsExe      = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$MaxAttempts   = 3     # tries per update before giving up on it
$MaxReboots    = 15    # safety stop against endless restart loops
$RebootSeconds = 60    # countdown before each restart

# ---------------------------------------------------------------- state and log

function Write-Log([string]$Text) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
    try { Add-Content -Path $LogFile -Value $line } catch { }
}

function New-State([bool]$Drivers, [string]$Source) {
    return @{
        IncludeDrivers = $Drivers; Source = $Source
        Phase = 'Starting'; PhaseStart = (Get-Date).ToString('o'); Title = ''
        Index = 0; Total = 0; Pass = 0; Reboots = 0; PendingTries = 0
        Verified = $false; Finished = $false; Result = ''; Message = ''; RebootAt = ''
        Installed = @(); Problems = @(); Attempts = @{}
    }
}

function Read-State {
    for ($i = 0; $i -lt 5; $i++) {
        try {
            $obj = Get-Content -Path $StateFile -Raw | ConvertFrom-Json
            $s = @{}
            foreach ($p in $obj.PSObject.Properties) { $s[$p.Name] = $p.Value }
            $attempts = @{}
            if ($s.Attempts) {
                foreach ($p in $s.Attempts.PSObject.Properties) { $attempts[$p.Name] = [int]$p.Value }
            }
            $s.Attempts = $attempts
            return $s
        } catch { Start-Sleep -Milliseconds 200 }
    }
    return $null
}

function Save-State($s) {
    $tmp = "$StateFile.tmp"
    for ($i = 0; $i -lt 10; $i++) {
        try {
            $s | ConvertTo-Json -Depth 5 | Set-Content -Path $tmp -Encoding UTF8
            Move-Item -Path $tmp -Destination $StateFile -Force
            return
        } catch { Start-Sleep -Milliseconds 200 }
    }
}

function Set-Phase($s, [string]$Phase, [string]$Title = '') {
    $s.Phase = $Phase
    $s.Title = $Title
    $s.PhaseStart = (Get-Date).ToString('o')
    Save-State $s
    Write-Log "$Phase $Title"
}

# ---------------------------------------------------------------- install / remove

function Register-Worker {
    $arg = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Mode Worker' -f $Script
    $action    = New-ScheduledTaskAction -Execute $PsExe -Argument $arg
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Seconds 0) `
                    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $WorkerTask -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
}

function Register-Viewer {
    # conhost.exe forces a classic console window, which can be maximized reliably
    $arg = '"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" -Mode Viewer' -f $PsExe, $Script
    $action    = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument $arg
    $trigger   = New-ScheduledTaskTrigger -AtLogOn
    $principal = New-ScheduledTaskPrincipal -GroupId 'S-1-5-32-544' -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -ExecutionTimeLimit (New-TimeSpan -Seconds 0)
    Register-ScheduledTask -TaskName $ViewerTask -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
}

function Install-Tool([bool]$Drivers) {
    if (Test-Path $Root) {
        if ((Get-Item $Root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "$Root is a link, not a normal folder. Delete it and run again."
        }
        Remove-Item $Root -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Root | Out-Null

    # Only SYSTEM and Administrators may change files here (the worker runs as SYSTEM)
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)')
    Set-Acl -Path $Root -AclObject $acl

    Copy-Item -Path $PSCommandPath -Destination $Script -Force
    Unblock-File -Path $Script
    Save-State (New-State $Drivers $PSCommandPath)
    Register-Worker
    Register-Viewer

    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($Shortcut)
    $link.TargetPath = $PsExe
    $link.Arguments  = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode Viewer' -f $Script
    $link.Save()

    Start-ScheduledTask -TaskName $WorkerTask
}

function Uninstall-Tool($s) {
    $keepLog  = Read-Host 'Keep a copy of the log on your desktop? (y/N)'
    $delSource = 'n'
    if ($s.Source -and ($s.Source -ne $Script) -and (Test-Path $s.Source)) {
        $delSource = Read-Host "Also delete the original file $($s.Source)? (y/N)"
    }
    if ($keepLog -eq 'y') {
        Copy-Item $LogFile (Join-Path ([Environment]::GetFolderPath('Desktop')) 'windows-update-log.txt') -Force
    }
    Stop-ScheduledTask -TaskName $WorkerTask -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $WorkerTask -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $ViewerTask -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item $Shortcut -Force -ErrorAction SilentlyContinue
    if ($delSource -eq 'y') { Remove-Item $s.Source -Force -ErrorAction SilentlyContinue }
    Set-Location $env:SystemRoot
    Remove-Item $Root -Recurse -Force
    Write-Host ''
    Write-Host 'Removed. Installed Windows updates are kept.'
    Read-Host 'Press Enter to close'
}

# ---------------------------------------------------------------- worker (runs as SYSTEM)

function Test-PendingReboot {
    if ((New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired) { return $true }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { return $true }
    return (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

function Stop-Run($s, [string]$Result, [string]$Message = '') {
    $s.Finished = $true
    $s.Result = $Result
    $s.Message = $Message
    Set-Phase $s 'Finished' $Message
    Remove-Item $StopFile -Force -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $WorkerTask -Confirm:$false -ErrorAction SilentlyContinue
}

function Restart-ForUpdates($s, [string]$Why) {
    if ($s.Reboots -ge $MaxReboots) {
        Stop-Run $s 'Issues' "Stopped after $MaxReboots restarts. Check the log."
        return
    }
    $s.RebootAt = (Get-Date).AddSeconds($RebootSeconds).ToString('o')
    Set-Phase $s 'Restarting' $Why
    for ($i = 0; $i -lt $RebootSeconds; $i++) {
        if (Test-Path $StopFile) { Stop-Run $s 'Stopped' 'Restart cancelled by you.'; return }
        Start-Sleep -Seconds 1
    }
    $s.Reboots = [int]$s.Reboots + 1
    Set-Phase $s 'Rebooting' $Why
    Restart-Computer -Force
}

function Find-Updates($session, $s) {
    $criteria = 'IsInstalled=0 and IsHidden=0'
    if (-not $s.IncludeDrivers) { $criteria += " and Type='Software'" }
    for ($try = 1; $try -le 10; $try++) {
        if (Test-Path $StopFile) { return $null }
        try {
            $result = $session.CreateUpdateSearcher().Search($criteria)
            if ($result.ResultCode -ne 2 -and $result.ResultCode -ne 3) { throw "Search result code $($result.ResultCode)" }
            return ,@($result.Updates)
        } catch {
            Write-Log "Search attempt $try failed: $($_.Exception.Message)"
            if ($try -eq 10) { throw "Cannot reach Windows Update. Check the network. ($($_.Exception.Message))" }
            Set-Phase $s 'Waiting for network' "attempt $try of 10"
            Start-Sleep -Seconds 30
        }
    }
}

function Test-Preview($u) {
    # \u30d7... is "Preview" in Japanese
    return ($u.Title -match 'Preview|\u30d7\u30ec\u30d3\u30e5\u30fc')
}

function Test-Firmware($u) {
    if ($u.Type -ne 2) { return $false }
    return (($u.DriverClass -eq 'Firmware') -or ($u.Title -match '\bFirmware\b|\bBIOS\b'))
}

function Test-Definition($u) {
    foreach ($c in $u.Categories) {
        if ($c.CategoryID -eq 'e0789628-ce08-4437-be74-2495b842f43b') { return $true }
    }
    return $false
}

function Install-One($session, $s, $u) {
    $id = $u.Identity.UpdateID
    $installer = $session.CreateUpdateInstaller()
    $waited = 0
    while ($installer.IsBusy -and $waited -lt 3600) {
        if (Test-Path $StopFile) { return $false }
        if ($waited -eq 0) { Set-Phase $s 'Waiting' 'Windows is already installing something' }
        Start-Sleep -Seconds 15
        $waited += 15
    }
    if ($installer.RebootRequiredBeforeInstallation) { return $true }

    $s.Attempts[$id] = [int]$s.Attempts[$id] + 1
    try {
        if (-not $u.EulaAccepted) { $u.AcceptEula() }
        $list = New-Object -ComObject Microsoft.Update.UpdateColl
        [void]$list.Add($u)

        if (-not $u.IsDownloaded) {
            Set-Phase $s 'Downloading' $u.Title
            $downloader = $session.CreateUpdateDownloader()
            $downloader.Updates = $list
            $d = $downloader.Download()
            if (-not $u.IsDownloaded) { throw ('Download failed, result {0}' -f $d.ResultCode) }
        }

        Set-Phase $s 'Installing' $u.Title
        $installer.Updates = $list
        try { $installer.ForceQuiet = $true } catch { }
        $r = $installer.Install()
        if ($r.ResultCode -eq 2 -or $r.ResultCode -eq 3) {
            $s.Installed = @($s.Installed) + $u.Title
            Write-Log "OK: $($u.Title)"
        } else {
            Write-Log ('FAILED (result {0}, 0x{1:X8}): {2}' -f $r.ResultCode, $r.GetUpdateResult(0).HResult, $u.Title)
        }
        Save-State $s
        return [bool]$r.RebootRequired
    } catch {
        Write-Log "FAILED: $($u.Title) - $($_.Exception.Message)"
        Save-State $s
        return $false
    }
}

function Invoke-Worker {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\FreshUpdateWorker')
    try { if (-not $mutex.WaitOne(0)) { return } } catch [System.Threading.AbandonedMutexException] { }

    $s = Read-State
    if (-not $s -or $s.Finished) { return }

    try {
        # Keep the PC from sleeping while this process is alive
        $api = Add-Type -Name Power -Namespace FreshUpdate -PassThru -MemberDefinition `
            '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);'
        [void]$api::SetThreadExecutionState([uint32]'2147483649')

        if (Test-Path $StopFile) { Stop-Run $s 'Stopped' 'Stopped by you.'; return }

        if ((Test-PendingReboot) -and ([int]$s.PendingTries -lt 2)) {
            $s.PendingTries = [int]$s.PendingTries + 1
            Restart-ForUpdates $s 'Finishing an earlier update'
            return
        }

        $session = New-Object -ComObject Microsoft.Update.Session
        $session.ClientApplicationID = 'FreshUpdate'

        while ([int]$s.Pass -lt 40) {
            $s.Pass = [int]$s.Pass + 1
            $s.Index = 0
            $s.Total = 0
            Set-Phase $s 'Checking for updates'
            $found = Find-Updates $session $s
            if (Test-Path $StopFile) { Stop-Run $s 'Stopped' 'Stopped by you.'; return }

            $required = @()
            $definitions = @()
            $problems = @()
            foreach ($u in $found) {
                if (Test-Preview $u) { continue }
                if (Test-Firmware $u) { Write-Log "Skipped firmware: $($u.Title)"; continue }
                if ($u.InstallationBehavior.CanRequestUserInput) { $problems += "Needs manual install: $($u.Title)"; continue }
                if ([int]$s.Attempts[$u.Identity.UpdateID] -ge $MaxAttempts) { $problems += "Gave up: $($u.Title)"; continue }
                if (Test-Definition $u) { $definitions += $u } else { $required += $u }
            }
            $s.Problems = $problems

            $batch = @($required) + @($definitions)
            $s.Total = $batch.Count
            $needReboot = $false
            foreach ($u in $batch) {
                if (Test-Path $StopFile) { Stop-Run $s 'Stopped' 'Stopped by you.'; return }
                $s.Index = [int]$s.Index + 1
                if (Install-One $session $s $u) { $needReboot = $true }
                # If Windows insists on a restart before anything else can install, do it now
                if ($session.CreateUpdateInstaller().RebootRequiredBeforeInstallation) { $needReboot = $true; break }
            }

            if ($required.Count -gt 0) { $s.Verified = $false }
            if ($needReboot) { Restart-ForUpdates $s 'Updates need a restart'; return }
            if ($required.Count -gt 0) { continue }

            # Nothing left (antivirus definitions don't count, they change all day)
            if (-not $s.Verified) {
                $s.Verified = $true
                Restart-ForUpdates $s 'Nothing found. One more restart to double-check'
                return
            }
            if ($problems.Count -gt 0) { Stop-Run $s 'Issues' 'Some updates could not be installed.' }
            else { Stop-Run $s 'Clean' }
            return
        }
        Stop-Run $s 'Issues' 'Too many update passes. Check the log.'
    } catch {
        Write-Log "ERROR: $($_.Exception.Message)"
        Stop-Run $s 'Error' $_.Exception.Message
    }
}

# ---------------------------------------------------------------- viewer

function Show-Lines([string[]]$Lines) {
    $width = [Math]::Max(20, [Console]::WindowWidth - 1)
    [Console]::SetCursorPosition(0, 0)
    foreach ($l in $Lines) {
        if ($l.Length -gt $width) { $l = $l.Substring(0, $width) }
        Write-Host $l.PadRight($width)
    }
}

function Show-Window {
    try {
        $w = Add-Type -Name Win -Namespace FreshUpdate -PassThru -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(System.IntPtr h, int cmd);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(System.IntPtr h);
'@
        $h = $w::GetConsoleWindow()
        [void]$w::ShowWindow($h, 3)
        [void]$w::SetForegroundWindow($h)
    } catch { }
}

function Set-Colors([string]$Back) {
    $Host.UI.RawUI.BackgroundColor = $Back
    $Host.UI.RawUI.ForegroundColor = 'White'
    Clear-Host
}

function Show-Done($s) {
    switch ($s.Result) {
        'Clean'   { $color = 'DarkGreen'; $head = 'NO MORE UPDATES' }
        'Issues'  { $color = 'DarkRed';   $head = 'FINISHED, BUT SOME UPDATES ARE NOT INSTALLED' }
        'Stopped' { $color = 'DarkRed';   $head = 'STOPPED - UPDATING IS NOT COMPLETE' }
        default   { $color = 'DarkRed';   $head = 'ERROR - UPDATING IS NOT COMPLETE' }
    }
    Set-Colors $color
    Show-Window
    $bar = '#' * ($head.Length + 8)
    Write-Host ''
    Write-Host "  $bar"
    Write-Host "  ##  $head  ##"
    Write-Host "  $bar"
    Write-Host ''
    Write-Host "  $($s.Message)"
    Write-Host "  Installed: $(@($s.Installed).Count)    Restarts: $($s.Reboots)"
    foreach ($p in @($s.Problems)) { if ($p) { Write-Host "  - $p" } }
    Write-Host ''
    Write-Host '  [R] Remove this tool and everything it installed'
    Write-Host '  [C] Check for updates again'
    Write-Host '  [L] Open the log'
    Write-Host '  [X] Close (run the script again to come back here)'
    [Console]::Beep(880, 300); [Console]::Beep(1175, 500)
    $popup = New-Object -ComObject WScript.Shell
    [void]$popup.Popup($head, 0, 'Windows Update', 0x40040)   # stays on top
}

function Invoke-Viewer {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\FreshUpdateViewer')
    try {
        if (-not $mutex.WaitOne(0)) {
            Write-Host 'The progress window is already open. Check the taskbar.'
            Start-Sleep -Seconds 5
            return
        }
    } catch [System.Threading.AbandonedMutexException] { }

    $Host.UI.RawUI.WindowTitle = 'Windows Update Progress'
    Show-Window
    Set-Colors 'Black'
    $spin = '|/-\'
    $tick = 0
    $idle = 0

    while ($true) {
        $s = Read-State
        if (-not $s) { Write-Host 'No status found.'; Start-Sleep 5; return }

        if ($s.Finished) {
            Show-Done $s
            while ($true) {
                $key = [Console]::ReadKey($true).Key.ToString()
                if ($key -eq 'X') { return }
                if ($key -eq 'L') { Start-Process notepad.exe $LogFile }
                if ($key -eq 'R') { Set-Colors 'Black'; Uninstall-Tool $s; return }
                if ($key -eq 'C') {
                    Save-State (New-State ([bool]$s.IncludeDrivers) $s.Source)
                    Register-Worker
                    Start-ScheduledTask -TaskName $WorkerTask
                    Set-Colors 'Black'
                    break
                }
            }
            continue
        }

        $elapsed = (Get-Date) - [datetime]$s.PhaseStart
        $status = "$($s.Phase)"
        if ($s.Phase -eq 'Restarting') {
            $left = [Math]::Max(0, [int](([datetime]$s.RebootAt) - (Get-Date)).TotalSeconds)
            $status = "RESTARTING in $left seconds. Press S to cancel."
        }
        $progress = ''
        if ([int]$s.Total -gt 0) {
            $done = [Math]::Max(0, [int]$s.Index - 1)
            $filled = [int][Math]::Floor(30 * $done / [int]$s.Total)
            $progress = '[{0}{1}]  update {2} of {3}' -f ('#' * $filled), ('.' * (30 - $filled)), $s.Index, $s.Total
        }

        $task = Get-ScheduledTask -TaskName $WorkerTask -ErrorAction SilentlyContinue
        if ($task -and $task.State -eq 'Running') { $idle = 0 } else { $idle++ }
        $warn = ''
        if ($idle -gt 40) { $warn = 'The background worker is not running. Press G to resume.' }

        Show-Lines @(
            '',
            '  WINDOWS UPDATE',
            '',
            "  $($spin[$tick % 4])  $status",
            "     $($s.Title)",
            "     $progress",
            '',
            ('     Time on this step: {0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($elapsed.TotalHours), $elapsed.Minutes, $elapsed.Seconds),
            "     Pass: $($s.Pass)    Restarts: $($s.Reboots)    Installed: $(@($s.Installed).Count)",
            '',
            '     Large updates can sit on one step for 30 minutes or more.',
            '     While the spinner moves, this window is alive.',
            '     Closing this window does NOT stop updating.',
            '     Press S to stop after the current update.',
            "     $warn",
            ''
        )

        if ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true).Key.ToString()
            if ($key -eq 'S') { New-Item -ItemType File -Path $StopFile -Force | Out-Null }
            if ($key -eq 'G') { Start-ScheduledTask -TaskName $WorkerTask -ErrorAction SilentlyContinue; $idle = 0 }
        }
        if (Test-Path $StopFile) { $Host.UI.RawUI.WindowTitle = 'Windows Update - stopping...' }
        else { $Host.UI.RawUI.WindowTitle = 'Windows Update Progress' }
        $tick++
        Start-Sleep -Milliseconds 250
    }
}

# ---------------------------------------------------------------- start

function Open-Viewer {
    $arg = '"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" -Mode Viewer' -f $PsExe, $Script
    Start-Process -FilePath 'conhost.exe' -ArgumentList $arg
    Write-Host ''
    Write-Host 'Progress is shown in a separate window. This one will close.'
    Start-Sleep -Seconds 3
}

function Invoke-Setup {
    if (Test-Path $StateFile) { Open-Viewer; return }

    Write-Host ''
    Write-Host 'Windows Update - install everything' -ForegroundColor Cyan
    Write-Host ''
    Write-Host 'This installs all updates, including new Windows versions that are offered.'
    Write-Host 'The PC WILL RESTART on its own, possibly several times.'
    Write-Host 'Save your work and plug in the power cable.'
    Write-Host ''
    $battery = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
    if ($battery | Where-Object { $_.BatteryStatus -eq 1 }) {
        Write-Host 'WARNING: this PC is running on battery.' -ForegroundColor Yellow
    }
    do { $a = (Read-Host 'Include driver updates? (y/N)').Trim().ToLower() } until (@('', 'y', 'n') -contains $a)
    $drivers = ($a -eq 'y')
    if ((Read-Host 'Start now? (Y/n)').Trim().ToLower() -eq 'n') { return }

    Install-Tool $drivers
    Open-Viewer
}

try {
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
        throw ('Windows is restricting PowerShell scripts on this PC (usually Smart App Control or a ' +
               'company policy). Check Windows Security > App & browser control > Smart App Control.')
    }
    if (-not $PSCommandPath) { throw 'Save this as a .ps1 file first, then right-click it > Run with PowerShell.' }

    if ($Mode -eq 'Worker') { Invoke-Worker; exit }

    $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
        if ($Mode) { $arg += " -Mode $Mode" }
        Start-Process -FilePath $PsExe -ArgumentList $arg -Verb RunAs
        exit
    }

    if ($Mode -eq 'Viewer') { Invoke-Viewer } else { Invoke-Setup }
} catch {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    if ($Mode -ne 'Worker') { Read-Host 'Press Enter to close' }
}
