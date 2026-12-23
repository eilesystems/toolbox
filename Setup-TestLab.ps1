<#
  Setup-TestLab.ps1
  Sets up a PC for the test lab. Asks for Basics or Full, then installs what's missing.

  HOW TO RUN: right-click this file > Run with PowerShell > choose 1 or 2 > click Yes.

  Copied from https://github.com/komorebidev/test-lab#first-time-setup
  Change it there first, then copy it here.
#>
& {
    param(
        [ValidateSet('Basics', 'Full')][string]$Mode,
        [switch]$Relaunched
    )

    # 0. Choose what to install
    if ($Relaunched -and $PSCommandPath) { Remove-Item -LiteralPath $PSCommandPath -ErrorAction SilentlyContinue }

    while (-not $Mode) {
        Write-Host "`n=== Test Lab setup ===" -ForegroundColor Cyan
        Write-Host "  1. Basics  winget, App Installer, Windows App, Prevent Computer Sleep"
        Write-Host "  2. Full    Basics + Azure VPN Client, WinSCP, DigiCert root certificates"
        switch ((Read-Host "Choose 1 or 2 (Q to quit)").Trim()) {
            '1' { $Mode = 'Basics' }
            '2' { $Mode = 'Full' }
            'q' { return }
        }
    }

    # 0.1 Restart in Windows PowerShell as administrator if needed (the script passes itself on)
    $IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $IsAdmin -or $PSVersionTable.PSEdition -eq 'Core') {
        if ($Relaunched) {
            Write-Host "Still not running as administrator. Stopping." -ForegroundColor Red
            return
        }
        $ScriptFile = Join-Path ([System.IO.Path]::GetTempPath()) "testlab-setup-$([guid]::NewGuid()).ps1"
        $OldModulePath = $env:PSModulePath
        try {
            Set-Content -LiteralPath $ScriptFile -Value $MyInvocation.MyCommand.ScriptBlock.ToString() -Encoding UTF8 -ErrorAction Stop
            $env:PSModulePath = $null   # stops PowerShell 7 modules leaking into Windows PowerShell
            Start-Process -FilePath "powershell.exe" -Verb RunAs -ErrorAction Stop -ArgumentList "-NoProfile -NoExit -ExecutionPolicy Bypass -File `"$ScriptFile`" -Mode $Mode -Relaunched"
            Write-Host "Continuing in the new administrator window." -ForegroundColor Green
        } catch {
            Remove-Item -LiteralPath $ScriptFile -ErrorAction SilentlyContinue
            Write-Host "Could not start as administrator: $($_.Exception.Message)" -ForegroundColor Red
        } finally {
            $env:PSModulePath = $OldModulePath
        }
        return
    }

    # 0.2 Settings for this window only
    try { Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction Stop } catch { Write-Verbose "Execution policy is set by group policy." }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    $Failed = New-Object System.Collections.Generic.List[string]

    function Get-WinGetPath {
        $Command = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($Command) { return $Command.Source }
        $Alias = Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\winget.exe"
        if (Test-Path -LiteralPath $Alias) { return $Alias }
    }

    function Install-WinGetPackage {
        param (
            [Parameter(Mandatory)][string]$PackageId,
            [Parameter(Mandatory)][string]$PackageName,
            [string]$Source = "winget"
        )
        Write-Host "`nChecking $PackageName..."
        & $WinGet list --id $PackageId --exact --source $Source --accept-source-agreements --disable-interactivity | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "$PackageName is already installed. Skipping." -ForegroundColor Green
            return
        }
        Write-Host "Installing $PackageName..."
        & $WinGet install --id $PackageId --exact --source $Source --silent --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Host
        $Code = $LASTEXITCODE
        # winget's codes for "already installed", "no newer version" and "newer version installed"
        $AlreadyInstalled = -1978335189, -1978335153, -1978335135, -1978334963, -1978334962
        if ($Code -eq 0) {
            Write-Host "$PackageName installed." -ForegroundColor Green
        } elseif ($Code -in $AlreadyInstalled) {
            Write-Host "$PackageName is already installed." -ForegroundColor Green
        } elseif ($Code -eq -1978334967) {
            Write-Host "$PackageName installed. Restart the PC to finish." -ForegroundColor Yellow
        } else {
            Write-Warning "$PackageName failed. Exit code: $Code"
            $Failed.Add($PackageName)
        }
    }

    # 1. Fix winget
    Write-Host "`n=== Fixing winget ===" -ForegroundColor Cyan
    try {
        if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue)) {
            Write-Host "Installing NuGet package provider..."
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -ErrorAction Stop | Out-Null
        }
        if (-not (Get-Module -Name Microsoft.WinGet.Client -ListAvailable)) {
            Write-Host "Installing Microsoft.WinGet.Client module..."
            Install-Module -Name Microsoft.WinGet.Client -Repository PSGallery -Scope AllUsers -Force -ErrorAction Stop
        }
        Import-Module Microsoft.WinGet.Client -ErrorAction Stop
        Write-Host "Installing or repairing winget..."
        Repair-WinGetPackageManager -Force -Latest -ErrorAction Stop
    } catch {
        Write-Warning "winget repair failed: $($_.Exception.Message)"
        $Failed.Add("winget repair")
    }

    $WinGet = Get-WinGetPath
    if ($WinGet) { & $WinGet --version | Out-Host }
    if (-not $WinGet -or $LASTEXITCODE -ne 0) {
        Write-Host "winget still doesn't work, so nothing else was installed. See 'Fix winget manually' in the README." -ForegroundColor Red
        return
    }

    # 2. Install applications
    Write-Host "`n=== Installing applications ($Mode) ===" -ForegroundColor Cyan

    # 2.1 Azure VPN Client
    if ($Mode -eq 'Full') { Install-WinGetPackage -PackageId "9NP355QT2SQB" -PackageName "Azure VPN Client" -Source "msstore" }

    # 2.2 App Installer
    Install-WinGetPackage -PackageId "Microsoft.AppInstaller" -PackageName "App Installer"

    # 2.3 Windows App
    Install-WinGetPackage -PackageId "Microsoft.WindowsApp" -PackageName "Windows App"

    # 2.4 WinSCP
    if ($Mode -eq 'Full') { Install-WinGetPackage -PackageId "WinSCP.WinSCP" -PackageName "WinSCP" }

    # 2.5 Prevent Computer Sleep
    Install-WinGetPackage -PackageId "VovSoft.PreventComputerSleep" -PackageName "Prevent Computer Sleep"

    # 3. Install DigiCert trusted root certificates
    if ($Mode -eq 'Full') {
        Write-Host "`n=== Installing DigiCert certificates ===" -ForegroundColor Cyan
        $Folder = "C:\tmp\DigiCertRoots"
        $Page = "https://knowledge.digicert.com/general-information/digicert-trusted-root-authority-certificates"
        $Installed = 0
        $Roots = 0
        try {
            New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop | Out-Null
            $Response = Invoke-WebRequest -Uri $Page -UseBasicParsing -ErrorAction Stop
            $Links = [regex]::Matches($Response.Content, '(?i)href=["'']([^"'']+\.(?:crt|cer|pem))["'']') |
                ForEach-Object { [System.Net.WebUtility]::HtmlDecode($_.Groups[1].Value) } |
                Select-Object -Unique

            foreach ($Link in $Links) {
                try {
                    $Uri = [uri]::new([uri]$Page, $Link)
                    $FilePath = Join-Path $Folder ([System.IO.Path]::GetFileName($Uri.AbsolutePath))
                    Invoke-WebRequest -Uri $Uri.AbsoluteUri -OutFile $FilePath -UseBasicParsing -ErrorAction Stop
                    $Cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($FilePath)
                    if ($Cert.Subject -ne $Cert.Issuer) { continue }   # only self-signed roots
                    $Roots++
                    if (Test-Path -Path "Cert:\LocalMachine\Root\$($Cert.Thumbprint)") {
                        Write-Host "Already installed: $($Cert.Subject)" -ForegroundColor Yellow
                    } else {
                        Import-Certificate -FilePath $FilePath -CertStoreLocation "Cert:\LocalMachine\Root" -ErrorAction Stop | Out-Null
                        Write-Host "Installed: $($Cert.Subject)" -ForegroundColor Green
                        $Installed++
                    }
                } catch {
                    Write-Warning "Skipped $Link : $_"
                }
            }
            if ($Roots -eq 0) { throw "No root certificates found on the DigiCert page." }
        } catch {
            Write-Warning "DigiCert certificates failed: $($_.Exception.Message)"
            $Failed.Add("DigiCert certificates")
        }

        # 4. Verify DigiCert certificates
        Write-Host "`n=== DigiCert certificate verification ===" -ForegroundColor Cyan
        Get-ChildItem -Path "Cert:\LocalMachine\Root" | Where-Object {
            $_.Issuer -like "*DigiCert*" -or $_.Subject -like "*DigiCert*"
        } | Format-Table Subject, Thumbprint, NotAfter -AutoSize | Out-Host
        Write-Host "New DigiCert root certificates installed: $Installed"
    }

    # 5. Summary
    Write-Host "`n=== $Mode setup finished ===" -ForegroundColor Cyan
    if ($Failed.Count) {
        Write-Host "Failed: $($Failed -join ', '). Run the script again to retry." -ForegroundColor Red
    } else {
        Write-Host "Everything installed." -ForegroundColor Green
    }
}
