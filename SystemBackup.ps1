# ============================================================
#  Winzilla Backup (SystemBackup.ps1)  -  Move Windows from an old PC to a new one (Acronis-light)
#  Saves drive C: (and optionally more drives) as a compressed image on a USB stick / external disk.
#  Restore: boot from the boot stick (see README.md / Restore.cmd)
# ============================================================
#  Without -Action the console menu starts. With -Action the tool runs one task without
#  questions (answers come from the parameters / -AnswersJson) - interface for a GUI.
# ============================================================
param(
    [ValidateSet('ListDrives', 'ListDisks', 'Status', 'PreCheck', 'Estimate', 'DriverStatus',
                 'ListBigFiles', 'ListForeignApps', 'ListGhostDevices', 'Backup', 'Verify',
                 'ExportDrivers', 'InstallDrivers', 'AfterMove', 'CreateBootStick', 'UpdateBootStick')]
    [string]$Action,
    [string]$Target,          # target / backup drive letter, e.g. E
    [string]$Drives,          # extra drives to back up, e.g. "D,F" (C: is always included)
    [ValidateSet('Normal', 'Fast')]
    [string]$Mode = 'Normal',
    [switch]$Esd,             # maximum compression (only with -Mode Normal)
    [switch]$SkipAv,          # exclude DISM / target folder from virus scanning during the task
    [string]$Staging,         # staging drive letter, 0 = none, empty = best one if needed
    [switch]$Replace,         # replace an existing backup / driver folder
    [string]$Disk,            # disk number for CreateBootStick
    [string]$AnswersJson,     # further answers: '{"backup.bigfiles.search":"y", ...}'
    [switch]$Json             # machine-readable events (one JSON object per line) on stdout
)

$ErrorActionPreference = 'Stop'
$script:NonInteractive = [bool]$Action
$script:JsonOut  = [bool]$Json
$script:ExitCode = 0
$script:CancelFlag = Join-Path $env:ProgramData 'SystemBackup_cancel.flag'
if ($script:JsonOut) { try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { } }

function Send-Event([string]$Type, [hashtable]$Data = @{}) {
    # One JSON object per line on stdout (only with -Json)
    if (-not $script:JsonOut) { return }
    $o = [ordered]@{ event = $Type; time = (Get-Date -Format 's') }
    foreach ($k in $Data.Keys) { $o[$k] = $Data[$k] }
    [Console]::Out.WriteLine(($o | ConvertTo-Json -Compress -Depth 6))
}

function Set-Title([string]$Text) {
    # The window title cannot be set without a console window (e.g. started hidden by a GUI)
    try { $Host.UI.RawUI.WindowTitle = $Text } catch { }
}

# Answers for -Action: parameters first, -AnswersJson overrides
$script:Answers = @{}
if ($Target)  { $script:Answers['target.drive'] = $Target }
if ($Drives)  { $script:Answers['backup.drives'] = (@($Drives -split '[\s,;:]+' | Where-Object { $_ -and $_ -ne ([string]$env:SystemDrive[0]) }) -join ' ') }
$script:Answers['backup.mode'] = if ($Mode -eq 'Fast') { '2' } else { '1' }
if ($Esd)     { $script:Answers['backup.esd'] = 'y' }
if ($SkipAv)  { $script:Answers['backup.skipav'] = 'y'; $script:Answers['drivers.export.skipav'] = 'y' }
if ($PSBoundParameters.ContainsKey('Staging')) { $script:Answers['backup.staging'] = $Staging }
if ($Replace) { $script:Answers['backup.replace'] = 'y'; $script:Answers['drivers.export.replace'] = 'y' }
if ($Disk)    { $script:Answers['bootstick.disk'] = $Disk }
if ($AnswersJson) {
    try { foreach ($pr in ($AnswersJson | ConvertFrom-Json).PSObject.Properties) { $script:Answers[$pr.Name] = [string]$pr.Value } }
    catch { Send-Event 'error' @{ text = "AnswersJson is not valid JSON: $($_.Exception.Message)" }; exit 6 }
}

# ---- Administrator rights ----
# Read-only actions also work without them (a GUI can show information before it asks for elevation).
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
$readOnly = $Action -in 'ListDrives', 'ListDisks', 'Status', 'PreCheck', 'Estimate', 'DriverStatus',
                       'ListBigFiles', 'ListForeignApps', 'ListGhostDevices'
if (-not $isAdmin -and $Action -and -not $readOnly) {
    Write-Host "Action $Action needs administrator rights." -ForegroundColor Red
    Send-Event 'error' @{ text = "Action $Action needs administrator rights."; code = 5 }
    Send-Event 'done' @{ action = $Action; ok = $false; exitCode = 5 }
    exit 5
}
if (-not $isAdmin -and -not $Action) {
    try {
        Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    } catch {
        Write-Host 'Administrator rights were declined. The tool does not work without them.' -ForegroundColor Red
        Read-Host 'Press Enter to exit'
    }
    exit
}

Set-Title 'Winzilla Backup (Administrator)'
$script:LogFile = $null

# ---- Turn off the console's QuickEdit mode ----
# Otherwise a click into the window pauses EVERYTHING (DISM too) until Esc is pressed.
try {
    if (-not ('SBConsole' -as [type])) {
        Add-Type -Name SBConsole -Namespace '' -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int h);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
'@
    }
    $hIn = [SBConsole]::GetStdHandle(-10)   # input handle
    $mode = [uint32]0
    if ([SBConsole]::GetConsoleMode($hIn, [ref]$mode)) {
        # 0x40 = QuickEdit off, 0x80 = apply extended flags
        [void][SBConsole]::SetConsoleMode($hIn, [uint32](($mode -bor 0x80) -band 0xFFBF))
    }
} catch { }
$script:Version = '0.9.1'
$BackupFolderName = 'SystemBackup'
$DriverFolderName = 'Drivers'
$Fat32Limit = 4000   # MB per part file on FAT32
$script:MainDrive = [string]$env:SystemDrive[0]   # Windows drive (always backed up)

# ---- Load our own files into memory at start ----
# (If the script runs from the stick that option 1 erases, the files are not lost
#  and are written back to the stick afterwards.)
$script:ToolFiles = @{}
$script:AllTools = @('SystemBackup.ps1', 'Start-Backup.bat', 'Restore.cmd', 'RestoreMenu.cmd', 'README.md')
foreach ($f in $script:AllTools) {
    $p = Join-Path $PSScriptRoot $f
    if (Test-Path -LiteralPath $p) { $script:ToolFiles[$f] = [IO.File]::ReadAllBytes($p) }
}

function Save-ToolFiles([string]$DestDir, [string[]]$Names) {
    [void][IO.Directory]::CreateDirectory($DestDir)
    foreach ($n in $Names) {
        if ($script:ToolFiles.ContainsKey($n)) { [IO.File]::WriteAllBytes([IO.Path]::Combine($DestDir, $n), $script:ToolFiles[$n]) }
    }
}

function Write-Log {
    param([string]$Text, [string]$Color = 'White')
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
    if ($script:JsonOut) {
        $lvl = switch ($Color) { 'Red' { 'error' } 'Yellow' { 'warning' } 'Green' { 'success' } default { 'info' } }
        Send-Event 'log' @{ level = $lvl; text = $Text }
    } else { Write-Host $Text -ForegroundColor $Color }
    # Log errors (e.g. drive unplugged) must never stop the script
    if ($script:LogFile) { try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { } }
}

function Set-KeepAwake([bool]$On) {
    # Prevents sleep/hibernate while a long task runs (the screen may still turn off)
    try {
        if (-not ('SBPower' -as [type])) {
            Add-Type -Name SBPower -Namespace '' -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
        }
        # ES_CONTINUOUS = 0x80000000, ES_SYSTEM_REQUIRED = 0x1
        if ($On) { [void][SBPower]::SetThreadExecutionState([uint32]'0x80000001') }
        else     { [void][SBPower]::SetThreadExecutionState([uint32]'0x80000000') }
    } catch { }
}

function Invoke-DismWithStatus {
    # Runs DISM and shows elapsed time + image size meanwhile (window title + one line every 5 min),
    # so you can see it is still working - also in the long phase without a progress bar.
    # With -Json: DISM's output is read from a file and sent as 'progress' events (percent).
    # Cancel: a GUI creates %ProgramData%\SystemBackup_cancel.flag -> DISM is stopped, everything is cleaned up.
    param([string]$Arguments, [string]$WatchFile, [string]$WatchDrive)
    $phase = switch -regex ($Arguments) { '^/Capture' { 'capture' } '^/Export' { 'esd' } '^/Split' { 'split' } default { 'dism' } }
    $outFile = $null
    if ($script:JsonOut) {
        $outFile = Join-Path $env:TEMP "SystemBackup_dism_$PID.txt"
        $p = Start-Process -FilePath "$env:SystemRoot\System32\dism.exe" -ArgumentList $Arguments -NoNewWindow -PassThru -RedirectStandardOutput $outFile
    } else {
        $p = Start-Process -FilePath "$env:SystemRoot\System32\dism.exe" -ArgumentList $Arguments -NoNewWindow -PassThru
    }
    $null = $p.Handle   # needed so ExitCode is available later
    $t0 = Get-Date
    $lastLine = $t0
    $wait = if ($script:JsonOut) { 2000 } else { 15000 }
    Set-KeepAwake $true   # the PC must not go to sleep while DISM runs
    try {
    while (-not $p.WaitForExit($wait)) {
        $min  = [int]((Get-Date) - $t0).TotalMinutes
        $size = 0
        try { $size = ([IO.FileInfo]$WatchFile).Length } catch { }
        if (Test-Path -LiteralPath $script:CancelFlag) {
            try { $p.Kill(); [void]$p.WaitForExit(30000) } catch { }
            $script:ExitCode = 2
            throw 'Cancelled by the user.'
        }
        if ($outFile) {
            $pct = $null
            try {
                $fs = [IO.File]::Open($outFile, 'Open', 'Read', 'ReadWrite')
                try {
                    if ($fs.Length -gt 4096) { [void]$fs.Seek(-4096, 'End') }
                    $tail = (New-Object IO.StreamReader($fs)).ReadToEnd()
                } finally { $fs.Dispose() }
                $m = [regex]::Matches($tail, '(\d{1,3}(?:[.,]\d)?)\s*%')
                if ($m.Count) { $pct = [double]($m[$m.Count - 1].Groups[1].Value -replace ',', '.') }
            } catch { }
            Send-Event 'progress' @{ phase = $phase; percent = $pct; elapsedSec = [int]((Get-Date) - $t0).TotalSeconds; bytes = [int64]$size }
        }
        $status = '{0} min, image so far {1}' -f $min, (Format-GB $size)
        Set-Title "Winzilla Backup running ... $status"
        if ($WatchDrive -and -not (Test-Path -LiteralPath "$WatchDrive\")) {
            Write-Host "`nWARNING: Target drive $WatchDrive is no longer reachable!" -ForegroundColor Red
        }
        if (((Get-Date) - $lastLine).TotalMinutes -ge 5) {
            Write-Host "`n   ... still working ($status) - do not cancel or unplug" -ForegroundColor DarkGray
            if ($size -eq 0 -and $min -ge 60) {
                Write-Host '   (Still 0 GB after 1 hour? Check Task Manager: is "Dism" causing disk activity? If not, press Ctrl+C and start again.)' -ForegroundColor DarkGray
            }
            $lastLine = Get-Date
        }
    }
    } finally {
        Set-KeepAwake $false
        if ($outFile) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue }
    }
    Set-Title 'Winzilla Backup (Administrator)'
    Send-Event 'progress' @{ phase = $phase; percent = 100; elapsedSec = [int]((Get-Date) - $t0).TotalSeconds; done = $true; dismExitCode = $p.ExitCode }
    return $p.ExitCode
}

function Format-GB([double]$Bytes) { '{0:N1} GB' -f ($Bytes / 1GB) }

function Test-YesAnswer([string]$Answer) { return ($Answer.Trim() -match '^(y|yes|j|ja)$') }

function Read-Answer([string]$Id, [string]$Prompt, [string]$Default = '', [switch]$Required) {
    # Console: asks the user. With -Action: takes the answer from the parameters / -AnswersJson,
    # otherwise the (safe) default. $Id is the name of the answer (see the handover document).
    if (-not $script:NonInteractive) { return [string](Read-Host $Prompt) }
    if ($script:Answers.ContainsKey($Id)) { $a = $script:Answers[$Id]; $src = 'given' }
    elseif ($Required) {
        $script:ExitCode = 6
        Send-Event 'error' @{ text = "Answer '$Id' is missing ($Prompt)."; id = $Id; code = 6 }
        throw "Answer '$Id' is missing ($Prompt)."
    } else { $a = $Default; $src = 'default' }
    Write-Host "$Prompt : $a  [$Id, $src]"
    Send-Event 'answer' @{ id = $Id; value = $a; source = $src; question = $Prompt }
    return [string]$a
}

function Confirm-Yes([string]$Question, [switch]$Quiet, [string]$Id = 'confirm', [string]$Default = 'n') {
    # -Quiet: for optional questions (no 'Cancelled.' after n)
    if (Test-YesAnswer (Read-Answer $Id "$Question (y/n)" $Default)) { return $true }
    if (-not $Quiet) {
        Write-Host 'Cancelled.' -ForegroundColor Yellow
        if ($script:NonInteractive -and -not $script:ExitCode) { $script:ExitCode = 2 }
    }
    return $false
}

function Select-TargetDrive {
    $sysLetter = [string]$env:SystemDrive[0]
    $vols = @(Get-Volume | Where-Object {
        $_.DriveLetter -and [string]$_.DriveLetter -ne $sysLetter -and
        $_.DriveType -in 'Removable', 'Fixed' -and $_.Size -gt 0 -and
        $_.FileSystemLabel -ne 'BOOT'
    } | Sort-Object DriveLetter)

    if (-not $vols) { Write-Host 'No external drive found. Connect a USB stick or disk.' -ForegroundColor Red; $script:ExitCode = 6; return $null }

    Write-Host ''
    Write-Host 'Available drives:'
    foreach ($v in $vols) {
        '  {0}:  {1,-20} {2,-6} free {3} of {4}' -f $v.DriveLetter, $v.FileSystemLabel, $v.FileSystem,
            (Format-GB $v.SizeRemaining), (Format-GB $v.Size) | Write-Host
    }
    $letter = (Read-Answer 'target.drive' 'Target drive letter (e.g. E)' -Required).Trim().TrimEnd(':', '\').ToUpper()
    $sel = $vols | Where-Object { [string]$_.DriveLetter -eq $letter } | Select-Object -First 1
    if (-not $sel) { Write-Host "Invalid choice: '$letter'." -ForegroundColor Red; $script:ExitCode = 6; return $null }
    return $sel
}

function New-ExclusionConfig([string]$Path, [bool]$System = $true, [string[]]$Extra = @()) {
    # Files/folders that do not go into the image (paths relative to the drive)
    $ex = @('\$ntfs.log', '\hiberfil.sys', '\pagefile.sys', '\swapfile.sys', '\System Volume Information',
            '\RECYCLER', '\$Recycle.Bin', '\SystemBackup_tmp', '\SystemBackup_Shadow', '\SystemBackup')
    if ($System) {
        $ex += @('\Windows\CSC', '\Windows\Temp\*', '\Windows\SoftwareDistribution\Download\*', '\Windows.old',
                 '\Windows\MEMORY.DMP', '\Windows\Minidump', '\Users\*\AppData\Local\Temp\*', '\Users\*\AppData\Local\CrashDumps',
                 '\Users\*\OneDrive*')   # OneDrive lives in the cloud; cloud-only placeholders make DISM fail in the shadow copy
    }
    $ex += @($Extra | Where-Object { $_ })   # cloud folders and big files excluded by the user
    $txt = "[ExclusionList]`r`n" + ($ex -join "`r`n") + "`r`n`r`n[CompressionExclusionList]`r`n*.mp3`r`n*.zip`r`n*.cab`r`n\WINDOWS\inf\*.pnf`r`n"
    Set-Content -Path $Path -Value $txt -Encoding Unicode
}

function Convert-ToEsd([string]$Wim, [string]$Esd, [char]$DriveLetter, [string]$DismLog) {
    # Converts the WIM into an ESD (written to $Esd). Returns $true = ESD done and verified.
    # The caller deletes the WIM.
    $wimSize = ([IO.FileInfo]$Wim).Length
    $free = (Get-Volume -DriveLetter $DriveLetter).SizeRemaining
    if ($free -lt [int64]($wimSize * 0.7)) {
        Write-Log "WARNING: Not enough space for maximum compression ($(Format-GB $free) free). Keeping the normal image." Yellow
        return $false
    }
    Write-Log 'Applying maximum compression (ESD). This takes a lot longer and slows the PC down ...'
    Remove-Item -LiteralPath $Esd -Force -ErrorAction SilentlyContinue
    $rc = Invoke-DismWithStatus -Arguments "/Export-Image /SourceImageFile:`"$Wim`" /SourceIndex:1 /DestinationImageFile:`"$Esd`" /Compress:recovery /LogPath:`"$DismLog`"" -WatchFile $Esd -WatchDrive "${DriveLetter}:"
    $okEsd = $false
    if ($rc -eq 0 -and [IO.File]::Exists($Esd)) {
        & dism.exe /Get-WimInfo /WimFile:"$Esd" /Index:1 | Out-Null
        $okEsd = ($LASTEXITCODE -eq 0)
    }
    if ($okEsd) {
        Write-Log "Maximum compression: $(Format-GB ([IO.FileInfo]$Esd).Length) instead of $(Format-GB $wimSize)." Green
        return $true
    }
    Remove-Item -LiteralPath $Esd -Force -ErrorAction SilentlyContinue
    Write-Log "WARNING: Maximum compression failed (code $rc). Keeping the normal image." Yellow
    return $false
}

function Convert-TargetToExFat($Vol) {
    # FAT32 only allows files up to 4 GB -> the image must be split and ESD is not possible.
    # Offers to reformat the drive to exFAT. Returns the (possibly new) volume, $null = cancelled.
    $L = [string]$Vol.DriveLetter
    Write-Host ''
    Write-Host "Drive ${L}: is FAT32 - it only allows files up to 4 GB:" -ForegroundColor Yellow
    Write-Host '  - the image has to be split into parts (needs a lot of temporary space on C:)'
    Write-Host '  - maximum compression (ESD) is not possible'
    Write-Host "Recommended: reformat ${L}: to exFAT. Then both work." -ForegroundColor Yellow

    # Safety: never format a partition of the system disk
    try {
        $part = Get-Partition -DriveLetter $Vol.DriveLetter -ErrorAction Stop
        $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
        if ($disk.IsSystem -or $disk.IsBoot) {
            Write-Host "${L}: is on the system disk and will not be reformatted. Keeping FAT32."
            return $Vol
        }
    } catch {
        Write-Host "Cannot determine the disk of ${L}: - it will not be reformatted, to be safe." -ForegroundColor Yellow
        return $Vol
    }

    $files = @(Get-ChildItem -LiteralPath "${L}:\" -Force -ErrorAction SilentlyContinue | Where-Object Name -ne 'System Volume Information')
    Write-Host ("WARNING: Reformatting ERASES EVERYTHING on {0}: (used: {1}, {2} entries)" -f $L,
        (Format-GB ($Vol.Size - $Vol.SizeRemaining)), $files.Count) -ForegroundColor Red
    $a = (Read-Answer 'target.exfat' "Reformat ${L}: to exFAT? Type YES (anything else keeps FAT32)").Trim()
    if ($a -ne 'yes') { Write-Host 'Keeping FAT32.'; return $Vol }

    $label = if ($Vol.FileSystemLabel) { $Vol.FileSystemLabel } else { 'BACKUP' }
    try {
        Format-Volume -DriveLetter $Vol.DriveLetter -FileSystem exFAT -NewFileSystemLabel $label -Confirm:$false -ErrorAction Stop | Out-Null
    } catch {
        Write-Host "ERROR while reformatting: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }
    $new = Get-Volume -DriveLetter $Vol.DriveLetter
    # Write the tool back to the drive right away (if it was started from there, it is gone now)
    Save-ToolFiles "${L}:\" @('Restore.cmd', 'README.md')
    Save-ToolFiles "${L}:\Backup-Script" $script:AllTools
    Write-Host ("{0}: is now exFAT ({1} free)." -f $L, (Format-GB $new.SizeRemaining)) -ForegroundColor Green
    return $new
}

function Set-DefenderSkip([bool]$On, [string[]]$Paths = @(), [bool]$WithDism = $true) {
    # During the backup, excludes ONLY dism.exe and the backup folders (target/staging) from
    # real-time virus scanning. Otherwise Defender scans every file read and the image written -
    # the backup becomes extremely slow. Everything is removed again afterwards.
    # The marker file remembers what WE added: it is removed on the next start even after a hard
    # abort. Exclusions that existed before are never removed.
    $marker = Join-Path $env:ProgramData 'SystemBackup_defender.flag'
    try {
        if ($On) {
            $pref  = Get-MpPreference -ErrorAction Stop
            $added = @()
            $proc  = "$env:SystemRoot\System32\Dism.exe"
            if ($WithDism -and @($pref.ExclusionProcess) -notcontains $proc) {
                Add-MpPreference -ExclusionProcess $proc -ErrorAction Stop
                $added += "P|$proc"
            }
            foreach ($pth in $Paths) {
                if (-not $pth -or @($pref.ExclusionPath) -contains $pth) { continue }
                Add-MpPreference -ExclusionPath $pth -ErrorAction Stop
                $added += "D|$pth"
            }
            if ($added) {
                Add-Content -LiteralPath $marker -Value $added
                if ($WithDism) { Write-Log 'Virus scanner: DISM and the backup folders are excluded during the backup (the rest of the PC stays protected).' }
                else { Write-Log "Virus scanner: target folder $($Paths -join ', ') temporarily excluded (the rest of the PC stays protected)." }
            }
        } elseif (Test-Path -LiteralPath $marker) {
            foreach ($l in Get-Content -LiteralPath $marker) {
                if ($l -match '^P\|(.+)$') { Remove-MpPreference -ExclusionProcess $Matches[1] -ErrorAction SilentlyContinue }
                elseif ($l -match '^D\|(.+)$') { Remove-MpPreference -ExclusionPath $Matches[1] -ErrorAction SilentlyContinue }
            }
            Remove-Item -LiteralPath $marker -Force
            Write-Log 'Virus scanner: exclusions removed again.'
        }
    } catch {
        Write-Log "Note: could not change the virus scanner setting ($($_.Exception.Message)). The backup still works, just slower." Yellow
    }
}

function Set-UsbSuspend([bool]$Off) {
    # Turns off "USB selective suspend" during the backup. Otherwise Windows now and then puts
    # external USB disks/SSDs to sleep -> drive gone -> DISM fails (code 6/21).
    # The old values are kept in a marker file and restored exactly afterwards (also on the next
    # start after a hard abort).
    $marker = Join-Path $env:ProgramData 'SystemBackup_usb.flag'
    $sub = '2a737441-1930-4402-8d77-b2bebba308a3'
    $set = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
    try {
        if ($Off) {
            if (Test-Path -LiteralPath $marker) { return }
            $scheme = [regex]::Match((powercfg /getactivescheme | Out-String), '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}').Value
            $hex = @([regex]::Matches((powercfg /q $scheme $sub $set | Out-String), '0x[0-9a-fA-F]{8}') | ForEach-Object { [Convert]::ToInt32($_.Value, 16) })
            if (-not $scheme -or $hex.Count -lt 2) { throw 'setting not found' }
            $ac = $hex[-2]; $dc = $hex[-1]
            if ($ac -eq 0 -and $dc -eq 0) { return }
            Set-Content -LiteralPath $marker -Value "$scheme|$ac|$dc"
            powercfg /setacvalueindex $scheme $sub $set 0 | Out-Null
            powercfg /setdcvalueindex $scheme $sub $set 0 | Out-Null
            powercfg /setactive $scheme | Out-Null
            Write-Log 'USB power saving turned off during the backup (the USB drive will not be put to sleep).'
        } elseif (Test-Path -LiteralPath $marker) {
            $p = (Get-Content -LiteralPath $marker -TotalCount 1) -split '\|'
            if ($p.Count -eq 3) {
                powercfg /setacvalueindex $p[0] $sub $set ([int]$p[1]) | Out-Null
                powercfg /setdcvalueindex $p[0] $sub $set ([int]$p[2]) | Out-Null
                powercfg /setactive SCHEME_CURRENT | Out-Null
            }
            Remove-Item -LiteralPath $marker -Force
            Write-Log 'USB power saving set back to its previous value.'
        }
    } catch {
        Write-Log "Note: could not change USB power saving ($($_.Exception.Message))." Yellow
    }
}

function Remove-OldShadow([string]$IdFile) {
    # Remove the shadow copy of an aborted run
    if (Test-Path -LiteralPath $IdFile) {
        $oldId = (Get-Content -LiteralPath $IdFile -Raw).Trim()
        Get-CimInstance Win32_ShadowCopy | Where-Object ID -eq $oldId | Remove-CimInstance -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $IdFile -Force
        Write-Log 'Removed the old shadow copy of an aborted backup.'
    }
}

function Backup-OneVolume {
    # Backs up ONE drive: shadow copy -> WIM (in staging or directly on the target)
    # -> then ESD / 4 GB parts / move to the target. Returns the expanded size in bytes.
    param([string]$Letter, [string]$Base, [string]$OutDir, [string]$StageDir, [string]$TargetLetter,
          [bool]$UseEsd, [bool]$Fat32, [bool]$IsSystem, [string]$DismLog, [string]$Stamp,
          [string]$Compress = 'max', [string[]]$Extra = @())
    $src    = "${Letter}:"
    $drive  = "${TargetLetter}:"
    $cfg    = Join-Path $env:TEMP 'SystemBackup_wimscript.ini'
    $link   = Join-Path $env:SystemDrive 'SystemBackup_Shadow'
    $idFile = Join-Path $env:ProgramData 'SystemBackup_shadow.id'
    $staged = ($StageDir -ne $OutDir)
    $wim    = Join-Path $StageDir "$Base.wim"
    $shadow = $null
    try {
        Write-Log "--- Drive $src ---" Cyan
        New-ExclusionConfig $cfg $IsSystem $Extra
        if (Test-Path -LiteralPath $link) { cmd /c rmdir "$link" | Out-Null }
        Remove-OldShadow $idFile
        New-Item -ItemType Directory -Path $StageDir -Force | Out-Null
        Remove-Item -LiteralPath $wim -Force -ErrorAction SilentlyContinue

        # 1) Shadow copy (snapshot). Only works on NTFS/ReFS.
        Write-Log "Creating shadow copy (VSS) of $src ..."
        $code = '?'
        try {
            $res = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = "$src\"; Context = 'ClientAccessible' }
            $code = $res.ReturnValue
            if ($code -eq 0) { $shadow = Get-CimInstance Win32_ShadowCopy | Where-Object ID -eq $res.ShadowID | Select-Object -First 1 }
        } catch { $code = $_.Exception.Message }
        if ($shadow) {
            Set-Content -LiteralPath $idFile -Value $shadow.ID   # for cleanup after a hard abort
            Write-Log "Shadow copy: $($shadow.DeviceObject)"
            cmd /c mklink /d "$link" "$($shadow.DeviceObject)\" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Could not create the link to the shadow copy.' }
            $captureDir = $link
        } elseif ($IsSystem) {
            throw "Shadow copy failed (code $code)."
        } else {
            Write-Log "WARNING: No shadow copy possible (code $code, e.g. on FAT32/exFAT). $src is read directly - do not change anything on it now." Yellow
            $captureDir = "$src\\"   # double backslash, otherwise \" escapes the quote (DISM error 87)
        }
        if ($IsSystem -and -not (Test-Path -LiteralPath (Join-Path $captureDir 'Windows'))) { throw 'Shadow copy is not readable (Windows folder missing).' }

        # 2) Create the image
        Write-Log "Creating compressed image of $src$(if ($staged) { " (staging $StageDir)" }). This can take a long time!"
        Write-Host '   Phase 1: DISM scans all files - there is NO progress bar for a long time.' -ForegroundColor Yellow
        Write-Host '   Phase 2: the progress bar appears. Elapsed time is in the window title + here every 5 min.' -ForegroundColor Yellow
        Write-Host '   Do NOT unplug drives, do NOT close the window.' -ForegroundColor Yellow
        $dismArgs = "/Capture-Image /ImageFile:`"$wim`" /CaptureDir:`"$captureDir`" /Name:`"$Base $Stamp`" " +
                    "/Description:`"$($env:COMPUTERNAME) $src`" /Compress:$Compress /ConfigFile:`"$cfg`" /LogPath:`"$DismLog`""
        $rc = Invoke-DismWithStatus -Arguments $dismArgs -WatchFile $wim -WatchDrive $drive
        if ($rc -ne 0) { throw "DISM capture of $src failed (code $rc). Details: $DismLog" }

        $wimSize = ([IO.FileInfo]$wim).Length
        Write-Log "Image size $src : $(Format-GB $wimSize)"
        if ($IsSystem -and $wimSize -lt 1GB) { throw 'Image is suspiciously small (< 1 GB) - the shadow copy was probably not read correctly.' }
        $vol = Get-Volume -DriveLetter $Letter
        $expanded = [int64]($vol.Size - $vol.SizeRemaining)
        try { $expanded = [int64](Get-WindowsImage -ImagePath $wim -Index 1 -ErrorAction Stop).ImageSize } catch { }

        # 3) Put the final form onto the target
        if ($UseEsd -and (Convert-ToEsd -Wim $wim -Esd "$OutDir\$Base.esd" -DriveLetter $TargetLetter -DismLog $DismLog)) {
            Remove-Item -LiteralPath $wim -Force
        } elseif ($Fat32 -and $wimSize -le ($Fat32Limit * 1MB)) {
            # Smaller than 4 GB: fits on FAT32 in one piece (DISM cannot split such small images anyway)
            Write-Log "Image is smaller than 4 GB - no splitting needed. Copying to $drive ..."
            Move-Item -LiteralPath $wim -Destination "$OutDir\$Base.wim" -Force
        } elseif ($Fat32) {
            Write-Log 'Splitting the image into 4 GB parts for FAT32 ...'
            $rc = Invoke-DismWithStatus -Arguments "/Split-Image /ImageFile:`"$wim`" /SWMFile:`"$OutDir\$Base.swm`" /FileSize:$Fat32Limit /LogPath:`"$DismLog`"" -WatchFile "$OutDir\$Base.swm" -WatchDrive $drive
            if ($rc -ne 0) { throw "DISM split failed (code $rc)." }
            Remove-Item -LiteralPath $wim -Force
        } elseif ($staged) {
            $free = (Get-Volume -DriveLetter $TargetLetter).SizeRemaining
            if ($free -lt ($wimSize + 50MB)) { throw "The image ($(Format-GB $wimSize)) does not fit on $drive ($(Format-GB $free) free)." }
            Write-Log "Copying the image from staging to $drive (can take a few minutes) ..."
            Set-KeepAwake $true
            try { Move-Item -LiteralPath $wim -Destination "$OutDir\$Base.wim" -Force } finally { Set-KeepAwake $false }
        }
        return [int64]$expanded
    }
    finally {
        if (Test-Path -LiteralPath $link) { cmd /c rmdir "$link" | Out-Null }
        if ($shadow) {
            $shadow | Remove-CimInstance -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $idFile -Force -ErrorAction SilentlyContinue
            Write-Log 'Shadow copy removed.'
        }
        Remove-Item -LiteralPath $cfg -Force -ErrorAction SilentlyContinue
        if ($staged) { Remove-Item -LiteralPath $wim -Force -ErrorAction SilentlyContinue }
    }
}

function Select-ExtraVolumes([string]$TargetLetter) {
    # Choose more drives (D:, E: ...) to back up as well
    $main = [string]$script:MainDrive
    $cands = @(Get-Volume | Where-Object {
        $_.DriveLetter -and ([string]$_.DriveLetter -notin @($main, $TargetLetter)) -and
        $_.DriveType -in 'Removable', 'Fixed' -and $_.Size -gt 0 -and $_.FileSystem -and $_.FileSystemLabel -ne 'BOOT'
    } | Sort-Object DriveLetter)
    if (-not $cands) { return @() }
    Write-Host ''
    Write-Host 'These drives can be backed up as well:'
    foreach ($v in $cands) {
        '  {0}:  {1,-20} {2,-6} used {3} of {4}' -f $v.DriveLetter, $v.FileSystemLabel, $v.FileSystem,
            (Format-GB ($v.Size - $v.SizeRemaining)), (Format-GB $v.Size) | Write-Host
    }
    $in = (Read-Answer 'backup.drives' "Enter letters (e.g. D or D E), Enter = only ${main}:").ToUpper()
    $sel = @()
    foreach ($l in @($in -split '[\s,;:\\]+' | Where-Object { $_ })) {
        $v = $cands | Where-Object { [string]$_.DriveLetter -eq $l } | Select-Object -First 1
        if (-not $v) { Write-Host "'$l' is not in the list - ignored." -ForegroundColor Yellow; continue }
        if (@($sel | Where-Object { $_.DriveLetter -eq $v.DriveLetter }).Count -eq 0) { $sel += $v }
    }
    return $sel   # the caller wraps it in @() again (also for 0 or 1 entries)
}

function Select-StagingDir([string]$TargetLetter, [int64]$NeedStage) {
    # Staging: the big WIM image is created there first, only the finished result goes to the target
    $cands = @(Get-Volume | Where-Object {
        $_.DriveLetter -and [string]$_.DriveLetter -ne $TargetLetter -and $_.DriveType -in 'Removable', 'Fixed' -and
        $_.FileSystem -in 'NTFS', 'ReFS', 'exFAT' -and $_.FileSystemLabel -ne 'BOOT'
    } | Sort-Object SizeRemaining -Descending)
    if (-not $cands) { Write-Host 'No other drive (NTFS/exFAT) available for staging.' -ForegroundColor Yellow; return $null }
    Write-Host ("Possible staging drives (about {0} needed, everything is deleted afterwards):" -f (Format-GB $NeedStage))
    foreach ($v in $cands) {
        $hint = if ($v.SizeRemaining -ge $NeedStage) { 'fits' } else { 'probably too small' }
        '  {0}:  {1,-20} free {2}  ({3})' -f $v.DriveLetter, $v.FileSystemLabel, (Format-GB $v.SizeRemaining), $hint | Write-Host
    }
    $best = [string]$cands[0].DriveLetter
    $in = (Read-Answer 'backup.staging' "Drive for staging (Enter = $best, 0 = none)").Trim().TrimEnd(':', '\').ToUpper()
    if ($in -eq '0') { return $null }
    if (-not $in) { $in = $best }
    $v = $cands | Where-Object { [string]$_.DriveLetter -eq $in } | Select-Object -First 1
    if (-not $v) { Write-Host "Invalid choice: '$in'." -ForegroundColor Red; return $null }
    return "$($v.DriveLetter):\SystemBackup_tmp"
}

function Get-CloudRoots {
    # All cloud sync folders registered with Windows (OneDrive, SharePoint libraries, Dropbox,
    # Google Drive, iCloud ...), for all users. They are often NOT under "OneDrive*".
    $base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager'
    $roots = foreach ($k in @(Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue)) {
        $u = Get-ItemProperty -LiteralPath (Join-Path $k.PSPath 'UserSyncRoots') -ErrorAction SilentlyContinue
        if ($u) { $u.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' -and $_.Value -is [string] } | ForEach-Object { $_.Value.TrimEnd('\') } }
    }
    @($roots | Where-Object { $_ -match '^[A-Za-z]:\\.' } | Sort-Object -Unique)
}

function Get-SkippedSize([string]$Letter, [bool]$System, [string[]]$CloudRoots) {
    # How much of the used space does not go into the image at all? (see New-ExclusionConfig)
    # Only for the estimate - an error here must never block the backup.
    $r = "${Letter}:\"
    $sum = [int64]0
    foreach ($f in 'pagefile.sys', 'hiberfil.sys', 'swapfile.sys') {
        $i = Get-Item -LiteralPath "$r$f" -Force -ErrorAction SilentlyContinue
        if ($i) { $sum += $i.Length }
    }
    $dirs = @($CloudRoots)
    if ($System) {
        $dirs += @("${r}Windows\Temp", "${r}Windows\SoftwareDistribution\Download", "${r}Windows.old", "${r}Windows\Minidump")
        $dirs += @(Get-ChildItem -LiteralPath "${r}Users" -Directory -Force -ErrorAction SilentlyContinue |
                   ForEach-Object { "$($_.FullName)\AppData\Local\Temp"; "$($_.FullName)\AppData\Local\CrashDumps" })
        $dmp = Get-Item -LiteralPath "${r}Windows\MEMORY.DMP" -Force -ErrorAction SilentlyContinue
        if ($dmp) { $sum += $dmp.Length }
    }
    foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        # Cloud-only placeholders (offline/recall attributes) take no local space -> do not count them
        $s = (Get-ChildItem -LiteralPath $d -Recurse -File -Force -ErrorAction SilentlyContinue |
              Where-Object { -not ([int64]$_.Attributes -band 0x441000) } | Measure-Object Length -Sum).Sum
        if ($s) { $sum += [int64]$s }
    }
    $sum
}

function Find-BigFiles([string]$Root, [int64]$Min, [string[]]$SkipDirs = @()) {
    # Finds files of at least $Min bytes. Does not follow links (junctions), skips locked folders.
    # $SkipDirs: folders that are excluded anyway (cloud folders). Cloud-only placeholders are skipped too.
    $skip = @('pagefile.sys', 'hiberfil.sys', 'swapfile.sys')
    $stack = New-Object System.Collections.Stack
    $stack.Push([IO.DirectoryInfo]$Root)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        try {
            foreach ($e in $d.EnumerateFileSystemInfos()) {
                if ($e -is [IO.DirectoryInfo]) {
                    if (-not ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                        $e.Name -notin 'System Volume Information', 'SystemBackup_Shadow', 'SystemBackup_tmp' -and
                        $SkipDirs -notcontains $e.FullName) { $stack.Push($e) }
                } elseif ($e.Length -ge $Min -and $e.Name -notin $skip -and -not ([int64]$e.Attributes -band 0x441000)) { $e }
            }
        } catch { }
    }
}

function Select-BigFiles($Items) {
    # Offers to EXCLUDE very big files (30 GB and more) from the backup. Nothing is deleted on the PC.
    Write-Host ''
    Write-Host 'Option: find very big files (30 GB and more, e.g. virtual machines) and exclude them from the backup if you want.'
    if (-not (Test-YesAnswer (Read-Answer 'backup.bigfiles.search' 'Search for very big files? (y/n)' 'n'))) { return }
    Write-Host 'Searching for very big files (30 GB and more) - takes 1-3 minutes ...'
    $big = @()
    foreach ($it in $Items) {
        foreach ($f in @(Find-BigFiles "$($it.Letter):\" 30GB $it.CloudFull)) { $big += [pscustomobject]@{ Item = $it; File = $f } }
    }
    if (-not $big) { Write-Host 'No files of 30 GB or more found.'; return }
    $big = @($big | Sort-Object { $_.File.Length } -Descending)

    Write-Host ''
    Write-Host 'These files are very big and make the backup much slower and larger:' -ForegroundColor Yellow
    for ($i = 0; $i -lt $big.Count; $i++) {
        '  {0,2} = {1,9}  {2}' -f ($i + 1), (Format-GB $big[$i].File.Length), $big[$i].File.FullName | Write-Host
    }
    Write-Host ''
    Write-Host '  ===========================  WARNING  ===========================' -ForegroundColor Red
    Write-Host '  Excluded files are NOT in the backup!' -ForegroundColor Red
    Write-Host '  After a restore they are MISSING - for good, with no replacement.' -ForegroundColor Red
    Write-Host '  Examples: ext4.vhdx        = all data of a WSL Linux installation' -ForegroundColor Red
    Write-Host '            .vdi .vhdx .vmdk = a complete virtual machine' -ForegroundColor Red
    Write-Host '  Only exclude what is saved elsewhere or no longer needed.' -ForegroundColor Red
    Write-Host '  ================================================================' -ForegroundColor Red
    Write-Host '  (NOTHING is deleted on this PC - the files are just left out of the backup.)'
    $in = (Read-Answer 'backup.bigfiles.exclude' 'Numbers to EXCLUDE (e.g. 1 3), A = all, Enter = exclude nothing').Trim()
    if (-not $in) { Write-Host 'Nothing is excluded.'; return }
    $sel = @()
    if ($in -match '^[Aa]$') { $sel = $big }
    else {
        foreach ($t in @($in -split '[\s,;]+' | Where-Object { $_ })) {
            if ($t -match '^\d{1,5}$' -and [int]$t -ge 1 -and [int]$t -le $big.Count) {
                if ($sel -notcontains $big[[int]$t - 1]) { $sel += $big[[int]$t - 1] }
            } else { Write-Host "'$t' is not a valid number - ignored." -ForegroundColor Yellow }
        }
    }
    if (-not $sel) { Write-Host 'Nothing is excluded.'; return }

    Write-Host ''
    Write-Host 'These files will NOT be backed up:' -ForegroundColor Red
    foreach ($b in $sel) { '  {0,9}  {1}' -f (Format-GB $b.File.Length), $b.File.FullName | Write-Host -ForegroundColor Red }
    $ok = (Read-Answer 'backup.bigfiles.confirm' 'Really exclude them? They will be missing after a restore! Type YES to confirm').Trim()
    if ($ok -ne 'yes') { Write-Host 'Cancelled - nothing is excluded.' -ForegroundColor Yellow; return }
    foreach ($b in $sel) {
        $b.Item.Excl += ('\' + $b.File.FullName.Substring(3))   # path relative to the drive, e.g. \Users\...\ext4.vhdx
        $b.Item.ExclFull += $b.File.FullName
        $b.Item.Used = [int64]($b.Item.Used - $b.File.Length)
    }
    Write-Host "$($sel.Count) file(s) will be left out of the backup." -ForegroundColor Yellow
}

# ============================================================
#  Pre-move check (old PC) and after-move assistant (new PC)
# ============================================================

function Get-WindowsLicense {
    # Windows license of this PC: channel (OEM/Retail/Volume), activation, key built into the firmware
    $p = Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" -ErrorAction Stop |
         Select-Object -First 1
    $svc = Get-CimInstance SoftwareLicensingService -ErrorAction SilentlyContinue
    $chan = 'unknown'
    if ($p.Description -match 'OEM') { $chan = 'OEM' }
    elseif ($p.Description -match 'RETAIL') { $chan = 'Retail' }
    elseif ($p.Description -match 'VOLUME') { $chan = 'Volume' }
    $edition = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).EditionID
    [pscustomobject]@{
        Channel     = $chan
        Activated   = ($p.LicenseStatus -eq 1)
        Edition     = [string]$edition                                          # e.g. Core (= Home), Professional
        Caption     = (Get-CimInstance Win32_OperatingSystem).Caption
        FwKey       = [string]$svc.OA3xOriginalProductKey                        # key in the firmware of this PC
        FwEdition   = (([string]$svc.OA3xOriginalProductKeyDescription -split '\s+') | Select-Object -Skip 1 -First 1)
    }
}

function Get-DesktopUser {
    # The user who is signed in at the desktop (the script may run as a different admin)
    try {
        $o = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Select-Object -First 1 | Invoke-CimMethod -MethodName GetOwner
        if ($o.User) { return [string]$o.User }
    } catch { }
    return $env:USERNAME
}

function Write-Check([string]$Kind, [string]$Text) {
    # [OK] green, [!] yellow, [i] gray
    Send-Event 'check' @{ kind = $Kind; text = $Text }
    if ($script:JsonOut) { return }
    switch ($Kind) {
        'ok'   { Write-Host "  [OK] $Text" -ForegroundColor Green }
        'warn' { Write-Host "  [!]  $Text" -ForegroundColor Yellow }
        default { Write-Host "  [i]  $Text" }
    }
}

function Show-PreMoveCheck {
    # Checks on the OLD PC what will cause trouble on the new PC - before the backup.
    Write-Host ''
    Write-Host '=== Check before moving (old PC) ===' -ForegroundColor Cyan
    Write-Host 'Checking ... (a few seconds)'

    # 1) Windows license
    try {
        $lic = Get-WindowsLicense
        Write-Host ''
        Write-Host "Windows: $($lic.Caption)"
        switch ($lic.Channel) {
            'OEM'    { Write-Check warn 'License: OEM (came with this PC). It stays with THIS PC.'
                       Write-Check info 'The new PC activates with its own built-in license - but only if it has the SAME edition (Home/Pro).' }
            'Retail' { Write-Check ok   'License: Retail (bought separately). It can be moved - stop using it on the old PC afterwards.' }
            'Volume' { Write-Check warn 'License: company (volume) license. Ask your IT whether you may move it.' }
            default  { Write-Check info 'License type could not be determined.' }
        }
        if (-not $lic.Activated) { Write-Check warn 'Windows is not activated on this PC either.' }
    } catch { Write-Check info "License could not be checked ($($_.Exception.Message))." }

    # 2) Sign-in: password instead of PIN
    Write-Host ''
    $user = Get-DesktopUser
    $kind = 'other'
    try { $kind = if ((Get-LocalUser -Name $user -ErrorAction Stop).PrincipalSource -eq 'MicrosoftAccount') { 'msa' } else { 'local' } } catch { }
    Write-Check warn 'PIN, fingerprint and face sign-in (Windows Hello) do NOT work on the new PC at first.'
    if ($kind -eq 'msa') {
        Write-Check warn "User '$user' signs in with a Microsoft account: you need the PASSWORD of that account."
        Write-Check info 'Not sure you know it? Test it now at https://account.microsoft.com (sign out and in again).'
    } elseif ($kind -eq 'local') {
        Write-Check warn "User '$user' is a local account: you need its Windows PASSWORD (if it has one)."
    } else {
        Write-Check warn "User '$user' is a company/domain account: you need its PASSWORD - and the new PC must reach the company network or Entra ID."
    }
    $plKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device'
    $pl = (Get-ItemProperty -LiteralPath $plKey -ErrorAction SilentlyContinue).DevicePasswordLessBuildVersion
    if ($pl -eq 2) {
        Write-Check warn '"Only allow Windows Hello sign-in" is ON. The password option is then hidden on the sign-in screen.'
        if (Confirm-Yes '  Turn it off now, so you can sign in with your password on the new PC?' -Quiet -Id 'precheck.passwordless') {
            try {
                Set-ItemProperty -LiteralPath $plKey -Name DevicePasswordLessBuildVersion -Value 0 -Type DWord -ErrorAction Stop
                Write-Check ok 'Turned off. (You can turn it on again on the new PC: Settings > Accounts > Sign-in options.)'
            } catch { Write-Check warn "Could not change it: $($_.Exception.Message)" }
        }
    }

    # 3) Company / school account
    Write-Host ''
    $ds = ''
    try { $ds = (& dsregcmd.exe /status 2>$null) -join "`n" } catch { }
    if ($ds -match '(?m)^\s*(AzureAdJoined|DomainJoined)\s*:\s*YES') {
        Write-Check warn 'This PC is JOINED to a company (Entra ID / domain). A copy on another PC may not be allowed to sign in.'
        Write-Check warn 'Ask your IT department before moving it.'
    } elseif ($ds -match '(?m)^\s*WorkplaceJoined\s*:\s*YES') {
        Write-Check info 'A work/school account is registered: Outlook, Teams and work OneDrive will ask you to sign in again.'
    } else {
        Write-Check ok 'No company account on this PC.'
    }

    # 4) Cloud folders
    $cloud = @(Get-CloudRoots)
    if ($cloud) {
        Write-Host ''
        Write-Check info 'Cloud folders are NOT copied - they come back after you sign in on the new PC:'
        foreach ($c in $cloud) { Write-Host "         $c" }
        Write-Check info 'Make sure they are fully synced (OneDrive icon without errors).'
    }

    # 5) Name
    Write-Host ''
    Write-Check info "The new PC will have the same name ($($env:COMPUTERNAME)). Option 7 renames it after the restore."
    Write-Host ''
}

function Get-InstalledApps {
    # Installed programs (64 bit, 32 bit, current user), without updates/system components
    $keys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
    @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue | Where-Object {
        $_.DisplayName -and $_.UninstallString -and $_.SystemComponent -ne 1 -and -not $_.ParentKeyName
    } | Sort-Object DisplayName -Unique)
}

function Get-ForeignApps {
    # Programs that probably belong to the OLD PC's hardware (other manufacturer / graphics / chipset)
    $mfr  = [string](Get-CimInstance Win32_ComputerSystem).Manufacturer
    $gpu  = (@(Get-CimInstance Win32_VideoController).Name) -join ' '
    $cpu  = [string](Get-CimInstance Win32_Processor | Select-Object -First 1).Manufacturer
    $rules = @(
        @{ Name = 'HP';      Pub = '^(HP|Hewlett)';            Here = ($mfr -match '^(HP|Hewlett)') }
        @{ Name = 'Dell';    Pub = '^Dell';                    Here = ($mfr -match '^Dell') }
        @{ Name = 'Lenovo';  Pub = '^Lenovo';                  Here = ($mfr -match '^Lenovo') }
        @{ Name = 'ASUS';    Pub = '^ASUS';                    Here = ($mfr -match '^ASUS') }
        @{ Name = 'Acer';    Pub = '^Acer';                    Here = ($mfr -match '^Acer') }
        @{ Name = 'MSI';     Pub = '^(MSI|Micro-Star)';        Here = ($mfr -match '^(MSI|Micro-Star)') }
        @{ Name = 'Toshiba'; Pub = '^(Toshiba|Dynabook)';      Here = ($mfr -match '^(Toshiba|Dynabook)') }
        @{ Name = 'Fujitsu'; Pub = '^Fujitsu';                 Here = ($mfr -match '^Fujitsu') }
        @{ Name = 'Medion';  Pub = '^Medion';                  Here = ($mfr -match '^Medion') }
        @{ Name = 'Gigabyte'; Pub = '^(Gigabyte|GIGA-BYTE)';   Here = ($mfr -match '^(Gigabyte|GIGA-BYTE)') }
        @{ Name = 'Razer';   Pub = '^Razer';                   Here = ($mfr -match '^Razer') }
        @{ Name = 'Huawei';  Pub = '^Huawei';                  Here = ($mfr -match '^Huawei') }
        @{ Name = 'NVIDIA';  Pub = '^NVIDIA';                  Here = ($gpu -match 'NVIDIA') }
        @{ Name = 'AMD';     Pub = '^(Advanced Micro Devices|AMD)'; Here = ($gpu -match 'AMD|Radeon' -or $cpu -match 'AMD') }
        @{ Name = 'Intel';   Pub = '^Intel';                   Here = ($gpu -match 'Intel' -or $cpu -match 'Intel') }
    )
    foreach ($a in Get-InstalledApps) {
        foreach ($r in $rules) {
            if (-not $r.Here -and [string]$a.Publisher -match $r.Pub) {
                [pscustomobject]@{ Name = $a.DisplayName; Vendor = $r.Name; Uninstall = [string]$a.UninstallString }
                break
            }
        }
    }
}

function Remove-ForeignApps {
    $apps = @(Get-ForeignApps)
    if (-not $apps) { Write-Check ok 'No programs of other hardware manufacturers found.'; return }
    Write-Host 'These programs probably belong to the OLD PC (other manufacturer or graphics/chipset):' -ForegroundColor Yellow
    for ($i = 0; $i -lt $apps.Count; $i++) { '  {0,2} = [{1}] {2}' -f ($i + 1), $apps[$i].Vendor, $apps[$i].Name | Write-Host }
    Write-Host '  Only remove what you do not need - when in doubt, keep it.' -ForegroundColor DarkGray
    $in = (Read-Answer 'aftermove.uninstall' 'Numbers to UNINSTALL (e.g. 1 3), A = all, Enter = none').Trim()
    if (-not $in) { return }
    $sel = if ($in -match '^[Aa]$') { $apps } else {
        @($in -split '[\s,;]+' | Where-Object { $_ -match '^\d{1,5}$' -and [int]$_ -ge 1 -and [int]$_ -le $apps.Count } |
          Sort-Object -Unique | ForEach-Object { $apps[[int]$_ - 1] })
    }
    foreach ($a in $sel) {
        Write-Host "Uninstalling $($a.Name) ... (the program's own uninstaller may open - follow it)"
        try {
            if ($a.Uninstall -match '(?i)msiexec.*(\{[0-9A-F-]{36}\})') {
                $p = Start-Process msiexec.exe -ArgumentList "/x $($Matches[1])" -Wait -PassThru
            } else {
                $p = Start-Process cmd.exe -ArgumentList "/c `"$($a.Uninstall)`"" -Wait -PassThru
            }
            Write-Host "  done (code $($p.ExitCode))."
        } catch { Write-Host "  could not start the uninstaller: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

function Get-GhostDevices {
    # Devices of the OLD PC that are no longer present (old chipset, graphics, WLAN, camera ...)
    $classes = @('System', 'Display', 'Net', 'HDC', 'SCSIAdapter', 'Processor', 'Firmware', 'Extension', 'SoftwareComponent',
                 'MEDIA', 'Camera', 'Image', 'Battery', 'Sensor', 'Biometric', 'Monitor', 'SecurityDevices', 'DiskDrive', 'USB')
    @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { -not $_.Present -and $_.Class -in $classes })
}

function Remove-GhostDevices {
    # Devices of the OLD PC that are no longer present (old chipset, graphics, WLAN, camera ...)
    $ghosts = @(Get-GhostDevices)
    if (-not $ghosts) { Write-Check ok 'No leftover devices of the old PC.'; return }
    Write-Host "$($ghosts.Count) device(s) of the old PC are still registered, e.g.:"
    foreach ($g in ($ghosts | Select-Object -First 12)) {
        $n = if ($g.FriendlyName) { $g.FriendlyName } else { $g.InstanceId }
        '  [{0,-12}] {1}' -f $g.Class, $n | Write-Host
    }
    if ($ghosts.Count -gt 12) { Write-Host "  ... and $($ghosts.Count - 12) more" }
    Write-Host '  (Harmless to remove: if a device is plugged in again, Windows simply sets it up again.)' -ForegroundColor DarkGray
    if (-not (Confirm-Yes 'Remove these old devices?' -Quiet -Id 'aftermove.ghosts')) { return }
    $n = 0
    foreach ($g in $ghosts) {
        & pnputil.exe /remove-device "$($g.InstanceId)" | Out-Null
        if ($LASTEXITCODE -eq 0) { $n++ }
    }
    Write-Check ok "$n of $($ghosts.Count) old devices removed."
}

function Start-AfterMove {
    # Assistant for the NEW PC after the restore: activation, name, drivers, cleanup
    Write-Host ''
    Write-Host '=== Finish the move (new PC) ===' -ForegroundColor Cyan
    Write-Host 'Run this on the NEW PC after the restore, connected to the internet.'
    $reboot = $false

    # 1) Activation
    Write-Host ''
    Write-Host '[1/7] Windows activation' -ForegroundColor Cyan
    try {
        $lic = Get-WindowsLicense
        if ($lic.Activated) {
            Write-Check ok "Windows is activated ($($lic.Caption))."
        } else {
            Write-Check warn "Windows is NOT activated ($($lic.Caption))."
            if ($lic.FwKey -and $lic.FwEdition -and $lic.FwEdition -eq $lic.Edition) {
                Write-Check info "This PC has a matching license built in ($($lic.FwEdition))."
                if (Confirm-Yes 'Activate Windows with it now?' -Quiet -Id 'aftermove.activate') {
                    $slmgr = "$env:SystemRoot\System32\slmgr.vbs"
                    & cscript.exe //nologo $slmgr /ipk $lic.FwKey | Out-Null
                    & cscript.exe //nologo $slmgr /ato | Out-Null
                    if ((Get-WindowsLicense).Activated) { Write-Check ok 'Windows is activated now.' }
                    else { Write-Check warn 'Activation did not work yet (internet connected?). Try again later or use Settings > Activation.' }
                }
            } elseif ($lic.FwKey) {
                Write-Check warn "This PC came with a different edition ($($lic.FwEdition)) than the backup ($($lic.Edition))."
                Write-Check info 'Options: buy an upgrade for this edition in Settings > Activation, or enter a key you own.'
            } else {
                Write-Check info 'No license built into this PC. If your license is linked to your Microsoft account, use'
                Write-Check info 'Settings > Activation > Troubleshoot > "I changed hardware on this device recently".'
            }
            if (Confirm-Yes 'Open the activation settings?' -Quiet -Id 'aftermove.openactivation') { Start-Process 'ms-settings:activation' }
        }
    } catch { Write-Check info "Activation could not be checked ($($_.Exception.Message))." }

    # 2) Computer name
    Write-Host ''
    Write-Host '[2/7] Computer name' -ForegroundColor Cyan
    Write-Host "This PC is called '$($env:COMPUTERNAME)' - the same as the old PC. Two PCs with the same name cause trouble in the network."
    $name = (Read-Answer 'aftermove.rename' 'New name (letters, numbers, -; max. 15 characters; Enter = keep)').Trim()
    if ($name) {
        if ($name -notmatch '^[A-Za-z0-9-]{1,15}$' -or $name -match '^\d+$') {
            Write-Check warn "'$name' is not a valid name - kept the old one."
        } else {
            try { Rename-Computer -NewName $name -Force -ErrorAction Stop; $reboot = $true; Write-Check ok "Renamed to '$name' (active after the restart)." }
            catch { Write-Check warn "Rename failed: $($_.Exception.Message)" }
        }
    }

    # 3) Drivers
    Write-Host ''
    Write-Host '[3/7] Drivers' -ForegroundColor Cyan
    $missing = Show-DriverProblems
    if ($missing -gt 0 -or (Confirm-Yes 'Look for driver updates anyway?' -Quiet -Id 'aftermove.drivers')) {
        # Repair-Drivers asks itself for Windows Update and the driver folder
        if (Repair-Drivers -Quiet) { $reboot = $true }
    }

    # 4) Programs of the old hardware
    Write-Host ''
    Write-Host '[4/7] Programs of the old PC' -ForegroundColor Cyan
    try { Remove-ForeignApps } catch { Write-Check info "Could not list programs ($($_.Exception.Message))." }

    # 5) Leftover devices
    Write-Host ''
    Write-Host '[5/7] Leftover devices of the old PC' -ForegroundColor Cyan
    try { Remove-GhostDevices } catch { Write-Check info "Could not check devices ($($_.Exception.Message))." }

    # 6) Disk space
    Write-Host ''
    Write-Host '[6/7] Disk space' -ForegroundColor Cyan
    try {
        $part = Get-Partition -DriveLetter $script:MainDrive -ErrorAction Stop
        $max  = (Get-PartitionSupportedSize -DriveLetter $script:MainDrive -ErrorAction Stop).SizeMax
        if ($max - $part.Size -gt 1GB) {
            Write-Check warn "$(Format-GB ($max - $part.Size)) of the disk are unused behind $($script:MainDrive):."
            if (Confirm-Yes "Add this space to $($script:MainDrive):?" -Quiet -Id 'aftermove.extend') {
                Resize-Partition -DriveLetter $script:MainDrive -Size $max -ErrorAction Stop
                Write-Check ok "$($script:MainDrive): now uses the whole space."
            }
        } else { Write-Check ok "$($script:MainDrive): already uses the whole disk." }
    } catch { Write-Check info "Disk space could not be checked ($($_.Exception.Message))." }

    # 7) Sign-in and accounts
    Write-Host ''
    Write-Host '[7/7] Sign-in and accounts' -ForegroundColor Cyan
    Write-Check info 'Set up PIN / fingerprint / face again: they do not move with the backup.'
    Write-Check info 'Sign in again to Outlook, Teams and OneDrive - cloud folders then download again.'
    Write-Check info 'Run Windows Update once (Settings > Windows Update).'
    if (Confirm-Yes 'Open the sign-in options now (to set up the PIN)?' -Quiet -Id 'aftermove.signin') { Start-Process 'ms-settings:signinoptions' }

    Write-Host ''
    Write-Host 'Move finished.' -ForegroundColor Green
    if ($reboot -and (Confirm-Yes 'A restart is needed. Restart now?' -Quiet -Id 'aftermove.restart')) { Restart-Computer -Force }
}

# ============================================================
#  Backup
# ============================================================

function Start-SystemBackup {
    $script:ExitCode = 2   # = not completed; set to 0 on success or to a specific error code
    Show-PreMoveCheck
    if (-not (Confirm-Yes 'Continue with the backup?' -Id 'backup.continue' -Default 'y')) { return }

    $target = Select-TargetDrive
    if (-not $target) { return }
    if ($target.FileSystem -eq 'FAT32') {
        $target = Convert-TargetToExFat $target
        if (-not $target) { return }
    }

    $T       = [string]$target.DriveLetter
    $drive   = "${T}:"
    $outDir  = "$drive\$BackupFolderName"
    $stamp   = Get-Date -Format 'yyyy-MM-dd_HHmm'
    $isFat32 = $target.FileSystem -eq 'FAT32'
    $main    = [string]$script:MainDrive
    if ($T -eq $main) { Write-Host "The target must not be ${main}: itself." -ForegroundColor Red; return }

    # Which drives? C: always, others optional
    $vols = @(Get-Volume -DriveLetter $main) + @(Select-ExtraVolumes $T)
    $items = @(foreach ($v in $vols) {
        $L = [string]$v.DriveLetter
        $used = [int64]($v.Size - $v.SizeRemaining)
        [pscustomobject]@{
            Vol = $v; Letter = $L; Used = $used; Data = $used; Est = [int64]0; Excl = @(); ExclFull = @(); CloudFull = @()
            IsSystem = ($L -eq [string]$env:SystemDrive[0]); Base = if ($L -eq $main) { 'image' } else { "data_$L" }
        }
    })
    # Always exclude cloud sync folders (OneDrive, SharePoint, Dropbox ...): DISM cannot load files that
    # only exist in the cloud from the shadow copy -> fails with code 6.
    # The data is in the cloud anyway and comes back after signing in on the new PC.
    $cloud = @(Get-CloudRoots)
    foreach ($it in $items) {
        foreach ($c in $cloud) {
            if ($c.Length -gt 3 -and $c.StartsWith("$($it.Letter):\", [StringComparison]::OrdinalIgnoreCase)) {
                $it.Excl += '\' + $c.Substring(3)
                $it.CloudFull += $c
            }
        }
    }
    foreach ($it in $items) { foreach ($c in $it.CloudFull) { Write-Host "Cloud folder is not backed up (it is in the cloud): $c" -ForegroundColor DarkYellow } }

    # Optionally exclude very big files (30 GB and more)
    Select-BigFiles $items

    # Mode: normal (small, slow) or fast
    Write-Host ''
    Write-Host 'How should the backup be made?'
    Write-Host '  1 = Normal   - smallest image, takes long'
    Write-Host '  2 = Fast     - about 2-3x faster, image about 10-20 % larger'
    $fast = ((Read-Answer 'backup.mode' 'Mode (1/2, Enter = 1)' '1').Trim() -eq '2')
    $compress = if ($fast) { 'fast' } else { 'max' }
    # Measured: fast mode gave about 46-49 % of the backed-up data -> with some reserve
    $factor   = if ($fast) { 0.55 } else { 0.5 }
    Write-Host 'Calculating the space needed (temp files, page file and cloud folders are subtracted) ...'
    foreach ($it in $items) {
        $skip = [int64]0
        try { $skip = [int64](Get-SkippedSize $it.Letter $it.IsSystem $it.CloudFull) } catch { }
        $it.Data = [math]::Max([int64]0, [int64]($it.Used - $skip))
        $it.Est  = [int64]($it.Data * $factor)
    }

    # A hard abort (power off, window closed) can leave the previous backup in previous_backup:
    # it is the complete one -> put it back, delete the unfinished files
    $prevDir = "$outDir\previous_backup"
    if (@(Get-ChildItem -LiteralPath $prevDir -File -ErrorAction SilentlyContinue).Count -gt 0) {
        Get-ChildItem -LiteralPath $outDir -File -ErrorAction SilentlyContinue | Where-Object Name -match '^(image|data_)' | Remove-Item -Force
        Get-ChildItem -LiteralPath $prevDir -File | Move-Item -Destination $outDir -Force
        Remove-Item -LiteralPath $prevDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host 'The previous backup was restored after an aborted run.' -ForegroundColor Yellow
    }
    # An existing backup on the target is replaced: its space counts as free for the checks below
    $old = @(Get-ChildItem -LiteralPath $outDir -File -ErrorAction SilentlyContinue | Where-Object Name -match '^(image|data_)')
    $oldSize = [int64]0
    if ($old) {
        $oldSize = [int64](($old | Measure-Object Length -Sum).Sum)
        Write-Host ''
        if (-not (Confirm-Yes "There is already a backup on $drive ($(Format-GB $oldSize)). Replace it?" -Id 'backup.replace')) { return }
    }
    $freeEff = [int64]$target.SizeRemaining + $oldSize

    $estimate = [int64](($items | Measure-Object Est -Sum).Sum)
    $maxWim   = [int64](($items | Measure-Object Est -Maximum).Maximum)
    $esdEst   = [int64]($estimate * 0.7)

    Write-Host ''
    foreach ($it in $items) { Write-Host ("Used on {0}: {1}, of that backed up about {2}  -> image about {3}" -f $it.Letter, (Format-GB $it.Used), (Format-GB $it.Data), (Format-GB $it.Est)) }
    if ($fast) { Write-Host ("Total estimate (fast mode): about {0}" -f (Format-GB $estimate)) }
    else { Write-Host ("Total estimate: normal about {0}, maximum compression (ESD) about {1}" -f (Format-GB $estimate), (Format-GB $esdEst)) }
    if ($oldSize) { Write-Host "Free on $drive : $(Format-GB $target.SizeRemaining) + $(Format-GB $oldSize) of the old backup = $(Format-GB $freeEff)" }
    else { Write-Host "Free on $drive : $(Format-GB $target.SizeRemaining)" }

    # Optional: also convert to ESD format (LZMS, about 25-35 % smaller).
    # Not possible on FAT32, because ESD files cannot be split into 4 GB parts.
    $useEsd = $false
    if (-not $isFat32 -and -not $fast) {
        Write-Host ''
        Write-Host 'Option: MAXIMUM compression (ESD). Saves about 25-35 % space, but takes much longer.'
        $useEsd = Test-YesAnswer (Read-Answer 'backup.esd' 'Use maximum compression? (y/n)' 'n')
    }
    $final = if ($useEsd) { $esdEst } else { $estimate }

    # Space: DISM cannot capture to ESD directly - the normal image is always created first.
    # Without staging, both versions are on the target for a short time with ESD.
    $needNoStage = if ($useEsd) { $final + $maxWim } else { $final }
    $stageDir = $outDir
    if ($isFat32 -or $freeEff -lt $needNoStage) {
        Write-Host ''
        if ($isFat32) {
            Write-Host 'Target is FAT32: the image is created in a staging folder first and then split into 4 GB parts.' -ForegroundColor Yellow
        } else {
            Write-Host ("Space on {0} is tight: about {1} is needed in between, {2} is free." -f $drive, (Format-GB $needNoStage), (Format-GB $freeEff)) -ForegroundColor Yellow
            Write-Host 'With STAGING, the big image is created on another drive first.'
            Write-Host "Only the finished result goes to $drive (about $(Format-GB $final))."
        }
        $s = Select-StagingDir $T $maxWim
        if ($s) { $stageDir = $s }
        elseif ($isFat32) { Write-Host 'On FAT32 it does not work without staging.' -ForegroundColor Red; $script:ExitCode = 3; return }
    }
    $needTarget = if ($stageDir -ne $outDir) { $final } else { $needNoStage }
    if ($freeEff -lt $needTarget) {
        Write-Host ''
        Write-Host "ERROR: Only $(Format-GB $freeEff) free on $drive, about $(Format-GB $needTarget) will probably be needed." -ForegroundColor Red
        Write-Host 'The backup would fail halfway. Solutions: a bigger target, fewer drives, or clean up first.' -ForegroundColor Red
        if (-not (Confirm-Yes 'Try anyway (the estimate may be too high)?' -Id 'backup.tryanyway')) { $script:ExitCode = 3; return }
    }

    # Keep the old backup until the new one is finished - if there is enough space for both.
    # Otherwise it must be deleted first: then a failed backup leaves NO backup.
    $keepOld = $old -and ($target.SizeRemaining -ge $needTarget)
    if ($old -and -not $keepOld) {
        Write-Host ''
        Write-Host "There is not enough space to keep the old backup during the new one." -ForegroundColor Yellow
        Write-Host 'It is deleted first. If the new backup fails, there is NO backup left on the drive.' -ForegroundColor Yellow
        if (-not (Confirm-Yes 'Delete the old backup and continue?' -Id 'backup.deleteold')) { return }
    }
    $names = ($items | ForEach-Object { "$($_.Letter):" }) -join ', '
    Write-Host ''
    Write-Host 'The Windows virus scanner checks every file DISM reads - this often makes the backup MUCH slower.'
    Write-Host 'Recommended: exclude only DISM and the backup folders from scanning during the backup. This is undone automatically afterwards.'
    $skipAv = Test-YesAnswer (Read-Answer 'backup.skipav' 'Exclude DISM from virus scanning during the backup? (y/n)' 'n')
    if (-not (Confirm-Yes "Start the backup of $names to $outDir?" -Id 'backup.start' -Default 'y')) { return }

    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    if ($keepOld) {
        # Same drive -> moving is instant. Deleted after success, moved back after a failure.
        Remove-Item -LiteralPath $prevDir -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path $prevDir -Force | Out-Null
        $old | Move-Item -Destination $prevDir -Force
    } else {
        $old | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    $script:LogFile = "$outDir\backup_$stamp.log"
    $dismLog = "$outDir\dism_backup_$stamp.log"
    $staged  = ($stageDir -ne $outDir)
    $ok      = $false
    $start   = Get-Date

    Write-Log "=== Backup started (Winzilla Backup $script:Version): $($env:COMPUTERNAME) / $names -> $outDir ===" Cyan
    if ($staged) { Write-Log "Staging: $stageDir" }
    Write-Log "Mode: $(if ($fast) { 'Fast (/Compress:fast)' } else { 'Normal (/Compress:max)' })$(if ($useEsd) { ' + maximum compression (ESD)' })"
    foreach ($it in $items) { foreach ($x in $it.ExclFull) { Write-Log "NOT in the backup (excluded by the user): $x" Yellow } }
    foreach ($it in $items) { foreach ($x in $it.CloudFull) { Write-Log "NOT in the backup (cloud folder, it is in the cloud): $x" } }
    if ($skipAv) { Set-DefenderSkip $true @($outDir, $(if ($staged) { $stageDir })) }
    Set-UsbSuspend $true
    try {
        if ($staged -and (Test-Path -LiteralPath $stageDir)) { Remove-Item -LiteralPath $stageDir -Recurse -Force }
        $info = "PC=$($env:COMPUTERNAME)`r`nDATE=$stamp`r`nSYS=$main`r`n"
        foreach ($it in $items) {
            $expanded = Backup-OneVolume -Letter $it.Letter -Base $it.Base -OutDir $outDir -StageDir $stageDir -TargetLetter $T `
                            -UseEsd $useEsd -Fat32 $isFat32 -IsSystem $it.IsSystem -DismLog $dismLog -Stamp $stamp `
                            -Compress $compress -Extra $it.Excl |
                        Select-Object -Last 1
            if ($it.Base -eq 'image') {
                # How big must the target disk be for Windows at least?
                $needGB = [int][math]::Ceiling($expanded / 1GB) + 5
                Write-Log "Expanded about $(Format-GB $expanded) -> the Windows partition needs at least $needGB GB"
                $info = "NEEDGB=$needGB`r`n" + $info
            } else {
                # Extra drive: letter;label;GB needed;original size GB;file name
                $label = ($it.Vol.FileSystemLabel -replace '[^A-Za-z0-9 _-]', '').Trim()
                if (-not $label) { $label = "Data $($it.Letter)" }
                if ($label.Length -gt 32) { $label = $label.Substring(0, 32) }
                $need = [int][math]::Ceiling($expanded / 1GB * 1.1) + 1
                $size = [int][math]::Ceiling($it.Vol.Size / 1GB)
                $info += "VOL=$($it.Letter);$label;$need;$size;$($it.Base)`r`n"
            }
        }

        # Copy the restore script + guide + tool to the target as well
        [IO.File]::WriteAllText("$outDir\info.txt", $info, [Text.Encoding]::ASCII)
        Save-ToolFiles "$drive\" @('Restore.cmd', 'README.md')
        Save-ToolFiles "$drive\Backup-Script" $script:AllTools
        $ok = $true
    }
    catch {
        $msg = $_.Exception.Message
        Write-Log "ERROR: $msg" Red
        if ($script:ExitCode -ne 2 -or $msg -ne 'Cancelled by the user.') {
            $script:ExitCode = if ($msg -match 'does not fit') { 3 } elseif ($msg -match 'DISM') { 4 } else { 1 }
        }
    }
    finally {
        if ($staged -and (Test-Path -LiteralPath $stageDir)) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
        Set-DefenderSkip $false
        Set-UsbSuspend $false
        if (-not $ok) {
            Get-ChildItem -LiteralPath $outDir -File -ErrorAction SilentlyContinue | Where-Object Name -match '^(image|data_)' |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
        if ($keepOld -and (Test-Path -LiteralPath $prevDir)) {
            if ($ok) {
                Remove-Item -LiteralPath $prevDir -Recurse -Force -ErrorAction SilentlyContinue
                Write-Log 'Old backup deleted (the new one is complete).'
            } else {
                Get-ChildItem -LiteralPath $prevDir -File | Move-Item -Destination $outDir -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $prevDir -Recurse -Force -ErrorAction SilentlyContinue
                Write-Log 'The previous backup was kept - it is still usable.' Yellow
            }
        }
    }

    $dur = (Get-Date) - $start
    if ($ok) {
        $size = (Get-ChildItem -LiteralPath $outDir -File | Where-Object Name -match '^(image|data_)' | Measure-Object Length -Sum).Sum
        Write-Log ("=== Backup FINISHED in {0:hh\:mm\:ss}. Size: {1} ===" -f $dur, (Format-GB $size)) Green
        $script:ExitCode = 0
        Send-Event 'result' @{ action = 'Backup'; folder = $outDir; bytes = [int64]$size; durationSec = [int]$dur.TotalSeconds; log = $script:LogFile }
    } else {
        Write-Log '=== Backup FAILED (the incomplete image was deleted) ===' Red
    }
    Write-Host "Log: $script:LogFile"
    $script:LogFile = $null
}

function Test-Backup {
    $target = Select-TargetDrive
    if (-not $target) { return }
    $dir = "$($target.DriveLetter):\$BackupFolderName"
    $bases = @('image')
    if (Test-Path -LiteralPath "$dir\info.txt") {
        foreach ($l in Get-Content -LiteralPath "$dir\info.txt") {
            if ($l -match '^VOL=([^;]+);[^;]*;[^;]*;[^;]*;(.+)$') { $bases += $Matches[2].Trim() }
        }
    }
    $allOk = $true
    foreach ($b in $bases) {
        $f = @("$dir\$b.esd", "$dir\$b.wim", "$dir\$b.swm") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $f) {
            if ($b -eq 'image') { Write-Host "No backup found in $dir." -ForegroundColor Red; $script:ExitCode = 7; return }
            Write-Host "MISSING: $b (esd/wim/swm)" -ForegroundColor Red; $allOk = $false; continue
        }
        Write-Host ''
        Write-Host "Checking $(Split-Path $f -Leaf) ..." -ForegroundColor Cyan
        & dism.exe /Get-WimInfo /WimFile:"$f" /Index:1
        if ($LASTEXITCODE -ne 0) { Write-Host "$(Split-Path $f -Leaf) is DAMAGED or incomplete!" -ForegroundColor Red; $allOk = $false }
        if ($f -like '*.swm' -and -not (Test-SwmParts $dir $b)) { $allOk = $false }
    }
    if ($allOk) {
        Write-Host 'All images are readable and complete.' -ForegroundColor Green
        Write-Host '(This checks the structure and all parts, not every single file inside.)' -ForegroundColor DarkGray
    } else { $script:ExitCode = 7 }
    Send-Event 'result' @{ action = 'Verify'; folder = $dir; ok = $allOk; images = $bases }
}

function Test-SwmParts([string]$Dir, [string]$Base) {
    # Split images: are ALL parts there and do they belong together?
    # WIM header: bytes 24-39 = image GUID, 40-41 = part number, 42-43 = total parts
    $read = {
        param($Path)
        $fs = [IO.File]::OpenRead($Path)
        try { $h = New-Object byte[] 44; if ($fs.Read($h, 0, 44) -ne 44) { return $null } } finally { $fs.Dispose() }
        [pscustomobject]@{ Guid = [BitConverter]::ToString($h, 24, 16); Part = [BitConverter]::ToUInt16($h, 40); Total = [BitConverter]::ToUInt16($h, 42) }
    }
    $first = & $read "$Dir\$Base.swm"
    if (-not $first -or $first.Total -lt 1) { Write-Host "$Base.swm: header cannot be read!" -ForegroundColor Red; return $false }
    $ok = $true
    for ($i = 1; $i -le $first.Total; $i++) {
        $name = if ($i -eq 1) { "$Base.swm" } else { "$Base$i.swm" }
        $path = "$Dir\$name"
        if (-not (Test-Path -LiteralPath $path)) { Write-Host "MISSING: part $i of $($first.Total) ($name)" -ForegroundColor Red; $ok = $false; continue }
        $h = & $read $path
        if (-not $h -or $h.Guid -ne $first.Guid -or $h.Part -ne $i) { Write-Host "DAMAGED or wrong part: $name" -ForegroundColor Red; $ok = $false }
    }
    if ($ok) { Write-Host "All $($first.Total) parts of $Base are there." -ForegroundColor Green }
    return $ok
}

# ============================================================
#  Boot stick
# ============================================================

function Get-WinREImage([string]$Dest) {
    # Copies the Windows Recovery Environment (winre.wim) of this PC to $Dest
    $local = "$env:SystemRoot\System32\Recovery\Winre.wim"
    if (Test-Path -LiteralPath $local) { Copy-Item -LiteralPath $local $Dest -Force; return }

    $info = (& reagentc.exe /info) -join "`n"
    if ($info -notmatch '(?i)harddisk(\d+)\\partition(\d+)(\\[^\s]+)') {
        throw 'Windows Recovery Environment (WinRE) not found or disabled. Check with: reagentc /info'
    }
    $diskNo = [int]$Matches[1]; $partNo = [int]$Matches[2]; $subPath = $Matches[3]
    $part   = Get-Partition -DiskNumber $diskNo -PartitionNumber $partNo
    $used   = @((Get-Volume | Where-Object DriveLetter).DriveLetter | ForEach-Object { [string]$_ })
    $free   = [char[]](82..90 + 72..81) | ForEach-Object { [string]$_ } | Where-Object { $_ -notin $used } | Select-Object -First 1
    if (-not $free) { throw 'No free drive letter.' }
    try {
        Add-PartitionAccessPath -InputObject $part -AccessPath "${free}:\"
        Copy-Item -LiteralPath ("${free}:" + $subPath + "\winre.wim") $Dest -Force
    } finally {
        Remove-PartitionAccessPath -InputObject $part -AccessPath "${free}:\" -ErrorAction SilentlyContinue
    }
}

function Get-WinRE([string]$Dest) {
    Get-WinREImage $Dest
    # winre.wim is hidden/system - set the copy back to "normal"
    if (-not [IO.File]::Exists($Dest)) { throw "WinRE could not be copied ($Dest is missing)." }
    [IO.File]::SetAttributes($Dest, [IO.FileAttributes]::Normal)
}

function New-BootBcd([string]$bcd) {
    # Creates a BCD file that starts boot.wim (WinRE) as a RAM disk
    Remove-Item -LiteralPath $bcd -Force -ErrorAction SilentlyContinue
    $bcdRun = {
        $o = & bcdedit.exe /store $bcd @args
        if ($LASTEXITCODE -ne 0) { throw "bcdedit $args failed: $o" }
        $o
    }
    $o = & bcdedit.exe /createstore $bcd
    if ($LASTEXITCODE -ne 0) { throw "bcdedit /createstore failed: $o" }
    & $bcdRun /create '{ramdiskoptions}' /d 'Ramdisk' | Out-Null
    & $bcdRun /set '{ramdiskoptions}' ramdisksdidevice boot | Out-Null
    & $bcdRun /set '{ramdiskoptions}' ramdisksdipath '\boot\boot.sdi' | Out-Null
    $out = & $bcdRun /create /d 'System-Restore' /application osloader
    if ("$out" -notmatch '\{[0-9a-fA-F-]{36}\}') { throw "Could not create the BCD entry: $out" }
    $id = $Matches[0]
    $dev = 'ramdisk=[boot]\sources\boot.wim,{ramdiskoptions}'
    foreach ($kv in @(
            @('device', $dev), @('osdevice', $dev),
            @('path', '\windows\system32\winload.efi'), @('systemroot', '\windows'),
            @('winpe', 'yes'), @('detecthal', 'yes'))) {
        & $bcdRun /set $id $kv[0] $kv[1] | Out-Null
    }
    & $bcdRun /create '{bootmgr}' /d 'Windows Boot Manager' | Out-Null
    & $bcdRun /set '{bootmgr}' device boot | Out-Null
    & $bcdRun /set '{bootmgr}' default $id | Out-Null
    & $bcdRun /set '{bootmgr}' displayorder $id | Out-Null
    & $bcdRun /set '{bootmgr}' timeout 0 | Out-Null
}

function Add-RestoreMenu([string]$Wim, [string]$Work) {
    # Builds the restore menu into boot.wim: it starts automatically when booting
    # (instead of Troubleshoot -> Advanced options -> Command Prompt).
    $mnt = Join-Path $Work 'mnt'
    [void][IO.Directory]::CreateDirectory($mnt)
    & dism.exe /Cleanup-Wim | Out-Null   # leftovers of earlier aborts
    $o = & dism.exe /Mount-Image /ImageFile:"$Wim" /Index:1 /MountDir:"$mnt"
    if ($LASTEXITCODE -ne 0) { throw "boot.wim could not be opened:`n$($o -join "`n")" }
    $ok = $false
    try {
        $sys = "$mnt\Windows\System32"
        foreach ($n in 'Restore.cmd', 'RestoreMenu.cmd') {
            if (-not $script:ToolFiles.ContainsKey($n)) { throw "$n is missing next to the script." }
            [IO.File]::WriteAllBytes("$sys\$n", $script:ToolFiles[$n])
        }
        $ini = "$sys\winpeshl.ini"
        if (Test-Path -LiteralPath $ini) {
            # The file belongs to TrustedInstaller -> take ownership so it can be replaced
            & takeown.exe /F "$ini" /A | Out-Null
            & icacls.exe "$ini" /grant '*S-1-5-32-544:F' | Out-Null
            [IO.File]::SetAttributes($ini, [IO.FileAttributes]::Normal)
        }
        # More RAM-disk space (X:) for the restore environment: default is only 32 MB,
        # loading drivers and DISM need more. Not fatal if the image does not support it.
        & dism.exe /Image:"$mnt" /Set-ScratchSpace:512 | Out-Null
        $iniText = "[LaunchApps]`r`nX:\Windows\System32\wpeinit.exe`r`nX:\Windows\System32\cmd.exe, /c X:\Windows\System32\RestoreMenu.cmd`r`n"
        [IO.File]::WriteAllText($ini, $iniText, [Text.Encoding]::ASCII)
        $ok = $true
    } finally {
        if ($ok) {
            $o = & dism.exe /Unmount-Image /MountDir:"$mnt" /Commit
            if ($LASTEXITCODE -ne 0) {
                & dism.exe /Unmount-Image /MountDir:"$mnt" /Discard | Out-Null
                throw "boot.wim could not be saved:`n$($o -join "`n")"
            }
        } else {
            & dism.exe /Unmount-Image /MountDir:"$mnt" /Discard | Out-Null
        }
    }
}

function Clear-BootWork([string]$Work) {
    # Cleans up leftovers of an aborted run. A boot.wim that is still mounted locks the folder
    # ("access denied") - so unmount it first, then delete.
    if (-not (Test-Path -LiteralPath $Work)) { return $true }
    $mnt = Join-Path $Work 'mnt'
    if (Test-Path -LiteralPath $mnt) {
        Write-Host 'Cleaning up leftovers of an aborted run ...'
        & dism.exe /Unmount-Image /MountDir:"$mnt" /Discard | Out-Null
    }
    & dism.exe /Cleanup-Wim | Out-Null
    try {
        Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction Stop
        return $true
    } catch {
        Write-Host "ERROR: Work folder $Work is still locked ($($_.Exception.Message))." -ForegroundColor Red
        Write-Host 'Solution: restart the PC and choose this option again.' -ForegroundColor Yellow
        return $false
    }
}

function New-BootWim([string]$Work) {
    # Gets WinRE of this PC and builds in the restore menu. Returns the path to the finished boot.wim.
    $wim = Join-Path $Work 'boot.wim'
    Write-Host '      Copying the recovery environment (WinRE) ...'
    Get-WinRE $wim | Out-Null
    Write-Host '      Building in the restore menu (1-3 min) ...'
    Add-RestoreMenu $wim $Work | Out-Null
    Write-Host "      OK ($(Format-GB ([IO.FileInfo]$wim).Length))"
    return $wim
}

function Install-BootFiles([string]$b, [string]$d, [string]$wim, [string]$Work) {
    # Writes boot files + BCD to the BOOT part and the tool to both parts
    foreach ($dir in "$b\EFI\Boot", "$b\EFI\Microsoft\Boot", "$b\boot", "$b\sources") {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    Copy-Item -LiteralPath "$env:SystemRoot\Boot\EFI\bootmgfw.efi" "$b\EFI\Boot\bootx64.efi" -Force
    Copy-Item -LiteralPath "$env:SystemRoot\Boot\DVD\EFI\boot.sdi" "$b\boot\boot.sdi" -Force
    if (Test-Path -LiteralPath "$env:SystemRoot\Boot\Fonts") {
        # Copy the contents (not the folder), otherwise an update creates Fonts\Fonts
        [void][IO.Directory]::CreateDirectory("$b\EFI\Microsoft\Boot\Fonts")
        Copy-Item -Path "$env:SystemRoot\Boot\Fonts\*" "$b\EFI\Microsoft\Boot\Fonts\" -Force -ErrorAction SilentlyContinue
    }
    $dst = "$b\sources\boot.wim"
    if (Test-Path -LiteralPath $dst) { [IO.File]::SetAttributes($dst, [IO.FileAttributes]::Normal) }
    Copy-Item -LiteralPath $wim $dst -Force

    $bcd = Join-Path $Work 'BCD'
    New-BootBcd $bcd
    $bcdDst = "$b\EFI\Microsoft\Boot\BCD"
    if (Test-Path -LiteralPath $bcdDst) { [IO.File]::SetAttributes($bcdDst, [IO.FileAttributes]::Normal) }
    Copy-Item -LiteralPath $bcd $bcdDst -Force

    Save-ToolFiles "$b\" @('Restore.cmd', 'README.md')
    Save-ToolFiles "$d\" @('Restore.cmd', 'README.md')
    Save-ToolFiles "$d\Backup-Script" $script:AllTools
    # Remove files of the old German version so the stick is not confusing
    foreach ($old in "$b\LIESMICH.md", "$d\LIESMICH.md", "$d\Backup-Script\LIESMICH.md", "$d\Backup-Script\Backup-Starten.bat") {
        Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
    }
}

function Update-BootStick {
    # Only renews the BOOT part + tool files. The backup on BACKUP is kept.
    $script:ExitCode = 2
    $boots = @(Get-Volume | Where-Object { $_.FileSystemLabel -eq 'BOOT' -and $_.DriveLetter })
    if ($boots.Count -ne 1) {
        Write-Host 'Exactly ONE boot stick (part BOOT) must be connected.' -ForegroundColor Red; $script:ExitCode = 6; return
    }
    $b = "$($boots[0].DriveLetter):"
    $diskNo = (Get-Partition -DriveLetter $boots[0].DriveLetter).DiskNumber
    $data = Get-Partition -DiskNumber $diskNo | Where-Object { $_.DriveLetter -and $_.DriveLetter -ne [char]0 } |
            Get-Volume | Where-Object FileSystemLabel -eq 'BACKUP' | Select-Object -First 1
    if (-not $data) { Write-Host 'Part BACKUP not found on the stick.' -ForegroundColor Red; $script:ExitCode = 6; return }
    $d = "$($data.DriveLetter):"
    Write-Host "Boot stick found: BOOT = $b, BACKUP = $d. The backup is kept."
    if (-not (Confirm-Yes 'Renew the boot part and tool files?' -Id 'bootstick.update' -Default 'y')) { return }

    $work = Join-Path $env:TEMP 'SystemBackup_boot'
    if (-not (Clear-BootWork $work)) { return }
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        Write-Host '[1/2] Creating the boot image ...'
        $wim = New-BootWim $work
        Write-Host '[2/2] Writing boot files and tool to the stick ...'
        Install-BootFiles $b $d $wim $work
        Write-Host 'Boot stick UPDATED.' -ForegroundColor Green
        $script:ExitCode = 0
        Send-Event 'result' @{ action = 'UpdateBootStick'; boot = $b; backup = $d }
    }
    catch {
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        $script:ExitCode = 1; Send-Event 'error' @{ text = $_.Exception.Message }
    }
    finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

function New-BootStick {
    $script:ExitCode = 2
    Write-Host ''
    Write-Host 'Creates a bootable restore stick from the recovery environment of this PC.'
    Write-Host 'The stick gets 2 parts: BOOT (2 GB, for starting) and BACKUP (the rest, for the image).'
    Write-Host 'WARNING: The chosen stick is COMPLETELY ERASED!' -ForegroundColor Yellow

    $disks = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsSystem -and -not $_.IsBoot } | Sort-Object Number)
    if (-not $disks) { Write-Host 'No USB drive found.' -ForegroundColor Red; $script:ExitCode = 6; return }
    Write-Host ''
    foreach ($d in $disks) { '  Disk {0}:  {1,-30} {2}' -f $d.Number, $d.FriendlyName, (Format-GB $d.Size) | Write-Host }
    $no = (Read-Answer 'bootstick.disk' 'Disk number of the stick' -Required).Trim()
    $disk = $disks | Where-Object { [string]$_.Number -eq $no } | Select-Object -First 1
    if (-not $disk) { Write-Host "Invalid choice: '$no'." -ForegroundColor Red; $script:ExitCode = 6; return }
    if ($disk.Size -lt 3.5GB) { Write-Host 'Stick too small (at least 4 GB, better 32-64 GB).' -ForegroundColor Red; $script:ExitCode = 3; return }
    $ans = (Read-Answer 'bootstick.erase' "Really erase disk $no ($($disk.FriendlyName))? Type YES" -Required).Trim()
    if ($ans -ne 'yes') { Write-Host 'Cancelled (YES was not typed).' -ForegroundColor Yellow; return }

    # Does the script itself run from this stick?
    $selfOnStick = $false
    try {
        $selfLetter = (Split-Path -Qualifier $PSScriptRoot).TrimEnd(':')
        $selfDisk = (Get-Partition -DriveLetter $selfLetter -ErrorAction Stop).DiskNumber
        $selfOnStick = ($selfDisk -eq $disk.Number)
    } catch { }
    if ($selfOnStick) {
        Write-Host 'Note: the script is on this stick. It is kept in memory and copied back to BACKUP afterwards.' -ForegroundColor Yellow
    }

    $work = Join-Path $env:TEMP 'SystemBackup_boot'
    if (-not (Clear-BootWork $work)) { return }
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        # 1) Get WinRE (before erasing, in case it fails)
        Write-Host '[1/4] Creating the boot image with the restore menu ...'
        $wim = New-BootWim $work

        # 2) Partition the stick (diskpart), then format with PowerShell
        Write-Host '[2/4] Erasing and partitioning the stick ...'
        $dpFile = Join-Path $work 'dp.txt'
        @"
select disk $($disk.Number)
clean
convert mbr
create partition primary size=2048
active
create partition primary
exit
"@ | Set-Content -Path $dpFile -Encoding ASCII
        $dpOut = & diskpart.exe /s $dpFile
        if ($LASTEXITCODE -ne 0) { throw "diskpart failed:`n$($dpOut -join "`n")" }
        Start-Sleep -Seconds 3
        Update-HostStorageCache

        $parts = @(Get-Partition -DiskNumber $disk.Number | Sort-Object PartitionNumber)
        if ($parts.Count -lt 2) { throw 'The partitions were not created. Plug the stick in again and retry.' }

        Write-Host '[3/4] Formatting BOOT (FAT32) and BACKUP (exFAT) ...'
        $parts[0] | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'BOOT'   -Confirm:$false | Out-Null
        $parts[1] | Format-Volume -FileSystem exFAT -NewFileSystemLabel 'BACKUP' -Confirm:$false | Out-Null
        foreach ($pt in $parts[0..1]) {
            $cur = Get-Partition -DiskNumber $disk.Number -PartitionNumber $pt.PartitionNumber
            if (-not $cur.DriveLetter -or $cur.DriveLetter -eq [char]0) { $cur | Add-PartitionAccessPath -AssignDriveLetter }
        }
        Start-Sleep -Seconds 2
        $bootLetter = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $parts[0].PartitionNumber).DriveLetter
        $dataLetter = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $parts[1].PartitionNumber).DriveLetter
        if (-not $bootLetter -or -not $dataLetter -or $bootLetter -eq [char]0 -or $dataLetter -eq [char]0) {
            throw 'The stick parts did not get a drive letter. Plug the stick in again and retry.'
        }
        $b = "${bootLetter}:"
        $d = "${dataLetter}:"

        # 4) Boot files, boot configuration (BCD) and tool onto the stick
        Write-Host '[4/4] Copying boot files (about 1 GB) and tool ...'
        Install-BootFiles $b $d $wim $work

        Write-Host ''
        Write-Host "Boot stick READY.  BOOT = $b   BACKUP = $d" -ForegroundColor Green
        Write-Host "The tool is now also in $d\Backup-Script."
        Write-Host "Next: option 3 (check) and option 4 (create backup) with target $d (BACKUP)."
        $script:ExitCode = 0
        Send-Event 'result' @{ action = 'CreateBootStick'; boot = $b; backup = $d }
    }
    catch {
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        $script:ExitCode = 1; Send-Event 'error' @{ text = $_.Exception.Message }
    }
    finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================
#  Drivers
# ============================================================

function Export-Drivers {
    # Saves the (third-party) drivers of THIS PC to <drive>:\Drivers\<Manufacturer_Model>.
    # Best run on the TARGET PC (if Windows still runs there) or on an identical PC.
    # Restore.cmd lets you choose the matching subfolder of \Drivers during the restore.
    Write-Host ''
    $script:ExitCode = 2
    Write-Host 'Saves the drivers of THIS PC (WLAN, chipset, disk controller ...) to the stick.'
    Write-Host 'Useful on the TARGET PC or an identical PC - during the restore you then choose this folder.'
    $target = Select-TargetDrive
    if (-not $target) { return }
    # Name the folder by device model (not by PC name: after a restore old and new PCs have the same name)
    $model = ''
    try {
        $cs = Get-CimInstance Win32_ComputerSystem
        $model = ("$($cs.Manufacturer) $($cs.Model)" -replace '[^A-Za-z0-9 _.-]', '').Trim() -replace '\s+', '_'
    } catch { }
    if (-not $model -or $model -match '^(System_manufacturer|To_be_filled|Default_string)') { $model = $env:COMPUTERNAME }
    if ($model.Length -gt 60) { $model = $model.Substring(0, 60) }
    $dest = "$($target.DriveLetter):\$DriverFolderName\$model"
    Write-Host "Device: $model"
    if (Test-Path -LiteralPath $dest) {
        if (-not (Confirm-Yes "There are already drivers for this device in $dest. Replace them?" -Id 'drivers.export.replace')) { return }
        Remove-Item -LiteralPath $dest -Recurse -Force
    } elseif (-not (Confirm-Yes "Save drivers to $dest?" -Id 'drivers.export.confirm' -Default 'y')) { return }
    [void][IO.Directory]::CreateDirectory($dest)
    # Exclude only the target folder (not PowerShell itself!) from virus scanning during the export
    $skipAv = Test-YesAnswer (Read-Answer 'drivers.export.skipav' 'Exclude the target folder from virus scanning during the export (faster, turned back on automatically)? (y/n)' 'n')
    if ($skipAv) { Set-DefenderSkip $true @($dest) $false }
    Write-Host 'Exporting drivers (1-5 min) ...'
    try { $list = @(Export-WindowsDriver -Online -Destination $dest) }
    finally { if ($skipAv) { Set-DefenderSkip $false } }
    $size = (Get-ChildItem -LiteralPath $dest -Recurse -File | Measure-Object Length -Sum).Sum
    Write-Host ("DONE: {0} drivers, {1} in {2}" -f $list.Count, (Format-GB $size), $dest) -ForegroundColor Green
    $script:ExitCode = 0
    Send-Event 'result' @{ action = 'ExportDrivers'; folder = $dest; drivers = $list.Count; bytes = [int64]$size }
}

function Get-DriverProblems {
    # Devices without a (proper) driver + graphics with the basic driver (then e.g. brightness does not work)
    $bad = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -in 'Error', 'Degraded', 'Unknown' })
    $basic = @(Get-PnpDevice -PresentOnly -Class Display -ErrorAction SilentlyContinue |
               Where-Object { $_.FriendlyName -match 'Basic Display|Basic Render|Standard-VGA|Standard VGA' })
    return @($bad + $basic | Sort-Object InstanceId -Unique)
}

function Show-DriverProblems {
    $p = @(Get-DriverProblems)
    if (-not $p) { Write-Host 'All devices have a driver.' -ForegroundColor Green; return 0 }
    Write-Host "$($p.Count) device(s) without a proper driver:" -ForegroundColor Yellow
    foreach ($d in $p) {
        $name = if ($d.FriendlyName) { $d.FriendlyName } else { $d.InstanceId }
        '  [{0,-12}] {1}' -f $d.Class, $name | Write-Host
    }
    return $p.Count
}

function Install-WUDrivers {
    # Searches drivers on Windows Update (also "optional" drivers) and installs them after asking
    Write-Host 'Searching drivers on Windows Update (1-5 min, needs internet) ...'
    $session  = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $result   = $searcher.Search("IsInstalled=0 and Type='Driver' and IsHidden=0")
    $found = @($result.Updates)
    if (-not $found) { Write-Host 'Windows Update has no further drivers for this PC.' -ForegroundColor Yellow; return $false }
    Write-Host "Found ($($found.Count)):"
    foreach ($u in $found) { Write-Host "  - $($u.Title)" }
    if (-not (Confirm-Yes 'Install these drivers?' -Quiet -Id 'drivers.wu.install' -Default 'y')) { return $false }

    $coll = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($u in $found) { if (-not $u.EulaAccepted) { $u.AcceptEula() }; [void]$coll.Add($u) }
    Write-Host 'Downloading ...'
    $dl = $session.CreateUpdateDownloader(); $dl.Updates = $coll; [void]$dl.Download()
    Write-Host 'Installing ...'
    $inst = $session.CreateUpdateInstaller(); $inst.Updates = $coll
    $r = $inst.Install()
    for ($i = 0; $i -lt $coll.Count; $i++) {
        $code = $r.GetUpdateResult($i).ResultCode   # 2 = OK, 3 = OK with errors, 4 = failed
        $txt = switch ($code) { 2 { 'OK' } 3 { 'partly' } default { "FAILED ($code)" } }
        Write-Host "  $txt  $($coll.Item($i).Title)"
    }
    return [bool]$r.RebootRequired
}

function Repair-Drivers([switch]$Quiet) {
    # Returns $true if a restart is needed.
    # -Quiet: called from 'Finish the move' - it already listed the devices and handles the restart
    if (-not $Quiet) {
        Write-Host ''
        Write-Host 'Checks which devices have no proper driver (e.g. graphics -> brightness, audio)'
        Write-Host "and installs missing drivers via Windows Update and/or from a \$DriverFolderName folder."
        Write-Host ''
        [void](Show-DriverProblems)
    }
    $reboot = $false

    # 1) Windows Update
    Write-Host ''
    if (Confirm-Yes 'Search for drivers on Windows Update?' -Quiet -Id 'drivers.wu' -Default 'y') {
        try { $reboot = Install-WUDrivers }
        catch { Write-Host "Windows Update did not work: $($_.Exception.Message)  (internet connected?)" -ForegroundColor Red }
    }

    # 2) Driver folder on stick/disk (from option 6 or downloaded from the manufacturer; \Treiber = old version)
    $dirs = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { "$($_.Root)$DriverFolderName"; "$($_.Root)Treiber" } |
              Where-Object { Test-Path -LiteralPath $_ })
    foreach ($dir in $dirs) {
        Write-Host ''
        Write-Host "Driver folder $dir :" -ForegroundColor Cyan
        # Do not blindly install everything: otherwise drivers of other devices end up on this PC
        $subs = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)
        $paths = @()
        if ($subs.Count -gt 0) {
            for ($i = 0; $i -lt $subs.Count; $i++) { Write-Host ("  {0} = {1}" -f ($i + 1), $subs[$i].Name) }
            if ($subs.Count -gt 1) { Write-Host '  A = all' }
            Write-Host '  0 = none (skip)'
            $sel = (Read-Answer 'drivers.folder' 'Which folder to install' '0').Trim()
            if ($sel -match '^[Aa]$' -and $subs.Count -gt 1) { $paths = @($dir) }
            elseif ($sel -match '^\d{1,5}$' -and [int]$sel -ge 1 -and [int]$sel -le $subs.Count) { $paths = @($subs[[int]$sel - 1].FullName) }
        } elseif (Confirm-Yes "Install drivers from $dir?" -Quiet -Id 'drivers.folder.confirm') { $paths = @($dir) }
        foreach ($pth in $paths) {
            Write-Host "Installing $pth (can take a few minutes) ..."
            & pnputil.exe /add-driver "$pth\*.inf" /subdirs /install | Out-Null
            Write-Host "Done (pnputil code $LASTEXITCODE)."
            if ($LASTEXITCODE -eq 3010) { $reboot = $true }
        }
    }

    # 3) Detect devices again and show the result
    & pnputil.exe /scan-devices | Out-Null
    Start-Sleep -Seconds 3
    Write-Host ''
    Write-Host 'Result:' -ForegroundColor Cyan
    $left = Show-DriverProblems
    if ($reboot -and -not $Quiet) { Write-Host 'Please RESTART the PC so all drivers become active.' -ForegroundColor Yellow }
    if ($left -gt 0) {
        Write-Host "For the remaining devices: download the driver from the manufacturer's support page (the model is on the bottom of the device)"
        Write-Host "and install it - or put it unpacked into a \$DriverFolderName folder on the stick and repeat this option."
    }
    return $reboot
}

# ============================================================
#  Main menu
# ============================================================

function Get-Backups {
    # Backups on all connected drives (read from \SystemBackup\info.txt)
    foreach ($v in @(Get-Volume | Where-Object { $_.DriveLetter } | Sort-Object DriveLetter)) {
        $info = "$($v.DriveLetter):\$BackupFolderName\info.txt"
        if (-not (Test-Path -LiteralPath $info)) { continue }
        $kv = @{}
        foreach ($l in Get-Content -LiteralPath $info -ErrorAction SilentlyContinue) { if ($l -match '^(\w+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] } }
        $extra = @(Get-Content -LiteralPath $info | Where-Object { $_ -like 'VOL=*' } | ForEach-Object { ($_ -split '[=;]')[1] })
        $sys = if ($kv['SYS']) { $kv['SYS'] } else { 'C' }   # SYS is missing in older backups
        $date = if ($kv['DATE']) { $kv['DATE'] } else { $kv['DATUM'] }   # DATUM = backups of the old German version
        $files = @(Get-ChildItem -LiteralPath "$($v.DriveLetter):\$BackupFolderName" -File -ErrorAction SilentlyContinue | Where-Object Name -match '^(image|data_)')
        [pscustomobject]@{
            Drive     = [string]$v.DriveLetter
            Date      = ($date -replace '^(\d{4})-(\d\d)-(\d\d)_(\d\d)(\d\d)$', '$1-$2-$3 $4:$5')
            PC        = $kv['PC']
            Drives    = @([string]$sys) + $extra
            NeedGB    = $kv['NEEDGB']
            Bytes     = [int64](($files | Measure-Object Length -Sum).Sum)
            Format    = (@($files | ForEach-Object { $_.Extension.TrimStart('.') }) | Select-Object -Unique) -join ','
        }
    }
}

function Show-BackupStatus {
    # Shows in the menu which backups are on connected drives
    foreach ($bk in @(Get-Backups)) {
        Write-Host ("  Backup found on {0}: from {1}, PC {2}, drives {3}" -f $bk.Drive, $bk.Date, $bk.PC,
            (@($bk.Drives | ForEach-Object { "${_}:" }) -join ' ')) -ForegroundColor Green
    }
}

function Get-DriveList {
    # All drives with letter, for a GUI
    $sys = [string]$env:SystemDrive[0]
    $bk = @(Get-Backups | ForEach-Object { $_.Drive })
    foreach ($v in @(Get-Volume | Where-Object { $_.DriveLetter -and $_.Size -gt 0 } | Sort-Object DriveLetter)) {
        $L = [string]$v.DriveLetter
        [pscustomobject]@{
            Letter     = $L
            Label      = $v.FileSystemLabel
            FileSystem = $v.FileSystem
            Type       = [string]$v.DriveType
            SizeBytes  = [int64]$v.Size
            FreeBytes  = [int64]$v.SizeRemaining
            IsSystem   = ($L -eq $sys)
            IsBootPart = ($v.FileSystemLabel -eq 'BOOT')
            CanBeTarget = ($L -ne $sys -and $v.FileSystemLabel -ne 'BOOT' -and [string]$v.DriveType -in 'Removable', 'Fixed')
            HasBackup  = ($bk -contains $L)
        }
    }
}

function Get-BackupEstimate([string[]]$Letters) {
    # Same calculation as before a backup: used space, what is left out, expected image size
    $cloud = @(Get-CloudRoots)
    foreach ($L in $Letters) {
        $v = Get-Volume -DriveLetter $L -ErrorAction SilentlyContinue
        if (-not $v) { continue }
        $isSys = ($L -eq [string]$env:SystemDrive[0])
        $cf = @($cloud | Where-Object { $_.StartsWith("${L}:\", [StringComparison]::OrdinalIgnoreCase) })
        $used = [int64]($v.Size - $v.SizeRemaining)
        $skip = [int64]0
        try { $skip = [int64](Get-SkippedSize $L $isSys $cf) } catch { }
        $data = [math]::Max([int64]0, [int64]($used - $skip))
        [pscustomobject]@{
            Letter = $L; UsedBytes = $used; SkippedBytes = $skip; DataBytes = $data
            ImageNormalBytes = [int64]($data * 0.5); ImageFastBytes = [int64]($data * 0.55); ImageEsdBytes = [int64]($data * 0.5 * 0.7)
            CloudFolders = $cf
        }
    }
}

function Invoke-Action([string]$Name) {
    # Runs ONE task without the menu (for a GUI) and ends with exit code + 'done' event:
    # 0 OK, 1 error, 2 cancelled / not confirmed, 3 not enough space, 4 DISM error,
    # 5 no administrator rights, 6 invalid or missing input, 7 backup missing or damaged
    $script:ExitCode = 0
    Remove-Item -LiteralPath $script:CancelFlag -Force -ErrorAction SilentlyContinue
    Send-Event 'start' @{ action = $Name; version = $script:Version }
    try {
        switch ($Name) {
            'ListDrives'   { Send-Event 'result' @{ action = $Name; drives = @(Get-DriveList) } }
            'Status'       {
                $bks = @(Get-Backups)
                if ($bks) { Show-BackupStatus } else { Write-Host 'No backup found on the connected drives.' }
                Send-Event 'result' @{ action = $Name; backups = $bks }
            }
            'PreCheck'     { Show-PreMoveCheck; Send-Event 'result' @{ action = $Name; cloudFolders = @(Get-CloudRoots); computerName = $env:COMPUTERNAME } }
            'Estimate'     {
                $ls = @([string]$env:SystemDrive[0]) + @(([string]$script:Answers['backup.drives']) -split '\s+' | Where-Object { $_ })
                $est = @(Get-BackupEstimate $ls)
                foreach ($e in $est) { Write-Host ("{0}: used {1}, backed up {2}, image normal {3} / fast {4} / ESD {5}" -f $e.Letter,
                    (Format-GB $e.UsedBytes), (Format-GB $e.DataBytes), (Format-GB $e.ImageNormalBytes), (Format-GB $e.ImageFastBytes), (Format-GB $e.ImageEsdBytes)) }
                Send-Event 'result' @{ action = $Name; drives = $est }
            }
            'DriverStatus' {
                $dp = @(Get-DriverProblems | ForEach-Object { [pscustomobject]@{ Class = $_.Class; Name = $_.FriendlyName; InstanceId = $_.InstanceId; Status = [string]$_.Status } })
                [void](Show-DriverProblems)
                Send-Event 'result' @{ action = $Name; problems = $dp }
            }
            'ListDisks' {
                # USB disks for CreateBootStick (same filter as there)
                $dl = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsSystem -and -not $_.IsBoot } | Sort-Object Number |
                    ForEach-Object { [pscustomobject]@{ Number = $_.Number; Name = $_.FriendlyName; SizeBytes = [int64]$_.Size } })
                foreach ($x in $dl) { Write-Host ('Disk {0}: {1} {2}' -f $x.Number, $x.Name, (Format-GB $x.SizeBytes)) }
                Send-Event 'result' @{ action = $Name; disks = $dl }
            }
            'ListBigFiles' {
                # Same order as the numbers for 'backup.bigfiles.exclude' (with the same -Drives)
                $cloud = @(Get-CloudRoots)
                $ls = @([string]$env:SystemDrive[0]) + @(([string]$script:Answers['backup.drives']) -split '\s+' | Where-Object { $_ })
                $all = @(foreach ($L in $ls) {
                    $cf = @($cloud | Where-Object { $_.StartsWith("${L}:\", [StringComparison]::OrdinalIgnoreCase) })
                    Find-BigFiles "${L}:\" 30GB $cf
                })
                $n = 0
                $bl = @($all | Sort-Object Length -Descending | ForEach-Object { $n++; [pscustomobject]@{ Number = $n; Path = $_.FullName; Bytes = [int64]$_.Length } })
                foreach ($x in $bl) { Write-Host ('{0,2} = {1,9}  {2}' -f $x.Number, (Format-GB $x.Bytes), $x.Path) }
                Send-Event 'result' @{ action = $Name; files = $bl }
            }
            'ListForeignApps' {
                # Same order as the numbers for 'aftermove.uninstall'
                $n = 0
                $al = @(Get-ForeignApps | ForEach-Object { $n++; [pscustomobject]@{ Number = $n; Name = $_.Name; Vendor = $_.Vendor } })
                foreach ($x in $al) { Write-Host ('{0,2} = [{1}] {2}' -f $x.Number, $x.Vendor, $x.Name) }
                Send-Event 'result' @{ action = $Name; apps = $al }
            }
            'ListGhostDevices' {
                $gl = @(Get-GhostDevices | ForEach-Object { [pscustomobject]@{ Class = $_.Class; Name = $(if ($_.FriendlyName) { $_.FriendlyName } else { $_.InstanceId }); InstanceId = $_.InstanceId } })
                Write-Host "$($gl.Count) device(s) of the old PC are still registered."
                Send-Event 'result' @{ action = $Name; devices = $gl }
            }
            'Backup'          { Start-SystemBackup }
            'Verify'          { Test-Backup }
            'ExportDrivers'   { Export-Drivers }
            'InstallDrivers'  { $rb = Repair-Drivers; Send-Event 'result' @{ action = $Name; rebootRequired = [bool]$rb } }
            'AfterMove'       { Start-AfterMove; Send-Event 'result' @{ action = $Name } }
            'CreateBootStick' { New-BootStick }
            'UpdateBootStick' { Update-BootStick }
        }
    } catch {
        if (-not $script:ExitCode) { $script:ExitCode = 1 }
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        Send-Event 'error' @{ text = $_.Exception.Message }
    }
    Remove-Item -LiteralPath $script:CancelFlag -Force -ErrorAction SilentlyContinue
    Send-Event 'done' @{ action = $Name; ok = ($script:ExitCode -eq 0); exitCode = $script:ExitCode }
    exit $script:ExitCode
}

# Remove the virus scanner exclusion / USB setting of a backup that was aborted hard
if ($isAdmin) {
    Set-DefenderSkip $false
    Set-UsbSuspend $false
}

# GUI / automation: run one task without the menu
if ($Action) { Invoke-Action $Action }

while ($true) {
    Write-Host ''
    Write-Host '==============================================' -ForegroundColor Cyan
    Write-Host "   WINZILLA BACKUP $script:Version  -  move your PC to a new one" -ForegroundColor Cyan
    Write-Host '==============================================' -ForegroundColor Cyan
    try { Show-BackupStatus } catch { }
    Write-Host ''
    Write-Host ' PREPARE  (once)' -ForegroundColor Yellow
    Write-Host '   1  Create boot stick           ERASES the stick'
    Write-Host '   2  Update boot stick           after a tool update, the backup is kept'
    Write-Host ''
    Write-Host ' ON THE OLD PC' -ForegroundColor Yellow
    Write-Host '   3  Check before moving         license, password, company account'
    Write-Host '   4  Create backup               C: + other drives if you want'
    Write-Host '   5  Verify backup               is the image readable?'
    Write-Host ''
    Write-Host ' ON THE NEW PC' -ForegroundColor Yellow
    Write-Host '   6  Save drivers of this PC     BEFORE the restore (if Windows still runs)'
    Write-Host '   7  Finish the move             AFTER the restore: activation, name, drivers, cleanup'
    Write-Host '   8  Install missing drivers     AFTER the restore'
    Write-Host ''
    Write-Host '   0  Exit'
    Write-Host ''
    Write-Host ' Restore: boot the new PC from the boot stick, the menu appears by itself.' -ForegroundColor DarkGray
    Write-Host ' While something is running, do NOT click into the window.' -ForegroundColor DarkGray
    $choice = (Read-Host 'Choice (0-8)').Trim()
    try {
        switch ($choice) {
            '1' { New-BootStick }
            '2' { Update-BootStick }
            '3' { Show-PreMoveCheck }
            '4' { Start-SystemBackup }
            '5' { Test-Backup }
            '6' { Export-Drivers }
            '7' { Start-AfterMove }
            '8' { [void](Repair-Drivers) }
            '0' { exit }
            default { Write-Host 'Please enter a number from 0 to 8.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Unexpected ERROR: $($_.Exception.Message)" -ForegroundColor Red
    }
}
