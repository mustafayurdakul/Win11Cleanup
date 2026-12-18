<#
.SYNOPSIS
    Windows 11 cleanup tool with an interactive menu: temp files, Recycle Bin, Disk
    Cleanup, Windows Update and Edge Update caches, driver installer leftovers,
    Store/icon caches, Windows.old, DISM, servicing logs, DNS, restore points,
    firewall reset and optional restart/shutdown.

.DESCRIPTION
    Run without -Steps to open the interactive menu:
        Up/Down = move, Space = select, Left/Right = when finished (None/Restart/Shutdown),
        A = all, N = none, Enter = review and start, Esc/Q = quit.
    Pass -Steps to run unattended (for example from a scheduled task).

    Available steps ([admin] = requires elevation):
      UserTemp            Temp files of the current user (%TEMP%)
      AllUsersTemp        Temp files of every user profile                       [admin]
      WindowsTemp         %SystemRoot%\Temp                                      [admin]
      WindowsUpdateCache  %SystemRoot%\SoftwareDistribution\Download             [admin]
      EdgeUpdateCache     Installers downloaded by Edge Update (Edge, WebView2)  [admin]
      DriverLeftovers     C:\NVIDIA and C:\AMD left by driver installers         [admin]
      RecycleBin          Empty the Recycle Bin on all drives
      StoreCache          Reset the Microsoft Store cache (WSReset.exe)
      IconCache           Delete the icon cache and restart Explorer
      DiskCleanup         cleanmgr.exe with a curated set of safe categories     [admin]
      WindowsOld          Remove Windows.old (previous Windows installation)     [admin]
      DismCleanup         DISM /StartComponentCleanup (WinSxS)                   [admin]
      RestorePoints       Delete all but the newest restore point (system drive) [admin]
      RestorePointsAll    Turn off System Restore, delete ALL restore points     [admin]
      WindowsLogs         CBS and DISM logs in %SystemRoot%\Logs                 [admin]
      FlushDns            Flush the DNS resolver cache
      FirewallReset       Back up, then reset Windows Firewall to defaults       [admin]

    Files in use are skipped and symbolic links / junctions are never followed.
    Use -WhatIf to preview without changing anything.

.PARAMETER Steps
    Steps to run without showing the menu (comma separated). See DESCRIPTION.

.PARAMETER AfterAction
    What to do when finished: None (default), Restart or Shutdown.

.PARAMETER AfterActionDelay
    Seconds to wait before restart/shutdown. Cancel with: shutdown /a. Default: 60.

.PARAMETER TempOlderThanDays
    Only delete temp files last modified more than this many days ago.
    Default: 0 (delete everything that is not in use).

.PARAMETER LogPath
    Log file path. Default: .\logs\cleanup_<timestamp>.log next to the script, or
    %TEMP%\Win11Cleanup\logs when the script is started with irm | iex.
    Firewall backups are written to the same folder.

.NOTES
    Per-user steps (UserTemp, RecycleBin, StoreCache, IconCache) clean the account the
    script runs as. If a standard user elevates with a different admin account, those
    steps clean the admin account instead - run them without elevation in that case.
    The script's own folder and its log folder are never cleaned.

    Exit code: 0 when all steps finished (OK, WARN or SKIP), 1 when at least one step failed.
    Not set when started with irm | iex, where exit would close the PowerShell window.

.EXAMPLE
    .\Invoke-Win11Cleanup.ps1
    Opens the interactive menu.

.EXAMPLE
    .\Invoke-Win11Cleanup.ps1 -WhatIf
    Opens the menu, then only previews what the selected steps would do.

.EXAMPLE
    .\Invoke-Win11Cleanup.ps1 -Steps UserTemp,WindowsTemp,RecycleBin,DiskCleanup -AfterAction Restart
    Runs the given steps unattended, then restarts the PC after 60 seconds.

.EXAMPLE
    irm https://raw.githubusercontent.com/mustafayurdakul/Win11Cleanup/main/Invoke-Win11Cleanup.ps1 | iex
    Downloads and runs the script with the interactive menu, without saving a file.

.EXAMPLE
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/mustafayurdakul/Win11Cleanup/main/Invoke-Win11Cleanup.ps1))) -Steps UserTemp,DiskCleanup
    Same, but with parameters (irm | iex cannot pass them). Run it from an elevated PowerShell.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    # Validated in Main (not ValidateSet) so "A,B" also works via powershell.exe -File.
    [ArgumentCompleter({
            $wordToComplete = $args[2]
            'UserTemp', 'AllUsersTemp', 'WindowsTemp', 'WindowsUpdateCache', 'EdgeUpdateCache', 'DriverLeftovers',
            'RecycleBin', 'StoreCache', 'IconCache', 'DiskCleanup', 'WindowsOld', 'DismCleanup', 'RestorePoints',
            'RestorePointsAll', 'WindowsLogs', 'FlushDns', 'FirewallReset' |
                Where-Object { $_ -like "$wordToComplete*" }
        })]
    [string[]]$Steps,

    [ValidateSet('None', 'Restart', 'Shutdown')]
    [string]$AfterAction = 'None',

    [ValidateRange(0, 3600)]
    [int]$AfterActionDelay = 60,

    [ValidateRange(0, 3650)]
    [int]$TempOlderThanDays = 0,

    [string]$LogPath
)

Set-StrictMode -Version Latest

#region Helpers

$script:LogFile = $null
$script:OutputDir = $null
$script:StepIssues = @{ WARN = 0; ERROR = 0 }
$script:CleanedPaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$script:KeepPaths = @()   # this script's folder and the log folder; never cleaned (set in Main)
# Downloaded again to restart as admin when the script was started with irm | iex (there is no file to restart).
$script:SourceUrl = 'https://raw.githubusercontent.com/mustafayurdakul/Win11Cleanup/main/Invoke-Win11Cleanup.ps1'

# Box-drawing and arrow characters are built at runtime so this file stays plain ASCII
# (Windows PowerShell 5.1 misreads UTF-8 files without a BOM).
$script:Glyph = @{
    H       = [string][char]0x2500
    V       = [string][char]0x2502
    TL      = [string][char]0x250C
    TR      = [string][char]0x2510
    BL      = [string][char]0x2514
    BR      = [string][char]0x2518
    LT      = [string][char]0x251C
    RT      = [string][char]0x2524
    Up      = [string][char]0x2191
    Down    = [string][char]0x2193
    Left    = [string][char]0x2190
    Right   = [string][char]0x2192
    Pointer = [string][char]0x25BA
    Dot     = [string][char]0x00B7
}
$script:TagColor = @{ admin = 'DarkYellow'; slow = 'Magenta'; caution = 'Red' }

function Add-LogFileLine {
    param([string]$Line)
    if ($script:LogFile) {
        $stamped = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Line
        Add-Content -LiteralPath $script:LogFile -Value $stamped -Encoding UTF8 -WhatIf:$false -Confirm:$false
    }
}

function Get-StatusStyle {
    param([string]$Status)
    switch ($Status) {
        'OK'    { return @{ Tag = '[ OK ]'; Color = 'Green' } }
        'WARN'  { return @{ Tag = '[WARN]'; Color = 'Yellow' } }
        'ERROR' { return @{ Tag = '[FAIL]'; Color = 'Red' } }
        'FAIL'  { return @{ Tag = '[FAIL]'; Color = 'Red' } }
        'SKIP'  { return @{ Tag = '[SKIP]'; Color = 'DarkGray' } }
        default { return @{ Tag = '      '; Color = 'Gray' } }
    }
}

function Write-CleanupLog {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO'
    )
    if ($Level -eq 'WARN' -or $Level -eq 'ERROR') { $script:StepIssues[$Level]++ }
    $style = Get-StatusStyle $Level
    Write-Host '   ' -NoNewline
    Write-Host $style.Tag -NoNewline -ForegroundColor $style.Color
    if ($Level -eq 'INFO') { Write-Host " $Message" -ForegroundColor Gray } else { Write-Host " $Message" }
    Add-LogFileLine ('[{0}] {1}' -f $Level, $Message)
}

function Format-Size {
    param([long]$Bytes)
    $abs = [math]::Abs($Bytes)
    if ($abs -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($abs -ge 1MB) { return '{0:N2} MB' -f ($Bytes / 1MB) }
    if ($abs -ge 1KB) { return '{0:N2} KB' -f ($Bytes / 1KB) }
    return "$Bytes B"
}

function Format-Duration {
    param([TimeSpan]$Duration)
    return '{0}:{1:00}' -f [int][math]::Floor($Duration.TotalMinutes), $Duration.Seconds
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-TotalFreeSpace {
    # Sum of free space on all local fixed drives.
    $total = [long]0
    Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue |
        ForEach-Object { $total += [long]$_.FreeSpace }
    return $total
}

function Get-NativeSystemPath {
    # From 32-bit PowerShell, System32 is redirected to SysWOW64; Sysnative reaches the real one.
    param([Parameter(Mandatory)][string]$Name)
    $native = Join-Path $env:SystemRoot "Sysnative\$Name"
    if (Test-Path -LiteralPath $native) { return $native }
    return Join-Path $env:SystemRoot "System32\$Name"
}

function Get-NormalizedPath {
    param([Parameter(Mandatory)][string]$Path)
    return [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
}

function Test-IsDriveRoot {
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    return [string]::Equals($full.TrimEnd('\', '/'), ([IO.Path]::GetPathRoot($full)).TrimEnd('\', '/'),
        [StringComparison]::OrdinalIgnoreCase)
}

function Test-IsSameOrChildPath {
    # True if $Path is $Parent itself or anything inside it (both normalized).
    param([string]$Path, [string]$Parent)
    return [string]::Equals($Path, $Parent, [StringComparison]::OrdinalIgnoreCase) -or
        $Path.StartsWith($Parent + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
}

function Get-ProtectedPath {
    # Folders that must never be emptied, and that no cleaned folder may contain.
    $userProfile = $env:USERPROFILE
    @(
        $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData
        $userProfile, $env:APPDATA, $env:LOCALAPPDATA, $env:OneDrive
        $(if ($userProfile) { Split-Path -Parent $userProfile; Join-Path $userProfile 'Downloads' })
        [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('MyDocuments')
        [Environment]::GetFolderPath('MyPictures'), [Environment]::GetFolderPath('MyMusic')
        [Environment]::GetFolderPath('MyVideos')
    ) | Where-Object { $_ } | ForEach-Object { Get-NormalizedPath $_ }
}

function Get-ChildItemNoReparse {
    # Recursive listing that never descends into symlinks/junctions,
    # so we can't accidentally delete data outside the target folder.
    # Folders in -SkipFolder (full paths) are left out together with their content.
    param([Parameter(Mandatory)][string]$Path, [string[]]$SkipFolder = @())
    $skip = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($folder in $SkipFolder) { [void]$skip.Add($folder) }
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($item in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($item.PSIsContainer) {
                if ($skip.Contains($item.FullName)) { continue }
                $stack.Push($item.FullName)
            }
            $item
        }
    }
}

function Get-UserProfileTempPath {
    Get-CimInstance -ClassName Win32_UserProfile -Filter 'Special = False' -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPath } |
        ForEach-Object { Join-Path $_.LocalPath 'AppData\Local\Temp' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Container }
}

#endregion Helpers

#region Console UI

function Get-UiWidth {
    $width = 0
    try { $width = [Console]::WindowWidth } catch { $width = 0 }
    if ($width -lt 40) { $width = 80 }
    return [math]::Min($width - 1, 78)
}

function Test-RichConsole {
    if ($Host.Name -eq 'Windows PowerShell ISE Host') { return $false }
    try {
        if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return $false }
        return [Console]::WindowWidth -ge 60
    }
    catch { return $false }
}

function Format-Segment {
    param([string]$Text, [string]$Fg = 'Gray', [string]$Bg = '')
    return @{ Text = $Text; Fg = $Fg; Bg = $Bg }
}

function Write-TuiLine {
    # Writes colored segments, clipped and padded to $Width so a redraw fully overwrites the line.
    param([object[]]$Segment = @(), [int]$Width, [string]$PadBg = '', [switch]$NoNewline)
    $length = 0
    foreach ($s in $Segment) {
        if (-not $s.Text) { continue }
        $remaining = $Width - $length
        if ($remaining -le 0) { break }
        $text = if ($s.Text.Length -gt $remaining) { $s.Text.Substring(0, $remaining) } else { $s.Text }
        $params = @{ Object = $text; NoNewline = $true; ForegroundColor = $s.Fg }
        if ($s.Bg) { $params.BackgroundColor = $s.Bg }
        Write-Host @params
        $length += $text.Length
    }
    if ($length -lt $Width) {
        $params = @{ Object = (' ' * ($Width - $length)); NoNewline = $true }
        if ($PadBg) { $params.BackgroundColor = $PadBg }
        Write-Host @params
    }
    if (-not $NoNewline) { Write-Host '' }
}

function Split-TextLine {
    param([string]$Text, [int]$Width)
    $lines = New-Object System.Collections.Generic.List[string]
    $current = ''
    foreach ($word in ($Text -split '\s+')) {
        if (-not $word) { continue }
        if ($current.Length -eq 0) { $current = $word }
        elseif ($current.Length + 1 + $word.Length -le $Width) { $current += ' ' + $word }
        else { $lines.Add($current); $current = $word }
    }
    if ($current) { $lines.Add($current) }
    return $lines.ToArray()
}

function Write-BoxHeader {
    param([string]$Title, [string]$TitleColor = 'White', [string]$Right = '', [string]$RightColor = 'DarkGray', [int]$Width)
    $g = $script:Glyph
    $inner = $Width - 2
    # Drop the right-hand text (then shorten the title) when the window is too narrow.
    if ($Title.Length + $Right.Length + 3 -gt $inner) { $Right = '' }
    if ($Title.Length + 3 -gt $inner) { $Title = $Title.Substring(0, $inner - 3) }
    $gap = [math]::Max(1, $inner - $Title.Length - $Right.Length - 2)
    Write-TuiLine -Width $Width -Segment @((Format-Segment ($g.TL + $g.H * $inner + $g.TR) 'DarkCyan'))
    Write-TuiLine -Width $Width -Segment @(
        (Format-Segment $g.V 'DarkCyan')
        (Format-Segment $Title $TitleColor)
        (Format-Segment (' ' * $gap))
        (Format-Segment $Right $RightColor)
        (Format-Segment '  ')
        (Format-Segment $g.V 'DarkCyan')
    )
    Write-TuiLine -Width $Width -Segment @((Format-Segment ($g.BL + $g.H * $inner + $g.BR) 'DarkCyan'))
}

function Write-MenuFrame {
    param([hashtable]$State, [int]$Width)

    $g = $script:Glyph
    $catalog = $script:StepCatalog

    $title = if ($WhatIfPreference) { '  WINDOWS 11 CLEANUP   PREVIEW MODE' } else { '  WINDOWS 11 CLEANUP' }
    $adminText = if ($State.IsAdmin) { 'Administrator: Yes' } else { 'Administrator: No' }
    $adminColor = if ($State.IsAdmin) { 'Green' } else { 'Yellow' }
    Write-BoxHeader -Title $title -Right $adminText -RightColor $adminColor -Width $Width

    $group = ''
    for ($i = 0; $i -lt $State.Keys.Count; $i++) {
        $key = $State.Keys[$i]
        $step = $catalog[$key]
        if ($step.Group -ne $group) {
            $group = $step.Group
            Write-TuiLine -Width $Width -Segment @((Format-Segment ('  ' + $group.ToUpperInvariant()) 'Cyan'))
        }

        $isCursor = $i -eq $State.Cursor
        $disabled = $step.Admin -and -not $State.IsAdmin
        $isOn = [bool]$State.Selected[$key]
        $bg = if ($isCursor) { 'DarkCyan' } else { '' }
        $pointer = if ($isCursor) { ' ' + $g.Pointer + ' ' } else { '   ' }
        $box = if ($disabled) { '[-]' } elseif ($isOn) { '[x]' } else { '[ ]' }
        $boxColor = if ($disabled) { 'DarkGray' } elseif ($isOn) { 'Green' } else { 'Gray' }
        $textColor = if ($disabled) { 'DarkGray' } elseif ($isCursor -or $isOn) { 'White' } else { 'Gray' }

        $tags = @(@(if ($step.Admin) { 'admin' }) + @($step.Tags) | Where-Object { $_ })
        $tagWidth = 0
        foreach ($tag in $tags) { $tagWidth += $tag.Length + 2 }
        $gap = [math]::Max(1, $Width - 7 - $step.Title.Length - $tagWidth)

        $segments = New-Object System.Collections.Generic.List[hashtable]
        $segments.Add((Format-Segment $pointer 'White' $bg))
        $segments.Add((Format-Segment $box $boxColor $bg))
        $segments.Add((Format-Segment (' ' + $step.Title) $textColor $bg))
        $segments.Add((Format-Segment (' ' * $gap) 'Gray' $bg))
        foreach ($tag in $tags) { $segments.Add((Format-Segment ($tag + '  ') $script:TagColor[$tag] $bg)) }
        Write-TuiLine -Width $Width -Segment $segments.ToArray() -PadBg $bg
    }

    $segments = New-Object System.Collections.Generic.List[hashtable]
    $segments.Add((Format-Segment '  WHEN FINISHED   ' 'Cyan'))
    foreach ($option in 'None', 'Restart', 'Shutdown') {
        if ($option -eq $State.AfterAction) { $segments.Add((Format-Segment " $option " 'Black' 'Cyan')) }
        else { $segments.Add((Format-Segment " $option " 'DarkGray')) }
        $segments.Add((Format-Segment ' '))
    }
    $hint = if ($Width -ge 64) { '  ' + $g.Left + ' ' + $g.Right + ' to change' } else { '  ' + $g.Left + ' ' + $g.Right }
    $segments.Add((Format-Segment $hint 'DarkGray'))
    Write-TuiLine -Width $Width -Segment $segments.ToArray()

    Write-TuiLine -Width $Width -Segment @((Format-Segment ($g.H * $Width) 'DarkGray'))
    $current = $catalog[$State.Keys[$State.Cursor]]
    $desc = @(Split-TextLine -Text $current.Description -Width ($Width - 4))
    if ($desc.Count -gt 2) {
        $desc = @($desc[0], ($desc[1].Substring(0, [math]::Min($desc[1].Length, $Width - 7)) + '...'))
    }
    for ($i = 0; $i -lt 2; $i++) {
        $text = if ($i -lt $desc.Count) { '  ' + $desc[$i] } else { '' }
        Write-TuiLine -Width $Width -Segment @((Format-Segment $text 'Gray'))
    }
    Write-TuiLine -Width $Width -Segment @((Format-Segment ($g.H * $Width) 'DarkGray'))

    $help = @(($g.Up + $g.Down), 'Move', 'Space', 'Select', 'A', 'All', 'N', 'None', 'Enter', 'Start', 'Esc', 'Quit')
    $separator = if ($Width -ge 64) { '  ' } else { ' ' }
    $segments = New-Object System.Collections.Generic.List[hashtable]
    $segments.Add((Format-Segment '  '))
    for ($i = 0; $i -lt $help.Count; $i += 2) {
        $prefix = if ($i -gt 0) { $separator } else { '' }
        $segments.Add((Format-Segment ($prefix + $help[$i]) 'White'))
        $segments.Add((Format-Segment (' ' + $help[$i + 1]) 'DarkGray'))
    }
    Write-TuiLine -Width $Width -Segment $segments.ToArray()

    $count = @($State.Keys | Where-Object { $State.Selected[$_] }).Count
    $right = "$count of $($State.Keys.Count) selected  "
    $left = if ($State.Message) { '  ' + $State.Message } else { '' }
    $maxLeft = $Width - $right.Length - 1
    if ($left.Length -gt $maxLeft) { $left = $left.Substring(0, $maxLeft) }
    Write-TuiLine -Width $Width -NoNewline -Segment @(
        (Format-Segment $left 'Yellow')
        (Format-Segment (' ' * ($Width - $left.Length - $right.Length)))
        (Format-Segment $right 'DarkGray')
    )
}

function Write-ConfirmScreen {
    param([string[]]$Steps, [string]$AfterAction, [int]$Width)

    $title = if ($WhatIfPreference) { '  READY TO START   PREVIEW - nothing will change' } else { '  READY TO START' }
    Write-BoxHeader -Title $title -Width $Width
    Write-Host ''
    Write-Host '  These steps will run, in this order:' -ForegroundColor Gray
    Write-Host ''
    $n = 0
    foreach ($key in $Steps) {
        $n++
        Write-Host ('   {0,2}. ' -f $n) -NoNewline -ForegroundColor DarkGray
        Write-Host $script:StepCatalog[$key].Title -ForegroundColor White
    }
    Write-Host ''
    $afterText = switch ($AfterAction) {
        'Restart'  { "Restart after a $AfterActionDelay second countdown (cancel with: shutdown /a)" }
        'Shutdown' { "Shut down after a $AfterActionDelay second countdown (cancel with: shutdown /a)" }
        default    { 'Nothing - the PC stays on' }
    }
    Write-Host '  When finished: ' -NoNewline -ForegroundColor Gray
    $afterLines = @(Split-TextLine -Text $afterText -Width ($Width - 17))
    Write-Host $afterLines[0] -ForegroundColor Cyan
    foreach ($line in ($afterLines | Select-Object -Skip 1)) { Write-Host ((' ' * 17) + $line) -ForegroundColor Cyan }

    $warnings = @($Steps | ForEach-Object { $script:StepCatalog[$_]['Warning'] } | Where-Object { $_ })
    if ($warnings.Count -gt 0) {
        Write-Host ''
        foreach ($warning in $warnings) {
            $lines = @(Split-TextLine -Text $warning -Width ($Width - 4))
            Write-Host '  ! ' -NoNewline -ForegroundColor Red
            Write-Host $lines[0] -ForegroundColor Yellow
            foreach ($line in ($lines | Select-Object -Skip 1)) { Write-Host ('    ' + $line) -ForegroundColor Yellow }
        }
    }
    Write-Host ''
    Write-Host '  Press ' -NoNewline -ForegroundColor Gray
    Write-Host 'Y' -NoNewline -ForegroundColor Green
    Write-Host ' to start, or any other key to go back.' -ForegroundColor Gray
}

function Write-RunBanner {
    param([int]$StepCount, [string]$AfterAction)
    $g = $script:Glyph
    $title = if ($WhatIfPreference) { '  WINDOWS 11 CLEANUP   PREVIEW MODE' } else { '  WINDOWS 11 CLEANUP' }
    $noun = if ($StepCount -eq 1) { 'step' } else { 'steps' }
    $info = "$StepCount $noun  $($g.Dot)  when finished: $AfterAction"
    Write-BoxHeader -Title $title -Right $info -Width (Get-UiWidth)
}

function Write-StepHeader {
    param([int]$Index, [int]$Total, [string]$Title)
    $g = $script:Glyph
    $label = " [$Index/$Total] "
    $rest = [math]::Max(0, (Get-UiWidth) - 3 - $label.Length - $Title.Length)
    Write-Host ''
    Write-Host ($g.H * 2) -NoNewline -ForegroundColor DarkCyan
    Write-Host $label -NoNewline -ForegroundColor Cyan
    Write-Host "$Title " -NoNewline -ForegroundColor White
    Write-Host ($g.H * $rest) -ForegroundColor DarkCyan
    Add-LogFileLine "--- [$Index/$Total] $Title ---"
}

function Write-RunSummary {
    param([object[]]$Results, [long]$FreeBefore, [long]$FreeAfter, [TimeSpan]$Elapsed)

    $g = $script:Glyph
    $width = Get-UiWidth
    $inner = $width - 2
    $titleWidth = [math]::Max(10, $inner - 30)

    Write-Host ''
    Write-Host ($g.TL + $g.H * $inner + $g.TR) -ForegroundColor DarkCyan
    Write-Host $g.V -NoNewline -ForegroundColor DarkCyan
    Write-Host '  SUMMARY'.PadRight($inner) -NoNewline -ForegroundColor White
    Write-Host $g.V -ForegroundColor DarkCyan
    Write-Host ($g.LT + $g.H * $inner + $g.RT) -ForegroundColor DarkCyan

    foreach ($result in $Results) {
        $style = Get-StatusStyle $result.Status
        $title = $result.Title
        if ($title.Length -gt $titleWidth) { $title = $title.Substring(0, $titleWidth - 3) + '...' }
        $freed = if ($result.Status -eq 'SKIP') { '-' } else { Format-Size $result.Freed }
        $text = ' {0} {1,11}  {2,5}  ' -f $title.PadRight($titleWidth), $freed, (Format-Duration $result.Duration)
        Write-Host $g.V -NoNewline -ForegroundColor DarkCyan
        Write-Host '  ' -NoNewline
        Write-Host $style.Tag -NoNewline -ForegroundColor $style.Color
        Write-Host $text -NoNewline
        Write-Host $g.V -ForegroundColor DarkCyan
        Add-LogFileLine ('SUMMARY {0} {1} | freed {2} | {3}' -f $style.Tag, $result.Title, $freed, (Format-Duration $result.Duration))
    }

    $totalFreed = [math]::Max([long]0, $FreeAfter - $FreeBefore)
    $line = '  Freed: {0}   Free space now: {1}   Time: {2}' -f (Format-Size $totalFreed), (Format-Size $FreeAfter), (Format-Duration $Elapsed)
    $footer = @($line)
    if ($line.Length -gt $inner) {
        $footer = @(('  Freed: {0}   Time: {1}' -f (Format-Size $totalFreed), (Format-Duration $Elapsed)),
            ('  Free space now: {0}' -f (Format-Size $FreeAfter)))
    }
    Write-Host ($g.LT + $g.H * $inner + $g.RT) -ForegroundColor DarkCyan
    foreach ($footerLine in $footer) {
        Write-Host $g.V -NoNewline -ForegroundColor DarkCyan
        Write-Host $footerLine.PadRight($inner) -NoNewline -ForegroundColor Green
        Write-Host $g.V -ForegroundColor DarkCyan
    }
    if ($WhatIfPreference) {
        Write-Host $g.V -NoNewline -ForegroundColor DarkCyan
        Write-Host '  Preview only - nothing was changed.'.PadRight($inner) -NoNewline -ForegroundColor Yellow
        Write-Host $g.V -ForegroundColor DarkCyan
    }
    Write-Host ($g.BL + $g.H * $inner + $g.BR) -ForegroundColor DarkCyan
    Add-LogFileLine $line.Trim()
}

#endregion Console UI

#region Cleanup steps

function Clear-FolderContent {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$OlderThanDays = 0
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        Write-CleanupLog "Not found, skipped: $Path" 'WARN'
        return
    }

    # Safety guard against a misconfigured TEMP variable: never clean a drive root, an
    # important folder, or a folder that contains one (for example %USERPROFILE%\AppData).
    $full = Get-NormalizedPath $Path
    $isRoot = Test-IsDriveRoot $Path
    $containsProtected = @(Get-ProtectedPath | Where-Object { Test-IsSameOrChildPath -Path $_ -Parent $full })
    if ($isRoot -or $containsProtected.Count -gt 0) {
        Write-CleanupLog "Refusing to clean protected location: $full" 'ERROR'
        return
    }
    foreach ($keepPath in $script:KeepPaths) {
        if (Test-IsSameOrChildPath -Path $full -Parent $keepPath) {
            Write-CleanupLog "Skipped $Path - it is inside this script's folder." 'WARN'
            return
        }
    }
    if (-not $script:CleanedPaths.Add($full)) {
        Write-CleanupLog "Already cleaned in this run: $Path"
        return
    }

    $cutoff = (Get-Date).AddDays(-$OlderThanDays)
    # The script's own folder and log folder are skipped, e.g. when it was started from a zip file.
    $items = @(Get-ChildItemNoReparse -Path $Path -SkipFolder $script:KeepPaths)
    $files = @($items | Where-Object { -not $_.PSIsContainer -and $_.LastWriteTime -lt $cutoff })
    $dirs = @($items | Where-Object { $_.PSIsContainer } | Sort-Object { $_.FullName.Length } -Descending)
    $totalBytes = [long]0
    foreach ($file in $files) { $totalBytes += $file.Length }

    $target = '{0} ({1} files, {2})' -f $Path, $files.Count, (Format-Size $totalBytes)
    if (-not $PSCmdlet.ShouldProcess($target, 'Delete files')) { return }

    $deleted = 0; $skipped = 0; $removedDirs = 0; $freed = [long]0
    foreach ($file in $files) {
        try {
            $length = $file.Length
            Remove-Item -LiteralPath $file.FullName -Force -Confirm:$false -ErrorAction Stop
            $deleted++
            $freed += $length
        }
        catch { $skipped++ }
    }

    # Remove now-empty folders, deepest first. Directory.Delete(path, $false)
    # is non-recursive and fails on non-empty folders, which is what we want.
    foreach ($dir in $dirs) {
        if ($dir.LastWriteTime -ge $cutoff) { continue }
        try {
            [IO.Directory]::Delete($dir.FullName, $false)
            $removedDirs++
        }
        catch { Write-Verbose "Folder kept (not empty or in use): $($dir.FullName)" }
    }

    Write-CleanupLog ('{0}: deleted {1} files ({2}), {3} folders; skipped {4} in use' -f `
            $Path, $deleted, (Format-Size $freed), $removedDirs, $skipped) 'OK'
}

function Clear-ExistingFolder {
    # Cleans each folder that exists, and says so when none of them does.
    param([Parameter(Mandatory)][string[]]$Path)
    $found = @($Path | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
    if ($found.Count -eq 0) {
        Write-CleanupLog "Nothing to clean: $($Path -join ', ') not found." 'OK'
        return
    }
    foreach ($folder in $found) { Clear-FolderContent -Path $folder }
}

function Invoke-WithServiceStopped {
    # Stops the running services in -Name, runs -Action, then starts again only the ones it stopped.
    # Errors from Stop-Service or -Action reach the caller, after the services were started again.
    param([Parameter(Mandatory)][string[]]$Name, [Parameter(Mandatory)][scriptblock]$Action)
    $stopped = @()
    try {
        foreach ($serviceName in $Name) {
            $svc = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
            if ($svc -and $svc.Status -ne 'Stopped') {
                Write-CleanupLog "Stopping service $serviceName..."
                Stop-Service -Name $serviceName -Force -Confirm:$false -ErrorAction Stop
                $stopped += $serviceName
            }
        }
        & $Action
    }
    finally {
        foreach ($serviceName in $stopped) {
            try {
                Start-Service -Name $serviceName -Confirm:$false -ErrorAction Stop
                Write-CleanupLog "Restarted service $serviceName."
            }
            catch { Write-CleanupLog "Could not restart service $serviceName : $($_.Exception.Message)" 'WARN' }
        }
    }
}

function Clear-WindowsUpdateCache {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $path = Join-Path $env:SystemRoot 'SoftwareDistribution\Download'
    if (-not $PSCmdlet.ShouldProcess($path, 'Stop wuauserv/bits and delete downloaded updates')) { return }

    try {
        Invoke-WithServiceStopped -Name 'wuauserv', 'bits' -Action { Clear-FolderContent -Path $path -Confirm:$false }
    }
    catch {
        Write-CleanupLog "Windows Update cache cleanup failed: $($_.Exception.Message)" 'ERROR'
    }
}

function Clear-EdgeUpdateCache {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    # Edge Update keeps the installers it downloaded for Edge and WebView2 here; often 1 GB or more.
    $root = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeUpdate'
    $paths = @('Download', 'Install' | ForEach-Object { Join-Path $root $_ } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Container })
    if ($paths.Count -eq 0) {
        Write-CleanupLog 'No Edge Update cache found.' 'OK'
        return
    }
    if (-not $PSCmdlet.ShouldProcess($root, 'Stop Edge Update and delete downloaded installers')) { return }

    try {
        Invoke-WithServiceStopped -Name 'edgeupdate', 'edgeupdatem' -Action {
            foreach ($path in $paths) { Clear-FolderContent -Path $path -Confirm:$false }
        }
    }
    catch {
        Write-CleanupLog "Edge Update cache cleanup failed: $($_.Exception.Message)" 'ERROR'
    }
}

function Clear-UserRecycleBin {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $count = -1
    try {
        $shell = New-Object -ComObject Shell.Application
        $count = $shell.NameSpace(0xA).Items().Count
    }
    catch { Write-Verbose "Could not count Recycle Bin items: $($_.Exception.Message)" }

    if ($count -eq 0) {
        Write-CleanupLog 'Recycle Bin is already empty.' 'OK'
        return
    }

    $label = if ($count -gt 0) { "Recycle Bin ($count items)" } else { 'Recycle Bin' }
    if (-not $PSCmdlet.ShouldProcess($label, 'Empty')) { return }

    if (-not ('Win32.RecycleBin' -as [type])) {
        Add-Type -Namespace Win32 -Name RecycleBin -MemberDefinition @'
[DllImport("shell32.dll", CharSet = CharSet.Unicode)]
public static extern int SHEmptyRecycleBin(IntPtr hwnd, string pszRootPath, uint dwFlags);
'@
    }

    # SHERB_NOCONFIRMATION (1) | SHERB_NOPROGRESSUI (2) | SHERB_NOSOUND (4)
    $hr = [Win32.RecycleBin]::SHEmptyRecycleBin([IntPtr]::Zero, $null, 7)
    if ($hr -eq 0) {
        Write-CleanupLog "Emptied $label." 'OK'
    }
    elseif ($hr -eq -2147418113) {
        # E_UNEXPECTED (0x8000FFFF) is what SHEmptyRecycleBin returns for an empty bin.
        Write-CleanupLog 'Recycle Bin is already empty.' 'OK'
    }
    else {
        Write-CleanupLog ('Failed to empty Recycle Bin (HRESULT 0x{0:X8}).' -f $hr) 'ERROR'
    }
}

function Reset-StoreCache {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $wsreset = Get-NativeSystemPath 'WSReset.exe'
    if (-not (Test-Path -LiteralPath $wsreset)) {
        Write-CleanupLog 'WSReset.exe not found (is the Microsoft Store installed?).' 'WARN'
        return
    }
    if (-not $PSCmdlet.ShouldProcess('Microsoft Store cache', 'Reset with WSReset.exe')) { return }

    $storeWasOpen = [bool](Get-Process -Name 'WinStore.App' -ErrorAction SilentlyContinue)
    Write-CleanupLog 'Running WSReset.exe...'
    try {
        $proc = Start-Process -FilePath $wsreset -WindowStyle Hidden -PassThru -ErrorAction Stop
        if (-not $proc.WaitForExit(120000)) {
            Stop-Process -Id $proc.Id -Force -Confirm:$false -ErrorAction SilentlyContinue
            Write-CleanupLog 'WSReset.exe did not finish within 2 minutes and was stopped.' 'WARN'
            return
        }
    }
    catch {
        Write-CleanupLog "WSReset failed: $($_.Exception.Message)" 'ERROR'
        return
    }

    # WSReset opens the Store when it is done; close it again unless it was already open.
    if (-not $storeWasOpen) {
        for ($i = 0; $i -lt 20; $i++) {
            $store = Get-Process -Name 'WinStore.App' -ErrorAction SilentlyContinue
            if ($store) {
                $store | Stop-Process -Force -Confirm:$false -ErrorAction SilentlyContinue
                break
            }
            Start-Sleep -Milliseconds 500
        }
    }
    Write-CleanupLog 'Microsoft Store cache reset.' 'OK'
}

function Reset-IconCache {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $files = @(
        Get-Item -LiteralPath (Join-Path $env:LOCALAPPDATA 'IconCache.db') -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer') -Filter 'iconcache_*.db' -Force -ErrorAction SilentlyContinue
    )
    if ($files.Count -eq 0) {
        Write-CleanupLog 'No icon cache files found.' 'OK'
        return
    }
    if (-not $PSCmdlet.ShouldProcess("$($files.Count) icon cache files", 'Delete and restart Explorer')) { return }

    # Only touch Explorer in our own session (other signed-in users keep theirs).
    $sessionId = (Get-Process -Id $PID).SessionId
    $getExplorer = { @(Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sessionId }) }
    # Only restart Explorer if it was running (not when run as SYSTEM or with another shell).
    $running = @(& $getExplorer)

    $deleted = 0
    try {
        if ($running.Count -gt 0) { Write-CleanupLog 'Stopping Explorer (the taskbar disappears for a moment)...' }
        foreach ($proc in $running) {
            try { $proc.Kill(); [void]$proc.WaitForExit(5000) }
            catch { Write-Verbose "Could not stop Explorer: $($_.Exception.Message)" }
        }
        foreach ($file in $files) {
            for ($attempt = 0; $attempt -lt 5; $attempt++) {
                try {
                    Remove-Item -LiteralPath $file.FullName -Force -Confirm:$false -ErrorAction Stop
                    $deleted++
                    break
                }
                catch { Start-Sleep -Milliseconds 200 }
            }
        }
    }
    finally {
        # Windows usually restarts Explorer by itself; give it a few seconds first.
        for ($i = 0; $running.Count -gt 0 -and $i -lt 10 -and @(& $getExplorer).Count -eq 0; $i++) { Start-Sleep -Milliseconds 500 }

        if ($running.Count -gt 0 -and @(& $getExplorer).Count -eq 0) {
            $explorerExe = Join-Path $env:SystemRoot 'explorer.exe'
            $launched = $false
            if (Test-IsAdmin) {
                # Starting Explorer from an elevated session would make the taskbar run as
                # admin. Launch it through a one-off scheduled task with a limited token.
                $taskName = 'Win11Cleanup-StartExplorer'
                try {
                    $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\cmd.exe') `
                        -Argument "/c start `"`" `"$explorerExe`""
                    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
                        -LogonType Interactive -RunLevel Limited
                    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
                    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal `
                        -Settings $settings -Force -ErrorAction Stop | Out-Null
                    Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
                    for ($i = 0; $i -lt 20 -and @(& $getExplorer).Count -eq 0; $i++) { Start-Sleep -Milliseconds 250 }
                    $launched = @(& $getExplorer).Count -gt 0
                }
                catch { Write-Verbose "Scheduled-task launch of Explorer failed: $($_.Exception.Message)" }
                finally { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }
            }
            if (-not $launched) { Start-Process -FilePath $explorerExe }
        }
    }

    $restarted = if ($running.Count -gt 0) { '; Explorer restarted' } else { '' }
    if ($deleted -eq $files.Count) {
        Write-CleanupLog "Deleted $deleted icon cache files$restarted." 'OK'
    }
    else {
        Write-CleanupLog "Deleted $deleted of $($files.Count) icon cache files (others were locked)$restarted." 'WARN'
    }
}

# Curated "safe" Disk Cleanup handlers. Deliberately NOT included:
#   DownloadsFolder                - deletes the user's Downloads folder
#   Previous Installations         - Windows.old (separate opt-in step: WindowsOld)
#   Windows ESD installation files - needed for "Reset this PC"
#   User file versions             - File History versions
#   Device Driver Packages         - old drivers (removes driver rollback)
#   Language Pack                  - unused language resources
$script:SafeCleanupCategories = @(
    'Active Setup Temp Folders'
    'BranchCache'
    'D3D Shader Cache'
    'Delivery Optimization Files'
    'Diagnostic Data Viewer database files'
    'Downloaded Program Files'
    'Internet Cache Files'
    'Old ChkDsk Files'
    'RetailDemo Offline Content'
    'Setup Log Files'
    'System error memory dump files'
    'System error minidump files'
    'Temporary Files'
    'Temporary Setup Files'
    'Thumbnail Cache'
    'Update Cleanup'
    'Upgrade Discarded Files'
    'Windows Defender'
    'Windows Error Reporting Files'
    'Windows Upgrade Log Files'
)

function Invoke-DiskCleanup {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string[]]$Categories = $script:SafeCleanupCategories,
        [string]$Label = 'Disk Cleanup',
        [ValidateRange(0, 9999)][int]$ProfileId = 777
    )

    if (-not (Get-Command -Name cleanmgr.exe -ErrorAction SilentlyContinue)) {
        Write-CleanupLog "cleanmgr.exe not found, $Label skipped." 'WARN'
        return
    }

    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
    $flag = 'StateFlags{0:D4}' -f $ProfileId
    try {
        $keys = @(Get-ChildItem -LiteralPath $root -ErrorAction Stop)
    }
    catch {
        Write-CleanupLog "Cannot read $root : $($_.Exception.Message)" 'ERROR'
        return
    }
    $selected = @($keys | Where-Object { $Categories -contains $_.PSChildName })
    if ($selected.Count -eq 0) {
        Write-CleanupLog "No matching Disk Cleanup categories on this PC; $Label skipped." 'WARN'
        return
    }

    if (-not $PSCmdlet.ShouldProcess("$Label ($($selected.Count) categories)", 'Run cleanmgr.exe')) { return }

    try {
        foreach ($key in $keys) {
            Remove-ItemProperty -LiteralPath $key.PSPath -Name $flag -Confirm:$false -ErrorAction SilentlyContinue
        }
        foreach ($key in $selected) {
            New-ItemProperty -LiteralPath $key.PSPath -Name $flag -Value 2 -PropertyType DWord -Force -Confirm:$false | Out-Null
        }
        Add-LogFileLine ('Disk Cleanup categories: ' + (@($selected | ForEach-Object { $_.PSChildName }) -join ', '))

        Write-CleanupLog "Running cleanmgr.exe with $($selected.Count) categories (this can take several minutes)..."
        $proc = Start-Process -FilePath 'cleanmgr.exe' -ArgumentList "/sagerun:$ProfileId" -WindowStyle Hidden -Wait -PassThru
        Write-CleanupLog "$Label finished (exit code $($proc.ExitCode))." 'OK'
    }
    catch {
        Write-CleanupLog "$Label failed: $($_.Exception.Message)" 'ERROR'
    }
    finally {
        # Leave no trace of our sageset profile in the registry.
        foreach ($key in $keys) {
            Remove-ItemProperty -LiteralPath $key.PSPath -Name $flag -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
}

function Remove-WindowsOld {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $path = Join-Path $env:SystemDrive 'Windows.old'
    if (-not (Test-Path -LiteralPath $path)) {
        Write-CleanupLog 'No Windows.old folder found - nothing to remove.' 'OK'
        return
    }
    if (-not $PSCmdlet.ShouldProcess($path, 'Remove previous Windows installation')) { return }

    # The "Previous Installations" Disk Cleanup handler is the supported way to remove
    # Windows.old (it handles the locked-down permissions on that folder).
    Invoke-DiskCleanup -Categories 'Previous Installations' -Label 'Windows.old removal' -Confirm:$false
    if (Test-Path -LiteralPath $path) {
        Write-CleanupLog "$path still exists; some files could not be removed." 'WARN'
    }
}

function Invoke-DismCleanup {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('Component store (WinSxS)', 'DISM /StartComponentCleanup')) { return }

    $dism = Get-NativeSystemPath 'dism.exe'
    Write-CleanupLog 'Running DISM component cleanup (can take 10+ minutes)...'
    try {
        $proc = Start-Process -FilePath $dism -ArgumentList '/Online', '/Cleanup-Image', '/StartComponentCleanup' `
            -NoNewWindow -Wait -PassThru -ErrorAction Stop
        switch ($proc.ExitCode) {
            0       { Write-CleanupLog 'DISM component cleanup finished.' 'OK' }
            3010    { Write-CleanupLog 'DISM component cleanup finished; a restart is required.' 'WARN' }
            default { Write-CleanupLog "DISM failed with exit code $($proc.ExitCode)." 'ERROR' }
        }
    }
    catch {
        Write-CleanupLog "DISM failed: $($_.Exception.Message)" 'ERROR'
    }
}

function Remove-OldRestorePoint {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $drive = $env:SystemDrive
    try {
        $volume = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter='$drive'" -ErrorAction Stop
        # System Restore points are "ClientAccessible" shadow copies of the volume.
        $shadows = @(Get-CimInstance -ClassName Win32_ShadowCopy -ErrorAction Stop |
            Where-Object { $_.VolumeName -eq $volume.DeviceID -and $_.ClientAccessible } |
            Sort-Object -Property InstallDate)
    }
    catch {
        Write-CleanupLog "Cannot list restore points: $($_.Exception.Message)" 'ERROR'
        return
    }

    if ($shadows.Count -le 1) {
        Write-CleanupLog "Nothing to delete ($($shadows.Count) restore point(s) on $drive)." 'OK'
        return
    }

    $newest = $shadows[-1]
    $old = @($shadows | Select-Object -First ($shadows.Count - 1))
    $target = '{0} old restore point(s) on {1} (keeping newest from {2})' -f $old.Count, $drive, $newest.InstallDate
    if (-not $PSCmdlet.ShouldProcess($target, 'Delete')) { return }

    $removed = 0
    foreach ($shadow in $old) {
        try {
            Remove-CimInstance -InputObject $shadow -Confirm:$false -ErrorAction Stop
            $removed++
        }
        catch {
            Write-CleanupLog "Could not delete restore point from $($shadow.InstallDate): $($_.Exception.Message)" 'WARN'
        }
    }
    Write-CleanupLog "Deleted $removed of $($old.Count) old restore point(s); kept the one from $($newest.InstallDate)." 'OK'
}

function Remove-AllRestorePoint {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $drive = $env:SystemDrive
    try {
        $volume = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter='$drive'" -ErrorAction Stop
        # Every shadow copy of the volume: restore points, and any that backup tools left behind.
        $listShadows = { @(Get-CimInstance -ClassName Win32_ShadowCopy -ErrorAction Stop |
                Where-Object { $_.VolumeName -eq $volume.DeviceID }) }
        $before = @(& $listShadows).Count
    }
    catch {
        Write-CleanupLog "Cannot list restore points: $($_.Exception.Message)" 'ERROR'
        return
    }

    $target = '{0} restore point(s) and shadow copies on {1}' -f $before, $drive
    if (-not $PSCmdlet.ShouldProcess($target, 'Turn off System Restore and delete all')) { return }

    # Turn System Restore off first, so Windows does not create a new restore point right away.
    try {
        $result = Invoke-CimMethod -Namespace 'root/default' -ClassName 'SystemRestore' -MethodName 'Disable' `
            -Arguments @{ Drive = "$drive\" } -ErrorAction Stop
        if ($result.ReturnValue -eq 0) { Write-CleanupLog "System Restore turned off on $drive." 'OK' }
        else { Write-CleanupLog "Could not turn off System Restore (return value $($result.ReturnValue))." 'WARN' }
    }
    catch {
        Write-CleanupLog "Could not turn off System Restore: $($_.Exception.Message)" 'WARN'
    }

    # List again: turning System Restore off can already delete the restore points.
    foreach ($shadow in @(& $listShadows)) {
        try { Remove-CimInstance -InputObject $shadow -Confirm:$false -ErrorAction Stop }
        catch { Write-Verbose "Could not delete shadow copy from $($shadow.InstallDate): $($_.Exception.Message)" }
    }
    $left = @(& $listShadows).Count
    if ($left -eq 0) {
        Write-CleanupLog "Deleted all $before restore point(s) and shadow copies on $drive." 'OK'
    }
    else {
        Write-CleanupLog "$left of $before restore point(s) and shadow copies on $drive could not be deleted." 'WARN'
    }
}

function Clear-DnsResolverCache {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('DNS resolver cache', 'Flush')) { return }
    $output = & ipconfig.exe /flushdns 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-CleanupLog 'DNS resolver cache flushed.' 'OK'
    }
    else {
        Write-CleanupLog "Flushing DNS failed (exit code $LASTEXITCODE): $output" 'ERROR'
    }
}

function Reset-FirewallPolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$BackupDir)

    if (-not $BackupDir -or -not (Test-Path -LiteralPath $BackupDir -PathType Container)) {
        Write-CleanupLog 'No backup folder available; firewall NOT reset.' 'ERROR'
        return
    }
    $backup = Join-Path $BackupDir ('firewall_backup_{0:yyyyMMdd_HHmmss}.wfw' -f (Get-Date))
    if (-not $PSCmdlet.ShouldProcess('Windows Firewall', "Reset to defaults (backup to $backup)")) { return }

    $netsh = Join-Path $env:SystemRoot 'System32\netsh.exe'
    $output = & $netsh advfirewall export "$backup" 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $backup)) {
        Write-CleanupLog "Firewall backup failed, firewall NOT reset: $output" 'ERROR'
        return
    }
    Write-CleanupLog "Firewall policy backed up to $backup"

    $output = & $netsh advfirewall reset 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-CleanupLog 'Windows Firewall reset to defaults.' 'OK'
        Write-CleanupLog "To undo: netsh advfirewall import `"$backup`""
    }
    else {
        Write-CleanupLog "Firewall reset failed (exit code $LASTEXITCODE): $output" 'ERROR'
    }
}

function Invoke-AfterAction {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('None', 'Restart', 'Shutdown')][string]$Action,
        [int]$DelaySeconds
    )

    if ($Action -eq 'None') { return }
    if (-not $PSCmdlet.ShouldProcess('This computer', "$Action in $DelaySeconds seconds")) { return }

    $mode = if ($Action -eq 'Restart') { '/r' } else { '/s' }
    $output = & shutdown.exe $mode /t $DelaySeconds /c "Windows 11 Cleanup finished. $Action in $DelaySeconds seconds." 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-CleanupLog "$Action scheduled in $DelaySeconds seconds. Run 'shutdown /a' to cancel." 'WARN'
    }
    else {
        Write-CleanupLog "Could not schedule $Action (exit code $LASTEXITCODE): $output" 'ERROR'
    }
}

#endregion Cleanup steps

#region Step catalog and menus

# Order here is the order steps are shown and run in.
$script:StepCatalog = [ordered]@{
    UserTemp           = @{
        Group = 'Files & caches'; Title = 'Temp files - current user'; Admin = $false; Default = $true; Tags = @()
        Description = 'Deletes files in your TEMP folder (%TEMP%). Files that are in use are skipped.'
        Action = { Clear-FolderContent -Path $env:TEMP -OlderThanDays $TempOlderThanDays }
    }
    AllUsersTemp       = @{
        Group = 'Files & caches'; Title = 'Temp files - all user profiles'; Admin = $true; Default = $false; Tags = @()
        Description = 'Deletes temp files of every user profile on this PC (C:\Users\*\AppData\Local\Temp).'
        Action = { foreach ($p in @(Get-UserProfileTempPath)) { Clear-FolderContent -Path $p -OlderThanDays $TempOlderThanDays } }
    }
    WindowsTemp        = @{
        Group = 'Files & caches'; Title = 'Windows temp folder'; Admin = $true; Default = $true; Tags = @()
        Description = 'Deletes files in C:\Windows\Temp left behind by Windows, services and installers.'
        Action = { Clear-FolderContent -Path (Join-Path $env:SystemRoot 'Temp') -OlderThanDays $TempOlderThanDays }
    }
    WindowsUpdateCache = @{
        Group = 'Files & caches'; Title = 'Windows Update download cache'; Admin = $true; Default = $false; Tags = @()
        Description = 'Stops Windows Update, deletes downloaded update files, then starts it again. Windows re-downloads anything it still needs.'
        Action = { Clear-WindowsUpdateCache }
    }
    EdgeUpdateCache    = @{
        Group = 'Files & caches'; Title = 'Edge Update download cache'; Admin = $true; Default = $false; Tags = @()
        Description = 'Deletes installers that Edge Update downloaded for Edge and WebView2 (often 1 GB). Edge Update downloads them again when it needs them.'
        Action = { Clear-EdgeUpdateCache }
    }
    DriverLeftovers    = @{
        Group = 'Files & caches'; Title = 'Driver installer leftovers'; Admin = $true; Default = $false; Tags = @()
        Description = 'Deletes the files in C:\NVIDIA and C:\AMD. NVIDIA and AMD driver installers unpack there and leave the files behind.'
        Action = { Clear-ExistingFolder -Path @('NVIDIA', 'AMD' | ForEach-Object { Join-Path $env:SystemDrive $_ }) }
    }
    RecycleBin         = @{
        Group = 'Files & caches'; Title = 'Empty Recycle Bin'; Admin = $false; Default = $true; Tags = @()
        Description = 'Permanently deletes everything in the Recycle Bin on all drives.'
        Action = { Clear-UserRecycleBin }
    }
    StoreCache         = @{
        Group = 'Files & caches'; Title = 'Microsoft Store cache'; Admin = $false; Default = $false; Tags = @()
        Description = 'Resets the Microsoft Store cache (WSReset). Fixes Store downloads and updates that are stuck or failing.'
        Action = { Reset-StoreCache }
    }
    IconCache          = @{
        Group = 'Files & caches'; Title = 'Rebuild icon cache'; Admin = $false; Default = $false; Tags = @()
        Description = 'Deletes the icon cache and restarts Explorer. Fixes blank or wrong icons. The taskbar disappears for a moment.'
        Warning = 'Icon cache: Explorer restarts - open File Explorer windows will close.'
        Action = { Reset-IconCache }
    }
    DiskCleanup        = @{
        Group = 'System'; Title = 'Disk Cleanup'; Admin = $true; Default = $true; Tags = @('slow')
        Description = 'Runs Windows Disk Cleanup with safe categories: temp files, update leftovers, error reports, thumbnails, Defender files and more.'
        Action = { Invoke-DiskCleanup }
    }
    WindowsOld         = @{
        Group = 'System'; Title = 'Remove Windows.old'; Admin = $true; Default = $false; Tags = @('slow', 'caution')
        Description = 'Removes C:\Windows.old left after a Windows upgrade. Often frees 10+ GB, but you can no longer go back to the previous version.'
        Warning = 'Windows.old: you will no longer be able to go back to the previous Windows version.'
        Action = { Remove-WindowsOld }
    }
    DismCleanup        = @{
        Group = 'System'; Title = 'DISM component store cleanup'; Admin = $true; Default = $false; Tags = @('slow')
        Description = 'Removes superseded Windows components from WinSxS. Safe, but can take 10+ minutes.'
        Action = { Invoke-DismCleanup }
    }
    RestorePoints      = @{
        Group = 'System'; Title = 'Delete old restore points'; Admin = $true; Default = $false; Tags = @('caution')
        Description = 'Deletes all System Restore points on the system drive except the newest one.'
        Warning = 'Restore points: all except the newest one will be deleted.'
        Action = { Remove-OldRestorePoint }
    }
    RestorePointsAll   = @{
        Group = 'System'; Title = 'Delete ALL restore points'; Admin = $true; Default = $false; Tags = @('caution')
        Description = 'Turns off System Restore on the system drive and deletes all of its restore points and other shadow copies. Useful before taking a disk image.'
        Warning = 'All restore points: System Restore is turned off and every restore point on the system drive is deleted.'
        Action = { Remove-AllRestorePoint }
    }
    WindowsLogs        = @{
        Group = 'System'; Title = 'Windows servicing logs'; Admin = $true; Default = $false; Tags = @()
        Description = 'Deletes the CBS and DISM logs in C:\Windows\Logs. They grow with every update and DISM run. Logs in use are skipped.'
        Action = { Clear-ExistingFolder -Path @('CBS', 'DISM' | ForEach-Object { Join-Path $env:SystemRoot "Logs\$_" }) }
    }
    FlushDns           = @{
        Group = 'Network & security'; Title = 'Flush DNS cache'; Admin = $false; Default = $true; Tags = @()
        Description = 'Clears the DNS cache. Helps when websites do not load after DNS or network changes.'
        Action = { Clear-DnsResolverCache }
    }
    FirewallReset      = @{
        Group = 'Network & security'; Title = 'Reset Windows Firewall'; Admin = $true; Default = $false; Tags = @('caution')
        Description = 'Resets Windows Firewall to factory defaults and removes ALL custom rules. A backup (.wfw) is saved to the logs folder first.'
        Warning = 'Firewall: ALL custom rules will be removed (a backup is saved to the logs folder first).'
        Action = { Reset-FirewallPolicy -BackupDir $script:OutputDir }
    }
}

function Show-CleanupMenu {
    # Full-screen arrow-key menu. Falls back to a simple text menu in hosts without
    # a real console (PowerShell ISE, redirected input, very narrow windows).
    param([bool]$IsAdmin, [string]$InitialAfterAction = 'None')

    if (-not (Test-RichConsole)) {
        return Show-CleanupMenuBasic -IsAdmin $IsAdmin -InitialAfterAction $InitialAfterAction
    }

    $keys = @($script:StepCatalog.Keys)
    $afterOptions = @('None', 'Restart', 'Shutdown')
    $state = @{
        Keys        = $keys
        Selected    = @{}
        Cursor      = 0
        IsAdmin     = $IsAdmin
        AfterAction = $InitialAfterAction
        Message     = ''
    }
    foreach ($key in $keys) {
        $step = $script:StepCatalog[$key]
        $state.Selected[$key] = $step.Default -and ($IsAdmin -or -not $step.Admin)
    }

    # Rows Write-MenuFrame draws: 10 fixed rows, plus one per group header and one per step
    # (30 today, which fits the default 30-row console window).
    $groupCount = @($keys | ForEach-Object { $script:StepCatalog[$_].Group } | Select-Object -Unique).Count
    $menuHeight = 10 + $groupCount + $keys.Count

    try { [Console]::CursorVisible = $false } catch { Write-Verbose 'Cannot hide the cursor.' }
    try {
        $lastWidth = -1
        while ($true) {
            $width = Get-UiWidth
            $fits = $false
            try { $fits = [Console]::WindowHeight -ge $menuHeight } catch { $fits = $false }
            if ($width -ne $lastWidth -or -not $fits) {
                Clear-Host
                $lastWidth = $width
            }
            [Console]::SetCursorPosition(0, 0)
            Write-MenuFrame -State $state -Width $width
            $state.Message = ''

            $pressed = [Console]::ReadKey($true)
            $current = $keys[$state.Cursor]
            switch ($pressed.Key) {
                'UpArrow'    { $state.Cursor = ($state.Cursor + $keys.Count - 1) % $keys.Count }
                'DownArrow'  { $state.Cursor = ($state.Cursor + 1) % $keys.Count }
                'Home'       { $state.Cursor = 0 }
                'End'        { $state.Cursor = $keys.Count - 1 }
                'Spacebar' {
                    if ($script:StepCatalog[$current].Admin -and -not $IsAdmin) {
                        $state.Message = 'Needs Administrator - restart the script as admin.'
                    }
                    else {
                        $state.Selected[$current] = -not $state.Selected[$current]
                    }
                }
                'LeftArrow' {
                    $index = [array]::IndexOf($afterOptions, $state.AfterAction)
                    $state.AfterAction = $afterOptions[($index + $afterOptions.Count - 1) % $afterOptions.Count]
                }
                'RightArrow' {
                    $index = [array]::IndexOf($afterOptions, $state.AfterAction)
                    $state.AfterAction = $afterOptions[($index + 1) % $afterOptions.Count]
                }
                'A' {
                    foreach ($key in $keys) { $state.Selected[$key] = $IsAdmin -or -not $script:StepCatalog[$key].Admin }
                }
                'N' {
                    foreach ($key in $keys) { $state.Selected[$key] = $false }
                }
                'Enter' {
                    $chosen = @($keys | Where-Object { $state.Selected[$_] })
                    if ($chosen.Count -eq 0) {
                        $state.Message = 'Nothing selected - press Space to select steps.'
                        break
                    }
                    Clear-Host
                    Write-ConfirmScreen -Steps $chosen -AfterAction $state.AfterAction -Width $width
                    $answer = [Console]::ReadKey($true)
                    Clear-Host
                    if ($answer.Key -eq [ConsoleKey]::Y) {
                        return [pscustomobject]@{ Steps = $chosen; AfterAction = $state.AfterAction }
                    }
                }
                'Escape' { return $null }
                'Q'      { return $null }
            }
        }
    }
    finally {
        try { [Console]::CursorVisible = $true } catch { Write-Verbose 'Cannot restore the cursor.' }
    }
}

function Show-CleanupMenuBasic {
    param(
        [bool]$IsAdmin,
        [string]$InitialAfterAction = 'None'
    )

    $keys = @($script:StepCatalog.Keys)
    $selected = @{}
    foreach ($key in $keys) {
        $step = $script:StepCatalog[$key]
        $selected[$key] = $step.Default -and ($IsAdmin -or -not $step.Admin)
    }
    $afterOptions = @('None', 'Restart', 'Shutdown')
    $afterAction = $InitialAfterAction
    $message = ''

    while ($true) {
        Clear-Host
        Write-Host '================================================' -ForegroundColor Cyan
        Write-Host '               Windows 11 Cleanup' -ForegroundColor Cyan
        Write-Host '================================================' -ForegroundColor Cyan
        if (-not $IsAdmin) {
            Write-Host ' Not running as Administrator: (admin) steps are unavailable.' -ForegroundColor Yellow
        }
        if ($WhatIfPreference) {
            Write-Host ' -WhatIf mode: nothing will actually be changed.' -ForegroundColor Yellow
        }
        Write-Host ''
        for ($i = 0; $i -lt $keys.Count; $i++) {
            $step = $script:StepCatalog[$keys[$i]]
            $mark = if ($selected[$keys[$i]]) { 'x' } else { ' ' }
            $tag = if ($step.Admin) { ' (admin)' } else { '' }
            $color = if ($step.Admin -and -not $IsAdmin) { 'DarkGray' } elseif ($selected[$keys[$i]]) { 'Green' } else { 'Gray' }
            Write-Host (' [{0}] {1,2}. {2}{3}' -f $mark, ($i + 1), $step.Title, $tag) -ForegroundColor $color
        }
        Write-Host ''
        Write-Host " When finished: $afterAction" -ForegroundColor Cyan
        Write-Host ''
        Write-Host " 1-$($keys.Count) = toggle (e.g. 2,4,7)   A = select all   N = select none"
        Write-Host ' R    = change "When finished" (None / Restart / Shutdown)'
        Write-Host ' S    = start                 Q = quit'
        if ($message) {
            Write-Host ''
            Write-Host " $message" -ForegroundColor Yellow
            $message = ''
        }
        Write-Host ''
        $choice = "$(Read-Host ' Choice')".Trim()

        if ($choice -match '^[Qq]$') {
            return $null
        }
        elseif ($choice -match '^[Aa]$') {
            foreach ($key in $keys) { $selected[$key] = $IsAdmin -or -not $script:StepCatalog[$key].Admin }
        }
        elseif ($choice -match '^[Nn]$') {
            foreach ($key in $keys) { $selected[$key] = $false }
        }
        elseif ($choice -match '^[Rr]$') {
            $afterAction = $afterOptions[([array]::IndexOf($afterOptions, $afterAction) + 1) % $afterOptions.Count]
        }
        elseif ($choice -match '^[Ss]$') {
            $chosen = @($keys | Where-Object { $selected[$_] })
            if ($chosen.Count -eq 0) {
                $message = 'Select at least one step first.'
                continue
            }
            Write-Host ''
            Write-Host ' You selected:' -ForegroundColor Cyan
            foreach ($key in $chosen) { Write-Host "   - $($script:StepCatalog[$key].Title)" }
            Write-Host "   - When finished: $afterAction"
            foreach ($key in $chosen) {
                $warning = $script:StepCatalog[$key]['Warning']
                if ($warning) {
                    Write-Host " WARNING: $warning" -ForegroundColor Red
                }
            }
            if ("$(Read-Host ' Start now? (Y/N)')".Trim() -match '^[Yy]') {
                return [pscustomobject]@{ Steps = $chosen; AfterAction = $afterAction }
            }
        }
        elseif ($choice -match '^[\d,\s]+$') {
            foreach ($token in ($choice -split '[,\s]+' | Where-Object { $_ })) {
                $number = 0
                if (-not [int]::TryParse($token, [ref]$number) -or $number -lt 1 -or $number -gt $keys.Count) {
                    $message = "Invalid number: $token"
                    continue
                }
                $key = $keys[$number - 1]
                if ($script:StepCatalog[$key].Admin -and -not $IsAdmin) {
                    $message = "'$($script:StepCatalog[$key].Title)' requires Administrator."
                    continue
                }
                $selected[$key] = -not $selected[$key]
            }
        }
        elseif ($choice) {
            $message = "Unknown choice: $choice"
        }
    }
}

#endregion Step catalog and menus

#region Main

$isAdmin = Test-IsAdmin
$interactive = -not $PSBoundParameters.ContainsKey('Steps')

# Resolve against the current PowerShell folder (the elevated copy starts in System32).
if ($LogPath) { $LogPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogPath) }

if (-not $interactive) {
    # Map to the catalog's spelling; ordinal comparison also works on e.g. Turkish Windows.
    $requested = @($Steps -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $known = @($script:StepCatalog.Keys)
    $Steps = @()
    $unknown = @()
    foreach ($name in $requested) {
        $match = @($known | Where-Object { [string]::Equals($_, $name, [StringComparison]::OrdinalIgnoreCase) })
        if ($match.Count -gt 0) { $Steps += $match[0] } else { $unknown += $name }
    }
    if ($unknown.Count -gt 0 -or $Steps.Count -eq 0) {
        throw "Invalid -Steps value '$($unknown -join ', ')'. Valid steps: $($known -join ', ')"
    }
}

if ($interactive -and -not $isAdmin) {
    Write-Host ''
    Write-Host '  Most cleanup steps need Administrator rights.' -ForegroundColor Yellow
    if ("$(Read-Host '  Restart this script as Administrator? (Y/N)')".Trim() -match '^[Yy]') {
        $hostExe = (Get-Process -Id $PID).Path
        $commonArgs = @('-AfterAction', $AfterAction, '-AfterActionDelay', $AfterActionDelay,
            '-TempOlderThanDays', $TempOlderThanDays)
        if ($PSCommandPath) {
            $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") + $commonArgs
            if ($LogPath) { $argList += @('-LogPath', "`"$LogPath`"") }
            if ($WhatIfPreference) { $argList += '-WhatIf' }
        }
        else {
            # Started with irm | iex: there is no file to restart, so the elevated window downloads the script again.
            $command = "& ([scriptblock]::Create((Invoke-RestMethod '$script:SourceUrl'))) $($commonArgs -join ' ')"
            if ($LogPath) { $command += " -LogPath '$($LogPath -replace "'", "''")'" }
            if ($WhatIfPreference) { $command += ' -WhatIf' }
            $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand',
                [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command)))
        }
        $startArgs = @{ FilePath = $hostExe; Verb = 'RunAs'; ArgumentList = $argList; ErrorAction = 'Stop' }
        # Windows PowerShell 5.1's Start-Process has no -WhatIf; PowerShell 7 would skip it in preview mode.
        if ((Get-Command Start-Process).Parameters.ContainsKey('WhatIf')) { $startArgs['WhatIf'] = $false }
        try {
            Start-Process @startArgs
            # With irm | iex, exit would also close the user's PowerShell window.
            if ($PSCommandPath) { exit } else { return }
        }
        catch {
            Write-Warning "Elevation was cancelled or failed; continuing without admin rights. ($($_.Exception.Message))"
            Start-Sleep -Seconds 2
        }
    }
}

if ($interactive) {
    $selection = Show-CleanupMenu -IsAdmin $isAdmin -InitialAfterAction $AfterAction
    if (-not $selection) {
        Clear-Host
        Write-Host 'Cancelled. Nothing was changed.'
        return
    }
    $Steps = $selection.Steps
    $AfterAction = $selection.AfterAction
    Clear-Host
}

if (-not $LogPath) {
    # With irm | iex there is no script folder, and an elevated window starts in System32: use TEMP.
    $baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { Join-Path $env:TEMP 'Win11Cleanup' }
    $LogPath = Join-Path $baseDir ('logs\cleanup_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))
}
try {
    $logDir = Split-Path -Parent ([IO.Path]::GetFullPath($LogPath))
    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force -WhatIf:$false -Confirm:$false -ErrorAction Stop | Out-Null
    }
    $script:LogFile = $LogPath
    $script:OutputDir = $logDir
}
catch {
    Write-Warning "Cannot create log folder, logging to console only: $($_.Exception.Message)"
}
$script:KeepPaths = @(@($PSScriptRoot, $script:OutputDir) | Where-Object { $_ -and -not (Test-IsDriveRoot $_) } |
        ForEach-Object { Get-NormalizedPath $_ })

$plan = @($script:StepCatalog.Keys | Where-Object { $Steps -contains $_ })
$stopwatch = [Diagnostics.Stopwatch]::StartNew()

Add-LogFileLine "=== Windows 11 Cleanup started (Admin: $isAdmin, WhatIf: $WhatIfPreference) ==="
Add-LogFileLine "Steps: $($plan -join ', '); when finished: $AfterAction"
Write-RunBanner -StepCount $plan.Count -AfterAction $AfterAction
$freeBefore = Get-TotalFreeSpace

$results = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt $plan.Count; $i++) {
    $step = $script:StepCatalog[$plan[$i]]
    Write-StepHeader -Index ($i + 1) -Total $plan.Count -Title $step.Title

    $script:StepIssues = @{ WARN = 0; ERROR = 0 }
    $stepTimer = [Diagnostics.Stopwatch]::StartNew()
    $stepFreeBefore = Get-TotalFreeSpace
    $status = 'OK'

    if ($step.Admin -and -not $isAdmin) {
        Write-CleanupLog 'Skipped (requires Administrator).' 'WARN'
        $status = 'SKIP'
    }
    else {
        try {
            & $step.Action
        }
        catch {
            Write-CleanupLog "Step failed: $($_.Exception.Message)" 'ERROR'
        }
        if ($script:StepIssues.ERROR -gt 0) { $status = 'FAIL' }
        elseif ($script:StepIssues.WARN -gt 0) { $status = 'WARN' }
    }

    $results.Add([pscustomobject]@{
            Title    = $step.Title
            Status   = $status
            Freed    = [math]::Max([long]0, (Get-TotalFreeSpace) - $stepFreeBefore)
            Duration = $stepTimer.Elapsed
        })
}

$freeAfter = Get-TotalFreeSpace
$stopwatch.Stop()

Write-RunSummary -Results $results.ToArray() -FreeBefore $freeBefore -FreeAfter $freeAfter -Elapsed $stopwatch.Elapsed
if ($script:LogFile) {
    Write-Host "  Log file: $($script:LogFile)" -ForegroundColor DarkGray
}

if ($AfterAction -ne 'None') { Write-Host '' }
Invoke-AfterAction -Action $AfterAction -DelaySeconds $AfterActionDelay

if ($interactive) {
    Write-Host ''
    Read-Host '  Press Enter to close' | Out-Null
}

# Exit code 1 when any step failed, so Task Scheduler and other callers can notice.
# Not with irm | iex: there, exit would close the user's PowerShell window.
$failedCount = @($results | Where-Object { $_.Status -eq 'FAIL' }).Count
Add-LogFileLine "=== Finished: $failedCount failed step(s) ==="
if ($failedCount -gt 0 -and $PSCommandPath) { exit 1 }

#endregion Main
