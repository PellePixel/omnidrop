import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

enum OfflineState { off, starting, on, failed }

/// An own Wi-Fi network made by this device, so devices can send directly
/// to each other with no router and no internet.
///
/// - Android: a local-only hotspot (Android picks name and password).
/// - Windows: a Wi-Fi Direct access point that any device can join
///   (Windows.Devices.WiFiDirect via PowerShell, kept alive by that process).
/// - macOS, Linux, iOS: can't create one from an app; they join one instead.
class OfflineNetwork extends ChangeNotifier {
  OfflineNetwork._() {
    if (Platform.isAndroid) {
      _ch.setMethodCallHandler((call) async {
        if (call.method == 'hotspotStopped') _set(OfflineState.off);
      });
    }
  }
  static final instance = OfflineNetwork._();

  static const _ch = MethodChannel('omnidrop/net');
  static const firewallRule = 'OmniDrop (all networks)';

  static bool get canHost => Platform.isAndroid || Platform.isWindows;

  OfflineState state = OfflineState.off;
  String? ssid;
  String? password;
  String? error;

  /// Android: WPA3-only networks can't be joined by older PCs.
  bool wpa3Only = false;

  Process? _ps;

  void _set(OfflineState s, {String? err}) {
    state = s;
    error = err;
    if (s == OfflineState.off) _ps = null;
    notifyListeners();
  }

  /// Text for a Wi-Fi QR code: phone cameras join the network directly.
  String? get qr {
    if (ssid == null || password == null) return null;
    String esc(String v) =>
        v.replaceAllMapped(RegExp(r'([\\;,:"])'), (m) => '\\${m[1]}');
    return 'WIFI:T:${wpa3Only ? 'SAE' : 'WPA'};S:${esc(ssid!)};P:${esc(password!)};;';
  }

  Future<void> start() async {
    if (state == OfflineState.on || state == OfflineState.starting) return;
    _set(OfflineState.starting);
    try {
      if (Platform.isAndroid) {
        final m = await _ch.invokeMapMethod<String, Object?>('startHotspot');
        ssid = (m?['ssid'] as String?)?.replaceAll('"', '');
        password = m?['password'] as String?;
        wpa3Only = m?['wpa3Only'] == true;
        _set(OfflineState.on);
      } else if (Platform.isWindows) {
        await _startWindows();
      } else {
        _set(OfflineState.failed, err: 'Stöds inte på den här enheten.');
      }
    } on PlatformException catch (e) {
      _set(OfflineState.failed, err: e.message ?? e.code);
    } on Object catch (e) {
      _set(OfflineState.failed, err: '$e');
    }
  }

  Future<void> stop() async {
    if (Platform.isAndroid) {
      try {
        await _ch.invokeMethod<void>('stopHotspot');
      } on Object {
        // already gone
      }
    }
    final ps = _ps;
    if (ps != null) {
      try {
        ps.stdin.writeln('stop');
        await ps.stdin.flush();
      } on Object {
        // exited
      }
      unawaited(
        ps.exitCode.timeout(
          const Duration(seconds: 3),
          onTimeout: () {
            ps.kill();
            return -1;
          },
        ),
      );
    }
    _set(OfflineState.off);
  }

  // ------------------------------------------------------------- Windows

  /// Name and password are kept so computers that joined once reconnect.
  Future<void> _loadWindowsCredentials() async {
    final dir = await getApplicationSupportDirectory();
    final f = File('${dir.path}/own-network.json');
    try {
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      ssid = m['ssid'] as String;
      password = m['password'] as String;
      return;
    } on Object {
      // first time
    }
    final rnd = Random.secure();
    const letters = 'abcdefghjkmnpqrstuvwxyz23456789';
    String pick(int n) =>
        List.generate(n, (_) => letters[rnd.nextInt(letters.length)]).join();
    ssid = 'OmniDrop-${pick(4).toUpperCase()}';
    password = pick(12);
    await f.writeAsString(jsonEncode({'ssid': ssid, 'password': password}));
  }

  static const _psScript = r'''
$ErrorActionPreference = 'Stop'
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
  while ($true) {
    $l = [Console]::In.ReadLine()
    if ($null -eq $l -or $l -eq 'stop') { break }
  }
  $p.Stop()
} catch {
  [Console]::Out.WriteLine('ERR ' + $_.Exception.Message)
  exit 1
}
''';

  Future<void> _startWindows() async {
    await _loadWindowsCredentials();
    unawaited(ensureFirewall());
    final encoded = base64.encode([
      for (final u in _psScript.codeUnits) ...[u & 0xFF, u >> 8],
    ]);
    final ps = await Process.start(
      'powershell.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        encoded,
      ],
      environment: {'OD_SSID': ssid!, 'OD_PASS': password!},
    );
    _ps = ps;
    final first = Completer<String>();
    ps.stdout
        .transform(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .listen((l) {
          if (!first.isCompleted && (l == 'OK' || l.startsWith('ERR'))) {
            first.complete(l);
          }
        });
    ps.stderr.drain<void>().ignore();
    unawaited(
      ps.exitCode.then((_) {
        if (!first.isCompleted) first.complete('ERR');
        if (_ps == ps && state == OfflineState.on) _set(OfflineState.off);
      }),
    );
    final res = await first.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () => 'ERR',
    );
    if (res == 'OK') {
      _set(OfflineState.on);
    } else {
      ps.kill();
      _set(
        OfflineState.failed,
        err:
            'Windows kunde inte starta nätverket. Slå på wifi och kontrollera att '
            'wifi-kortet stöder Wi-Fi Direct. (${res.replaceFirst('ERR', '').trim()})',
      );
    }
  }

  /// Windows treats a new network (own network, direct cable) as public, and
  /// the firewall then blocks other devices. Adds a rule for OmniDrop on all
  /// networks; Windows asks for admin approval once.
  static Future<bool> firewallOk() async {
    if (!Platform.isWindows) return true;
    try {
      final r = await Process.run('netsh', [
        'advfirewall',
        'firewall',
        'show',
        'rule',
        'name=$firewallRule',
      ]);
      return r.exitCode == 0;
    } on Object {
      return true;
    }
  }

  static Future<bool> ensureFirewall() async {
    if (await firewallOk()) return true;
    final exe = Platform.resolvedExecutable.replaceAll("'", "''");
    final args =
        'advfirewall firewall add rule name="$firewallRule" dir=in action=allow '
        'program="$exe" enable=yes profile=any';
    try {
      await Process.run('powershell.exe', [
        '-NoProfile',
        '-Command',
        "Start-Process netsh -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList '$args'",
      ]);
    } on Object {
      // declined
    }
    return firewallOk();
  }
}
