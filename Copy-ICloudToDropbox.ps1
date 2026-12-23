<#
  Copy-ICloudToDropbox.ps1
  Copies an iCloud Drive folder to Dropbox with rclone. Installs rclone if it's missing.
  It only copies and checks. It never deletes anything in iCloud Drive or Dropbox.

  HOW TO RUN: right-click this file > Run with PowerShell. No administrator rights needed.

  rclone keeps your Apple sign-in in rclone.conf, hidden but not encrypted.
  Choose "Remove iCloud sign-in" in the menu when you're done.
#>
& {
    $ErrorActionPreference = 'Stop'

    function Test-Remote([string]$Name) {
        $remotes = @(rclone listremotes)
        if ($LASTEXITCODE -ne 0) { throw "rclone could not read its settings. Run 'rclone config' to see why." }
        return ($remotes -contains "${Name}:")
    }

    function Read-Default([string]$Prompt, [string]$Default) {
        $answer = (Read-Host "$Prompt [$Default]").Trim()
        if ($answer) { return $answer }
        return $Default
    }

    # Browse iCloud Drive by number. Returns the chosen folder path, or $null to quit.
    function Select-ICloudFolder {
        $path = ''
        while ($true) {
            Write-Host ''
            # Macs store some letters in two parts (accents, Japanese voiced marks). rclone lists
            # iCloud names that way but only finds them in the one-part form, so convert to that.
            $path = $path.Normalize([Text.NormalizationForm]::FormC)
            Write-Host "iCloud Drive/$path" -ForegroundColor Cyan
            $items = @(rclone lsf "icloud:$path")
            if ($LASTEXITCODE -ne 0) {
                if ($path) {
                    Write-Host 'Could not open that folder. Going back to the top.' -ForegroundColor Red
                    $path = ''
                    continue
                }
                throw "Could not read iCloud Drive. The sign-in lasts 30 days: run 'rclone config reconnect icloud:', then this script again."
            }
            $folders = @($items | Where-Object { $_.EndsWith('/') } | ForEach-Object { $_.TrimEnd('/') })
            $files = @($items | Where-Object { -not $_.EndsWith('/') })

            for ($i = 0; $i -lt $folders.Count; $i++) { Write-Host ('  {0,3}. {1}' -f ($i + 1), $folders[$i]) }
            if ($folders.Count -eq 0) { Write-Host '  (no folders in here)' }
            if ($files.Count -gt 0) {
                Write-Host "  Files here: $($files.Count)" -ForegroundColor DarkGray
                $files | Select-Object -First 5 | ForEach-Object { Write-Host "       $_" -ForegroundColor DarkGray }
                if ($files.Count -gt 5) { Write-Host '       ...' -ForegroundColor DarkGray }
            }

            Write-Host ''
            $help = 'Number = open'
            if ($path) { $help += ', C = copy this folder, B = back' }
            $answer = (Read-Host "$help, P = type a path, Q = quit").Trim()

            if ($answer -eq 'q') { return $null }
            if ($answer -eq 'c' -and $path) { return $path }
            if ($answer -eq 'b' -and $path) {
                $cut = $path.LastIndexOf('/')
                if ($cut -lt 0) { $path = '' } else { $path = $path.Substring(0, $cut) }
                continue
            }
            if ($answer -eq 'p') {
                $path = (Read-Host 'Path, e.g. Documents/Videos').Trim().Trim('/')
                continue
            }
            $number = 0
            if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $folders.Count) {
                if ($path) { $path = "$path/$($folders[$number - 1])" } else { $path = $folders[$number - 1] }
                continue
            }
            Write-Host 'Not one of the choices. Try again.' -ForegroundColor Yellow
        }
    }

    try {
        # Folder names in Japanese need UTF-8
        try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { Write-Verbose 'No console.' }

        # ---- 1. rclone ----
        if (-not (Get-Command rclone -ErrorAction SilentlyContinue)) {
            Write-Host 'rclone not found. Installing with winget...' -ForegroundColor Yellow
            if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
                throw 'winget is not available. Install rclone manually: https://rclone.org/downloads/'
            }
            winget install --id Rclone.Rclone -e --accept-package-agreements --accept-source-agreements | Out-Host
            $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                        [Environment]::GetEnvironmentVariable('Path', 'User')
            if (-not (Get-Command rclone -ErrorAction SilentlyContinue)) {
                throw 'rclone is still not found. If winget showed an error above, fix that first. Otherwise close this window and run the script again.'
            }
        }
        Write-Host "OK: $(@(rclone version)[0])" -ForegroundColor Green

        # ---- 2. Sign in to both services ----
        if (-not (Test-Remote 'icloud')) {
            Write-Host ''
            Write-Host 'iCloud is not set up yet. rclone will ask some questions. Answer like this:' -ForegroundColor Cyan
            Write-Host '  n                  new remote'
            Write-Host '  name               icloud'
            Write-Host '  Storage            iclouddrive'
            Write-Host '  service            press Enter'
            Write-Host '  apple_id           your Apple Account email'
            Write-Host '  password           y, then your normal Apple password twice'
            Write-Host '  advanced config    n'
            Write-Host '  2FA code           the code from your device, or sms'
            Write-Host '  keep this remote   y, then q to quit'
            Read-Host 'Press Enter to start' | Out-Null
            rclone config
            if (-not (Test-Remote 'icloud')) { throw "No remote called 'icloud' was made. Run this script again to retry." }
        }
        if (-not (Test-Remote 'dropbox')) {
            Write-Host ''
            Write-Host 'Dropbox is not set up yet. Approve rclone in the browser window that opens.' -ForegroundColor Cyan
            rclone config create dropbox dropbox | Out-Null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Remote 'dropbox')) { throw 'Dropbox sign-in failed. Run this script again to retry.' }
        }

        # ---- 3. Choose folders ----
        $from = Select-ICloudFolder
        if (-not $from) { return }
        $to = (Read-Default 'Dropbox folder to copy into' $from).Trim('/')
        $source = "icloud:$from"
        $target = "dropbox:$to"

        $json = rclone size $source --json
        if ($LASTEXITCODE -ne 0) { throw "Could not read $source. Check the folder name." }
        $size = "$json" | ConvertFrom-Json
        if ($size.count -eq 0) { throw "$source is empty, so there is nothing to copy." }
        Write-Host ("{0} files, {1:N1} GB: {2} -> {3}" -f $size.count, ($size.bytes / 1GB), $source, $target) -ForegroundColor Green

        $logFolder = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'rclone-logs'
        New-Item -ItemType Directory -Path $logFolder -Force | Out-Null

        # ---- 4. Menu ----
        while ($true) {
            Write-Host ''
            Write-Host '  1. Preview                 shows what would be copied'
            Write-Host '  2. Copy                    skips files already copied'
            Write-Host '  3. Check                   compares names and sizes'
            Write-Host '  4. Full check              compares contents, downloads everything from both'
            Write-Host '  5. Remove iCloud sign-in   from this PC only, when you are done'
            $choice = (Read-Host 'Choose 1 to 5 (Q to quit)').Trim().ToLower()
            if ($choice -eq 'q') { return }
            if ($choice -notin '1', '2', '3', '4', '5') { continue }

            if ($choice -eq '5') {
                rclone config delete icloud
                if ($LASTEXITCODE -eq 0) { Write-Host 'iCloud sign-in removed. Your files were not touched.' -ForegroundColor Green; return }
                Write-Host 'Could not remove it.' -ForegroundColor Red
                continue
            }

            $log = Join-Path $logFolder ('icloud-to-dropbox-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
            $logging = '--progress', '--log-file', $log, '--log-level', 'INFO'

            if ($choice -eq '1') {
                rclone copy $source $target --dry-run
                if ($LASTEXITCODE -eq 0) { Write-Host 'Preview only. Nothing was copied.' -ForegroundColor Green }
                else { Write-Host 'Preview failed. See the error above.' -ForegroundColor Red }
            }
            elseif ($choice -eq '2') {
                $limit = (Read-Host 'Speed limit, e.g. 4M (Enter for none)').Trim()
                $extra = @()
                if ($limit) { $extra = '--bwlimit', $limit }
                Write-Host 'Keep the PC awake until this finishes.' -ForegroundColor Yellow
                rclone copy $source $target --transfers 2 --checkers 4 --retries 5 --retries-sleep 30s --low-level-retries 20 @extra @logging
                if ($LASTEXITCODE -eq 0) { Write-Host 'Copy finished. Now choose 3 to check it.' -ForegroundColor Green }
                else { Write-Host 'Copy stopped with errors. Choose 2 again to continue.' -ForegroundColor Red }
                Write-Host "Log: $log"
            }
            else {
                # iCloud Drive gives no checksums, so the quick check can only compare sizes
                $how = '--size-only'
                if ($choice -eq '4') { $how = '--download' }
                rclone check $source $target --one-way $how @logging
                if ($LASTEXITCODE -eq 0) { Write-Host 'OK: every file matches.' -ForegroundColor Green }
                else { Write-Host 'NOT OK: files are missing or different. Do not delete anything from iCloud Drive.' -ForegroundColor Red }
                Write-Host "Log: $log"
            }
        }
    } catch {
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        Read-Host 'Press Enter to close' | Out-Null
    }
}
