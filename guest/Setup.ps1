# WinBoat Helios kit, Windows side. Started by Setup.cmd (elevated).
#
# 1. Copies the kit to C:\ProgramData\WinBoatHelios\kit.
#    Unless the kit has a prebuilt\ folder, builds the drivers from source first:
#    Helios' toolchain script, then Build.ps1 (1-2 hours the first time).
# 2. Runs HeliosSetup.exe in WinBoat's unattended mode. It turns on test-signing
#    (restart), installs the Helios GPU driver at the next startup (restart).
# 3. A startup task (this script with -Resume) waits for that, restarts Windows
#    when Helios asks for it, then installs the Looking Glass display driver.
# The Linux side (install.sh) notices when Looking Glass starts and finishes up.
# -BuildOnly builds (again) and saves the build without installing anything.
param([switch]$Resume, [switch]$BuildOnly)

$ErrorActionPreference = 'Stop'
$Root = Join-Path $env:ProgramData 'WinBoatHelios'
$Kit = Join-Path $Root 'kit'
$Prebuilt = Join-Path $Kit 'prebuilt'
$BuildLog = Join-Path $Root 'build.log'
$LogPath = Join-Path $Root 'setup.log'
$TaskName = 'WinBoatHeliosSetup'
$HeliosStatusPath = Join-Path $env:ProgramData 'Helios\provisioning-status.json'
$HeliosTask = 'HeliosGraphicsProvisioning'
$LgDir = Join-Path $env:ProgramFiles 'Looking Glass (IDD)'

New-Item -ItemType Directory -Force $Root | Out-Null
function Log([string]$m) {
    $line = "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    Add-Content -LiteralPath $LogPath -Value $line
    Write-Host $m
}
function Get-HeliosStatus {
    if (Test-Path -LiteralPath $HeliosStatusPath) {
        try { return (Get-Content -LiteralPath $HeliosStatusPath -Raw | ConvertFrom-Json) } catch { }
    }
    return $null
}
function Write-LinuxFile([string]$setting, [string]$value) {
    # Leaves a file in the shared folder for install.sh. Right after a restart the network
    # share may not be reachable yet, so retry for about a minute.
    $path = Get-Setting $setting
    if (-not $path) { return }
    for ($i = 1; $i -le 12; $i++) {
        try { Set-Content -LiteralPath $path -Value $value -ErrorAction Stop; return }
        catch { if ($i -eq 12) { Log "Could not write ${path}: $($_.Exception.Message)" } else { Start-Sleep -Seconds 5 } }
    }
}
function Notify([string]$m) {
    # A setup failure: leave a note on the desktop for the user (the startup task has no
    # window), and tell install.sh, which otherwise waits forever.
    Set-Content -LiteralPath (Join-Path $env:PUBLIC 'Desktop\WinBoat Helios setup.txt') -Value $m
    Log $m
    Write-LinuxFile 'FailedFile' $m
}
function Restart-Soon([string]$why) {
    $countFile = Join-Path $Root 'restarts.txt'
    $n = 0; if (Test-Path -LiteralPath $countFile) { $n = [int](Get-Content -LiteralPath $countFile -Raw) }
    if ($n -ge 4) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
        Notify "WinBoat Helios setup stopped after $n restarts without progress ($why). Logs: C:\ProgramData\Helios\logs and $LogPath"
        return
    }
    Set-Content -LiteralPath $countFile -Value ($n + 1)
    Log "Restarting Windows: $why"
    & shutdown.exe /r /t 30 /c "WinBoat Helios setup: $why. Restarting in 30 seconds."
}

function Get-Setting([string]$name) {
    $ini = Join-Path $Kit 'settings.ini'
    if (-not (Test-Path -LiteralPath $ini)) { return $null }
    foreach ($line in Get-Content -LiteralPath $ini) {
        # A password may start or end with spaces: keep it exactly as install.sh wrote it.
        if ($line -match "^\s*$name\s*=(.*)$") { if ($name -eq 'Password') { return $Matches[1] } else { return $Matches[1].Trim() } }
    }
    return $null
}

function Remove-StagedPassword {
    $ini = Join-Path $Kit 'settings.ini'
    if (Test-Path -LiteralPath $ini) {
        (Get-Content -LiteralPath $ini) | Where-Object { $_ -notmatch '^\s*Password\s*=' } | Set-Content -LiteralPath $ini
    }
}

function Set-AutoLogon {
    # Looking Glass's helper runs in the signed-in console session, so Windows must sign in by itself.
    # install.sh passes WinBoat's own username/password (from its compose file).
    $user = Get-Setting 'Username'; $pass = Get-Setting 'Password'
    $k = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    if ($user -and $null -ne $pass) {
        Set-ItemProperty $k AutoAdminLogon '1'
        Set-ItemProperty $k DefaultUserName $user
        Set-ItemProperty $k DefaultPassword $pass
        Set-ItemProperty $k DefaultDomainName $env:COMPUTERNAME
        Remove-ItemProperty $k AutoLogonCount -ErrorAction SilentlyContinue
        Log "Automatic sign-in set for $user"
    }
    Remove-StagedPassword
}

function Get-Resolution {
    $r = Get-Setting 'Resolution'
    if ($r -match '^\d+x\d+$') { return $r }
    return '1920x1080'
}

function Update-Environment {
    # Pick up PATH and the variables the toolchain installer set machine-wide.
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    foreach ($name in 'RUSTUP_HOME', 'CARGO_HOME', 'VULKAN_SDK') {
        $value = [Environment]::GetEnvironmentVariable($name, 'Machine')
        if ($value) { Set-Item "env:$name" $value }
    }
}

function Invoke-Logged([string]$Exe, [string[]]$Arguments) {
    # Runs a long command, showing its output and appending it to build.log.
    $writer = New-Object IO.StreamWriter($BuildLog, $true)
    $writer.AutoFlush = $true
    if (-not (Test-Path -LiteralPath $Exe)) { throw "$Exe is missing" }
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 1
    try {
        & $Exe @Arguments 2>&1 | ForEach-Object { $line = "$_"; $writer.WriteLine($line); Write-Host $line }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
        $writer.Dispose()
    }
    return $code
}

function Get-Pin([string]$name) {
    foreach ($line in Get-Content -LiteralPath (Join-Path $Kit 'pins.txt')) {
        if ($line -match "^\s*$name=(.*)$") { return $Matches[1].Trim() }
    }
    throw "pins.txt has no $name"
}

function Build-FromSource {
    Log "Building the drivers from source. The first build installs about 30 GB of build tools and takes 1-2 hours. Output: $BuildLog"
    # The toolchain script from the pinned Helios revision (Git, PowerShell 7, Python,
    # LLVM, VS Build Tools, Windows SDK + WDK, Vulkan SDK, Rust).
    $repo = (Get-Pin 'HELIOS_REPO') -replace '^https://github\.com/', 'https://raw.githubusercontent.com/' -replace '\.git$', ''
    $toolchain = Join-Path $Root 'Install-LocalToolchain.ps1'
    [Net.ServicePointManager]::SecurityProtocol = 'Tls12'
    Invoke-WebRequest "$repo/$(Get-Pin 'HELIOS_REF')/ci/windows/local/Install-LocalToolchain.ps1" -OutFile $toolchain -UseBasicParsing
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Log 'Installing the build tools'
    $code = Invoke-Logged $ps @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $toolchain)
    if ($code) { throw "Installing the build tools failed (exit $code); see $BuildLog" }
    Update-Environment

    $out = Join-Path $Root 'build-out'
    Log 'Building'
    $pwsh = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    $code = Invoke-Logged $pwsh @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Kit 'Build.ps1'), '-Out', $out)
    if ($code) { throw "The build failed (exit $code); see $BuildLog" }
    Set-Content -LiteralPath (Join-Path $out 'BUILD_ID') -Value (Get-Setting 'Id')
    if (Test-Path -LiteralPath $Prebuilt) { Remove-Item -LiteralPath $Prebuilt -Recurse -Force }
    Copy-Item -LiteralPath $out -Destination $Prebuilt -Recurse
    Log 'Build finished'

    # Save it on the Linux side, so reinstalling (or './install.sh bundle') can reuse it.
    $save = Get-Setting 'SaveTo'
    if ($save) {
        try {
            if (Test-Path -LiteralPath $save) { Get-ChildItem -LiteralPath $save | Remove-Item -Recurse -Force }
            else { New-Item -ItemType Directory -Force $save | Out-Null }
            Copy-Item -Path (Join-Path $out '*') -Destination $save -Recurse -Force
            Log "Saved the build to $save"
        } catch { Log "Could not save the build to ${save}: $($_.Exception.Message)" }
    }
}

function Invoke-Native([scriptblock]$Command) {
    # Windows PowerShell 5.1 turns a native program's redirected stderr into a terminating
    # error under 'Stop'. These tools print warnings there (LGIddInstall: "Access is denied"
    # removing an old driver's key), so collect it as text instead.
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    # LGIddInstall writes stderr as UTF-16 (_O_U16TEXT), which arrives here with a NUL after
    # every character ("d e l e t e ..." in the log); drop the NULs.
    try { return (& $Command 2>&1 | ForEach-Object { "$_" -replace "`0", '' }) -join "`r`n" } finally { $ErrorActionPreference = $old }
}

function Register-ReleaseConsoleTask {
    # With autologon the console is always signed in, and a Remote Desktop sign-in (how WinBoat
    # opens Windows apps) then stops at "someone else is signed in" and is dropped after 30
    # seconds. So when an RDP connection arrives, disconnect the console session first; the RDP
    # sign-in takes it over. "Return to Looking Glass" moves it back.
    $name = 'WinBoatHeliosReleaseConsole'
    $log = 'Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational'
    $out = Invoke-Native { & schtasks.exe /Create /F /TN $name /RU SYSTEM /RL HIGHEST /SC ONEVENT /EC $log `
        /MO '*[System[(EventID=261)]]' /TR '%SystemRoot%\System32\tsdiscon.exe console' }
    Log ("Console release task for Remote Desktop: " + $out.Trim())
}

function Install-LookingGlass {
    Log 'Installing the IVSHMEM driver (shared memory for Looking Glass)'
    $out = Invoke-Native { & pnputil.exe /add-driver (Join-Path $Prebuilt 'LookingGlass\ivshmem\ivshmem.inf') /install }
    Log $out.Trim()
    # pnputil's exit code also flags harmless cases (already installed), so check the device.
    $iv = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -match 'VEN_1AF4&DEV_1110' }
    if (-not $iv) { throw 'there is no IVSHMEM device (the shared memory for Looking Glass); check the WinBoat container arguments' }
    if (-not ($iv | Where-Object { $_.Status -eq 'OK' -and $_.Service -eq 'IVSHMEM' })) {
        throw ("the IVSHMEM driver did not install (device status: {0}); see the pnputil output above" -f (($iv | ForEach-Object { $_.Status }) -join ', '))
    }

    # Reinstalling restarts the display driver under the signed-in desktop, and right after a
    # reinstall its host process has crashed repeatedly in IddCx until the next restart. So when
    # an update ships the same Looking Glass files and the display device is working, keep it.
    $lgSame = $false
    $lgDev = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -contains 'Root\LGIdd' }
    # The driver reads its modes when it starts, so a resolution change still needs the reinstall.
    $lgMode = (Get-ItemProperty 'HKLM:\SOFTWARE\LookingGlass\IDD' -Name ExtraMode -ErrorAction SilentlyContinue).ExtraMode
    if (($lgDev | Where-Object { $_.Status -eq 'OK' }) -and (Get-Service LGIddHelper -ErrorAction SilentlyContinue) -and
        $lgMode -eq "$(Get-Resolution)@60*") {
        $lgSame = $true
        foreach ($f in Get-ChildItem -File (Join-Path $Prebuilt 'LookingGlass')) {
            $dst = Join-Path $LgDir $f.Name
            if (-not (Test-Path -LiteralPath $dst) -or
                (Get-FileHash -LiteralPath $f.FullName).Hash -ne (Get-FileHash -LiteralPath $dst).Hash) {
                $lgSame = $false; break
            }
        }
    }

    if ($lgSame) {
        Log 'The Looking Glass display driver is already installed and unchanged; keeping it'
    } else {
        Log 'Installing the Looking Glass display driver'
        if (Test-Path -LiteralPath (Join-Path $LgDir 'LGIddInstall.exe')) {
            Invoke-Native { & sc.exe stop LGIddHelper } | Out-Null
            Start-Sleep -Seconds 2
            $out = Invoke-Native { & (Join-Path $LgDir 'LGIddInstall.exe') uninstall }
            Log ("Removed the previous Looking Glass display driver: " + $out.Trim())
        }
        New-Item -ItemType Directory -Force $LgDir | Out-Null
        Copy-Item -Force (Join-Path $Prebuilt 'LookingGlass\*') $LgDir -Exclude 'ivshmem'

        # The driver is test-signed with the certificate in its catalog: trust it.
        $sig = Get-AuthenticodeSignature (Join-Path $LgDir 'lgidd.cat')
        if (-not $sig.SignerCertificate) { throw 'lgidd.cat has no signer certificate' }
        $cer = Join-Path $Root 'looking-glass-idd.cer'
        [IO.File]::WriteAllBytes($cer, $sig.SignerCertificate.Export('Cert'))
        foreach ($store in 'Root', 'TrustedPublisher') {
            Import-Certificate -FilePath $cer -CertStoreLocation "Cert:\LocalMachine\$store" | Out-Null
        }
    }

    $res = Get-Resolution
    $rk = 'HKLM:\SOFTWARE\LookingGlass\IDD'
    New-Item -Force $rk -ErrorAction SilentlyContinue | Out-Null
    # Render on the Helios GPU; Helios D3D12 can't open the IddCx surface, so use D3D11 readback.
    New-ItemProperty -Force $rk -Name HeliosRenderAdapter -PropertyType DWord -Value 1 | Out-Null
    New-ItemProperty -Force $rk -Name D3D11Readback -PropertyType DWord -Value 1 | Out-Null
    New-ItemProperty -Force $rk -Name ExtraMode -PropertyType String -Value "$res@60*" | Out-Null
    Log "Looking Glass resolution: $res"

    # LGIddInstall can fail without printing anything (it used to crash while scanning
    # devices), so check its exit code and that the device exists; retry once.
    foreach ($attempt in 1, 2) {
        if ($lgSame) { $dev = $lgDev; break }
        Push-Location $LgDir
        try { $out = Invoke-Native { & .\LGIddInstall.exe install }; $code = $LASTEXITCODE } finally { Pop-Location }
        Log ("LGIddInstall exit code {0}: {1}" -f $code, $out.Trim())
        $dev = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -contains 'Root\LGIdd' }
        if ($dev) { break }
        Log "Looking Glass display device is missing after attempt $attempt"
        Start-Sleep -Seconds 3
    }
    if (-not $dev) {
        throw 'the Looking Glass display driver did not install (no Root\LGIdd device), so Looking Glass would show no picture. Run Setup.cmd again.'
    }

    # The Looking Glass helper needs a signed-in console session; WinBoat sets up autologon.
    $wl = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    if ($wl.AutoAdminLogon -ne '1') {
        Log 'Warning: automatic sign-in is off; Looking Glass shows the desktop only after you sign in.'
    }
    & powercfg.exe /change monitor-timeout-ac 0
    & powercfg.exe /change standby-timeout-ac 0

    Register-ReleaseConsoleTask

    $ret = Join-Path $Root 'Return to Looking Glass.cmd'
    Copy-Item -Force (Join-Path $Kit 'Return to Looking Glass.cmd') $ret
    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut((Join-Path $env:PUBLIC 'Desktop\Return to Looking Glass.lnk'))
    $lnk.TargetPath = $ret
    $lnk.IconLocation = (Join-Path $LgDir 'icon.ico')
    $lnk.Description = 'Move this Windows session back to the Looking Glass display after using WinBoat apps (RDP)'
    $lnk.Save()

    Start-Sleep -Seconds 8
    $svc = Get-Service LGIddHelper -ErrorAction SilentlyContinue
    Log ("LGIddHelper service: " + $(if ($svc) { $svc.Status } else { 'missing' }))
}

function Remove-StaleHeliosRuntimes {
    # Helios's installer retires the previous version's runtime only when an update finishes
    # in one pass. A kit update usually takes two (the same INF forces a restart in between),
    # and by the second pass install-state.json already names the new folder, so the old
    # Vulkan/OpenCL registrations stay and every program sees the GPU twice. Remove the
    # registrations and runtime folders of any Helios package other than the installed one.
    # Returns whether a registration was removed: programs started before that (dwm among
    # them) have both runtimes loaded, and dwm then fails every present until it restarts.
    $removed = $false
    try { $state = Get-Content -LiteralPath (Join-Path $env:ProgramData 'Helios\install-state.json') -Raw | ConvertFrom-Json } catch { return $false }
    if (-not [string]$state.installRoot) { return $false }
    $current = [IO.Path]::GetFullPath([string]$state.installRoot).TrimEnd('\')
    $base = Join-Path $env:ProgramFiles 'Helios'
    foreach ($key in 'HKLM:\SOFTWARE\Khronos\Vulkan\Drivers', 'HKLM:\SOFTWARE\WOW6432Node\Khronos\Vulkan\Drivers',
                     'HKLM:\SOFTWARE\Khronos\OpenCL\Vendors', 'HKLM:\SOFTWARE\WOW6432Node\Khronos\OpenCL\Vendors') {
        $item = Get-Item -LiteralPath $key -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        foreach ($name in @($item.Property)) {
            if ($name.StartsWith("$base\helios-", [StringComparison]::OrdinalIgnoreCase) -and
                -not $name.StartsWith("$current\", [StringComparison]::OrdinalIgnoreCase)) {
                Remove-ItemProperty -LiteralPath $key -Name $name
                Log "Removed the old Helios registration $name"
                $removed = $true
            }
        }
    }
    foreach ($dir in @(Get-ChildItem -LiteralPath $base -Directory -Filter 'helios-*' -ErrorAction SilentlyContinue)) {
        if ($dir.FullName.TrimEnd('\') -ieq $current) { continue }
        try { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop; Log "Removed the old Helios runtime $($dir.FullName)" }
        catch {
            # Loaded by programs started before the cleanup: delete it during the next restart.
            if (-not ('WinBoatHelios.PendingDelete' -as [type])) {
                Add-Type -Namespace WinBoatHelios -Name PendingDelete -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool MoveFileEx(string existing, string replacement, int flags);
'@
            }
            $left = @(Get-ChildItem -LiteralPath $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue |
                Sort-Object { $_.FullName.Length } -Descending) + @($dir)
            $queued = @($left | Where-Object { [WinBoatHelios.PendingDelete]::MoveFileEx($_.FullName, [NullString]::Value, 4) }).Count
            Log "The old Helios runtime $($dir.FullName) is still in use; $queued of $($left.Count) entries will be deleted at the next restart."
        }
    }
    return $removed
}

function Clear-StaleHeliosRuntimes {
    # Before Looking Glass is (re)installed: its new display host must not start while the
    # old runtime is still registered, or it loads both and never brings up its device.
    try { if (Remove-StaleHeliosRuntimes) { $script:StaleRemoved = $true } }
    catch { Log "Could not clean up old Helios runtimes: $($_.Exception.Message)" }
}

function Finish-Setup {
    Clear-StaleHeliosRuntimes
    $stale = [bool]$script:StaleRemoved
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Set-Content -LiteralPath (Join-Path $Root 'done.txt') -Value (Get-Date -Format o)
    Remove-Item -LiteralPath (Join-Path $Root 'restarts.txt') -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $env:PUBLIC 'Desktop\WinBoat Helios setup.txt') -ErrorAction SilentlyContinue
    $id = Get-Setting 'Id'
    if ($id) { Set-Content -LiteralPath (Join-Path $Root 'installed-build-id.txt') -Value $id }
    # Tell the Linux side (install.sh waits for this file).
    Write-LinuxFile 'DoneFile' (Get-Date -Format o)
    Log 'All done. Back on Linux, the installer finishes by itself (or run ./install.sh finish).'
    if ($stale) {
        Log 'Restarting Windows in 1 minute so that every program uses only the updated GPU driver.'
        & shutdown.exe /r /t 60 /c 'WinBoat Helios: restarting in 1 minute to finish the driver update.'
        $script:RestartScheduled = $true
    }
}

function Register-ResumeTask {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$Kit\Setup.ps1`" -Resume"
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
        -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
}

function Step {
    # One step of the state machine; returns after scheduling a restart or finishing.
    $st = Get-HeliosStatus
    $status = if ($st) { [string]$st.status } else { '' }
    Log "Helios status: '$status'"
    switch ($status) {
        'finished' {
            Clear-StaleHeliosRuntimes
            Install-LookingGlass
            Finish-Setup
            return
        }
        'driver-restart-required' { Restart-Soon 'the GPU driver is installed'; return }
        'test-signing-restart-required' { Restart-Soon 'test-signing was turned on'; return }
        'failed' {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
            Notify ("Helios driver setup failed: " + $st.message + "`r`nLogs: C:\ProgramData\Helios\logs and $LogPath")
            return
        }
    }
    Notify "Helios driver setup did not report progress (status '$status'). See $LogPath."
}

if ($Resume) {
    Log '--- startup task'
    # Helios's own startup task does the driver work this boot; wait for it.
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime()
    $deadline = (Get-Date).AddMinutes(20)
    while ((Get-Date) -lt $deadline) {
        $st = Get-HeliosStatus
        $status = if ($st) { [string]$st.status } else { '' }
        $fresh = $false
        if ($st -and $st.updatedAtUtc) {
            try { $fresh = ([DateTimeOffset]::Parse([string]$st.updatedAtUtc)).UtcDateTime -gt $boot } catch { }
        }
        $task = Get-ScheduledTask -TaskName $HeliosTask -ErrorAction SilentlyContinue
        $running = $task -and $task.State -eq 'Running'
        if ($status -eq 'finished' -or $status -eq 'failed') { break }
        if ($fresh -and -not $running -and $status -eq 'driver-restart-required') { break }
        if (-not $task) { break }
        Start-Sleep -Seconds 10
    }
    try { Step } catch { Notify ("WinBoat Helios setup error: " + $_.Exception.Message + "`r`nSee $LogPath"); throw }
    exit 0
}

# ---- interactive run (Setup.cmd)
Log '--- WinBoat Helios setup'
$src = $PSScriptRoot
if (-not $src.Equals($Kit, [StringComparison]::OrdinalIgnoreCase)) {
    Log "Copying the kit to $Kit"
    if (Test-Path -LiteralPath $Kit) { Remove-Item -LiteralPath $Kit -Recurse -Force }
    New-Item -ItemType Directory -Force $Kit | Out-Null
    Copy-Item -Path (Join-Path $src '*') -Destination $Kit -Recurse -Force
}
if ($BuildOnly) { Remove-StagedPassword; Build-FromSource; exit 0 }
# A new run starts with a fresh restart budget.
Remove-Item -LiteralPath (Join-Path $Root 'restarts.txt') -ErrorAction SilentlyContinue
trap {
    # Tell install.sh (waiting on Linux) instead of leaving it waiting forever.
    Remove-StagedPassword
    Write-LinuxFile 'FailedFile' ("WinBoat Helios setup error: " + $_.Exception.Message)
    break
}
# Tell the Linux side that setup started (install.sh opens this window over Remote Desktop).
$started = Get-Setting 'StartedFile'
if ($started) {
    try { Set-Content -LiteralPath $started -Value (Get-Date -Format o) } catch { Log "Could not write ${started}: $($_.Exception.Message)" }
}
$secureBoot = $false
try { $secureBoot = [bool](Confirm-SecureBootUEFI -ErrorAction Stop) } catch { $secureBoot = $false }
if ($secureBoot) {
    throw 'Secure Boot is on in this VM. The Helios driver is test-signed, so Secure Boot has to be off.'
}
if (-not (Test-Path -LiteralPath (Join-Path $Prebuilt 'HeliosSetup.exe'))) { Build-FromSource }
Set-AutoLogon

$st = Get-HeliosStatus
if ($st -and $st.status -eq 'finished') {
    Log 'Helios is already installed.'
    $was = Join-Path $Root 'installed-build-id.txt'
    $id = Get-Setting 'Id'
    $restart = $false
    # Kit builds name their package helios-<version>-kit[-<hash>]; kits before
    # installed-build-id.txt existed are recognised by that.
    $old = $null
    if (Test-Path -LiteralPath $was) { $old = (Get-Content -LiteralPath $was -Raw).Trim() }
    else {
        try {
            $state = Get-Content -LiteralPath (Join-Path $env:ProgramData 'Helios\install-state.json') -Raw | ConvertFrom-Json
            if ([string]$state.packageId -like 'helios-*-kit*') { $old = 'unknown (older kit)' }
        } catch { }
    }
    if ($id -and $old) {
        if ($old -ne $id) {
            # An earlier version of the kit installed it: update it in place. (Without
            # --automatic, HeliosSetup re-applies over the existing install.)
            # Replacing the driver crashes programs that use the GPU (the old driver's memory
            # goes away under them), so give the user a moment to save their work.
            Write-Host ''
            Write-Host 'The Helios GPU driver is about to be updated. Programs that use the GPU (browsers,' -ForegroundColor Yellow
            Write-Host 'games, Paint, ...) will close without saving: save your work and close them now.' -ForegroundColor Yellow
            Write-Host 'Continuing in 60 seconds (or press Ctrl+C to stop).' -ForegroundColor Yellow
            Start-Sleep -Seconds 60
            Log "Updating the Helios driver from kit build $old to $id (the screen goes black for a moment)..."
            $heliosLog = Join-Path $Root 'helios-setup.log'
            $p = Start-Process -FilePath (Join-Path $Prebuilt 'HeliosSetup.exe') -ArgumentList '--silent', '--log', "`"$heliosLog`"" -Wait -PassThru
            Log "HeliosSetup.exe exit code $($p.ExitCode)"
            if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
                if (Test-Path $heliosLog) { Get-Content $heliosLog -Tail 30 | ForEach-Object { Write-Host "  $_" } }
                throw "Updating the Helios driver failed (exit $($p.ExitCode)); full log: $heliosLog"
            }
            $restart = $p.ExitCode -eq 3010
            $after = Get-HeliosStatus
            if ($after -and [string]$after.status -eq 'driver-restart-required') {
                # The usual case for a kit update: the new driver has the same INF as the old one,
                # so Helios removed the old package and installs the new one only after a restart.
                # Nothing would run that second pass (a Repair run registers no startup task), so
                # hand over to the same restart sequence a first install uses. The -Automatic run
                # sees the pending replacement, registers Helios's startup task and asks for the
                # restart; Looking Glass and the build id are recorded once Helios says finished.
                Log 'The driver update finishes over the next restarts (Windows restarts twice).'
                Register-ResumeTask
                $p = Start-Process -FilePath (Join-Path $Prebuilt 'HeliosSetup.exe') -ArgumentList '--silent', '--automatic', '--log', "`"$heliosLog`"" -Wait -PassThru
                Log "HeliosSetup.exe (automatic) exit code $($p.ExitCode)"
                if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
                    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
                    throw "Updating the Helios driver failed (exit $($p.ExitCode)); full log: $heliosLog"
                }
                Step
                exit 0
            }
        }
    } elseif ($id) {
        Log "Note: this Helios driver wasn't installed by the kit, so it is left as it is. To replace it with the kit's build, run $(Join-Path $Prebuilt 'HeliosSetup.exe') yourself."
    }
    Log 'Installing Looking Glass.'
    Clear-StaleHeliosRuntimes
    Install-LookingGlass
    Finish-Setup
    if ($restart -and -not $script:RestartScheduled) {
        Log 'Restarting Windows to finish the driver update.'
        & shutdown.exe /r /t 60 /c 'WinBoat Helios: restarting in 1 minute to finish the driver update.'
    }
    exit 0
}

Register-ResumeTask
Log 'Running the Helios GPU driver installer (a few minutes)...'
$heliosLog = Join-Path $Root 'helios-setup.log'
$p = Start-Process -FilePath (Join-Path $Prebuilt 'HeliosSetup.exe') -ArgumentList '--silent', '--automatic', '--log', "`"$heliosLog`"" -Wait -PassThru
Log "HeliosSetup.exe exit code $($p.ExitCode)"
if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
    if (Test-Path $heliosLog) { Get-Content $heliosLog -Tail 30 | ForEach-Object { Write-Host "  $_" } }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    throw "The Helios installer failed (exit $($p.ExitCode)); full log: $heliosLog"
}
Write-Host ''
Write-Host 'Windows will now restart (twice). The rest happens by itself; you can close this window.' -ForegroundColor Green
Step
