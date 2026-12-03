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

  /// Inside single quotes in PowerShell, a quote is written twice.
  static String _q(String s) => s.replaceAll("'", "''");
}
