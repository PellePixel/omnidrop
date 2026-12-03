import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'core/win_scripts.dart';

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
        if (call.method == 'networkChanged') onNetworkChanged?.call();
      });
    }
  }
  static final instance = OfflineNetwork._();

  static const _ch = MethodChannel('omnidrop/net');
  static const firewallRule = 'OmniDrop (all networks)';

  static bool get canHost => Platform.isAndroid || Platform.isWindows;

  /// Android moved the app to another network: sockets must be made anew.
  void Function()? onNetworkChanged;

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
        // The permission dialog can be lost (app restarted meanwhile):
        // never leave the switch spinning forever.
        final m = await _ch
            .invokeMapMethod<String, Object?>('startHotspot')
            .timeout(
              const Duration(seconds: 60),
              onTimeout: () => throw PlatformException(
                code: 'timeout',
                message: 'Svarade inte. Försök igen.',
              ),
            );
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

  Future<void> _startWindows() async {
    await _loadWindowsCredentials();
    final encoded = base64.encode([
      for (final u in WinScripts.hotspot.codeUnits) ...[u & 0xFF, u >> 8],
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
    // Writing to a process that already ended fails here: not an error.
    ps.stdin.done.catchError((Object _) {}).ignore();
    final first = Completer<String>();
    String? died;
    ps.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((
      l,
    ) {
      if (!first.isCompleted && (l == 'OK' || l.startsWith('ERR'))) {
        first.complete(l);
      } else if (l.startsWith('ERR')) {
        died = l.substring(3).trim();
      }
    });
    ps.stderr.drain<void>().ignore();
    unawaited(
      ps.exitCode.then((_) {
        if (!first.isCompleted) first.complete('ERR');
        if (_ps == ps && state == OfflineState.on) {
          _set(
            OfflineState.failed,
            err:
                'Nätverket stängdes av Windows (${died ?? 'okänt'}). Slå på wifi och försök igen.',
          );
        }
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
      _ps = null;
      _set(
        OfflineState.failed,
        err:
            'Windows kunde inte starta nätverket. Slå på wifi och kontrollera att '
            'wifi-kortet stöder Wi-Fi Direct. (${res.replaceFirst('ERR', '').trim()})',
      );
    }
  }

  /// Windows treats a new network (own network, direct cable) as public, and
  /// the firewall then blocks other devices. OmniDrop needs an allow rule for
  /// all networks for this very exe, and no block rule (Windows makes one
  /// when only "private" was ticked at the first question; block wins).
  static Future<bool> firewallOk() async {
    if (!Platform.isWindows) return true;
    final check = WinScripts.firewallCheck(
      Platform.resolvedExecutable,
      firewallRule,
    );
    try {
      final r = await Process.run('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        _encode(check),
      ]);
      return '${r.stdout}'.trim() == 'ok';
    } on Object {
      return true; // can't tell: don't nag
    }
  }

  static Future<bool>? _fixing;

  /// Fixes the firewall (one Windows admin prompt). Only from the button.
  static Future<bool> ensureFirewall() =>
      _fixing ??= _ensureFirewall().whenComplete(() => _fixing = null);

  static Future<bool> _ensureFirewall() async {
    if (await firewallOk()) return true;
    final fix = WinScripts.firewallFix(
      Platform.resolvedExecutable,
      firewallRule,
    );
    try {
      // Elevated: Windows asks once. The script travels encoded, so no
      // quoting of paths can break it.
      await Process.run('powershell.exe', [
        '-NoProfile',
        '-Command',
        "Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden "
            "-ArgumentList '-NoProfile','-EncodedCommand','${_encode(fix)}'",
      ]);
    } on Object {
      // declined
    }
    return firewallOk();
  }

  /// PowerShell's -EncodedCommand: UTF-16LE in base64.
  static String _encode(String script) => base64.encode([
    for (final u in script.codeUnits) ...[u & 0xFF, u >> 8],
  ]);
}
