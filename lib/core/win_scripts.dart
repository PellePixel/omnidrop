/// PowerShell scripts OmniDrop runs on Windows. Pure Dart, so GitHub can
/// check their syntax on Windows before every release (tool/ps_scripts.dart).
class WinScripts {
  /// Own Wi-Fi (Wi-Fi Direct access point). Name and password come in as
  /// OD_SSID / OD_PASS. Prints OK or ERR <why>; runs until 'stop' on stdin.
  static const hotspot = r'''
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
try {
  $null = [Windows.Devices.WiFiDirect.WiFiDirectAdvertisementPublisher, Windows.Devices.WiFiDirect, ContentType = WindowsRuntime]
  $null = [Windows.Security.Credentials.PasswordCredential, Windows.Security.Credentials, ContentType = WindowsRuntime]
  $p = New-Object Windows.Devices.WiFiDirect.WiFiDirectAdvertisementPublisher
  $p.Advertisement.IsAutonomousGroupOwnerEnabled = $true
  $p.Advertisement.LegacySettings.IsEnabled = $true
  $p.Advertisement.LegacySettings.Ssid = $env:OD_SSID
  $c = New-Object Windows.Security.Credentials.PasswordCredential
  $c.Password = $env:OD_PASS
  $p.Advertisement.LegacySettings.Passphrase = $c
  $p.Start()
  for ($i = 0; $i -lt 50 -and "$($p.Status)" -ne 'Started' -and "$($p.Status)" -ne 'Aborted'; $i++) {
    Start-Sleep -Milliseconds 100
  }
  if ("$($p.Status)" -ne 'Started') {
    [Console]::Out.WriteLine("ERR $($p.Status)")
    exit 1
  }
  [Console]::Out.WriteLine('OK')
  # Wait for 'stop' (or the app going away), and notice if the network
  # dies by itself (Wi-Fi turned off, driver gave up).
  $read = [Console]::In.ReadLineAsync()
  while ($true) {
    if ($read.Wait(1000)) {
      $l = $read.Result
      if ($null -eq $l -or $l -eq 'stop') { break }
      $read = [Console]::In.ReadLineAsync()
    }
    if ("$($p.Status)" -ne 'Started') {
      [Console]::Out.WriteLine("ERR $($p.Status)")
      exit 1
    }
  }
  $p.Stop()
} catch {
  [Console]::Out.WriteLine('ERR ' + $_.Exception.Message)
  exit 1
}
''';

  /// Prints 'ok' if [exe] has an inbound allow rule named [rule] and no
  /// inbound block rule.
  static String firewallCheck(String exe, String rule) =>
      '''
\$exe = '${_q(exe)}'
\$allow = Get-NetFirewallRule -DisplayName '${_q(rule)}' -ErrorAction SilentlyContinue |
  Get-NetFirewallApplicationFilter | Where-Object { \$_.Program -eq \$exe }
\$block = Get-NetFirewallApplicationFilter -Program \$exe -ErrorAction SilentlyContinue |
  Get-NetFirewallRule | Where-Object { \$_.Action -eq 'Block' -and \$_.Enabled -eq 'True' -and \$_.Direction -eq 'Inbound' }
if (\$allow -and -not \$block) { 'ok' } else { 'no' }
''';

  /// Removes [exe]'s inbound block rules and (re)creates the allow rule.
  /// Needs admin.
  static String firewallFix(String exe, String rule) =>
      '''
\$exe = '${_q(exe)}'
Get-NetFirewallApplicationFilter -Program \$exe -ErrorAction SilentlyContinue |
  Get-NetFirewallRule | Where-Object { \$_.Action -eq 'Block' -and \$_.Direction -eq 'Inbound' } |
  Remove-NetFirewallRule
Get-NetFirewallRule -DisplayName '${_q(rule)}' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName '${_q(rule)}' -Direction Inbound -Action Allow -Program \$exe -Profile Any | Out-Null
''';

  /// Shares every internal disk as "OmniDrop X" (for [user] only, SMB
  /// encryption on) and lets in SMB from the home network and Tailscale
  /// (100.64.0.0/10) only, on every network profile (Tailscale counts as a
  /// public network). Needs admin.
  static String shareDisks(String user) =>
      '''
\$user = '${_q(user)}'
Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
  \$letter = \$_.DeviceID.Substring(0, 1)
  \$name = "OmniDrop \$letter"
  if (-not (Get-SmbShare -Name \$name -ErrorAction SilentlyContinue)) {
    New-SmbShare -Name \$name -Path (\$_.DeviceID + [IO.Path]::DirectorySeparatorChar) -FullAccess \$user -EncryptData \$true -FolderEnumerationMode AccessBased | Out-Null
  }
}
Get-NetFirewallRule -DisplayName 'OmniDrop diskdelning' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'OmniDrop diskdelning' -Direction Inbound -Protocol TCP -LocalPort 445 -RemoteAddress LocalSubnet,100.64.0.0/10 -Action Allow -Profile Any | Out-Null
''';

  /// Undoes [shareDisks]. Needs admin.
  static const unshareDisks = r'''
Get-SmbShare -Name 'OmniDrop *' -ErrorAction SilentlyContinue | Remove-SmbShare -Force
Get-NetFirewallRule -DisplayName 'OmniDrop diskdelning' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
''';

  /// Installs OmniDrop's elevated input helper ([helper], next to [client]
  /// = omnidrop.exe) for [user]: copied to an admin-only folder, allowed to
  /// serve [client] only, started at every sign-in with administrator
  /// rights, and now. Needs admin.
  static String inputHelperInstall(String helper, String client, String user) =>
      '''
\$dir = Join-Path \$env:ProgramData 'OmniDrop'
New-Item -ItemType Directory -Force -Path \$dir | Out-Null
icacls \$dir /inheritance:r /grant '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
Get-Process omnidrop_input -ErrorAction SilentlyContinue | Stop-Process -Force
Copy-Item -LiteralPath '${_q(helper)}' -Destination (Join-Path \$dir 'omnidrop_input.exe') -Force
[IO.File]::WriteAllText((Join-Path \$dir 'client.txt'), '${_q(client)}')
\$a = New-ScheduledTaskAction -Execute (Join-Path \$dir 'omnidrop_input.exe')
\$t = New-ScheduledTaskTrigger -AtLogOn -User '${_q(user)}'
\$p = New-ScheduledTaskPrincipal -UserId '${_q(user)}' -LogonType Interactive -RunLevel Highest
\$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'OmniDrop indata' -Action \$a -Trigger \$t -Principal \$p -Settings \$s -Force | Out-Null
Start-ScheduledTask -TaskName 'OmniDrop indata'
''';

  /// Removes the input helper. Needs admin.
  static const inputHelperUninstall = r'''
Unregister-ScheduledTask -TaskName 'OmniDrop indata' -Confirm:$false -ErrorAction SilentlyContinue
Get-Process omnidrop_input -ErrorAction SilentlyContinue | Stop-Process -Force
Remove-Item -LiteralPath (Join-Path $env:ProgramData 'OmniDrop') -Recurse -Force -ErrorAction SilentlyContinue
''';

  /// Inside single quotes in PowerShell, a quote is written twice.
  static String _q(String s) => s.replaceAll("'", "''");
}
