# ado-lab: Windows-side setup for the Azure DevOps Server VM.
# Runs at first logon (from the unattend ISO), then from C:\lab at every logon
# until done. Each stage writes C:\lab\state\<stage>.done, so a reboot resumes.
# Progress: C:\lab\status.txt (one line) and C:\lab\setup.log (transcript).
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Lab = 'C:\lab'
New-Item -ItemType Directory -Force -Path $Lab, "$Lab\state", "$Lab\dl" | Out-Null
Start-Transcript -Append -Path "$Lab\setup.log" | Out-Null

function Status([string]$s) { "$(Get-Date -Format s) $s" | Set-Content -Path "$Lab\status.txt"; Write-Host "### $s" }
function Done([string]$n)   { Test-Path "$Lab\state\$n.done" }
function Mark([string]$n)   { New-Item -ItemType File -Force -Path "$Lab\state\$n.done" | Out-Null }
function Reboot([string]$why) { Status "REBOOTING: $why"; Stop-Transcript | Out-Null; Restart-Computer -Force; exit 0 }
function Run([string]$exe, [string[]]$argv, [int[]]$ok = @(0)) {
  Write-Host "> $exe $($argv -join ' ')"
  $p = Start-Process -FilePath $exe -ArgumentList $argv -Wait -PassThru -NoNewWindow
  if ($ok -notcontains $p.ExitCode) { throw "$exe exited with $($p.ExitCode)" }
  return $p.ExitCode
}

try {
  # ---- 0. copy payload from the unattend CD on first run -------------------------
  if (-not (Test-Path "$Lab\lab.json")) {
    $cd = Get-PSDrive -PSProvider FileSystem | Where-Object { Test-Path (Join-Path $_.Root 'lab.json') } | Select-Object -First 1
    if (-not $cd) { throw 'unattend CD with lab.json not found' }
    Copy-Item -Path (Join-Path $cd.Root '*') -Destination $Lab -Recurse -Force
    Copy-Item -Path (Join-Path $cd.Root 'lab-setup.ps1') -Destination "$Lab\setup.ps1" -Force
    Get-ChildItem $Lab -Recurse -File | ForEach-Object { $_.IsReadOnly = $false }   # CD files come over read-only
  }
  $cfg = Get-Content "$Lab\lab.json" -Raw | ConvertFrom-Json

  # Resume at every logon until finished; keep auto-logon on until then.
  if (-not (Get-ScheduledTask -TaskName 'ado-lab-setup' -ErrorAction SilentlyContinue)) {
    $a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File $Lab\setup.ps1"
    $t = New-ScheduledTaskTrigger -AtLogOn -User "$env:COMPUTERNAME\Administrator"
    $pr = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\Administrator" -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName 'ado-lab-setup' -Action $a -Trigger $t -Principal $pr -Force | Out-Null
  }
  $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
  Set-ItemProperty $wl AutoAdminLogon '1'
  Set-ItemProperty $wl DefaultUserName 'Administrator'
  Set-ItemProperty $wl DefaultPassword $cfg.password
  Set-ItemProperty $wl AutoLogonCount 999 -Type DWord

  # ---- 1. VirtIO drivers + QEMU guest agent -------------------------------------
  if (-not (Done 'drivers')) {
    Status 'stage drivers: installing VirtIO drivers and QEMU guest agent'
    $vio = Get-PSDrive -PSProvider FileSystem | Where-Object { Test-Path (Join-Path $_.Root 'virtio-win-guest-tools.exe') } | Select-Object -First 1
    if (-not $vio) { throw 'virtio-win ISO not found' }
    Run (Join-Path $vio.Root 'virtio-win-guest-tools.exe') @('/install','/quiet','/norestart') @(0,3010) | Out-Null
    Mark 'drivers'
  }

  # ---- 2. Static IP, firewall, basics ---------------------------------------------
  if (-not (Done 'network')) {
    Status 'stage network: static IP and firewall'
    $nic = $null
    for ($i = 0; $i -lt 60 -and -not $nic; $i++) {
      $nic = Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | Select-Object -First 1
      if (-not $nic) { Start-Sleep 5 }
    }
    if (-not $nic) { throw 'no network adapter came up (VirtIO NetKVM driver?)' }
    $idx = $nic.ifIndex
    Set-NetIPInterface -InterfaceIndex $idx -Dhcp Disabled
    Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
    Get-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    New-NetIPAddress -InterfaceIndex $idx -IPAddress $cfg.ip -PrefixLength ([int]$cfg.prefix) -DefaultGateway $cfg.gw | Out-Null
    Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses @($cfg.dns)
    Set-NetConnectionProfile -InterfaceIndex $idx -NetworkCategory Private -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName 'ado-lab ICMPv4' -Protocol ICMPv4 -IcmpType 8 -Direction Inbound -Action Allow -ErrorAction SilentlyContinue | Out-Null
    New-NetFirewallRule -DisplayName 'ado-lab HTTP 80' -Protocol TCP -LocalPort 80 -Direction Inbound -Action Allow -ErrorAction SilentlyContinue | Out-Null
    Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue
    Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null
    powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c
    # no surprise reboots while the lab installs
    New-Item 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -Force | Out-Null
    Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' NoAutoRebootWithLoggedOnUsers 1 -Type DWord
    Mark 'network'
  }

  Status 'waiting for internet access'
  for ($i = 0; $i -lt 60; $i++) {
    if ((Test-NetConnection -ComputerName 'go.microsoft.com' -Port 443 -WarningAction SilentlyContinue).TcpTestSucceeded) { break }
    Start-Sleep 5
  }

  if (-not (Done 'activate')) {
    Status 'stage activate: activating the evaluation licence'
    # Non-fatal. 0xC004E028 only means an activation is already running in the background.
    try { cscript.exe //nologo "$env:windir\System32\slmgr.vbs" /ato | Write-Host } catch {}
    Mark 'activate'
  }

  # ---- 3. SQL Server 2022 Express with Full-Text Search ----------------------------
  if (-not (Done 'sql')) {
    # SQL Server 2022 Express with Advanced Services (includes Full-Text Search).
    # 1) package shipped on the unattend ISO, 2) direct download, 3) the SSEI bootstrapper.
    $pkg = Get-ChildItem "$Lab\media", "$Lab\dl\sql" -Recurse -Filter 'SQLEXPRADV*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pkg) {
      Status 'stage sql: downloading SQL Server 2022 Express Advanced'
      New-Item -ItemType Directory -Force -Path "$Lab\dl\sql" | Out-Null
      $url = if ($cfg.PSObject.Properties['sqlAdvUrl'] -and $cfg.sqlAdvUrl) { $cfg.sqlAdvUrl } else { 'https://download.microsoft.com/download/3/8/d/38de7036-2433-4207-8eae-06e247e17b25/SQLEXPRADV_x64_ENU.exe' }
      try {
        Start-BitsTransfer -Source $url -Destination "$Lab\dl\sql\SQLEXPRADV_x64_ENU.exe" -ErrorAction Stop
      } catch {
        Write-Warning "BITS download failed ($_), trying Invoke-WebRequest"
        try { Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile "$Lab\dl\sql\SQLEXPRADV_x64_ENU.exe" }
        catch {
          Write-Warning "direct download failed ($_), trying the SSEI bootstrapper"
          Remove-Item "$Lab\dl\sql\SQLEXPRADV_x64_ENU.exe" -Force -ErrorAction SilentlyContinue
          $ssei = Start-Process "$Lab\media\sql-ssei.exe" -ArgumentList '/ACTION=Download', "/MEDIAPATH=$Lab\dl\sql", '/MEDIATYPE=Advanced', '/QUIET', '/VERBOSE' -Wait -PassThru
          Write-Host "SSEI exit code $($ssei.ExitCode)"
          Get-ChildItem "$env:TEMP\SSEI*", "$env:TEMP\*SSEI*" -Recurse -Filter *.log -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "--- $($_.FullName)"; Get-Content $_.FullName -Tail 30 | Write-Host }
        }
      }
      $pkg = Get-ChildItem "$Lab\dl\sql" -Recurse -Filter 'SQLEXPRADV*.exe' -ErrorAction SilentlyContinue | Where-Object Length -gt 100MB | Select-Object -First 1
    }
    if (-not $pkg) { throw 'could not obtain SQL Server Express Advanced (SQLEXPRADV_x64_ENU.exe); see the warnings above' }
    if (-not (Test-Path "$Lab\dl\sql\extract\setup.exe")) { Run $pkg.FullName @('/q', "/x:$Lab\dl\sql\extract") | Out-Null }
    Status 'stage sql: installing SQL Server Express (SQLEngine, FullText)'
    $rc = Run "$Lab\dl\sql\extract\setup.exe" @('/Q', '/IACCEPTSQLSERVERLICENSETERMS', '/ACTION=Install',
      '/FEATURES=SQLEngine,FullText', '/INSTANCENAME=SQLEXPRESS', '/SQLSYSADMINACCOUNTS="BUILTIN\Administrators"',
      '/TCPENABLED=1', '/SQLSVCSTARTUPTYPE=Automatic', '/UPDATEENABLED=False', '/SUPPRESSPRIVACYSTATEMENTNOTICE') @(0, 3010)
    $cs = 'Server=localhost\SQLEXPRESS;Integrated Security=True;Database=master'
    $c = New-Object System.Data.SqlClient.SqlConnection $cs; $c.Open()
    $cmd = $c.CreateCommand()
    $cmd.CommandText = "EXEC sp_configure 'show advanced options',1; RECONFIGURE; EXEC sp_configure 'max server memory (MB)',$([int]$cfg.sqlMaxMemMb); RECONFIGURE;"
    $cmd.ExecuteNonQuery() | Out-Null; $c.Close()
    Mark 'sql'
    if ($rc -eq 3010) { Reboot 'after SQL Server install' }
  }

  # ---- 4. Azure DevOps Server binaries -------------------------------------------
  if (-not (Done 'ados-install')) {
    Status 'stage ados-install: installing Azure DevOps Server (takes a while)'
    $rc = Run "$Lab\media\ados.exe" @('/Quiet', '/NoRestart', "/Log", "$Lab\ados-install.log") @(0, 3010)
    Mark 'ados-install'
    Reboot 'after Azure DevOps Server install'
  }

  $tfscfg = Get-ChildItem 'C:\Program Files\Azure DevOps Server*\Tools\TfsConfig.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $tfscfg) { throw 'TfsConfig.exe not found under C:\Program Files\Azure DevOps Server*\Tools' }
  $tc = $tfscfg.FullName

  # ---- 5. Configure: new single-server (Basic) deployment --------------------------
  # SQL Express may come up as Manual start; Azure DevOps needs it running and automatic.
  foreach ($svc in 'MSSQL$SQLEXPRESS', 'MSSQLFDLauncher$SQLEXPRESS') {
    if (Get-Service $svc -ErrorAction SilentlyContinue) {
      Set-Service $svc -StartupType Automatic
      if ((Get-Service $svc).Status -ne 'Running') { Start-Service $svc }
    }
  }
  if (-not (Done 'ados-config')) {
    Status 'stage ados-config: configuring Azure DevOps Server (NewServerBasic)'
    $ini = "$Lab\ados.ini"
    & $tc unattend /create /type:NewServerBasic "/unattendfile:$ini" | Write-Host
    if (-not (Test-Path $ini)) { throw 'TfsConfig did not create the unattend file' }
    $lines = [System.Collections.Generic.List[string]](Get-Content $ini)
    function Set-Ini([string]$k, [string]$v, [bool]$add = $false) {
      $hit = $false
      for ($j = 0; $j -lt $lines.Count; $j++) { if ($lines[$j] -match "^\s*$([regex]::Escape($k))\s*=") { $lines[$j] = "$k=$v"; $hit = $true } }
      if (-not $hit -and $add) { $lines.Add("$k=$v") }
    }
    Set-Ini 'SqlInstance'       'localhost\SQLEXPRESS' $true
    Set-Ini 'InstallSqlExpress' 'False'
    Set-Ini 'UseExistingEmptyDatabase' 'False'
    Set-Ini 'ConfigureSearch'   'False'
    Set-Ini 'InstallSearchService' 'False'
    Set-Ini 'SendFeedback'      'False'
    Set-Ini 'PublicUrl'         "http://$($cfg.ip)/"
    Set-Ini 'CollectionName'    $cfg.collection
    $lines | Set-Content $ini
    Get-Content $ini | Write-Host
    & $tc unattend /configure "/unattendfile:$ini" /continue | Write-Host
    if ($LASTEXITCODE -ne 0) { throw "TfsConfig unattend /configure exited with $LASTEXITCODE (see C:\ProgramData\Microsoft\Azure DevOps\Server Configuration\Logs)" }
    & $tc settings "/publicUrl:http://$($cfg.ip)/" | Write-Host
    Mark 'ados-config'
  }

  # ---- 6. Optional cumulative patch -------------------------------------------------
  if ((Test-Path "$Lab\media\ados-patch.exe") -and -not (Done 'ados-patch')) {
    Status 'stage ados-patch: applying the Azure DevOps Server patch'
    try { Run "$Lab\media\ados-patch.exe" @('/Quiet') @(0, 3010) | Out-Null }
    catch { Write-Warning "patch failed (non-fatal): $_" ; 'patch failed' | Set-Content "$Lab\state\ados-patch.warn" }
    Mark 'ados-patch'
  }

  # ---- 7. Basic auth in IIS (used by the Linux agent: --auth alt, and by the REST bootstrap)
  if (-not (Done 'basic-auth')) {
    Status 'stage basic-auth: enabling IIS Basic authentication for the lab'
    Install-WindowsFeature Web-Basic-Auth | Out-Null
    Import-Module WebAdministration
    $site = (Get-Website | Where-Object { $_.Name -like 'Azure DevOps Server*' -or $_.Name -like 'Team Foundation Server*' } | Select-Object -First 1).Name
    if (-not $site) { $site = (Get-Website | Where-Object { $_.Name -ne 'Default Web Site' } | Select-Object -First 1).Name }
    if (-not $site) { throw 'Azure DevOps IIS site not found' }
    Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $site -Filter 'system.webServer/security/authentication/basicAuthentication' -Name enabled -Value $true
    Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $site -Filter 'system.webServer/security/authentication/basicAuthentication' -Name defaultLogonDomain -Value $env:COMPUTERNAME
    iisreset | Write-Host
    Mark 'basic-auth'
  }

  # ---- 8. Finish --------------------------------------------------------------------
  Set-ItemProperty $wl AutoAdminLogon '0'
  Remove-ItemProperty $wl DefaultPassword -ErrorAction SilentlyContinue
  Remove-ItemProperty $wl AutoLogonCount -ErrorAction SilentlyContinue
  Unregister-ScheduledTask -TaskName 'ado-lab-setup' -Confirm:$false -ErrorAction SilentlyContinue
  Remove-Item "$Lab\lab.json" -Force -ErrorAction SilentlyContinue   # holds the password
  Status 'DONE'
}
catch {
  Status "FAILED: $($_.Exception.Message)"
  Write-Host ($_ | Out-String)
}
finally {
  try { Stop-Transcript | Out-Null } catch {}
}
