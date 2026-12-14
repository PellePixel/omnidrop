// "Lås upp med telefonen": the Windows sign-in screen asks the paired phone,
// the owner confirms with the fingerprint. Protocol and storage:
// windows/runner/unlock_crypto.h; tile: unlock_provider.cpp; phone:
// android/.../Unlock.kt. The Windows password is kept only encrypted with a
// key K that lives on the phone, behind its fingerprint.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';

import 'core/kvm.dart';
import 'core/win_scripts.dart';

const kUnlockPort = 47823;

/// Phone side: keeps the keys and answers sign-in screens.
class PhoneUnlock {
  static const _ch = MethodChannel('omnidrop/unlock');
  static bool get supported => Platform.isAndroid;

  RawDatagramSocket? _sock;
  final _seen = <String>{};
  bool _asking = false;

  /// Listens for sign-in screens asking (while the app runs).
  Future<void> start() async {
    if (!supported || _sock != null) return;
    try {
      _sock = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        kUnlockPort,
        reuseAddress: true,
      );
    } on Object {
      return;
    }
    _sock!.listen((e) {
      if (e != RawSocketEvent.read) return;
      final dg = _sock?.receive();
      if (dg == null || dg.data.length > 4096) return;
      unawaited(_onRequest(dg));
    });
  }

  Future<void> _onRequest(Datagram dg) async {
    Map<String, dynamic> m;
    try {
      m = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
    } on Object {
      return;
    }
    final n = m['n'];
    if (m['t'] != 'unlock?' || n is! String) return;
    // It repeats the question every few seconds: answer it once.
    if (_asking || !_seen.add(n)) return;
    if (_seen.length > 100) _seen.remove(_seen.first);
    _asking = true;
    try {
      final answer = await _ch.invokeMethod<String>('answer', {
        'request': utf8.decode(dg.data),
      });
      if (answer != null) {
        for (var i = 0; i < 3; i++) {
          _sock?.send(utf8.encode(answer), dg.address, dg.port);
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      }
    } on Object {
      // not ours
    } finally {
      _asking = false;
    }
  }

  /// Setup from a computer: keep its key behind the owner's fingerprint.
  static Future<bool> store(String pc, String name, String k, String rk) async {
    try {
      return await _ch.invokeMethod<bool>('store', {
            'pc': pc,
            'name': name,
            'k': k,
            'rk': rk,
          }) ??
          false;
    } on Object {
      return false;
    }
  }
}

/// Windows side: sets the tile up (and removes it).
class WindowsUnlock {
  static const _input = MethodChannel('omnidrop/input');
  static bool get supported => Platform.isWindows;

  static File get _marker => File(
    '${Platform.environment['APPDATA']}\\se.omnidrop\\omnidrop\\unlock-phone.txt',
  );

  /// The phone it is set up with (its name), or null.
  static String? configuredWith() {
    try {
      return _marker.existsSync() ? _marker.readAsStringSync() : null;
    } on Object {
      return null;
    }
  }

  /// Checks [password] with Windows, gives the phone [phoneId] the key
  /// (its owner confirms there), then installs the tile (one administrator
  /// prompt). Returns null or why not.
  static Future<String?> setUp(
    KvmService kvm,
    String phoneId,
    String password,
  ) async {
    final user = Platform.environment['USERNAME'] ?? '';
    final domain = Platform.environment['USERDOMAIN'] ?? '';
    final err = await _input.invokeMethod<int>('checkPassword', {
      'user': user,
      'domain': domain,
      'password': password,
    });
    if (err != 0) {
      return err == 1326
          ? 'Fel lösenord (det du loggar in i Windows med, inte PIN-koden)'
          : 'Windows godtog inte lösenordet (fel $err)';
    }
    final rnd = Random.secure();
    List<int> bytes(int n) => List.generate(n, (_) => rnd.nextInt(256));
    final k = bytes(32), rk = bytes(32), iv = bytes(12);
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(password),
      secretKey: SecretKey(k),
      nonce: iv,
      aad: utf8.encode('omnidrop-pw'),
    );
    final blob = [...iv, ...box.cipherText, ...box.mac.bytes];
    final ok = await kvm.sendUnlockKey(
      phoneId,
      base64Encode(k),
      base64Encode(rk),
    );
    for (var i = 0; i < k.length; i++) {
      k[i] = 0;
    }
    if (!ok)
      return 'Telefonen sparade inte nyckeln (bekräftade du med fingret?)';
    final phoneAddr = kvm.peer(phoneId).link?.remoteAddress.address;
    final config = jsonEncode({
      'pc': kvm.myId,
      'name': kvm.myName,
      'user': user,
      'domain': domain,
      'rk': base64Encode(rk),
      'pw': base64Encode(blob),
      'phones': [?phoneAddr],
    });
    final dir = File(Platform.resolvedExecutable).parent.path;
    await _elevated(
      WinScripts.unlockInstall('$dir\\omnidrop_unlock.dll', config),
    );
    final name = kvm.pairs[phoneId]?.name ?? 'telefonen';
    try {
      _marker.writeAsStringSync(name);
    } on Object {
      // only for the settings text
    }
    return null;
  }

  static Future<void> remove() async {
    await _elevated(WinScripts.unlockUninstall);
    try {
      _marker.deleteSync();
    } on Object {
      // not there
    }
  }

  static Future<void> _elevated(String script) async {
    final enc = base64.encode([
      for (final u in script.codeUnits) ...[u & 0xFF, u >> 8],
    ]);
    try {
      await Process.run('powershell.exe', [
        '-NoProfile',
        '-Command',
        "Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden "
            "-ArgumentList '-NoProfile','-EncodedCommand','$enc'",
      ]);
    } on Object {
      // declined
    }
  }
}
