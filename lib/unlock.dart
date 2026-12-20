// "Lås upp med telefonen": the sign-in screen asks the paired phone,
// the owner confirms with the fingerprint. Protocol and storage:
// windows/runner/unlock_crypto.h; tile: unlock_provider.cpp; phone:
// android/.../Unlock.kt. The password is kept only encrypted with a
// key K that lives on the phone, behind its fingerprint.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'core/kvm.dart';
import 'core/win_scripts.dart';

/// Phone side: keeps the keys. The questions themselves are heard and shown
/// by android/.../UnlockService.kt, also when the app isn't open.
class PhoneUnlock {
  static const _ch = MethodChannel('omnidrop/unlock');
  static bool get supported => Platform.isAndroid || Platform.isIOS;

  /// iPhone: the sign-in screen's questions are heard here (Android has a
  /// service for it, ios/Runner/AppDelegate.swift answers with Face ID). iOS
  /// stops apps in the background: only while OmniDrop is open.
  static Future<void> listenOnIphone({
    required List<InternetAddress> Function(String pc) addressesOf,
    required Future<List<String>> Function() lockAll,
  }) async {
    if (!Platform.isIOS || _listening) return;
    _listening = true;
    _addressesOf = addressesOf;
    _lockAll = lockAll;
    AppLifecycleListener(
      onResume: () async {
        await _bind();
        unawaited(_lockIfAsked());
        await _wakeIfAsked();
      },
    );
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'wakeRequested') {
        unawaited(_lockIfAsked());
        await _wakeIfAsked();
      }
    });
    await _bind();
    unawaited(_lockIfAsked());
    await _wakeIfAsked();
  }

  static List<InternetAddress> Function(String pc)? _addressesOf;
  static Future<List<String>> Function()? _lockAll;
  static bool _locking = false;

  /// "Lås dator": locks the linked computers. Just opened, the links may
  /// need a moment to come up.
  static Future<void> _lockIfAsked() async {
    if (_locking) return;
    final bool asked;
    try {
      asked = await _ch.invokeMethod<bool>('takeLock') ?? false;
    } on Object {
      return;
    }
    if (!asked) return;
    _locking = true;
    try {
      for (var i = 0; i < 20; i++) {
        final done = await _lockAll?.call() ?? const [];
        if (done.isNotEmpty) return;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } finally {
      _locking = false;
    }
  }
  static bool _waking = false;

  /// "Lås upp dator" (the iPhone's Action button, Back Tap, Shortcuts):
  /// tells each computer set up here to ask now. Its question then comes
  /// to [_bind]'s socket and Face ID decides.
  static Future<void> _wakeIfAsked() async {
    if (_waking) return;
    final bool asked;
    try {
      asked = await _ch.invokeMethod<bool>('takeWake') ?? false;
    } on Object {
      return;
    }
    if (!asked) return;
    _waking = true;
    // Started by a gesture or link: go away again once Face ID is done, or
    // after a while if no computer asks.
    _leaveAfter = true;
    _leaveLater(const Duration(seconds: 25));
    try {
      final pcs = [
        for (final e in await _ch.invokeListMethod<Map>('list') ?? <Map>[])
          '${e['pc']}',
      ];
      final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final sent = <String>{};
      // For a while: the link to a computer may come up only now.
      for (var round = 0; round < 12; round++) {
        for (final pc in pcs) {
          final to = _addressesOf?.call(pc) ?? const [];
          if (to.isEmpty) continue;
          final msg = await _ch.invokeMethod<String>('wake', {'pc': pc});
          if (msg == null) continue;
          for (final a in to) {
            s.send(utf8.encode(msg), a, 47824);
            sent.add(pc);
          }
        }
        // Answered (or on the way): stop knocking.
        if (sent.length == pcs.length && round >= 2) break;
        await Future<void>.delayed(const Duration(milliseconds: 700));
      }
      s.close();
    } on Object {
      // nothing more to do
    } finally {
      _waking = false;
    }
  }

  static bool _listening = false;
  static RawDatagramSocket? _sock;
  static bool _leaveAfter = false;
  static Timer? _leaveTimer;

  /// Back out of the app (to the Home Screen: iOS has no way back to the
  /// app before) once nothing is asking any more.
  static void _leaveLater(Duration after) {
    if (!_leaveAfter) return;
    _leaveTimer?.cancel();
    _leaveTimer = Timer(after, () {
      if (_asking.isNotEmpty || !_leaveAfter) return;
      _leaveAfter = false;
      unawaited(_ch.invokeMethod<void>('leave').catchError((_) {}));
    });
  }

  /// Answers by request (the computer asks again every few seconds, and
  /// must not get a new Face ID prompt for each).
  static final _answers = <String, String>{};
  static final _asking = <String>{};

  static Future<void> _bind() async {
    _sock?.close();
    _sock = null;
    try {
      final s = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        47823,
        reuseAddress: true,
      );
      _sock = s;
      s.listen(
        (ev) {
          if (ev != RawSocketEvent.read) return;
          final dg = s.receive();
          if (dg != null) unawaited(_onRequest(s, dg));
        },
        onError: (_) {},
        onDone: () {
          if (identical(_sock, s)) _sock = null;
        },
      );
    } on Object {
      // the port is taken: the next time the app is opened
    }
  }

  static Future<void> _onRequest(RawDatagramSocket s, Datagram dg) async {
    final String text;
    final Object? m;
    try {
      text = utf8.decode(dg.data);
      m = jsonDecode(text);
    } on Object {
      return;
    }
    if (m is! Map || m['t'] != 'unlock?' || m['n'] is! String) return;
    final n = m['n'] as String;
    final known = _answers[n];
    if (known != null) {
      s.send(utf8.encode(known), dg.address, dg.port);
      return;
    }
    if (!_asking.add(n)) return;
    _leaveTimer?.cancel();
    try {
      final reply = await _ch.invokeMethod<String>('answer', {'request': text});
      if (reply == null) return;
      if (_answers.length > 20) _answers.clear();
      _answers[n] = reply;
      (_sock ?? s).send(utf8.encode(reply), dg.address, dg.port);
    } on Object {
      // not answered: the computer gives up by itself
    } finally {
      _asking.remove(n);
      // A moment for another computer's question (one Face ID each).
      _leaveLater(const Duration(milliseconds: 1500));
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

  /// The sign-in screen asks the phone at the address it had at setup.
  /// Phones get new addresses, and a sleeping phone doesn't hear what is
  /// sent to everyone: the address is kept current while they are linked.
  static void keepPhonesCurrent(KvmService kvm) {
    if (!supported) return;
    var last = '';
    Future<void> look() async {
      if (configuredWith() == null) return;
      final now = <String>[
        for (final id in kvm.pairs.keys)
          if (kvm.pairs[id]?.os == 'android' || kvm.pairs[id]?.os == 'ios')
            ?kvm.peer(id).link?.remoteAddress.address,
      ]..sort();
      if (now.isEmpty || now.join(',') == last) return;
      try {
        if (Platform.isMacOS) {
          await _input.invokeMethod<void>('unlockPhones', {'phones': now});
        } else {
          final f = File(
            '${Platform.environment['ProgramData'] ?? r'C:\ProgramData'}'
            r'\OmniDrop\unlock-phones.json',
          );
          if (!f.existsSync()) return; // set up by an older version
          await f.writeAsString(jsonEncode({'phones': now}));
        }
        last = now.join(',');
      } on Object {
        // again next time
      }
    }

    Timer.periodic(const Duration(seconds: 20), (_) => look());
    unawaited(look());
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
