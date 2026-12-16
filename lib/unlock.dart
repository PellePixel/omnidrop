// "Lås upp med telefonen": the sign-in screen asks the paired phone,
// the owner confirms with the fingerprint. Protocol and storage:
// windows/runner/unlock_crypto.h; tile: unlock_provider.cpp; phone:
// android/.../Unlock.kt. The password is kept only encrypted with a
// key K that lives on the phone, behind its fingerprint.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';

import 'core/kvm.dart';
import 'core/win_scripts.dart';

/// Phone side: keeps the keys. The questions themselves are heard and shown
/// by android/.../UnlockService.kt, also when the app isn't open.
class PhoneUnlock {
  static const _ch = MethodChannel('omnidrop/unlock');
  static bool get supported => Platform.isAndroid;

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

/// Computer side: sets it up (and removes it). Windows: a tile on the
/// sign-in screen. Mac: macos/Runner/MacUnlock.swift.
class ComputerUnlock {
  static const _input = MethodChannel('omnidrop/input');
  static bool get supported => Platform.isWindows || Platform.isMacOS;

  static File get _marker => File(
    Platform.isMacOS
        ? '${Platform.environment['HOME']}/Library/Application Support/'
              'se.omnidrop.omnidrop/unlock-phone.txt'
        : '${Platform.environment['APPDATA']}\\se.omnidrop\\omnidrop\\unlock-phone.txt',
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
    if (Platform.isMacOS) {
      final ok = await _input.invokeMethod<bool>('unlockCheck', {
        'password': password,
      });
      if (ok != true) return 'Fel lösenord (det du loggar in på Macen med)';
    }
    final err = Platform.isMacOS
        ? 0
        : await _input.invokeMethod<int>('checkPassword', {
            'user': user,
            'domain': domain,
            'password': password,
          });
    if (err != 0) {
      return err == 1326
          ? 'Fel lösenord. Det är lösenordet till ditt Microsoft-konto (eller '
                'Windows-kontot om du inte har något), inte PIN-koden.'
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
    if (Platform.isMacOS) {
      final ok = await _input.invokeMethod<bool>('unlockConfigure', {
        'config': config,
      });
      if (ok != true) return 'Kunde inte spara';
    } else {
      final dir = File(Platform.resolvedExecutable).parent.path;
      await _elevated(
        WinScripts.unlockInstall('$dir\\omnidrop_unlock.dll', config),
      );
    }
    final name = kvm.pairs[phoneId]?.name ?? 'telefonen';
    try {
      _marker.writeAsStringSync(name);
    } on Object {
      // only for the settings text
    }
    return null;
  }

  static Future<void> remove() async {
    Platform.isMacOS
        ? await _input.invokeMethod<void>('unlockRemove')
        : await _elevated(WinScripts.unlockUninstall);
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
