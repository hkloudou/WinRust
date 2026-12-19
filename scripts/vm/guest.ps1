# Runs INSIDE a throwaway Windows: installs the plugins, removes them, installs again, rolls back, and checks after each that
# Windows is as it was. It changes the system it runs on, so it refuses to start anywhere but in the test VM or on a GitHub runner.
#   guest.ps1 -Setup                                 first sign-in of the VM (autounattend.xml): copies itself to C:\wr, reboots
#   guest.ps1                                        every later sign-in (task wr-vm-test): the next stage
#   guest.ps1 -Here -Installer <exe>                 all stages in this session without reboots (GitHub's Windows runner)
# The report is in C:\wr\out.
# In the VM everything is reported over COM1, which run-vm.py reads: WR-LOG, WR-SHOT, WR-FILE .. WR-END, WR-DONE.
# Windows PowerShell 5.1, ASCII only (no BOM).
param([switch]$Setup, [switch]$Here, [string]$Installer, [string]$Plugins)
$ErrorActionPreference = 'Stop'
$wr = 'C:\wr'
if ($Here) {
    if ($env:GITHUB_ACTIONS -ne 'true') { throw 'guest.ps1 changes Windows: -Here is only for a GitHub Actions runner' }
} elseif ($env:COMPUTERNAME -ne 'WRTEST') { throw 'guest.ps1 changes Windows: it runs only in the test VM (WRTEST)' }

# ---------- reporting ----------

$script:port = $null
if (-not $Here) {
    $script:port = New-Object System.IO.Ports.SerialPort 'COM1', 115200
    $script:port.NewLine = "`n"
    $script:port.Open()
}
function Say([string]$s) {
    if ($Here) { Write-Host $s } else { $script:port.WriteLine("WR-LOG $s") }
    Add-Content "$wr\out\test.log" $s -Encoding UTF8
}
# A failure is counted and the test goes on: one run should show everything that is wrong.
function Fail([string]$s) { Add-Content "$wr\out\failures.txt" $s -Encoding UTF8; Say "FAIL: $s" }
function Shot([string]$name) {
    if (-not $Here) { $script:port.WriteLine("WR-SHOT $name"); Start-Sleep 3; return }
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size)
        $bmp.Save("$wr\out\$name.png")
        $g.Dispose(); $bmp.Dispose()
    } catch { Say "no screenshot ${name}: $($_.Exception.Message)" }
}
function Send-Files {
    if ($Here) { return }
    foreach ($f in Get-ChildItem "$wr\out" -File) {
        $script:port.WriteLine("WR-FILE $($f.Name)")
        $t = [Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FullName))
        for ($i = 0; $i -lt $t.Length; $i += 1000) { $script:port.WriteLine($t.Substring($i, [Math]::Min(1000, $t.Length - $i))) }
        $script:port.WriteLine('WR-END')
    }
}

# ---------- the installer ----------

# Not `&` and not -Wait: the installer starts programs that stay (topbar, rs), and both would wait for those too.
function Invoke-Installer([string[]]$a) {
    $log = "$wr\installer.out"
    $p = Start-Process "$wr\plugin-launcher.exe" -ArgumentList ($a + '--lang=en') -RedirectStandardOutput $log -PassThru
    $null = $p.Handle # without it ExitCode stays empty
    if (-not $p.WaitForExit(900000)) { try { $p.Kill() } catch { }; $code = 'timeout' } else { $code = $p.ExitCode }
    $fs = [IO.File]::Open($log, 'Open', 'Read', 'ReadWrite') # programs it started may still hold the file
    $r = New-Object IO.StreamReader $fs
    $text = $r.ReadToEnd(); $r.Dispose()
    foreach ($l in ($text -split "`r?`n")) { if ($l.Trim()) { Say "  | $l" } }
    Say "  $($a -join ' ') -> $code"
    [pscustomobject]@{ Code = $code; Text = $text }
}
function Get-Installed {
    $r = Invoke-Installer @('list')
    if ($r.Code -ne 0) { Fail "list: exit code $($r.Code)" }
    # "topbar          installed". The name column is 16 wide, and a longer name is followed by the state at once.
    $lines = $r.Text -split "`r?`n"
    @($names | Where-Object { $n = [regex]::Escape($_); $lines -match "^$n\s*installed\b" })
}
function Assert-Installed([string[]]$want, [string]$when) {
    $have = @(Get-Installed)
    foreach ($n in $names) {
        if (($want -contains $n) -and ($have -notcontains $n)) { Fail "${when}: $n is not installed" }
        if (($want -notcontains $n) -and ($have -contains $n)) { Fail "${when}: $n is still installed" }
    }
}

# ---------- what Windows looks like ----------

# Windows changes these itself between two sign-ins: they are reported, but do not fail the test.
$driftService = '^(BITS|TrustedInstaller|wuauserv|UsoSvc|WaaSMedicSvc|MapsBroker|edgeupdate|edgeupdatem|MicrosoftEdgeElevationService|sppsvc|ClipSVC|AppXSvc|InstallService|wlidsvc|MDCoreSvc|WdNisSvc|WinDefend|Sense)$'
$driftTask = '^\\(Microsoft\\|OneDrive|MicrosoftEdge|User_Feed)'
$driftWinlogon = '^(AutoLogonCount|AutoLogonSID|LastUsedUsername|LastLogOffEndTimePerfCounter|ShutdownFlags|DefaultUserName|DefaultPassword|AutoAdminLogon|EnableFirstLogonAnimation|FirstLogonAnimation|Background|PasswordExpiryWarning)$'

function Add-Values($s, [string]$hive, [string]$path, [bool]$deep, [string]$skip) {
    $base = if ($hive -eq 'HKLM') { [Microsoft.Win32.Registry]::LocalMachine } else { [Microsoft.Win32.Registry]::CurrentUser }
    try { $k = $base.OpenSubKey($path) } catch { $s["reg $hive\$path"] = 'no access'; return }
    if (-not $k) { return }
    $s["reg $hive\$path"] = 'key'
    foreach ($n in $k.GetValueNames()) {
        if ($skip -and $n -match $skip) { continue }
        $v = $k.GetValue($n, $null, 'DoNotExpandEnvironmentNames')
        $s["reg $hive\$path : $n"] = "$($k.GetValueKind($n)) $($v -join ',')"
    }
    if ($deep) { foreach ($n in $k.GetSubKeyNames()) { Add-Values $s $hive "$path\$n" $true $skip } }
    $k.Close()
}
function Get-Snapshot([string]$name) {
    $s = @{}
    $cv = 'SOFTWARE\Microsoft\Windows\CurrentVersion'
    $nt = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    Add-Values $s HKLM "$nt\Image File Execution Options" $true ''
    foreach ($h in 'HKLM', 'HKCU') {
        Add-Values $s $h "$nt\Winlogon" $false $driftWinlogon
        Add-Values $s $h "$cv\Run" $false '^(OneDrive|MicrosoftEdgeAutoLaunch|SecurityHealth)'
        Add-Values $s $h 'SOFTWARE\RegisteredApplications' $false ''
        Add-Values $s $h 'SOFTWARE\WinRust' $true ''
    }
    Add-Values $s HKLM 'SOFTWARE\plugin-launcher' $true ''
    Add-Values $s HKLM "$cv\Uninstall\WinRust" $true ''
    Add-Values $s HKLM 'SYSTEM\CurrentControlSet\Control' $false '^(SystemBootDevice|FirmwareBootDevice|SystemStartOptions|LastBootSucceeded|LastBootShutdown|DirtyShutdownCount)$'
    Add-Values $s HKCU 'Software\rs-shell' $true ''
    Add-Values $s HKCU "$cv\Shell Extensions\Blocked" $true ''
    foreach ($c in 'Folder', 'Drive', 'Directory') { Add-Values $s HKCU "Software\Classes\$c" $true '' }
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$cv\Search")
    if ($k) { $s['reg HKCU Search : SearchboxTaskbarMode'] = "$($k.GetValue('SearchboxTaskbarMode'))"; $k.Close() }
    # program IDs and "Open with" lists
    $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Classes')
    foreach ($n in $k.GetSubKeyNames()) {
        if ($n -match 'WinRust|photoview|wintools|rust|rs-') { $s["class $n"] = 'key' }
        if ($n[0] -eq '.') {
            $o = $k.OpenSubKey("$n\OpenWithProgids")
            if ($o) { foreach ($v in $o.GetValueNames()) { $s["open with $n : $v"] = 'value' }; $o.Close() }
        }
    }
    $k.Close()
    # services: the start mode. Per-user copies (name_1a2b3) get a new name at every sign-in.
    $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Services')
    foreach ($n in $k.GetSubKeyNames()) {
        if ($n -match '_[0-9a-f]{4,}$') { continue }
        $o = $k.OpenSubKey($n)
        if ($o -and $null -ne $o.GetValue('Start') -and $null -ne $o.GetValue('ImagePath')) {
            $kind = if ($n -match $driftService) { 'info service' } else { 'service' }
            $start = $o.GetValue('Start')
            $s["$kind $n"] = "start $start" + $(if ($start -eq 2) { " delayed $([int]$o.GetValue('DelayedAutostart'))" }) # means nothing for the others
        }
        if ($o) { $o.Close() }
    }
    $k.Close()
    foreach ($t in Get-ScheduledTask) {
        $p = "$($t.TaskPath)$($t.TaskName)"
        $kind = if ($p -match $driftTask) { 'info task' } else { 'task' }
        $s["$kind $p"] = if ($t.State -eq 'Disabled') { 'disabled' } else { 'enabled' }
    }
    foreach ($d in Get-ChildItem $env:ProgramFiles -Directory -Force) { $s["folder $($d.FullName)"] = 'folder' }
    foreach ($d in @("$env:ProgramData\WinRust", "$env:ProgramData\plugin-launcher", "$env:LOCALAPPDATA\rs-search", "$env:LOCALAPPDATA\reshell")) {
        if (Test-Path $d) { $s["info folder $d"] = 'folder' } # settings and the log may stay
    }
    foreach ($m in "$env:ProgramData\Microsoft\Windows\Start Menu", "$env:APPDATA\Microsoft\Windows\Start Menu") {
        foreach ($f in Get-ChildItem $m -Recurse -Filter *.lnk -ErrorAction SilentlyContinue) {
            $kind = if ($f.Name -match '^(OneDrive|Microsoft Edge)') { 'info shortcut' } else { 'shortcut' }
            $s["$kind $($f.FullName)"] = 'file'
        }
    }
    $prof = "$([Environment]::GetFolderPath('MyDocuments'))\WindowsPowerShell\Microsoft.PowerShell_profile.ps1"
    if (Test-Path $prof) { $s["profile $prof"] = (Get-FileHash $prof).Hash }
    $lines = @($s.Keys | Sort-Object | ForEach-Object { ("$_ = $($s[$_])" -replace '[\r\n]+', ' ') })
    [IO.File]::WriteAllLines("$wr\out\$name.txt", $lines)
    Say "snapshot ${name}: $($lines.Count) lines"
}
function Compare-Snapshot([string]$name, [string]$what) {
    $a = [IO.File]::ReadAllLines("$wr\out\base.txt")
    $b = [IO.File]::ReadAllLines("$wr\out\$name.txt")
    $d = @(Compare-Object $a $b | Sort-Object InputObject | ForEach-Object { if ($_.SideIndicator -eq '=>') { "+ $($_.InputObject)" } else { "- $($_.InputObject)" } })
    # An empty key left behind does nothing (its values and subkeys would have lines of their own), except a shell verb:
    # `open` hides the machine's verb by being there. The rest is reported only.
    $d = @($d | ForEach-Object { if ($_ -match '^\+ reg .* = key$' -and $_ -notmatch '\\(open|command) = key$') { $_ -replace '^\+ reg', '+ info empty reg' } else { $_ } })
    [IO.File]::WriteAllLines("$wr\out\diff-$name.txt", $d)
    $bad = @($d | Where-Object { $_ -notmatch '^[+-] info ' })
    foreach ($l in $d) { Say "  $l" }
    if ($bad.Count) { Fail "${what}: $($bad.Count) differences from before the first install (diff-$name.txt)" } else { Say "${what}: Windows is as it was" }
}

# ---------- checks while installed ----------

$folders = 'rs-search', 'rtaskmgr', 'topbar', 'rust-explorer', 'winrust-disk', 'photoview', 'rust-settings', 'winrust-files', 'wintools', 'debloat', 'WinRust'
function Test-Files {
    $want = if ([IntPtr]::Size -eq 4) { 0x014c } else { 0x8664 }
    $n = 0
    foreach ($f in $folders) {
        foreach ($e in Get-ChildItem "$env:ProgramFiles\$f" -Recurse -Filter *.exe -ErrorAction SilentlyContinue) {
            $b = New-Object byte[] 4096
            $fs = [IO.File]::Open($e.FullName, 'Open', 'Read', 'ReadWrite, Delete'); $null = $fs.Read($b, 0, 4096); $fs.Close()
            $m = [BitConverter]::ToUInt16($b, [BitConverter]::ToInt32($b, 0x3c) + 4)
            if ($m -ne $want) { Fail "$($e.FullName) has the wrong architecture ($('{0:x4}' -f $m))" }
            $n++
        }
    }
    Say "$n installed programs have the right architecture"
}
function Test-Running([string[]]$exes) {
    $run = @(Get-Process | ForEach-Object { $_.ProcessName })
    foreach ($e in $exes) { if ($run -contains $e) { Say "running: $e" } else { Fail "$e is not running" } }
}
# Opens each program that has a window, looks whether it is still there after a few seconds, and closes it.
function Test-Windows {
    $pf = $env:ProgramFiles
    $pic = 'C:\Windows\Web\Wallpaper\Windows\img0.jpg'
    $apps = @(
        @('wiztree', "$pf\winrust-disk\wiztree.exe", ''), @('photoview', "$pf\photoview\photoview.exe", $pic),
        @('rust-settings', "$pf\rust-settings\rust-settings.exe", ''), @('wintools', "$pf\wintools\wintools.exe", 'calc'),
        @('oxid-settings', "$pf\topbar\oxid-settings.exe", ''))
    $tm = Get-ChildItem "$pf\rtaskmgr" -Filter *.exe -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^(rs-du|debloat)' } | Select-Object -First 1
    if ($tm) { $apps += , @('taskmgr', $tm.FullName, '') }
    foreach ($a in $apps) {
        if (-not (Test-Path $a[1])) { continue }
        $p = if ($a[2]) { Start-Process $a[1] -ArgumentList $a[2] -PassThru } else { Start-Process $a[1] -PassThru }
        $null = $p.Handle
        Start-Sleep 10
        Shot "app-$($a[0])"
        if (-not $p.HasExited) {
            Say "$($a[0]): open, $([int]($p.WorkingSet64 / 1MB)) MB, $([int]$p.TotalProcessorTime.TotalSeconds) s CPU"
            try { $p.Kill() } catch { }
        } elseif ($p.ExitCode -eq 0) { Say "$($a[0]): handed over to another process" }
        elseif ($a[0] -eq 'oxid-settings') { Say "oxid-settings: does not open here (exit code $($p.ExitCode)); it needs Direct3D 12 or Vulkan" }
        else { Fail "$($a[0]) ended with $($p.ExitCode)" }
    }
}
function Test-Crashes {
    $since = [datetime]::Parse((Get-Content "$wr\since.txt"), [Globalization.CultureInfo]::InvariantCulture, 'RoundtripKind')
    $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; Id = 1000; StartTime = $since } -ErrorAction SilentlyContinue)
    $re = '\\(' + (($folders | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')\\[^\\]+\.exe|plugin-launcher\.exe'
    foreach ($e in $ev) {
        $m = "$($e.Properties.Value -join ' ')"
        # closing oxid-settings without a graphics adapter is the known limit above
        if ($m -match $re) { if ($m -match 'oxid-settings') { Say "crash: $m" } else { Fail "crash: $m" } }
    }
}

# ---------- stages ----------

function Wait-Quiet([int]$seconds) { if ($Here) { Start-Sleep ([Math]::Min($seconds, 20)) } else { Start-Sleep $seconds } }
function Copy-InstallLog { Copy-Item "$env:ProgramData\plugin-launcher\install.log" "$wr\out\install.log" -ErrorAction SilentlyContinue }

function Stage-Install {
    Wait-Quiet 180 # a fresh Windows is still busy with itself
    (Get-Date).ToString('o') | Set-Content "$wr\since.txt"
    $os = Get-CimInstance Win32_OperatingSystem
    Say "$($os.Caption) $($os.Version) $($os.OSArchitecture), PowerShell pointer size $([IntPtr]::Size)"
    Assert-Installed @() 'before the first install'
    Get-Snapshot base
    Shot '1-before'
    foreach ($n in $names) {
        Say "install $n"
        $r = Invoke-Installer @('install', $n, '--yes')
        if ($r.Code -ne 0) { Fail "install ${n}: exit code $($r.Code)" }
    }
    Assert-Installed $names 'after install'
    Get-Snapshot installed
    Shot '2-installed'
}
function Stage-Uninstall {
    Wait-Quiet 90
    Shot '3-next-sign-in'
    Assert-Installed $names 'after a restart'
    Test-Files
    $exes = @()
    if ($names -contains 'rust-search') { $exes += 'rs', 'rs-launcher' }
    if ($names -contains 'topbar') { $exes += 'topbar', 'reshell' }
    if ($names -contains 'rust-explorer') { $exes += 'rs-shell' }
    if ($exes.Count) { Test-Running $exes }
    Test-Windows
    $back = @($names); [array]::Reverse($back)
    foreach ($n in $back) {
        Say "uninstall $n"
        $r = Invoke-Installer @('uninstall', $n)
        if ($r.Code -ne 0) { Fail "uninstall ${n}: exit code $($r.Code)" }
    }
}
function Stage-Again {
    Wait-Quiet 90
    Shot '4-after-uninstall'
    Assert-Installed @() 'after uninstall'
    Get-Snapshot uninstalled
    Compare-Snapshot uninstalled 'after uninstalling every plugin'
    Say 'install all of them with one command'
    $r = Invoke-Installer (@('install') + $names + '--yes')
    if ($r.Code -ne 0) { Fail "second install: exit code $($r.Code)" }
    Assert-Installed $names 'after the second install'
}
function Stage-Rollback {
    Wait-Quiet 60
    $r = Invoke-Installer @('rollback', '--yes')
    if ($r.Code -ne 0) { Fail "rollback: exit code $($r.Code)" }
}
function Stage-End {
    Wait-Quiet 90
    Shot '5-after-rollback'
    Assert-Installed @() 'after rollback'
    Get-Snapshot rolledback
    Compare-Snapshot rolledback 'after rollback'
    Test-Crashes
}
$stages = 'Stage-Install', 'Stage-Uninstall', 'Stage-Again', 'Stage-Rollback', 'Stage-End'

function Invoke-Stage([int]$i) {
    Say "=== $($stages[$i])"
    try { & $stages[$i] } catch { Fail "$($stages[$i]) stopped: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage -replace '\s+', ' ')" }
    Copy-InstallLog
}
function Get-Verdict { if (Test-Path "$wr\out\failures.txt") { 'fail' } else { 'pass' } }

# ---------- entry ----------

if ($Setup -or $Here) {
    New-Item -ItemType Directory -Force "$wr\out" | Out-Null
    if ($Here) { Copy-Item $Installer "$wr\plugin-launcher.exe" -Force } else {
        Copy-Item "$PSScriptRoot\*" $wr -Force
        Get-ChildItem $wr -File | ForEach-Object { $_.IsReadOnly = $false } # copied from a CD
    }
}
if (-not $Plugins) { $Plugins = if ($Here) { 'rust-search rtaskmgr-win32 topbar rust-explorer wiztree photoview rust-settings rust-explorer-app wintools' } else { Get-Content "$wr\plugins.txt" -Raw } }
$names = @($Plugins.Trim() -split '\s+')

if ($Setup) {
    $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Fail 'the first sign-in is not elevated'; $script:port.WriteLine('WR-DONE fail'); exit 1 }
    Say 'Windows is installed'
    foreach ($w in 'monitor-timeout-ac', 'standby-timeout-ac', 'hibernate-timeout-ac') { powercfg /change $w 0 }
    $act = New-ScheduledTaskAction -Execute powershell.exe -Argument "-NoProfile -WindowStyle Minimized -ExecutionPolicy Bypass -File $wr\guest.ps1"
    $who = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$env:USERNAME" -LogonType Interactive -RunLevel Highest
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask 'wr-vm-test' -Action $act -Principal $who -Settings $set -Trigger (New-ScheduledTaskTrigger -AtLogOn -User "$env:COMPUTERNAME\$env:USERNAME") | Out-Null
    Set-Content "$wr\stage.txt" 0
    $script:port.Close()
    Restart-Computer -Force
    exit 0
}
if ($Here) {
    for ($i = 0; $i -lt $stages.Count; $i++) { Invoke-Stage $i }
    $v = Get-Verdict
    Write-Host "result: $v"
    exit [int]($v -ne 'pass')
}
$i = [int](Get-Content "$wr\stage.txt")
if ($i -ge $stages.Count) { exit 0 }
Set-Content "$wr\stage.txt" ($i + 1) # first: a stage that takes Windows down must not repeat forever
Invoke-Stage $i
Send-Files
if ($i + 1 -lt $stages.Count) { $script:port.Close(); Restart-Computer -Force } else {
    $script:port.WriteLine("WR-DONE $(Get-Verdict)")
    $script:port.Close()
    Stop-Computer -Force
}
