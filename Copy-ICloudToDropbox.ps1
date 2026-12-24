<#
  Copy-ICloudToDropbox.ps1
  Copies an iCloud Drive folder to Dropbox with rclone. Installs rclone if it's missing.
  It never changes or deletes anything in iCloud Drive. In Dropbox, it only deletes if you
  choose "Clear Dropbox folder", and then only the folder you picked.

  HOW TO RUN: right-click this file > Run with PowerShell. No administrator rights needed.

  "Copy" checks Dropbox against iCloud Drive before and after, and replaces files that don't match.

  rclone keeps your Apple sign-in in rclone.conf, hidden but not encrypted.
  Choose "Remove iCloud sign-in" in the menu when you're done.
#>
& {
    $ErrorActionPreference = 'Stop'

    # The commit this version came from. A file can't hold its own commit number, so after
    # each change: commit it, put that commit's number here and in index.html, commit again.
    $version = 'b357d4f (2026-12-24)'
    Write-Host "Copy-ICloudToDropbox, version $version" -ForegroundColor DarkGray

    # Dropbox refuses these system files, so leave them out everywhere
    $skip = '--ignore-case', '--exclude', '.DS_Store', '--exclude', 'desktop.ini', '--exclude', 'Thumbs.db'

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

    function Get-FolderSize([string]$Remote) {
        $json = rclone size $Remote --json @skip
        if ($LASTEXITCODE -ne 0) { throw "Could not read $Remote. Check the folder name." }
        $result = "$json" | ConvertFrom-Json
        if ($result.count -eq 0) { throw "$Remote is empty, so there is nothing to copy." }
        return $result
    }

    # Explains where the copy will go, using the folder that was picked. Returns the Dropbox path.
    function Read-DropboxFolder([string]$Picked) {
        $name = $Picked.Substring($Picked.LastIndexOf('/') + 1)
        $other = $name
        if ($other -eq $Picked) { $other = "Backup/$name" }

        Write-Host ''
        Write-Host 'Where should it go in Dropbox?' -ForegroundColor Cyan
        Write-Host '  Press Enter to keep the same path:'
        Write-Host "      Dropbox/$Picked/" -ForegroundColor Green
        Write-Host "  Or type a different one. For example, $other gives you:"
        Write-Host "      Dropbox/$other/" -ForegroundColor Green
        Write-Host '  Subfolders and file names stay the same. Missing folders are created.'
        Write-Host '  Give the same answer every time you run this, or everything is uploaded again.'

        $answer = (Read-Default 'Dropbox folder' $Picked) -replace '^/*Dropbox/', ''
        return $answer.Trim('/').Normalize([Text.NormalizationForm]::FormC)
    }

    # Compares what is left to upload with the free space. Returns $false if the user stops.
    function Test-DropboxSpace($Size, [string]$Target, [string]$LogFolder) {
        Write-Host 'Checking Dropbox space...'
        $quiet = '--log-file', (Join-Path $LogFolder 'space-check.log')

        # Files from an earlier run are already there. A folder that doesn't exist yet counts as 0.
        $there = 0
        $json = rclone size $Target --json @skip @quiet
        if ($LASTEXITCODE -eq 0) { $there = ("$json" | ConvertFrom-Json).bytes }
        $needed = [Math]::Max(0, $Size.bytes - $there)

        $free = $null
        $json = rclone about dropbox: --json @quiet
        if ($LASTEXITCODE -eq 0) { $free = ("$json" | ConvertFrom-Json).free }
        if ($null -eq $free) {
            Write-Host 'Dropbox did not report its free space. Check it on dropbox.com before you copy.' -ForegroundColor Yellow
            return $true
        }

        Write-Host ('  Already in that folder:  {0,10:N2} GB' -f ($there / 1GB))
        Write-Host ('  Left to upload, about:   {0,10:N2} GB' -f ($needed / 1GB))
        Write-Host ('  Free in Dropbox:         {0,10:N2} GB' -f ($free / 1GB))
        if ($needed -le $free) {
            Write-Host 'OK: it fits.' -ForegroundColor Green
            return $true
        }
        Write-Host ('NOT ENOUGH SPACE: about {0:N2} GB short. The copy would stop partway.' -f (($needed - $free) / 1GB)) -ForegroundColor Red
        return ((Read-Host 'Continue anyway? (y/N)').Trim() -eq 'y')
    }

    # Compares every file in iCloud Drive with Dropbox. Only reads, never changes anything.
    # Full:  compares contents. Dropbox keeps a fingerprint of every file. rclone reads the file from
    #        iCloud Drive, works out the same fingerprint and compares. Files it has already read on
    #        this PC, during a copy or a check, are remembered and not read again.
    # Quick: compares names and sizes only.
    function Compare-Folders([string]$From, [string]$To, [bool]$Full, [string]$LogFolder) {
        $base = Join-Path $LogFolder ('check-{0}' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
        $lists = '--match', "$base-same.txt", '--differ', "$base-different.txt", '--missing-on-dst', "$base-missing.txt", '--error', "$base-unreadable.txt"
        if ($Full) { $left = "icloudcheck:$From"; $how = '--hasher-auto-size', '1P' }
        else { $left = "icloud:$From"; $how = @('--size-only') }
        rclone check $left "dropbox:$To" --one-way --checkers 8 @how @skip @lists --progress --log-file "$base.log" --log-level NOTICE | Out-Host
        $code = $LASTEXITCODE

        $r = @{ Log = "$base.log" }
        foreach ($name in 'same', 'different', 'missing', 'unreadable') {
            $r[$name] = @(if (Test-Path -LiteralPath "$base-$name.txt") { Get-Content -LiteralPath "$base-$name.txt" -Encoding UTF8 | Where-Object { $_ } })
        }
        # A file whose fingerprint couldn't be compared must never count as good
        $r.unproven = [bool]((Test-Path -LiteralPath $r.Log) -and (Select-String -LiteralPath $r.Log -Pattern 'could not be checked' -Quiet))
        $problems = $r.different.Count + $r.missing.Count + $r.unreadable.Count
        $r.ok = ($code -eq 0 -and $problems -eq 0 -and $r.same.Count -gt 0 -and -not $r.unproven)
        $r.failed = ($code -ne 0 -and $problems -eq 0 -and -not $r.unproven)
        return $r
    }

    function Show-Comparison($Result, [bool]$Full) {
        $word = 'same size'
        if ($Full) { $word = 'same contents' }
        Write-Host ('  Match ({0}):  {1}' -f $word, $Result.same.Count)
        Write-Host ('  Different:              {0}' -f $Result.different.Count)
        Write-Host ('  Not in Dropbox:         {0}' -f $Result.missing.Count)
        Write-Host ('  Could not be read:      {0}' -f $Result.unreadable.Count)
        @($Result.different) + @($Result.unreadable) | Select-Object -First 10 | ForEach-Object { Write-Host "      $_" -ForegroundColor Yellow }
        if ($Result.unproven) { Write-Host '  Some files could not be read, so their contents are not proven. They may be counted as a match above.' -ForegroundColor Red }
        if ($Result.failed) { Write-Host '  The check itself did not finish.' -ForegroundColor Red }
        Write-Host "  Log: $($Result.Log)" -ForegroundColor DarkGray
    }

    # Uploads the listed files again, even if they look the same. Dropbox keeps the old version until
    # the new one has fully arrived.
    function Repair-Files([string]$From, [string]$To, $Names, [string]$LogFolder) {
        $list = Join-Path $LogFolder ('repair-{0}.txt' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
        $lines = [string[]]@($Names | ForEach-Object { $_.Normalize([Text.NormalizationForm]::FormC) })
        [IO.File]::WriteAllLines($list, $lines, (New-Object Text.UTF8Encoding $false))
        rclone copy "icloudcheck:$From" "dropbox:$To" --files-from-raw $list --ignore-times --transfers 4 --retries 5 --retries-sleep 30s --low-level-retries 20 --progress --log-file "$list.log" --log-level INFO | Out-Host
    }

    # The only place in this script that deletes files. It takes a path inside Dropbox, never a
    # full address, so there is no way to pass it iCloud. Every doubt means stop.
    function Clear-DropboxFolder([string]$Folder, [string]$LogFolder) {
        $parts = $Folder -split '[/\\]'
        if (-not $Folder.Trim() -or $parts -contains '' -or $parts -contains '.' -or $parts -contains '..') {
            Write-Host 'Stopped: this only clears a named folder, never your whole Dropbox.' -ForegroundColor Red
            return
        }
        # Make sure the connection called "dropbox" really is Dropbox
        $kind = @(rclone listremotes --long) | Where-Object { $_ -match '^dropbox:\s+dropbox\s*$' }
        if (-not $kind) {
            Write-Host 'Stopped: the connection called "dropbox" is not a Dropbox account.' -ForegroundColor Red
            return
        }

        $quiet = '--log-file', (Join-Path $LogFolder 'clear-folder.log')
        $json = rclone size "dropbox:$Folder" --json @quiet
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Nothing to clear: Dropbox/$Folder does not exist yet, or could not be read." -ForegroundColor Yellow
            return
        }
        $found = "$json" | ConvertFrom-Json

        Write-Host ''
        Write-Host 'This deletes a folder in DROPBOX, with everything in it:' -ForegroundColor Red
        Write-Host "      Dropbox/$Folder/" -ForegroundColor Red
        Write-Host ('      {0} files, {1:N2} GB' -f $found.count, ($found.bytes / 1GB)) -ForegroundColor Red
        Write-Host '  iCloud Drive is not touched.'
        Write-Host '  You can restore it on dropbox.com, under Deleted files, for 30 days or more.'
        if ((Read-Host 'Type DELETE in capitals to go ahead. Anything else cancels').Trim() -cne 'DELETE') {
            Write-Host 'Cancelled. Nothing was deleted.' -ForegroundColor Green
            return
        }
        rclone purge "dropbox:$Folder"
        if ($LASTEXITCODE -eq 0) { Write-Host 'Dropbox folder cleared. Choose 2 to start a fresh copy.' -ForegroundColor Green }
        else { Write-Host 'Could not delete everything. See the error above, then try again.' -ForegroundColor Red }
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

        # A second view of icloud: that remembers each file's Dropbox-style fingerprint. Made for this
        # window only, and nothing is written to rclone.conf.
        $env:RCLONE_CONFIG_ICLOUDCHECK_TYPE = 'hasher'
        $env:RCLONE_CONFIG_ICLOUDCHECK_REMOTE = 'icloud:'
        $env:RCLONE_CONFIG_ICLOUDCHECK_HASHES = 'dropbox'
        $env:RCLONE_CONFIG_ICLOUDCHECK_MAX_AGE = 'off'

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
        $to = Read-DropboxFolder $from
        $source = "icloud:$from"
        $target = "dropbox:$to"
        Write-Host ''
        Write-Host "iCloud Drive/$from -> Dropbox/$to" -ForegroundColor Green

        $logFolder = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'rclone-logs'
        New-Item -ItemType Directory -Path $logFolder -Force | Out-Null

        # Size and space check. Can be skipped, because counting a big folder is slow
        $size = $null
        $answer = (Read-Host 'Check the folder size and free space in Dropbox? (Enter = yes, S = skip)').Trim()
        if ($answer -eq 's') {
            Write-Host 'Skipped. If Dropbox fills up, the copy stops with an error.' -ForegroundColor Yellow
        } else {
            Write-Host 'Counting files in iCloud Drive. A big folder can take a few minutes...'
            $size = Get-FolderSize $source
            Write-Host ('  Files: {0}   Size: {1:N2} GB' -f $size.count, ($size.bytes / 1GB))
            if (-not (Test-DropboxSpace $size $target $logFolder)) { return }
        }

        # ---- 4. Menu ----
        while ($true) {
            Write-Host ''
            Write-Host '  1. Preview                 shows what would be copied'
            Write-Host '  2. Copy                    checks before, copies, repairs, checks after'
            Write-Host '  3. Quick check             compares names and sizes'
            Write-Host '  4. Full check              compares contents, reads files from iCloud Drive once'
            Write-Host '  5. Remove iCloud sign-in   from this PC only, when you are done'
            Write-Host '  6. Clear Dropbox folder    deletes the copy in Dropbox, never iCloud Drive'
            $choice = (Read-Host 'Choose 1 to 6 (Q to quit)').Trim().ToLower()
            if ($choice -eq 'q') { return }
            if ($choice -notin '1', '2', '3', '4', '5', '6') { continue }
            if ($choice -eq '6') { Clear-DropboxFolder $to $logFolder; continue }

            if ($choice -eq '5') {
                rclone config delete icloud
                if ($LASTEXITCODE -eq 0) { Write-Host 'iCloud sign-in removed. Your files were not touched.' -ForegroundColor Green; return }
                Write-Host 'Could not remove it.' -ForegroundColor Red
                continue
            }

            $log = Join-Path $logFolder ('icloud-to-dropbox-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
            $logging = '--progress', '--log-file', $log, '--log-level', 'INFO'

            if ($choice -eq '1') {
                rclone copy $source $target --dry-run @skip
                if ($LASTEXITCODE -eq 0) { Write-Host 'Preview only. Nothing was copied.' -ForegroundColor Green }
                else { Write-Host 'Preview failed. See the error above.' -ForegroundColor Red }
            }
            elseif ($choice -eq '2') {
                Write-Host 'How should it check your files, before and after?' -ForegroundColor Cyan
                Write-Host '   F   Full: compares contents. The only way to prove nothing is corrupted.'
                Write-Host '       Reads files that are already in Dropbox from iCloud Drive again, once per PC.'
                Write-Host '   Q   Quick: names and sizes. Finds missing and half-copied files, not damaged ones.'
                do { $kind = Read-Default 'F or Q' 'F' } until ($kind -in 'f', 'q')
                $full = ($kind -eq 'f')
                Write-Host 'How many files at once?' -ForegroundColor Cyan
                Write-Host '   4   slow connection'
                Write-Host '   8   good for most'
                Write-Host '  16   fast network, such as a cloud VM. Go back to 8 if you see too_many_requests'
                do { $files = Read-Default '4, 8 or 16' '8' } until ($files -in '4', '8', '16')
                $limit = (Read-Host 'Speed limit, e.g. 4M (Enter for none)').Trim()
                $extra = @()
                if ($limit) { $extra = '--bwlimit', $limit }
                Write-Host 'Keep the PC awake until this finishes.' -ForegroundColor Yellow

                # Before: find files in Dropbox that don't match, and replace them
                rclone lsf $target --max-depth 1 --log-file (Join-Path $logFolder 'before.log') | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Host "`n--- 1 of 3: checking what is already in Dropbox ---" -ForegroundColor Cyan
                    $before = Compare-Folders $from $to $full $logFolder
                    Show-Comparison $before $full
                    if ($before.failed) {
                        Write-Host 'Stopped before copying, because the check did not finish. Choose 2 to try again.' -ForegroundColor Red
                        continue
                    }
                    if ($before.different.Count) {
                        Write-Host "Replacing $($before.different.Count) files that don't match..." -ForegroundColor Yellow
                        Repair-Files $from $to $before.different $logFolder
                    }
                }
                else { Write-Host "`nNothing in that Dropbox folder yet, so there is nothing to check first." }

                # Copy. Reading through icloudcheck: records each file's fingerprint on the way
                Write-Host "`n--- 2 of 3: copying ---" -ForegroundColor Cyan
                rclone copy "icloudcheck:$from" $target --transfers $files --checkers 16 --retries 5 --retries-sleep 30s --low-level-retries 20 @skip @extra @logging
                if ($LASTEXITCODE -ne 0) { Write-Host "Some files had errors. The next check shows which. Log: $log" -ForegroundColor Yellow }

                # After: compare everything again, and try once more to fix what is wrong
                Write-Host "`n--- 3 of 3: checking the result ---" -ForegroundColor Cyan
                $after = Compare-Folders $from $to $full $logFolder
                $wrong = @($after.different) + @($after.missing)
                if (-not $after.failed -and $wrong.Count) {
                    Write-Host "$($wrong.Count) files are not right yet. Copying them again..." -ForegroundColor Yellow
                    Repair-Files $from $to $wrong $logFolder
                    $after = Compare-Folders $from $to $full $logFolder
                }
                Show-Comparison $after $full
                if ($after.ok -and $full) { Write-Host 'VERIFIED: every file in Dropbox has the same contents as in iCloud Drive.' -ForegroundColor Green }
                elseif ($after.ok) { Write-Host 'OK: every file is there with the right size. Choose 4 to compare contents too.' -ForegroundColor Green }
                else { Write-Host 'NOT OK: do not delete anything from iCloud Drive. Choose 2 to continue where it stopped.' -ForegroundColor Red }
            }
            else {
                $full = ($choice -eq '4')
                $result = Compare-Folders $from $to $full $logFolder
                Show-Comparison $result $full
                if ($result.ok -and $full) { Write-Host 'VERIFIED: every file in Dropbox has the same contents as in iCloud Drive.' -ForegroundColor Green }
                elseif ($result.ok) { Write-Host 'OK: every file is there with the right size. Choose 4 to compare contents too.' -ForegroundColor Green }
                else { Write-Host 'NOT OK: do not delete anything from iCloud Drive. Choose 2 to fix it.' -ForegroundColor Red }
            }
        }
    } catch {
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        Read-Host 'Press Enter to close' | Out-Null
    } finally {
        Remove-Item Env:RCLONE_CONFIG_ICLOUDCHECK_* -ErrorAction SilentlyContinue
    }
}
