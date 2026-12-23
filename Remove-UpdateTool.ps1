<#
  Remove-UpdateTool.ps1
  Removes everything Update-Windows.ps1 installed. Installed Windows updates are kept.

  HOW TO RUN: right-click this file > Run with PowerShell > click Yes.
#>
$ErrorActionPreference = 'Stop'

try {
    $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        if (-not $PSCommandPath) { throw 'Save this as a .ps1 file first.' }
        Start-Process powershell.exe -Verb RunAs -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath)
        exit
    }

    $root     = Join-Path $env:ProgramData 'FreshUpdate'
    $shortcut = Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'Windows Update Progress.lnk'
    $names    = 'FreshUpdate-Worker', 'FreshUpdate-Viewer'

    function Get-Leftovers {
        foreach ($n in $names) {
            if (Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue) { "Scheduled task: $n" }
        }
        if (Test-Path $root)     { "Folder: $root" }
        if (Test-Path $shortcut) { "Shortcut: $shortcut" }
    }

    $found = @(Get-Leftovers)
    if ($found.Count -eq 0) {
        Write-Host 'Nothing to remove. This PC is clean.' -ForegroundColor Green
    } else {
        Write-Host 'Found:'
        $found | ForEach-Object { Write-Host "  $_" }
        Write-Host ''
        Write-Host 'This also stops any update run in progress.'
        if ((Read-Host 'Remove all of this? (y/N)').Trim().ToLower() -eq 'y') {
            foreach ($n in $names) {
                Stop-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue
            }
            $log = Join-Path $root 'update.log'
            if ((Test-Path $log) -and ((Read-Host 'Keep a copy of the log on your desktop? (y/N)').Trim().ToLower() -eq 'y')) {
                Copy-Item $log (Join-Path ([Environment]::GetFolderPath('Desktop')) 'windows-update-log.txt') -Force
            }
            Remove-Item $shortcut -Force -ErrorAction SilentlyContinue
            if (Test-Path $root) {
                Set-Location $env:SystemRoot
                Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
            }
            $left = @(Get-Leftovers)
            Write-Host ''
            if ($left.Count -eq 0) {
                Write-Host 'Removed. Restart the PC if an update was still installing.' -ForegroundColor Green
            } else {
                Write-Host 'Could not remove:' -ForegroundColor Red
                $left | ForEach-Object { Write-Host "  $_" }
                Write-Host 'Restart the PC and run this again.'
            }
        }
    }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
Read-Host 'Press Enter to close'
