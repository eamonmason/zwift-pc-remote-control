# Zwift PC setup: the one script that sets up the PC. See "Set up the Windows PC" in README.md.
# Serve this folder from the Mac, then run on the PC in PowerShell as administrator:
#   irm http://<mac-ip>:8000/s.ps1 -OutFile s.ps1; powershell -ep bypass -f s.ps1 <mac-ip>
# Safe to run more than once. ASCII only, for Windows PowerShell 5.1.
param([Parameter(Mandatory = $true)][string]$Server)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'
$base = "http://${Server}:8000"
$results = @()

function Step([string]$name, [scriptblock]$body) {
    Write-Host "`n== $name" -ForegroundColor Cyan
    try {
        & $body
        $script:results += "OK      $name"
    } catch {
        Write-Host "FAILED: $_" -ForegroundColor Red
        $script:results += "FAILED  $name - $_"
    }
}

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Run this from PowerShell opened with "Run as administrator".' -ForegroundColor Red
    exit 1
}

Step 'Install OpenSSH server' {
    if (Get-Service sshd -ErrorAction SilentlyContinue) {
        Write-Host 'Already installed'
        return
    }
    $msi = Join-Path $env:TEMP 'openssh.msi'
    $url = 'https://github.com/PowerShell/Win32-OpenSSH/releases/download/10.4.0.0p1-Preview/OpenSSH-Win64-v10.4.0.0.msi'
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $msi
    $sig = Get-AuthenticodeSignature $msi
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "Installer signature is not a valid Microsoft one ($($sig.Status))"
    }
    $p = Start-Process msiexec.exe -Wait -PassThru -ArgumentList "/i `"$msi`" /qn /norestart"
    if ($p.ExitCode -notin 0, 3010) { throw "msiexec exit code $($p.ExitCode)" }
}

Step 'Start OpenSSH and open the firewall to the local network' {
    Set-Service sshd -StartupType Automatic
    Start-Service sshd
    if (-not (Get-NetFirewallRule -Name 'sshd-lan' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'sshd-lan' -DisplayName 'OpenSSH (LAN)' -Direction Inbound `
            -Protocol TCP -LocalPort 22 -Action Allow -RemoteAddress LocalSubnet | Out-Null
    }
    # The OpenSSH installer adds its own port 22 rule, open to any address. Sunshine's do the same.
    Get-NetFirewallRule -Direction Inbound |
        Where-Object { $_.DisplayName -like 'OpenSSH*' -or $_.DisplayName -eq 'Sunshine' } |
        ForEach-Object {
            $_ | Set-NetFirewallRule -RemoteAddress LocalSubnet
            Write-Host "Local network only: $($_.DisplayName)"
        }
}

Step 'Install SSH public keys (keys.pub)' {
    $text = (New-Object Net.WebClient).DownloadString("$base/keys.pub")
    $keys = @($text -split "`r?`n" | Where-Object { $_ -match '^(ssh-|ecdsa-)' })
    if ($keys.Count -eq 0) { throw 'keys.pub has no public keys in it' }
    $file = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
    $old = @()
    if (Test-Path $file) { $old = @(Get-Content $file | Where-Object { $_ }) }
    @($old + $keys | Select-Object -Unique) | Set-Content -Path $file -Encoding Ascii
    # sshd ignores this file unless only Administrators and SYSTEM can access it.
    icacls $file /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'icacls failed' }
    Write-Host "$($keys.Count) key(s) installed"
}

Step 'Create Zwift scheduled tasks' {
    $keysScript = Join-Path $env:USERPROFILE 'zwift-launcher-keys.ps1'
    Invoke-WebRequest -UseBasicParsing -Uri "$base/zwift-launcher-keys.ps1" -OutFile $keysScript
    $launcher = 'C:\Program Files (x86)\Zwift\ZwiftLauncher.exe'
    if (-not (Test-Path $launcher)) { throw "Zwift launcher not found at $launcher" }

    # Interactive: runs on the signed-in desktop, which SSH sessions cannot reach.
    $who = New-ScheduledTaskPrincipal -UserId $id.Name -LogonType Interactive -RunLevel Highest
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
    $run = New-ScheduledTaskAction -Execute $launcher
    Register-ScheduledTask -TaskName 'LaunchZwiftRemote' -Action $run -Principal $who -Settings $set -Force | Out-Null
    $send = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$keysScript`""
    Register-ScheduledTask -TaskName 'ZwiftLauncherKeys' -Action $send -Principal $who -Settings $set -Force | Out-Null

    # Harmless before Sauce for Zwift is installed: the script just reports that it is missing.
    New-Item -ItemType Directory -Force 'C:\tools' | Out-Null
    $sauceScript = 'C:\tools\LaunchSauce.ps1'
    Invoke-WebRequest -UseBasicParsing -Uri "$base/LaunchSauce.ps1" -OutFile $sauceScript
    $sauce = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File $sauceScript"
    Register-ScheduledTask -TaskName 'LaunchSauceRemote' -Action $sauce -Principal $who -Settings $set -Force | Out-Null
}

# Windows' built-in Realtek driver has no Wake-on-LAN. Windows Update has the maker's driver.
function Install-NicDriver($nic) {
    $ids = @((Get-PnpDeviceProperty -InstanceId $nic.PnPDeviceID -KeyName 'DEVPKEY_Device_HardwareIds').Data)
    $session = New-Object -ComObject Microsoft.Update.Session
    $found = $session.CreateUpdateSearcher().Search("IsInstalled=0 and Type='Driver'").Updates
    $pick = @($found | Where-Object { $_.DriverClass -eq 'Networking' -and $ids -contains $_.DriverHardwareID }) |
        Sort-Object DriverVerDate -Descending | Select-Object -First 1
    if (-not $pick) { throw "No Windows Update driver for $($nic.Name); install one from the PC maker" }
    Write-Host "Installing $($pick.Title) (the network will drop briefly)"
    if (-not $pick.EulaAccepted) { $pick.AcceptEula() }
    $list = New-Object -ComObject Microsoft.Update.UpdateColl
    [void]$list.Add($pick)
    $down = $session.CreateUpdateDownloader()
    $down.Updates = $list
    if ($down.Download().ResultCode -ne 2) { throw 'Driver download failed' }
    $inst = $session.CreateUpdateInstaller()
    $inst.Updates = $list
    if ($inst.Install().ResultCode -ne 2) { throw 'Driver install failed' }
    $until = (Get-Date).AddSeconds(60)
    while ((Get-NetAdapter -Name $nic.Name).Status -ne 'Up' -and (Get-Date) -lt $until) { Start-Sleep 2 }
}

Step 'Wake-on-LAN' {
    # Fast Startup leaves the PC in a state that often ignores wake packets.
    Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' HiberbootEnabled 0 -Type DWord
    $nics = @(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' -and $_.MediaType -eq '802.3' })
    if ($nics.Count -eq 0) { throw 'No connected Ethernet adapter found' }
    foreach ($n in $nics) {
        if ((Get-NetAdapterPowerManagement -Name $n.Name).WakeOnMagicPacket -eq 'Unsupported') {
            Install-NicDriver $n
        }
        if ((Get-NetAdapterPowerManagement -Name $n.Name).WakeOnMagicPacket -ne 'Enabled') {
            Set-NetAdapterPowerManagement -Name $n.Name -WakeOnMagicPacket Enabled
        }
        $state = (Get-NetAdapterPowerManagement -Name $n.Name).WakeOnMagicPacket
        if ($state -ne 'Enabled') { throw "Wake-on-LAN is $state on $($n.Name)" }
        Write-Host "$($n.Name): MAC $($n.MacAddress)"
    }
}

Step 'Allow ping from the local network and never sleep' {
    # The control service pings the PC first; Windows blocks ping by default.
    if (-not (Get-NetFirewallRule -DisplayName 'Ping (LAN)' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'ping-lan' -DisplayName 'Ping (LAN)' -Direction Inbound `
            -Protocol ICMPv4 -IcmpType 8 -Action Allow -RemoteAddress LocalSubnet | Out-Null
    }
    powercfg /change standby-timeout-ac 0
    powercfg /change hibernate-timeout-ac 0
}

Step 'Sunshine starts manually, not at boot' {
    # Left on automatic, Sunshine runs after every boot and stops the PC being switched off when idle.
    if (-not (Get-Service SunshineService -ErrorAction SilentlyContinue)) {
        Write-Host 'Sunshine is not installed. Run this script again after installing it.'
        return
    }
    Set-Service SunshineService -StartupType Manual
}

Step 'Update the CI runner supervisor (supervisor.py)' {
    $distro = 'indoor-cycling-runner'
    # wsl.exe lists names in UTF-16, which arrives here with a null after every letter.
    $names = @()
    if (Get-Command wsl.exe -ErrorAction SilentlyContinue) {
        $names = @(wsl.exe -l -q | ForEach-Object { ($_ -replace "`0", '').Trim() })
    }
    if ($names -notcontains $distro) {
        Write-Host 'The CI runner is not installed. Nothing to update.'
        return
    }
    $new = Join-Path $env:TEMP 'supervisor.py'
    Remove-Item $new -ErrorAction SilentlyContinue
    try {
        Invoke-WebRequest -UseBasicParsing -Uri "$base/supervisor.py" -OutFile $new
    } catch {
        throw "supervisor.py is not in the served folder (see README.md): $_"
    }
    $want = (Get-FileHash $new -Algorithm SHA256).Hash
    $live = '/opt/pc-runner/supervisor.py'
    if ("$(wsl.exe -d $distro -u root -- sha256sum $live)".Split(' ')[0] -eq $want) {
        Write-Host 'Already up to date'
        return
    }
    # Through cmd, because PowerShell 5.1 changes the bytes it pipes to a program.
    cmd.exe /c "wsl.exe -d $distro -u root -- tee /root/supervisor.new < `"$new`" > nul"
    if ("$(wsl.exe -d $distro -u root -- sha256sum /root/supervisor.new)".Split(' ')[0] -ne $want) {
        throw 'The copy in the runner does not match. The old supervisor is still in place'
    }
    # A restart would kill a running job.
    wsl.exe -d $distro -u root -- pgrep -u runner -f Runner.Worker | Out-Null
    if ($LASTEXITCODE -eq 0) { throw 'A CI job is running. Run this script again when it has finished' }
    if ($LASTEXITCODE -ne 1) { throw 'Cannot tell whether a CI job is running' }
    wsl.exe -d $distro -u root -- install -m 755 /root/supervisor.new $live
    if ($LASTEXITCODE -ne 0) { throw 'Could not install the new supervisor' }
    wsl.exe -d $distro -u root -- systemctl restart pc-runner-supervisor
    if ($LASTEXITCODE -ne 0) { throw 'The supervisor did not restart' }
    Start-Sleep 5
    wsl.exe -d $distro -u root -- systemctl is-active --quiet pc-runner-supervisor
    if ($LASTEXITCODE -ne 0) { throw 'The supervisor stopped after the update' }
    Write-Host 'Updated and restarted'
}

Write-Host "`n===== Summary =====" -ForegroundColor Cyan
$results | ForEach-Object { Write-Host $_ }
Get-Service sshd -ErrorAction SilentlyContinue | Format-Table Name, Status, StartType

Write-Host 'Not done by this script (see README.md): Autologon, Windows updates, apps, first install of the CI runner.'
