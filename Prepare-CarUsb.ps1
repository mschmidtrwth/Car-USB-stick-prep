<#
.SYNOPSIS
    Prepares a USB stick for an older car head unit (written for a Ford Focus).

.DESCRIPTION
    1. Checks for ffmpeg/ffprobe and offers to install them with winget.
    2. Lets you pick a USB drive. The Windows disk, the disk holding the work
       folder and anything that looks like an external HDD/SSD cannot be picked.
    3. Reports whether the stick is USB 2.0 or USB 3.x (warning only).
    4. Scans the files. Audio the head unit can't play (FLAC, OGG, Opus, ALAC,
       HE-AAC, WMA Pro/Lossless, 24-bit or >48 kHz WAV, ...) is marked for
       conversion to MP3 or AAC.
    5. If the stick isn't FAT32 on an MBR partition table: backs everything up
       to the work folder, verifies the backup, converts, reformats, and copies
       everything back in sorted order (many head units play files in the order
       they were written). Otherwise converts in place and moves the originals
       to the work folder.

    Nothing on the stick is erased before a verified backup exists, and the
    work folder is never deleted automatically.

.PARAMETER TargetFormat
    Format to convert unsupported audio to: mp3 or aac (.m4a). Asked if omitted.

.PARAMETER Bitrate
    Constant bitrate for converted files, e.g. 192k or 256k. Default 256k.

.PARAMETER KeepFormats
    Formats the head unit plays, which are left alone. Default: mp3,wma,aac,wav.
    Drop one if the car turns out not to like it, e.g. -KeepFormats mp3,wma

.PARAMETER WorkDir
    Where backups, converted files and logs go. Default: %USERPROFILE%\CarUsbPrep

.PARAMETER MaxPartitionGB
    Size cap for a newly created FAT32 partition. Default 32, the largest FAT32
    volume Windows will format. Try smaller if the head unit dislikes big sticks.

.PARAMETER MaxDiskSizeGB
    Disks larger than this are refused as "probably an external hard drive".
    Default 128.

.PARAMETER AllowLargeOrFixedDisk
    Allow disks larger than -MaxDiskSizeGB, or that report themselves as HDD/SSD.

.PARAMETER ForceReformat
    Reformat even if the stick is already FAT32 on MBR. Useful when the car plays
    tracks in the wrong order: the rewrite puts files on the stick sorted.

.PARAMETER KeepJunk
    Keep macOS/Windows metadata files (._*, .DS_Store, Thumbs.db, .Trashes, ...)
    instead of removing them. Some head units list ._ files as broken tracks.

.PARAMETER AnalyzeOnly
    Show what would be done, then stop. Changes nothing.

.PARAMETER Label
    Volume label for a reformatted stick. Default: the current label, or MUSIC.

.PARAMETER FfmpegDir
    Folder containing ffmpeg.exe and ffprobe.exe, if they aren't on PATH.

.PARAMETER Jobs
    Number of files converted in parallel. Default: number of CPU cores.

.PARAMETER PauseAtEnd
    Wait for Enter before exiting (used by the .bat launcher).

.EXAMPLE
    .\Prepare-CarUsb.ps1 -AnalyzeOnly

.EXAMPLE
    .\Prepare-CarUsb.ps1 -TargetFormat mp3 -Bitrate 192k
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [ValidateSet('mp3', 'aac')]
    [string]$TargetFormat,

    [ValidatePattern('^\d{2,3}k$')]
    [string]$Bitrate = '256k',

    [string[]]$KeepFormats = @('mp3', 'wma', 'aac', 'wav'),

    [string]$WorkDir,

    [ValidateRange(1, 32)]
    [int]$MaxPartitionGB = 32,

    [ValidateRange(1, 100000)]
    [int]$MaxDiskSizeGB = 128,

    [switch]$AllowLargeOrFixedDisk,

    [switch]$ForceReformat,

    [switch]$KeepJunk,

    [switch]$AnalyzeOnly,

    [string]$Label,

    [string]$FfmpegDir,

    [ValidateRange(1, 64)]
    [int]$Jobs = [Math]::Max(1, [Environment]::ProcessorCount),

    [switch]$PauseAtEnd
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1.0

# ---------------------------------------------------------------------------
# State and constants
# ---------------------------------------------------------------------------

$script:BoundParams    = $PSBoundParameters
$script:ScriptPath     = $PSCommandPath
$script:Relaunched     = $false
$script:Recovery       = $null    # printed if the script stops after the point of no return
$script:Touched        = $false   # set right before the first change to the stick
$script:TranscriptOn   = $false
$script:Session        = $null    # work folder for this run
$script:DiscardSession = $false   # delete the session folder at exit (nothing was done)
$script:BitrateBps     = 0
$script:ProgressClock  = [System.Diagnostics.Stopwatch]::StartNew()

# Extensions the head unit can play, by format family. The codec inside is
# still checked (an .m4a can hold ALAC, a .wav can be 24-bit, ...).
$script:PlayableExt = @{ '.mp3' = 'mp3'; '.wma' = 'wma'; '.m4a' = 'aac'; '.aac' = 'aac'; '.wav' = 'wav' }

# Audio extensions that are always converted.
$script:ConvertExt = @('.flac', '.ogg', '.oga', '.opus', '.m4b', '.mp2', '.mpc', '.ape', '.wv', '.tta',
                       '.aif', '.aiff', '.aifc', '.caf', '.mka', '.ac3', '.dts', '.dsf', '.dff', '.spx',
                       '.amr', '.au')

$script:SkipDirs  = @('System Volume Information', '$RECYCLE.BIN', 'RECYCLER', 'RECYCLED')
$script:JunkDirs  = @('.Trashes', '.Spotlight-V100', '.fseventsd', '.TemporaryItems')
$script:JunkFiles = @('.DS_Store', 'Thumbs.db')

$script:Fat32MaxFileSize = 4GB - 1

# ---------------------------------------------------------------------------
# Output and small helpers
# ---------------------------------------------------------------------------

function Write-Step([string]$Text) { Write-Host ''; Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Info([string]$Text) { Write-Host "    $Text" }
function Write-Good([string]$Text) { Write-Host "    $Text" -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host "    WARNING: $Text" -ForegroundColor Yellow }

function Read-YesNo([string]$Question, [bool]$Default = $false) {
    $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $answer = "$(Read-Host "    $Question $hint")".Trim()
        if ($answer -eq '') { return $Default }
        if ($answer -match '^(y|yes)$') { return $true }
        if ($answer -match '^(n|no)$') { return $false }
    }
}

function Stop-Cancelled { throw (New-Object System.OperationCanceledException 'Cancelled - nothing was changed.') }

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB' -f ($Bytes / 1KB) }
    return '{0:N0} bytes' -f $Bytes
}

function Get-Sum($Items, [string]$Property) {
    $total = [long]0
    foreach ($i in $Items) { $total += [long]$i.$Property }
    $total
}

function Get-FirstLine([string]$Text) {
    if (-not $Text) { return '' }
    $line = ($Text -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1
    "$line".Trim()
}

# First meaningful line of ffmpeg/ffprobe stderr, without the file path and
# "[mov,mp4,... @ 0x1234]" prefixes.
function Get-ToolError([string]$StdErr, [string]$Path) {
    $line = Get-FirstLine $StdErr
    if ($Path -and $line.StartsWith("$($Path): ")) { $line = $line.Substring($Path.Length + 2) }
    ($line -replace '^\[[^\]]+ @ (0x)?[0-9a-fA-F]+\]\s*', '').Trim()
}

function Get-LetterString($Value) {
    if ($null -eq $Value) { return '' }
    $s = ([string]$Value).Trim([char]0, ' ')
    if ($s -match '^[A-Za-z]$') { return $s.ToUpperInvariant() }
    ''
}

function Write-ProgressThrottled([string]$Activity, [string]$Status, [double]$Percent) {
    if ($script:ProgressClock.ElapsedMilliseconds -lt 250) { return }
    $script:ProgressClock.Reset(); $script:ProgressClock.Start()
    Write-Progress -Activity $Activity -Status $Status -PercentComplete ([int][Math]::Min(100, [Math]::Max(0, $Percent)))
}

# Quotes one argument for a Windows command line (CommandLineToArgvW rules).
function ConvertTo-CommandLineArg([string]$Value) {
    if ($Value -and $Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $slashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq [char]'\') { $slashes++; continue }
        if ($ch -eq [char]'"') {
            [void]$sb.Append('\' * ($slashes * 2 + 1)); [void]$sb.Append('"'); $slashes = 0; continue
        }
        if ($slashes) { [void]$sb.Append('\' * $slashes); $slashes = 0 }
        [void]$sb.Append($ch)
    }
    [void]$sb.Append('\' * ($slashes * 2))
    [void]$sb.Append('"')
    $sb.ToString()
}

# Runs a console program and captures its output without letting stderr
# trip $ErrorActionPreference = 'Stop' (a Windows PowerShell 5.1 quirk).
function Invoke-Native([string]$FilePath, [string[]]$ArgumentList) {
    $ErrorActionPreference = 'Continue'
    $output = & $FilePath @ArgumentList 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($output | ForEach-Object { "$_" }) }
}

function New-PoolItem([string]$Exe, [string[]]$Arguments, [string]$Text, $Tag) {
    [pscustomobject]@{ Exe = $Exe; Arguments = $Arguments; Text = $Text; Tag = $Tag; ExitCode = $null; StdOut = ''; StdErr = '' }
}

# Runs external processes, at most $Throttle at a time. Fills in ExitCode,
# StdOut and StdErr on each item.
function Invoke-ProcessPool([object[]]$Items, [int]$Throttle, [string]$Activity, [switch]$EchoEach) {
    $total = $Items.Count
    if ($total -eq 0) { return }
    $queue = New-Object System.Collections.Queue
    foreach ($it in $Items) { $queue.Enqueue($it) }
    $running = New-Object System.Collections.ArrayList
    $finished = 0
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    try {
        while ($queue.Count -gt 0 -or $running.Count -gt 0) {
            while ($queue.Count -gt 0 -and $running.Count -lt $Throttle) {
                $it = $queue.Dequeue()
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $it.Exe
                $psi.Arguments = (@($it.Arguments | ForEach-Object { ConvertTo-CommandLineArg $_ }) -join ' ')
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.StandardOutputEncoding = $utf8
                $psi.StandardErrorEncoding = $utf8
                $proc = [System.Diagnostics.Process]::Start($psi)
                # Read both pipes asynchronously so a chatty process can't block on a full pipe.
                [void]$running.Add([pscustomobject]@{
                    Item = $it
                    Proc = $proc
                    Out  = $proc.StandardOutput.ReadToEndAsync()
                    Err  = $proc.StandardError.ReadToEndAsync()
                })
            }
            $anyDone = $false
            for ($i = $running.Count - 1; $i -ge 0; $i--) {
                $r = $running[$i]
                if (-not $r.Proc.HasExited) { continue }
                $anyDone = $true
                $r.Proc.WaitForExit()
                $r.Item.ExitCode = $r.Proc.ExitCode
                $r.Item.StdOut = $r.Out.Result
                $r.Item.StdErr = $r.Err.Result
                $r.Proc.Dispose()
                $running.RemoveAt($i)
                $finished++
                if ($EchoEach) {
                    $line = '    [{0}/{1}] {2}' -f $finished, $total, $r.Item.Text
                    if ($r.Item.ExitCode -eq 0) { Write-Host $line }
                    else { Write-Host "$line  -- FAILED: $(Get-FirstLine $r.Item.StdErr)" -ForegroundColor Yellow }
                }
                Write-ProgressThrottled $Activity "$finished of $total" (100.0 * $finished / $total)
            }
            if (-not $anyDone) { Start-Sleep -Milliseconds 50 }
        }
    }
    finally {
        foreach ($r in @($running)) { try { if (-not $r.Proc.HasExited) { $r.Proc.Kill() } } catch { } }
        Write-Progress -Activity $Activity -Completed
    }
}

# ---------------------------------------------------------------------------
# Startup: platform, elevation, settings
# ---------------------------------------------------------------------------

function Test-IsWindows { $env:OS -eq 'Windows_NT' }

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Restart-Elevated {
    Write-Info 'Administrator rights are needed to format drives. Asking Windows for permission...'
    $argList = New-Object System.Collections.Generic.List[string]
    foreach ($a in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:ScriptPath)) { $argList.Add($a) }
    foreach ($kv in $script:BoundParams.GetEnumerator()) {
        if ($kv.Key -eq 'PauseAtEnd') { continue }
        $v = $kv.Value
        if ($v -is [System.Management.Automation.SwitchParameter]) {
            if ($v.IsPresent) { $argList.Add("-$($kv.Key)") }
            continue
        }
        if ($kv.Key -in 'WorkDir', 'FfmpegDir') {
            # The elevated window starts in another folder, so make paths absolute.
            $v = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath([string]$v)
        }
        $argList.Add("-$($kv.Key)")
        $argList.Add((@($v) -join ','))
    }
    $argList.Add('-PauseAtEnd')
    $cmdLine = (@($argList) | ForEach-Object { ConvertTo-CommandLineArg $_ }) -join ' '
    $exe = (Get-Process -Id $PID).Path
    try {
        Start-Process -FilePath $exe -Verb RunAs -ArgumentList $cmdLine | Out-Null
    }
    catch {
        throw 'Administrator rights were not granted. Accept the Windows prompt, or right-click the .bat file and choose "Run as administrator".'
    }
    $script:Relaunched = $true
    Write-Info 'Continuing in the new window.'
}

function Initialize-Settings {
    $formats = @($KeepFormats | ForEach-Object { "$_" -split '[,; ]+' } | Where-Object { $_ } | ForEach-Object { $_.Trim().ToLowerInvariant() })
    foreach ($f in $formats) {
        if ($f -notin 'mp3', 'wma', 'aac', 'wav') { throw "Unknown -KeepFormats entry '$f' (allowed: mp3, wma, aac, wav)." }
    }
    if (-not ($formats -contains 'mp3' -or $formats -contains 'aac')) {
        throw '-KeepFormats must include mp3 or aac, the formats this script converts to.'
    }
    $script:KeepFormats = $formats
    if ($TargetFormat -and $formats -notcontains $TargetFormat) {
        throw "-TargetFormat $TargetFormat is not in -KeepFormats ($($formats -join ','))."
    }

    if (-not $WorkDir) {
        $base = if ($env:USERPROFILE) { $env:USERPROFILE } else { [IO.Path]::GetTempPath() }
        $script:WorkDir = Join-Path $base 'CarUsbPrep'
    }
    $script:WorkDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkDir)
    $script:BitrateBps = [int]($Bitrate.TrimEnd('k', 'K')) * 1000
}

# ---------------------------------------------------------------------------
# ffmpeg
# ---------------------------------------------------------------------------

function Find-FFmpegPair {
    $dirs = New-Object System.Collections.Generic.List[string]
    if ($FfmpegDir) { $dirs.Add($FfmpegDir) }
    $cmd = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $dirs.Add((Split-Path -Parent $cmd.Source)) }
    if ($env:LOCALAPPDATA) { $dirs.Add((Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links')) }
    $packageRoots = @()
    if ($env:LOCALAPPDATA) { $packageRoots += Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages' }
    if ($env:ProgramFiles) { $packageRoots += Join-Path $env:ProgramFiles 'WinGet\Packages' }
    foreach ($root in $packageRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($pkg in @(Get-ChildItem -LiteralPath $root -Directory -Filter 'Gyan.FFmpeg*' -ErrorAction SilentlyContinue)) {
            foreach ($exe in @(Get-ChildItem -LiteralPath $pkg.FullName -Recurse -Filter 'ffmpeg.exe' -ErrorAction SilentlyContinue)) {
                $dirs.Add($exe.DirectoryName)
            }
        }
    }
    foreach ($d in $dirs) {
        $ff = Join-Path $d 'ffmpeg.exe'
        $fp = Join-Path $d 'ffprobe.exe'
        if ((Test-Path -LiteralPath $ff) -and (Test-Path -LiteralPath $fp)) {
            return [pscustomobject]@{ FFmpeg = $ff; FFprobe = $fp; HasLame = $false }
        }
    }
    $null
}

function Find-FFmpeg {
    $tools = Find-FFmpegPair
    if (-not $tools) {
        Write-Warn 'ffmpeg/ffprobe not found.'
        $winget = Get-Command winget.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $winget) {
            throw ('ffmpeg is required. Install it (e.g. a build from https://www.gyan.dev/ffmpeg/builds/), then run ' +
                   'again with -FfmpegDir <folder containing ffmpeg.exe and ffprobe.exe>.')
        }
        if (-not (Read-YesNo 'Install ffmpeg now with winget (package Gyan.FFmpeg)?' $true)) {
            throw 'ffmpeg is required. Install it and run the script again.'
        }
        & $winget.Source install --id Gyan.FFmpeg --exact --accept-source-agreements --accept-package-agreements
        # winget updates PATH in the registry, not in this session.
        $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
        $tools = Find-FFmpegPair
        if (-not $tools) { throw 'ffmpeg was installed but cannot be found yet. Open a new window and run the script again.' }
    }
    $ver = Invoke-Native $tools.FFmpeg @('-hide_banner', '-version')
    Write-Info "Using $(Get-FirstLine ($ver.Output -join "`n"))"
    Write-Info "  at $($tools.FFmpeg)"
    $enc = Invoke-Native $tools.FFmpeg @('-hide_banner', '-encoders')
    $tools.HasLame = (($enc.Output -join "`n") -match 'libmp3lame')
    $tools
}

# ---------------------------------------------------------------------------
# Drive selection and safety checks
# ---------------------------------------------------------------------------

# Disk number -> reason, for disks that must never be touched.
function Get-ProtectedDisks {
    $letters = @{}
    if ($env:SystemDrive) { $letters[$env:SystemDrive.Substring(0, 1).ToUpperInvariant()] = 'holds Windows' }
    try {
        foreach ($pf in @(Get-CimInstance Win32_PageFileUsage)) {
            $letters["$($pf.Name)".Substring(0, 1).ToUpperInvariant()] = 'holds the page file'
        }
    } catch { }
    $wdRoot = [IO.Path]::GetPathRoot($WorkDir)
    if ($wdRoot -match '^([A-Za-z]):') {
        $letters[$Matches[1].ToUpperInvariant()] = "holds the work folder $WorkDir (pick another with -WorkDir)"
    }
    $result = @{}
    foreach ($l in @($letters.Keys)) {
        $p = Get-Partition -DriveLetter $l -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($p) { $result[[int]$p.DiskNumber] = $letters[$l] }
    }
    $result
}

function Get-UsbDiskCandidates {
    $protected = Get-ProtectedDisks
    $mediaTypes = @{}
    try { foreach ($pd in @(Get-PhysicalDisk)) { $mediaTypes["$($pd.DeviceId)"] = "$($pd.MediaType)" } } catch { }
    $wmiDisks = @{}
    try { foreach ($dd in @(Get-CimInstance Win32_DiskDrive)) { $wmiDisks[[int]$dd.Index] = $dd } } catch { }

    foreach ($d in @(Get-Disk | Where-Object { "$($_.BusType)" -eq 'USB' } | Sort-Object Number)) {
        $n = [int]$d.Number
        if ([long]$d.Size -le 0) { continue }   # card reader without a card

        $volumes = @()
        foreach ($p in @(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue)) {
            $v = $null
            try { $v = $p | Get-Volume -ErrorAction Stop | Select-Object -First 1 } catch { }
            $fs = if ($v) { "$($v.FileSystem)" } else { '' }
            if ($fs -eq 'RAW') { $fs = '' }
            $volumes += [pscustomobject]@{
                PartitionNumber = [int]$p.PartitionNumber
                Letter          = Get-LetterString $p.DriveLetter
                FileSystem      = $fs
                VolLabel        = if ($v) { "$($v.FileSystemLabel)" } else { '' }
                Size            = [long]$p.Size
                Free            = if ($v -and $fs) { [long]$v.SizeRemaining } else { [long]0 }
            }
        }

        $blocked = @()
        $notes = @()
        if ($protected.ContainsKey($n)) { $blocked += $protected[$n] }
        if ($d.IsBoot -or $d.IsSystem) { $blocked += 'Windows boot/system disk' }
        if ($d.IsOffline) { $blocked += 'disk is offline' }
        if ($d.IsReadOnly) { $blocked += 'disk is read-only (write-protect switch?)' }
        if (-not $AllowLargeOrFixedDisk) {
            if ([long]$d.Size -gt ([long]$MaxDiskSizeGB * 1GB)) {
                $blocked += "larger than $MaxDiskSizeGB GB, looks like an external hard drive (override: -AllowLargeOrFixedDisk)"
            }
            $media = $mediaTypes["$n"]
            if ($media -in 'HDD', 'SSD') {
                $blocked += "reports itself as $media, looks like an external drive (override: -AllowLargeOrFixedDisk)"
            }
        }
        $wmi = $wmiDisks[$n]
        if ($wmi -and "$($wmi.MediaType)" -notmatch 'Removable') {
            $notes += 'reports as a fixed disk rather than removable (normal for some fast USB 3 sticks)'
        }

        [pscustomobject]@{
            Number         = $n
            Disk           = $d
            FriendlyName   = "$($d.FriendlyName)".Trim()
            SerialNumber   = "$($d.SerialNumber)".Trim()
            UniqueId       = "$($d.UniqueId)"
            Size           = [long]$d.Size
            PartitionStyle = "$($d.PartitionStyle)"
            Volumes        = $volumes
            Blocked        = $blocked
            Notes          = $notes
        }
    }
}

function Format-VolumeLine($Volume) {
    $letter = if ($Volume.Letter) { "$($Volume.Letter):" } else { '--' }
    $fs = if ($Volume.FileSystem) { $Volume.FileSystem } else { 'no file system' }
    $name = if ($Volume.VolLabel) { "`"$($Volume.VolLabel)`" " } else { '' }
    $free = if ($Volume.FileSystem) { ", $(Format-Size $Volume.Free) free" } else { '' }
    '{0,-3} {1} {2}{3}{4}' -f $letter, $fs, $name, (Format-Size $Volume.Size), $free
}

function Select-TargetDrive {
    $candidates = @(Get-UsbDiskCandidates)
    if ($candidates.Count -eq 0) { throw 'No USB disks found. Plug in the stick and run the script again.' }

    $selectable = New-Object System.Collections.Generic.List[object]
    foreach ($c in $candidates) {
        $ok = ($c.Blocked.Count -eq 0)
        if ($ok) { $selectable.Add($c); $tag = "[$($selectable.Count)]" } else { $tag = '[-]' }
        $color = if ($ok) { 'White' } else { 'DarkGray' }
        Write-Host ('    {0,-4} Disk {1}: {2}, {3}, {4}' -f $tag, $c.Number, $c.FriendlyName, (Format-Size $c.Size), $c.PartitionStyle) -ForegroundColor $color
        foreach ($v in $c.Volumes) { Write-Host "           $(Format-VolumeLine $v)" -ForegroundColor $color }
        if ($c.Volumes.Count -eq 0) { Write-Host '           (no partitions)' -ForegroundColor $color }
        foreach ($b in $c.Blocked) { Write-Host "           not allowed: $b" -ForegroundColor DarkYellow }
        foreach ($nt in $c.Notes) { Write-Host "           note: $nt" -ForegroundColor DarkGray }
    }
    if ($selectable.Count -eq 0) { throw 'None of the USB disks can be used (see the reasons above).' }

    $pick = $null
    while (-not $pick) {
        $answer = "$(Read-Host '    Number of the drive to prepare (Q to quit)')".Trim()
        if ($answer -match '^q$') { Stop-Cancelled }
        $num = 0
        if ([int]::TryParse($answer, [ref]$num) -and $num -ge 1 -and $num -le $selectable.Count) { $pick = $selectable[$num - 1] }
        else { Write-Warn "Enter a number from 1 to $($selectable.Count)." }
    }

    # Which volume holds the music?
    $lettered = @($pick.Volumes | Where-Object { $_.Letter })
    $volume = $null
    if ($lettered.Count -eq 0) {
        if (@($pick.Volumes | Where-Object { $_.FileSystem }).Count -gt 0) {
            throw ("Disk $($pick.Number) has a file system but no drive letter, so its files can't be backed up. " +
                   'Give it a letter in Disk Management (diskmgmt.msc) and run the script again.')
        }
    }
    elseif ($lettered.Count -eq 1) { $volume = $lettered[0] }
    else {
        $letters = @($lettered | ForEach-Object { $_.Letter })
        while (-not $volume) {
            $answer = "$(Read-Host "    This disk has several drives ($($letters -join ', ')). Which one holds the music?")".Trim().TrimEnd(':').ToUpperInvariant()
            $volume = $lettered | Where-Object { $_.Letter -eq $answer } | Select-Object -First 1
        }
    }

    $hasFiles = [bool]($volume -and $volume.FileSystem)
    [pscustomobject]@{
        DiskNumber      = $pick.Number
        FriendlyName    = $pick.FriendlyName
        SerialNumber    = $pick.SerialNumber
        UniqueId        = $pick.UniqueId
        Size            = $pick.Size
        PartitionStyle  = $pick.PartitionStyle
        Volumes         = $pick.Volumes
        PartitionNumber = if ($volume) { $volume.PartitionNumber } else { -1 }
        DriveLetter     = if ($volume) { $volume.Letter } else { '' }
        Root            = if ($volume) { "$($volume.Letter):\" } else { '' }
        HasFiles        = $hasFiles
        FileSystem      = if ($volume) { $volume.FileSystem } else { '' }
        VolLabel        = if ($volume) { $volume.VolLabel } else { '' }
        VolSize         = if ($volume) { $volume.Size } else { [long]0 }
        VolFree         = if ($volume) { $volume.Free } else { [long]0 }
    }
}

# Re-reads the disk right before wiping it and makes sure it is still the one
# the user confirmed (same serial, id and size; still USB; not a system disk).
function Assert-SameDisk($Target) {
    $d = Get-Disk -Number $Target.DiskNumber -ErrorAction SilentlyContinue
    if (-not $d) { throw "Disk $($Target.DiskNumber) is gone (unplugged?)." }
    $same = ("$($d.BusType)" -eq 'USB') -and
            ([long]$d.Size -eq $Target.Size) -and
            ("$($d.SerialNumber)".Trim() -eq $Target.SerialNumber) -and
            ("$($d.UniqueId)" -eq $Target.UniqueId) -and
            (-not $d.IsBoot) -and (-not $d.IsSystem)
    if (-not $same) { throw "Disk $($Target.DiskNumber) no longer matches the drive you confirmed (was it swapped?)." }
    if ((Get-ProtectedDisks).ContainsKey([int]$Target.DiskNumber)) { throw "Disk $($Target.DiskNumber) is now a protected disk." }
    $d
}

# ---------------------------------------------------------------------------
# USB version (best effort: asks the hub driver about the port the stick is in)
# ---------------------------------------------------------------------------

$script:UsbProbeSource = @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace CarUsbPrep
{
    public static class UsbProbe
    {
        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern int CM_Get_Device_Interface_List_SizeW(out int length, ref Guid interfaceClass, string deviceId, int flags);

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern int CM_Get_Device_Interface_ListW(ref Guid interfaceClass, string deviceId, [Out] char[] buffer, int bufferLength, int flags);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string fileName, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] inBuffer, int inSize, byte[] outBuffer, int outSize, out int returned, IntPtr overlapped);

        // CTL_CODE(FILE_DEVICE_USB, USB_GET_NODE_CONNECTION_INFORMATION_EX_V2 (279), METHOD_BUFFERED, FILE_ANY_ACCESS)
        private const uint IoctlConnectionInfoExV2 = 0x22045C;

        public static string GetHubInterfacePath(string hubInstanceId)
        {
            Guid usbHub = new Guid("f18a0e88-c30c-11d0-8815-00a0c906bed8");
            int length;
            if (CM_Get_Device_Interface_List_SizeW(out length, ref usbHub, hubInstanceId, 0) != 0 || length < 2) return null;
            char[] buffer = new char[length];
            if (CM_Get_Device_Interface_ListW(ref usbHub, hubInstanceId, buffer, length, 0) != 0) return null;
            string first = new string(buffer).Split('\0')[0];
            return first.Length > 0 ? first : null;
        }

        // USB_NODE_CONNECTION_INFORMATION_EX_V2: returns Flags
        // (bit 0 = operating at SuperSpeed, bit 1 = SuperSpeed capable), or -1 on failure.
        public static int GetConnectionFlags(string hubPath, int port, out int protocols)
        {
            protocols = 0;
            using (SafeFileHandle hub = CreateFileW(hubPath, 0x40000000, 0x2, IntPtr.Zero, 3, 0, IntPtr.Zero))
            {
                if (hub.IsInvalid) return -1;
                byte[] buffer = new byte[16];
                BitConverter.GetBytes(port).CopyTo(buffer, 0);   // ConnectionIndex
                BitConverter.GetBytes(16).CopyTo(buffer, 4);     // Length
                BitConverter.GetBytes(4).CopyTo(buffer, 8);      // SupportedUsbProtocols: Usb300
                int returned;
                if (!DeviceIoControl(hub, IoctlConnectionInfoExV2, buffer, buffer.Length, buffer, buffer.Length, out returned, IntPtr.Zero)) return -1;
                protocols = BitConverter.ToInt32(buffer, 8);
                return BitConverter.ToInt32(buffer, 12);
            }
        }
    }
}
'@

function Get-UsbSpeedInfo([int]$DiskNumber) {
    try {
        $dd = Get-CimInstance Win32_DiskDrive -Filter "Index=$DiskNumber" | Select-Object -First 1
        if (-not $dd) { return $null }
        # Walk up the device tree from the disk to the USB device itself
        # (skipping interfaces of composite devices, which have &MI_xx).
        $current = "$($dd.PNPDeviceID)"
        $usbDevice = $null
        for ($i = 0; $i -lt 8 -and $current; $i++) {
            if ($current -match '^USB\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}\\') { $usbDevice = $current; break }
            $current = "$((Get-PnpDeviceProperty -InstanceId $current -KeyName 'DEVPKEY_Device_Parent').Data)"
        }
        if (-not $usbDevice) { return $null }
        $hub = "$((Get-PnpDeviceProperty -InstanceId $usbDevice -KeyName 'DEVPKEY_Device_Parent').Data)"
        $port = [int](Get-PnpDeviceProperty -InstanceId $usbDevice -KeyName 'DEVPKEY_Device_Address').Data
        if (-not ('CarUsbPrep.UsbProbe' -as [type])) { Add-Type -TypeDefinition $script:UsbProbeSource }
        $hubPath = [CarUsbPrep.UsbProbe]::GetHubInterfacePath($hub)
        if (-not $hubPath) { return $null }
        $protocols = 0
        $flags = [CarUsbPrep.UsbProbe]::GetConnectionFlags($hubPath, $port, [ref]$protocols)
        if ($flags -lt 0) { return $null }
        [pscustomobject]@{
            SuperSpeedCapable     = [bool]($flags -band 2)
            OperatingAtSuperSpeed = [bool]($flags -band 1)
            PortSupportsUsb3      = [bool]($protocols -band 4)
        }
    }
    catch {
        Write-Verbose "USB version check failed: $($_.Exception.Message)"
        $null
    }
}

function Show-UsbVersion($Target) {
    $info = Get-UsbSpeedInfo $Target.DiskNumber
    if (-not $info) { Write-Info 'Could not determine the USB version (not critical, carrying on).'; return }
    if ($info.SuperSpeedCapable) {
        $how = if ($info.OperatingAtSuperSpeed) { 'connected at USB 3 speed' } else { 'currently connected at USB 2 speed' }
        Write-Warn "This is a USB 3.x stick ($how)."
        Write-Warn 'Older head units sometimes fail to recognise USB 3 sticks. If the car does not see it, try a USB 2.0 stick.'
    }
    else {
        Write-Good 'USB 2.0 (or older) stick - good for older head units.'
    }
}

# ---------------------------------------------------------------------------
# Analysis
# ---------------------------------------------------------------------------

function New-FileEntry($Item, [string]$Root) {
    [pscustomobject]@{
        FullName      = $Item.FullName
        RelPath       = $Item.FullName.Substring($Root.Length)
        Name          = $Item.Name
        Ext           = $Item.Extension.ToLowerInvariant()
        Length        = [long]$Item.Length
        Category      = ''      # keep | convert | other | junk | unreadable | toolarge | failed
        Reason        = ''
        Probe         = $null
        DestRel       = $Item.FullName.Substring($Root.Length)
        ConvertedPath = ''
        EstBytes      = [long]$Item.Length
    }
}

# All files on the volume except Windows' own folders. Any read error aborts:
# a file we can't see would be a file we don't back up.
function Get-FileInventory([string]$Root) {
    $files = New-Object System.Collections.Generic.List[object]
    foreach ($top in @(Get-ChildItem -LiteralPath $Root -Force)) {
        if ($top.PSIsContainer) {
            if ($script:SkipDirs -contains $top.Name) { continue }
            foreach ($f in @(Get-ChildItem -LiteralPath $top.FullName -Recurse -Force -File)) { $files.Add((New-FileEntry $f $Root)) }
        }
        else { $files.Add((New-FileEntry $top $Root)) }
    }
    $files
}

function Test-IsJunk($Entry) {
    if ($Entry.Name.StartsWith('._')) { return $true }
    if ($script:JunkFiles -contains $Entry.Name) { return $true }
    $script:JunkDirs -contains ($Entry.RelPath.Split('\')[0])
}

function ConvertFrom-ProbeResult($Item) {
    $info = [pscustomobject]@{ Ok = $false; Codec = ''; Profile = ''; SampleRate = 0; Channels = 0; Container = ''; Duration = 0.0; Error = '' }
    if ($Item.ExitCode -ne 0) {
        $info.Error = Get-ToolError $Item.StdErr $Item.Tag.FullName
        if (-not $info.Error) { $info.Error = "ffprobe exit code $($Item.ExitCode)" }
        return $info
    }
    try { $j = $Item.StdOut | ConvertFrom-Json } catch { $info.Error = 'could not read ffprobe output'; return $info }
    $stream = $null
    if ($j.streams) { $stream = @($j.streams)[0] }
    if (-not $stream) { $info.Error = 'no audio stream found'; return $info }
    $info.Codec = "$($stream.codec_name)"
    $info.Profile = "$($stream.profile)"
    $rate = 0
    if ([int]::TryParse("$($stream.sample_rate)", [ref]$rate)) { $info.SampleRate = $rate }
    $info.Channels = [int]$stream.channels
    if ($j.format) {
        $info.Container = "$($j.format.format_name)"
        $seconds = 0.0
        if ([double]::TryParse("$($j.format.duration)", [Globalization.NumberStyles]::Float,
                               [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds)) { $info.Duration = $seconds }
    }
    $info.Ok = $true
    $info
}

# Why a file with a playable extension still won't play; $null if it's fine.
function Get-UnplayableReason([string]$Family, [string]$Ext, $Info) {
    switch ($Family) {
        'mp3' { if ($Info.Codec -ne 'mp3') { return "$Ext file containing $($Info.Codec)" } }
        'wma' { if ($Info.Codec -notin 'wmav1', 'wmav2') { return "WMA variant $($Info.Codec) (Pro/Lossless/Voice)" } }
        'aac' {
            if ($Info.Codec -ne 'aac') { return "$Ext file containing $($Info.Codec)" }
            if ($Info.Profile -and $Info.Profile -ne 'LC') { return "AAC profile $($Info.Profile) (only AAC-LC is widely supported)" }
        }
        'wav' { if ($Info.Codec -ne 'pcm_s16le') { return "WAV with $($Info.Codec) (only 16-bit PCM is widely supported)" } }
    }
    if ($Info.SampleRate -gt 48000) { return 'sample rate above 48 kHz' }
    if ($Info.Channels -gt 2) { return 'more than 2 channels' }
    $null
}

function Invoke-Analysis($Target, $Tools) {
    $files = @()
    if ($Target.HasFiles) { $files = @(Get-FileInventory $Target.Root) }

    foreach ($f in $files) {
        if (-not $KeepJunk -and (Test-IsJunk $f)) { $f.Category = 'junk'; continue }
        $family = $script:PlayableExt[$f.Ext]
        if ($family -eq 'mp3' -and $KeepFormats -contains 'mp3') { $f.Category = 'keep' }    # MP3 is MP3; not worth probing
        elseif ($family -or $script:ConvertExt -contains $f.Ext) { $f.Category = 'probe' }
        else { $f.Category = 'other' }
    }

    $toProbe = @($files | Where-Object { $_.Category -eq 'probe' })
    if ($toProbe.Count -gt 0) {
        Write-Info "Inspecting $($toProbe.Count) audio file(s) with ffprobe..."
        $probeItems = @(foreach ($f in $toProbe) {
            New-PoolItem $Tools.FFprobe @('-v', 'error', '-select_streams', 'a:0',
                '-show_entries', 'stream=codec_name,profile,sample_rate,channels:format=format_name,duration',
                '-of', 'json', '-i', $f.FullName) $f.RelPath $f
        })
        Invoke-ProcessPool -Items $probeItems -Throttle ([Math]::Min(32, $Jobs * 2)) -Activity 'Inspecting audio files'
        foreach ($item in $probeItems) {
            $f = $item.Tag
            $info = ConvertFrom-ProbeResult $item
            $f.Probe = $info
            if (-not $info.Ok) { $f.Category = 'unreadable'; $f.Reason = $info.Error; continue }
            $family = $script:PlayableExt[$f.Ext]
            if ($family -and $KeepFormats -contains $family) {
                $why = Get-UnplayableReason $family $f.Ext $info
                if ($why) { $f.Category = 'convert'; $f.Reason = $why } else { $f.Category = 'keep' }
            }
            elseif ($family) { $f.Category = 'convert'; $f.Reason = "$family (not in -KeepFormats)" }
            else { $f.Category = 'convert'; $f.Reason = "$($info.Codec) audio" }
        }
    }

    [pscustomobject]@{ Files = $files; TotalBytes = (Get-Sum $files 'Length') }
}

# ---------------------------------------------------------------------------
# Planning
# ---------------------------------------------------------------------------

function Get-FormatReasons($Target) {
    $reasons = @()
    if ($ForceReformat) { $reasons += 'requested with -ForceReformat' }
    if (-not $Target.FileSystem) { $reasons += 'no usable file system' }
    elseif ($Target.FileSystem -ne 'FAT32') { $reasons += "file system is $($Target.FileSystem) (the head unit needs FAT32)" }
    if ($Target.PartitionStyle -ne 'MBR') { $reasons += "partition table is $($Target.PartitionStyle) (older head units need MBR)" }
    elseif ($Target.Volumes.Count -gt 1) { $reasons += "disk has $($Target.Volumes.Count) partitions (head units usually read only the first)" }
    $reasons
}

# Sort key that mimics Explorer: case-insensitive, numbers compared by value,
# a folder's contents before sibling folders whose names extend it ("A" before "A B").
function Get-SortKey([string]$Path) {
    $k = $Path.ToLowerInvariant().Replace('\', [string][char]1)
    [regex]::Replace($k, '\d+', { param($m) $m.Value.PadLeft(12, '0') })
}

function Get-HeadUnitOrder($Items) {
    # Enumerate explicitly: in Windows PowerShell 5.1, @($Items) on a List[object]
    # throws "Argument types do not match" (a bug in its array binder).
    $objs = [object[]]@(foreach ($x in $Items) { $x })
    if ($objs.Count -lt 2) { return $objs }
    $keys = [string[]]@($objs | ForEach-Object { Get-SortKey $_.DestRel })
    # Sort an index array: PowerShell would hand Array.Sort a converted copy of $objs.
    $index = [int[]](0..($objs.Count - 1))
    [Array]::Sort($keys, $index, [StringComparer]::Ordinal)
    foreach ($i in $index) { $objs[$i] }
}

function Get-FolderStats($Items) {
    $perFolder = @{}
    $maxDepth = 0
    foreach ($i in $Items) {
        $rel = $i.DestRel
        $cut = $rel.LastIndexOf('\')
        $dir = if ($cut -ge 0) { $rel.Substring(0, $cut) } else { '' }
        $perFolder[$dir] = 1 + [int]$perFolder[$dir]
        $depth = $rel.Split('\').Count - 1
        if ($depth -gt $maxDepth) { $maxDepth = $depth }
    }
    $maxFiles = 0
    foreach ($count in $perFolder.Values) { if ($count -gt $maxFiles) { $maxFiles = $count } }
    [pscustomobject]@{ Folders = $perFolder.Count; MaxDepth = $maxDepth; MaxFilesPerFolder = $maxFiles }
}

function New-Plan($Target, $Analysis) {
    $files = $Analysis.Files
    $reasons = @(Get-FormatReasons $Target)
    $needsFormat = $reasons.Count -gt 0
    $newExt = if ($TargetFormat -eq 'aac') { '.m4a' } else { '.mp3' }

    if ($needsFormat) {
        foreach ($f in $files) {
            if ($f.Category -in 'keep', 'other', 'unreadable' -and $f.Length -gt $script:Fat32MaxFileSize) {
                $f.Category = 'toolarge'; $f.Reason = 'larger than 4 GB, which FAT32 cannot store'
            }
        }
    }

    # Names for converted files; never clash with a file that stays.
    $taken = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($f in $files) { if ($f.Category -in 'keep', 'other', 'unreadable', 'toolarge') { [void]$taken.Add($f.RelPath) } }
    $converts = @($files | Where-Object { $_.Category -eq 'convert' } | Sort-Object RelPath)
    foreach ($f in $converts) {
        $stem = $f.RelPath.Substring(0, $f.RelPath.Length - $f.Ext.Length)
        $dest = $stem + $newExt
        if ($taken.Contains($dest)) { $dest = $f.RelPath + $newExt }          # "song.flac.mp3"
        $n = 2
        while ($taken.Contains($dest)) { $dest = "$stem ($n)$newExt"; $n++ }
        [void]$taken.Add($dest)
        $f.DestRel = $dest
        $f.EstBytes = if ($f.Probe -and $f.Probe.Duration -gt 0) {
            [long]($f.Probe.Duration * $script:BitrateBps / 8 * 1.03) + 64KB
        } else { $f.Length }
    }

    $junk = @($files | Where-Object { $_.Category -eq 'junk' })
    $written = @($files | Where-Object { $_.Category -in 'keep', 'other', 'unreadable', 'convert' })
    $slack = 32KB   # per-file allowance for FAT32 cluster rounding

    $workFree = [long]::MaxValue   # unknown, e.g. a network share
    try { $workFree = [long](New-Object System.IO.DriveInfo ([IO.Path]::GetPathRoot($WorkDir))).AvailableFreeSpace } catch { }

    if ($needsFormat) {
        $partitionBytes = [long][Math]::Min([double]($Target.Size - 2MB), [double]([long]$MaxPartitionGB * 1GB - 16MB))
        $capacity = [long]($partitionBytes * 0.99)
        $after = (Get-Sum $written 'EstBytes') + $written.Count * $slack
        $workNeeded = $Analysis.TotalBytes + (Get-Sum $converts 'EstBytes') + 256MB
    }
    else {
        $partitionBytes = [long]0
        $capacity = $Target.VolSize
        $removed = (Get-Sum $converts 'Length') + (Get-Sum $junk 'Length')
        $after = ($Target.VolSize - $Target.VolFree) - $removed + (Get-Sum $converts 'EstBytes') + $converts.Count * $slack
        $workNeeded = (Get-Sum $converts 'EstBytes') + $removed + 256MB
    }

    [pscustomobject]@{
        NeedsFormat    = $needsFormat
        Reasons        = $reasons
        PartitionBytes = $partitionBytes
        NewExt         = $newExt
        Capacity       = $capacity
        After          = $after
        Fits           = ($after -le $capacity)
        WorkNeeded     = $workNeeded
        WorkFree       = $workFree
        WorkFits       = ($workNeeded -le $workFree)
        ConvertCount   = $converts.Count
        JunkCount      = $junk.Count
        NothingToDo    = (-not $needsFormat) -and $converts.Count -eq 0 -and $junk.Count -eq 0
        Stats          = Get-FolderStats $written
    }
}

function Get-ExtSummary($Items) {
    $groups = @($Items | Group-Object Ext | Sort-Object Count -Descending)
    $parts = @($groups | Select-Object -First 6 | ForEach-Object {
        $name = if ($_.Name) { $_.Name } else { '(no extension)' }
        "$($_.Count) $name"
    })
    if ($groups.Count -gt 6) { $parts += '...' }
    $parts -join ', '
}

function Show-Plan($Target, $Analysis, $Plan) {
    $files = $Analysis.Files
    $byCategory = @{}
    foreach ($c in 'keep', 'convert', 'other', 'junk', 'unreadable', 'toolarge') {
        $byCategory[$c] = @($files | Where-Object { $_.Category -eq $c })
    }

    Write-Step 'What will happen'
    if ($Target.HasFiles) {
        Write-Info ('{0} files, {1}, on {2} ({3}, {4})' -f $files.Count, (Format-Size $Analysis.TotalBytes), $Target.Root, $Target.FileSystem, $Target.PartitionStyle)
    }
    else { Write-Info "Disk $($Target.DiskNumber) has no readable files." }

    $keep = $byCategory['keep']; $conv = $byCategory['convert']; $other = $byCategory['other']
    $junk = $byCategory['junk']; $bad = $byCategory['unreadable']; $big = $byCategory['toolarge']
    if ($keep.Count)  { Write-Info ('  {0,6} playable audio files, left as they are ({1})' -f $keep.Count, (Get-ExtSummary $keep)) }
    if ($conv.Count)  {
        Write-Info ('  {0,6} audio files to convert to {1} {2} ({3}):' -f $conv.Count, $TargetFormat.ToUpperInvariant(), $Bitrate, (Get-ExtSummary $conv))
        foreach ($g in @($conv | Group-Object Reason | Sort-Object Count -Descending)) { Write-Info ('           {0,5} x {1}' -f $g.Count, $g.Name) }
    }
    if ($other.Count) { Write-Info ('  {0,6} other files, left as they are ({1})' -f $other.Count, (Get-ExtSummary $other)) }
    if ($junk.Count)  { Write-Info ('  {0,6} macOS/Windows metadata files (._*, .DS_Store, ...) to remove (they go to the work folder)' -f $junk.Count) }
    if ($bad.Count) {
        Write-Warn "$($bad.Count) audio file(s) could not be read and are left as they are:"
        foreach ($f in @($bad | Select-Object -First 10)) { Write-Info "    $($f.RelPath): $($f.Reason)" }
        if ($bad.Count -gt 10) { Write-Info "    ... and $($bad.Count - 10) more" }
    }
    if ($big.Count) {
        Write-Warn "$($big.Count) file(s) are larger than 4 GB and can't go on FAT32. They stay in the backup only:"
        foreach ($f in @($big | Select-Object -First 10)) { Write-Info "    $($f.RelPath) ($(Format-Size $f.Length))" }
    }
    if ($Plan.Stats.MaxFilesPerFolder -gt 255 -or $Plan.Stats.MaxDepth -gt 7) {
        Write-Warn ('up to {0} files in one folder and {1} folder level(s). Older head units often limit both (255 files / 8 levels are common limits).' -f $Plan.Stats.MaxFilesPerFolder, $Plan.Stats.MaxDepth)
    }

    Write-Host ''
    if ($Plan.NeedsFormat) {
        Write-Host '    Reformat: YES' -ForegroundColor Yellow
        foreach ($r in $Plan.Reasons) { Write-Info "  - $r" }
        Write-Info ("  New layout: MBR partition table, one FAT32 partition of {0}" -f (Format-Size $Plan.PartitionBytes))
        if ($Plan.PartitionBytes -lt $Target.Size - 64MB) {
            Write-Info ("  (the disk has {0}; the rest stays unused because Windows won't format FAT32 above 32 GB)" -f (Format-Size $Target.Size))
        }
        Write-Info '  Order: back up -> verify backup -> convert -> reformat -> copy back in sorted order'
    }
    else {
        Write-Info "Reformat: not needed ($($Target.FileSystem) on $($Target.PartitionStyle))."
        if ($Plan.ConvertCount -gt 0) { Write-Info 'Converted files are written next to the originals; the originals move to the work folder.' }
    }
    Write-Info ('Size on the stick afterwards: about {0} of {1}' -f (Format-Size $Plan.After), (Format-Size $Plan.Capacity))
    if (-not $Plan.Fits) { Write-Warn 'That does not fit.' }
    Write-Info ('Work folder: {0} (needs about {1}, {2} free)' -f $script:Session, (Format-Size $Plan.WorkNeeded), (Format-Size $Plan.WorkFree))
    if (-not $Plan.WorkFits) { Write-Warn 'Not enough free space for the work folder.' }
}

function Select-TargetFormat {
    $options = @('mp3', 'aac' | Where-Object { $KeepFormats -contains $_ })
    if ($options.Count -eq 1) { $script:TargetFormat = $options[0]; return }
    Write-Host ''
    Write-Info 'Convert unsupported audio to:'
    Write-Info '  [1] MP3 (recommended: plays on practically every head unit)'
    Write-Info '  [2] AAC (.m4a: a bit smaller for the same quality, but older units are pickier)'
    while ($true) {
        $answer = "$(Read-Host '    Choice [1]')".Trim().ToLowerInvariant()
        if ($answer -in '', '1', 'mp3') { $script:TargetFormat = 'mp3'; return }
        if ($answer -in '2', 'aac') { $script:TargetFormat = 'aac'; return }
    }
}

function Confirm-Plan($Target, $Plan) {
    Write-Host ''
    if (-not $Plan.NeedsFormat) {
        if (-not (Read-YesNo 'Go ahead?' $false)) { Stop-Cancelled }
        return
    }
    Write-Host '    !!! EVERYTHING ON THIS DISK WILL BE ERASED !!!' -ForegroundColor Red
    $serial = if ($Target.SerialNumber) { ", serial $($Target.SerialNumber)" } else { '' }
    Write-Host "    Disk $($Target.DiskNumber): $($Target.FriendlyName), $(Format-Size $Target.Size)$serial" -ForegroundColor Red
    foreach ($v in $Target.Volumes) {
        $fate = if ($v.PartitionNumber -eq $Target.PartitionNumber -and $Target.HasFiles) { 'backed up first, then copied back' }
                elseif ($v.FileSystem) { 'NOT backed up - its contents will be lost' }
                else { 'empty' }
        Write-Host "      $(Format-VolumeLine $v)  -> $fate" -ForegroundColor Red
    }
    $token = if ($Target.DriveLetter) { "FORMAT $($Target.DriveLetter)" } else { "FORMAT DISK $($Target.DiskNumber)" }
    $answer = "$(Read-Host "    Type $token to continue (anything else cancels)")"
    if (($answer -replace '\s+', ' ').Trim() -ne $token) { Stop-Cancelled }
}

# ---------------------------------------------------------------------------
# Doing the work
# ---------------------------------------------------------------------------

function Get-FfmpegArgs([string]$Source, [string]$Dest, $Probe) {
    $a = @('-hide_banner', '-nostdin', '-loglevel', 'error', '-y', '-i', $Source, '-map', '0:a:0')
    # Ogg (Vorbis/Opus) keeps tags on the stream, everything else on the file.
    if ($Probe -and "$($Probe.Container)" -like 'ogg*') { $a += @('-map_metadata', '0:s:a:0') } else { $a += @('-map_metadata', '0') }
    # 44.1 kHz stereo, constant bitrate, no embedded cover art (-map 0:a:0 drops
    # it): the safest combination for old head units.
    $a += @('-ar', '44100', '-ac', '2', '-b:a', $Bitrate)
    if ($TargetFormat -eq 'aac') { $a += @('-c:a', 'aac', '-movflags', '+faststart') }
    else { $a += @('-c:a', 'libmp3lame', '-id3v2_version', '3', '-write_id3v1', '1') }   # ID3v2.3: old units can't read v2.4
    $a += $Dest
    $a
}

function Invoke-Conversions($Files, [string]$SourceRoot, [string]$ConvDir, $Tools) {
    $todo = @($Files | Where-Object { $_.Category -eq 'convert' })
    if ($todo.Count -eq 0) { return }
    Write-Step ('Converting {0} file(s) to {1} {2}, {3} at a time' -f $todo.Count, $TargetFormat.ToUpperInvariant(), $Bitrate, $Jobs)
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($f in $todo) {
        $src = [IO.Path]::Combine($SourceRoot, $f.RelPath)
        $out = [IO.Path]::Combine($ConvDir, $f.DestRel)
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($out))
        $f.ConvertedPath = $out
        $items.Add((New-PoolItem $Tools.FFmpeg (Get-FfmpegArgs $src $out $f.Probe) $f.RelPath $f))
    }
    Invoke-ProcessPool -Items $items.ToArray() -Throttle $Jobs -Activity 'Converting audio' -EchoEach
    $failed = 0
    foreach ($item in $items) {
        $f = $item.Tag
        $fi = New-Object IO.FileInfo $f.ConvertedPath
        if ($item.ExitCode -eq 0 -and $fi.Exists -and $fi.Length -gt 0) { $f.EstBytes = $fi.Length; continue }
        $failed++
        if ($fi.Exists) { $fi.Delete() }
        $f.Category = 'failed'
        $f.Reason = Get-ToolError $item.StdErr $f.ConvertedPath
        $f.DestRel = $f.RelPath
        $f.ConvertedPath = ''
        $f.EstBytes = $f.Length
    }
    if ($failed) { Write-Warn "$failed file(s) could not be converted and are kept as they are." }
    else { Write-Good 'All conversions succeeded.' }
}

function Copy-Verified([string]$Source, [string]$Dest) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Dest))
    [IO.File]::Copy($Source, $Dest, $true)
    $want = (New-Object IO.FileInfo $Source).Length
    $got = (New-Object IO.FileInfo $Dest).Length
    if ($want -ne $got) { throw "size mismatch after copying ($got of $want bytes)" }
}

function Move-FileTo([string]$Source, [string]$Dest) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Dest))
    $fi = New-Object IO.FileInfo $Source
    if ($fi.IsReadOnly) { $fi.IsReadOnly = $false }
    [IO.File]::Move($Source, $Dest)
}

function Backup-Stick($Target, $Files, [string]$BackupDir) {
    Write-Step "Backing up $($Target.Root) to $BackupDir"
    [void][IO.Directory]::CreateDirectory($BackupDir)
    & robocopy.exe $Target.Root $BackupDir /E /COPY:DAT /DCOPY:T /R:2 /W:2 /XJ /NP /NDL /NJH /XD 'System Volume Information' '$RECYCLE.BIN'
    $code = $LASTEXITCODE
    if ($code -ge 8) { throw "Backup failed (robocopy exit code $code)." }

    Write-Info 'Verifying the backup...'
    $bad = New-Object System.Collections.Generic.List[string]
    foreach ($f in $Files) {
        $fi = New-Object IO.FileInfo ([IO.Path]::Combine($BackupDir, $f.RelPath))
        if (-not $fi.Exists -or $fi.Length -ne $f.Length) { $bad.Add($f.RelPath) }
    }
    if ($bad.Count -gt 0) {
        foreach ($p in @($bad | Select-Object -First 10)) { Write-Info "  missing or different: $p" }
        throw "The backup is incomplete ($($bad.Count) file(s) missing or different)."
    }
    Write-Good ('Backup verified: {0} files, {1}.' -f $Files.Count, (Format-Size (Get-Sum $Files 'Length')))
}

function Get-Fat32Label([string]$Text) {
    $s = ($Text.ToUpperInvariant() -replace '[^A-Z0-9 _\-!#$%&''()@^`{}~]', '').Trim()
    if ($s.Length -gt 11) { $s = $s.Substring(0, 11).Trim() }
    if (-not $s) { $s = 'MUSIC' }
    $s
}

# Re-reads the disk after refreshing Windows' cached view of it. Right after a
# wipe the cache can still show the old layout, i.e. no free space.
function Get-FreshDisk([int]$Number) {
    try { Update-Disk -Number $Number } catch { }
    Get-Disk -Number $Number
}

# Prints the raw disk layout into the console/log when something goes wrong.
function Write-DiskState([int]$Number) {
    Write-Info 'Disk state (for troubleshooting):'
    try {
        $d = Get-FreshDisk $Number
        Write-Info ('  size {0}, allocated {1}, largest free extent {2}, style {3}, read-only {4}, offline {5}' -f
            $d.Size, $d.AllocatedSize, $d.LargestFreeExtent, $d.PartitionStyle, $d.IsReadOnly, $d.IsOffline)
        foreach ($p in @(Get-Partition -DiskNumber $Number -ErrorAction SilentlyContinue)) {
            Write-Info ('  partition {0}: offset {1}, size {2}, type {3}' -f $p.PartitionNumber, $p.Offset, $p.Size, $p.Type)
        }
    }
    catch { Write-Info "  (could not read it: $($_.Exception.Message))" }
}

# Creates the partition with the Storage cmdlets. Returns its number, or 0 if
# Windows keeps refusing (e.g. "Not enough available capacity").
function New-Fat32Partition([int]$Number, [long]$SizeMB) {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        # The boot flag is cosmetic for a music stick, and some removable disks
        # refuse it, so only the first attempt asks for it.
        $extra = @{ MbrType = 'FAT32' }
        if ($attempt -eq 1) { $extra['IsActive'] = $true }
        try {
            if ($SizeMB -gt 0) { $p = New-Partition -DiskNumber $Number -Size ($SizeMB * 1MB) @extra }
            else { $p = New-Partition -DiskNumber $Number -UseMaximumSize @extra }
            return [int]$p.PartitionNumber
        }
        catch {
            Write-Info "Creating the partition failed (attempt $attempt of 3): $($_.Exception.Message)"
            Start-Sleep -Seconds 2
            try { Update-HostStorageCache } catch { }
            [void](Get-FreshDisk $Number)
            $existing = Get-Partition -DiskNumber $Number -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($existing) { return [int]$existing.PartitionNumber }   # it was created after all
        }
    }
    Write-DiskState $Number
    0
}

function Format-Fat32Volume([int]$Number, [int]$PartitionNumber, [string]$NewLabel) {
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            Get-Partition -DiskNumber $Number -PartitionNumber $PartitionNumber |
                Format-Volume -FileSystem FAT32 -NewFileSystemLabel $NewLabel -Force -Confirm:$false | Out-Null
            return
        }
        catch {
            if ($attempt -ge 4) { throw "Formatting failed: $($_.Exception.Message) (if it mentions the size, try -MaxPartitionGB 31)" }
            Start-Sleep -Seconds 2
        }
    }
}

# Fallback for sticks the Storage cmdlets trip over: diskpart talks to the disk
# more directly. Only runs on the already wiped stick. Returns the partition number.
function Invoke-DiskpartFormat($Target, [long]$SizeMB, [string]$NewLabel) {
    $n = $Target.DiskNumber
    # Lighter identity check than Assert-SameDisk: the disk is blank now, and
    # its unique ID may have changed with the wipe.
    $d = Get-FreshDisk $n
    $same = ("$($d.BusType)" -eq 'USB') -and ([long]$d.Size -eq $Target.Size) -and
            ("$($d.SerialNumber)".Trim() -eq $Target.SerialNumber) -and (-not $d.IsBoot) -and (-not $d.IsSystem) -and
            (-not (Get-ProtectedDisks).ContainsKey([int]$n))
    if (-not $same) { throw "Disk $n no longer matches the drive you confirmed, so diskpart was not run." }

    $size = if ($SizeMB -gt 0) { " size=$SizeMB" } else { '' }
    $scriptFile = Join-Path $script:Session 'diskpart.txt'
    $lines = @(
        "select disk $n"
        'clean'
        'convert mbr noerr'
        "create partition primary$size"
        "format fs=fat32 quick label=`"$NewLabel`""
        'assign noerr'
    )
    Set-Content -LiteralPath $scriptFile -Value $lines -Encoding Ascii
    $result = Invoke-Native 'diskpart.exe' @('/s', $scriptFile)
    foreach ($line in $result.Output) { if ("$line".Trim()) { Write-Info "  $line" } }
    if ($result.ExitCode -ne 0) { Write-DiskState $n; throw "diskpart failed as well (exit code $($result.ExitCode))." }
    [void](Get-FreshDisk $n)
    $p = Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $p) { Write-DiskState $n; throw 'diskpart reported success, but no partition is visible.' }
    [int]$p.PartitionNumber
}

# Wipes the disk and creates one FAT32 partition on an MBR partition table.
# Returns the new drive letter.
function Format-Stick($Target, [long]$PartitionBytes, [string]$NewLabel) {
    $ConfirmPreference = 'None'
    $n = $Target.DiskNumber
    $disk = Assert-SameDisk $Target

    Write-Step "Formatting disk $n ($($Target.FriendlyName)) as FAT32 on MBR"
    Write-Info 'If Windows pops up "You need to format the disk...", click Cancel - the script does that itself.'

    if ("$($disk.PartitionStyle)" -ne 'RAW') {
        try { Clear-Disk -Number $n -RemoveData -RemoveOEM -Confirm:$false }
        catch {
            [void](Get-FreshDisk $n)
            if (@(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue).Count -gt 0) { Write-DiskState $n; throw }
        }
    }
    $disk = Get-FreshDisk $n
    if ([long]$disk.Size -ne $Target.Size) { throw 'The disk changed unexpectedly while being wiped.' }
    switch ("$($disk.PartitionStyle)") {
        'RAW' { Initialize-Disk -Number $n -PartitionStyle MBR }
        'GPT' { Set-Disk -Number $n -PartitionStyle MBR }
    }
    $disk = Get-FreshDisk $n
    if ("$($disk.PartitionStyle)" -ne 'MBR') { Write-DiskState $n; throw "Could not switch the disk to MBR (it is $($disk.PartitionStyle))." }
    if (@(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue).Count -gt 0) {
        Write-DiskState $n
        throw 'The disk still has partitions after wiping it.'
    }

    # Ask for a specific size only when the FAT32 cap is smaller than the stick.
    # Otherwise let Windows take all free space instead of trusting its
    # free-space figure, which can be stale right after the wipe.
    $sizeMB = [long]0
    if ($PartitionBytes -lt $Target.Size - 64MB) { $sizeMB = [long][Math]::Floor($PartitionBytes / 1MB) }

    $pn = New-Fat32Partition $n $sizeMB
    if ($pn -gt 0) {
        Format-Fat32Volume $n $pn $NewLabel
    }
    else {
        Write-Warn 'Windows would not create the partition. Trying diskpart instead...'
        $pn = Invoke-DiskpartFormat $Target $sizeMB $NewLabel
    }

    $letter = ''
    for ($i = 1; $i -le 15 -and -not $letter; $i++) {
        $letter = Get-LetterString (Get-Partition -DiskNumber $n -PartitionNumber $pn).DriveLetter
        if ($letter) { break }
        if ($i -eq 3) { try { Add-PartitionAccessPath -DiskNumber $n -PartitionNumber $pn -AssignDriveLetter } catch { } }
        Start-Sleep -Seconds 1
    }
    if (-not $letter) { throw 'The stick was formatted, but Windows did not give it a drive letter.' }
    for ($i = 1; $i -le 15 -and -not (Test-Path -LiteralPath "$($letter):\"); $i++) { Start-Sleep -Seconds 1 }
    Write-Good "Formatted: $($letter): `"$NewLabel`" FAT32, $(Format-Size (Get-Partition -DiskNumber $n -PartitionNumber $pn).Size)"
    $letter
}

function Write-FilesToStick($Items, [string]$DestRoot) {
    $total = Get-Sum $Items 'Bytes'
    $done = [long]0
    $i = 0
    $errors = New-Object System.Collections.Generic.List[string]
    foreach ($w in $Items) {
        $i++
        try { Copy-Verified $w.Source ([IO.Path]::Combine($DestRoot, $w.DestRel)) }
        catch { $errors.Add("$($w.DestRel): $($_.Exception.Message)") }
        $done += $w.Bytes
        Write-ProgressThrottled "Copying to $DestRoot" "$i of $($Items.Count): $($w.DestRel)" (100.0 * $done / [Math]::Max(1, $total))
    }
    Write-Progress -Activity "Copying to $DestRoot" -Completed
    , $errors.ToArray()
}

function Show-Errors([string[]]$Errors, [string]$What) {
    if (-not $Errors -or $Errors.Count -eq 0) { return }
    Write-Warn "$($Errors.Count) file(s) failed while $What"
    foreach ($e in @($Errors | Select-Object -First 15)) { Write-Info "  $e" }
    if ($Errors.Count -gt 15) { Write-Info "  ... and $($Errors.Count - 15) more (full list in the log)" }
}

function Invoke-Reformat($Target, $Analysis, $Plan, $Tools) {
    $files = $Analysis.Files
    $backupDir = Join-Path $script:Session 'backup'
    $convDir = Join-Path $script:Session 'converted'
    $sourceRoot = ''

    if ($files.Count -gt 0) {
        Backup-Stick $Target $files $backupDir
        $sourceRoot = $backupDir
    }
    Invoke-Conversions $files $sourceRoot $convDir $Tools

    $write = New-Object System.Collections.Generic.List[object]
    foreach ($f in $files) {
        if ($f.Category -eq 'convert') {
            $write.Add([pscustomobject]@{ Source = $f.ConvertedPath; DestRel = $f.DestRel; Bytes = $f.EstBytes })
        }
        elseif ($f.Category -in 'keep', 'other', 'unreadable', 'failed') {
            $write.Add([pscustomobject]@{ Source = [IO.Path]::Combine($sourceRoot, $f.RelPath); DestRel = $f.RelPath; Bytes = $f.Length })
        }
    }
    $needed = (Get-Sum $write 'Bytes') + $write.Count * 32KB
    if ($needed -gt $Plan.Capacity) {
        throw ('After conversion the files need {0}, but the new partition holds about {1}. Nothing was formatted.' -f (Format-Size $needed), (Format-Size $Plan.Capacity))
    }

    $labelSource = if ($Label) { $Label } elseif ($Target.VolLabel) { $Target.VolLabel } else { 'MUSIC' }
    $newLabel = Get-Fat32Label $labelSource

    # Point of no return.
    $script:Touched = $true
    if ($files.Count -gt 0) {
        $script:Recovery = @"
The stick may now be blank or only partly written. Your files are safe in:
    $backupDir
Copy them back onto the stick (e.g. in Explorer), then run this script again: it will convert in place.
"@
    }
    $letter = Format-Stick $Target $Plan.PartitionBytes $newLabel
    $root = "$($letter):\"

    if ($write.Count -gt 0) {
        Write-Step "Copying $($write.Count) file(s) to $root in sorted order"
        $errors = Write-FilesToStick @(Get-HeadUnitOrder $write) $root
        Show-Errors $errors 'copying to the stick'
        if ($errors.Count -eq 0) { Write-Good ('Copied and verified {0} files ({1}).' -f $write.Count, (Format-Size (Get-Sum $write 'Bytes'))) }
    }
    $script:Recovery = $null
    $root
}

function Invoke-InPlace($Target, $Analysis, $Tools) {
    $files = $Analysis.Files
    $root = $Target.Root
    $convDir = Join-Path $script:Session 'converted'
    $origDir = Join-Path $script:Session 'originals'

    Invoke-Conversions $files $root $convDir $Tools

    $converted = @(Get-HeadUnitOrder @($files | Where-Object { $_.Category -eq 'convert' }))
    $junk = @($files | Where-Object { $_.Category -eq 'junk' })
    $errors = New-Object System.Collections.Generic.List[string]
    $script:Touched = $true
    $script:Recovery = "Some files on the stick may already be replaced by converted versions. The originals are in:`n    $origDir"
    if ($converted.Count -gt 0) {
        Write-Step "Writing $($converted.Count) converted file(s) to $root"
        $i = 0
        foreach ($f in $converted) {
            $i++
            try {
                Copy-Verified $f.ConvertedPath ([IO.Path]::Combine($root, $f.DestRel))
                Move-FileTo $f.FullName ([IO.Path]::Combine($origDir, $f.RelPath))
            }
            catch { $errors.Add("$($f.RelPath): $($_.Exception.Message)") }
            Write-ProgressThrottled "Writing to $root" "$i of $($converted.Count)" (100.0 * $i / $converted.Count)
        }
        Write-Progress -Activity "Writing to $root" -Completed
    }
    if ($junk.Count -gt 0) {
        Write-Step "Moving $($junk.Count) metadata file(s) off the stick"
        foreach ($f in $junk) {
            try { Move-FileTo $f.FullName ([IO.Path]::Combine($origDir, $f.RelPath)) }
            catch { $errors.Add("$($f.RelPath): $($_.Exception.Message)") }
        }
    }
    $script:Recovery = $null
    Show-Errors $errors.ToArray() 'updating the stick'
    if ($errors.Count -eq 0) { Write-Good 'Stick updated.' }
    $root
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

function Main {
    Write-Host ''
    Write-Host 'Car USB stick preparation' -ForegroundColor White
    Write-Host '=========================' -ForegroundColor White

    if (-not (Test-IsWindows)) { throw 'This script needs Windows.' }
    if (-not (Test-IsAdmin)) { Restart-Elevated; return }

    Initialize-Settings
    $script:Session = Join-Path $WorkDir (Get-Date -Format 'yyyyMMdd-HHmmss')
    [void][IO.Directory]::CreateDirectory($script:Session)
    # Don't keep the stick busy if the script was started from it.
    Set-Location -LiteralPath $WorkDir
    [Environment]::CurrentDirectory = $WorkDir
    try { Start-Transcript -Path (Join-Path $script:Session 'log.txt') | Out-Null; $script:TranscriptOn = $true } catch { }

    Write-Step 'Checking for ffmpeg'
    $tools = Find-FFmpeg

    Write-Step 'USB drives'
    $target = Select-TargetDrive

    Write-Step 'Checking the USB version'
    Show-UsbVersion $target

    if ($target.HasFiles) { Write-Step "Scanning $($target.Root)" }
    $analysis = Invoke-Analysis $target $tools

    $convertCount = @($analysis.Files | Where-Object { $_.Category -eq 'convert' }).Count
    if (-not $TargetFormat) {
        if ($convertCount -gt 0 -and -not $AnalyzeOnly) { Select-TargetFormat }
        elseif ($KeepFormats -contains 'mp3') { $script:TargetFormat = 'mp3' }
        else { $script:TargetFormat = 'aac' }
    }
    if ($convertCount -gt 0 -and $TargetFormat -eq 'mp3' -and -not $tools.HasLame) {
        throw 'This ffmpeg build has no MP3 encoder (libmp3lame). Use -TargetFormat aac, or install a full build (winget install Gyan.FFmpeg).'
    }

    $plan = New-Plan $target $analysis
    Show-Plan $target $analysis $plan

    if ($plan.NothingToDo) {
        Write-Host ''
        Write-Good 'Nothing to do - the stick already looks right for the car.'
        Write-Info 'Tip: if the car plays tracks out of order, run again with -ForceReformat.'
        $script:DiscardSession = $true
        return
    }
    if ($AnalyzeOnly) {
        Write-Host ''
        Write-Info '-AnalyzeOnly: stopping here. Nothing was changed.'
        $script:DiscardSession = $true
        return
    }
    if (-not $plan.Fits) { throw 'The files would not fit on the stick (see above). Nothing was changed.' }
    if (-not $plan.WorkFits) { throw 'Not enough free space for the work folder. Free some up or use -WorkDir on another drive. Nothing was changed.' }

    Confirm-Plan $target $plan

    if ($plan.NeedsFormat) { $root = Invoke-Reformat $target $analysis $plan $tools }
    else { $root = Invoke-InPlace $target $analysis $tools }

    Write-Step 'Done'
    Write-Info "The stick ($root) is ready. Eject it with 'Safely Remove Hardware' before unplugging."
    Write-Info "Work folder (backup/originals, converted files, log): $script:Session"
    Write-Info 'Keep it until the stick works in the car, then delete it.'
}

# Run unless dot-sourced (dot-sourcing loads the functions, e.g. for testing).
if ($MyInvocation.InvocationName -ne '.') {
    $exitCode = 0
    try {
        Main
    }
    catch [System.OperationCanceledException] {
        Write-Host ''
        Write-Host "    $($_.Exception.Message)" -ForegroundColor Yellow
        $script:DiscardSession = $true
        $exitCode = 2
    }
    catch {
        $exitCode = 1
        Write-Host ''
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        if (-not $script:Touched) { Write-Host 'Nothing on the stick was changed.' -ForegroundColor Red }
    }
    finally {
        if ($script:Recovery) {
            Write-Host ''
            Write-Host $script:Recovery -ForegroundColor Yellow
        }
        if ($script:TranscriptOn) { try { Stop-Transcript | Out-Null } catch { } }
        if ($script:DiscardSession -and $script:Session -and (Test-Path -LiteralPath $script:Session)) {
            # Only a log so far: tidy up.
            try { Remove-Item -LiteralPath $script:Session -Recurse -Force } catch { }
        }
        if ($PauseAtEnd -and -not $script:Relaunched) {
            Write-Host ''
            [void](Read-Host 'Press Enter to close this window')
        }
    }
    exit $exitCode
}
