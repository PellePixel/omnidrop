import 'dart:typed_data';
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'core/kvm.dart';
import 'health.dart';

/// Talks to the native input controller (macOS: MainFlutterWindow.swift,
/// Windows: windows/runner/input_controller.cpp).
class ChannelInputBackend implements InputBackend {
  ChannelInputBackend() {
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'event' && call.arguments is Map) {
        _ev.add(Map<String, dynamic>.from(call.arguments as Map));
      }
    });
  }

  static const _ch = MethodChannel('omnidrop/input');
  final _ev = StreamController<Map<String, dynamic>>.broadcast();

  static bool get supported => Platform.isMacOS || Platform.isWindows;

  @override
  Stream<Map<String, dynamic>> get events => _ev.stream;

  Future<bool> hasPermission() async {
    try {
      return await _ch.invokeMethod<bool>('hasPermission') ?? false;
    } on Object {
      return false;
    }
  }

  Future<void> requestPermission() async {
    try {
      await _ch.invokeMethod<void>('requestPermission');
    } on Object {
      // ignore
    }
  }

  @override
  Future<bool> start() async {
    if (!supported) return false;
    try {
      return await _ch.invokeMethod<bool>('start') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<List<List<double>>> screens() async {
    final r = await _ch.invokeListMethod<Object?>('screens') ?? [];
    return [
      for (final s in r) [for (final v in s! as List) (v! as num).toDouble()],
    ];
  }

  @override
  Future<void> arm(List<List<double>> peerRects) =>
      _ch.invokeMethod('arm', {'rects': peerRects});

  @override
  Future<double> unitScale() async {
    try {
      return await _ch.invokeMethod<double>('unitScale') ?? 1;
    } on Object {
      return 1;
    }
  }

  @override
  Future<void> stopRemote(double x, double y) =>
      _ch.invokeMethod('stopRemote', {'x': x, 'y': y});

  @override
  Future<void> warpTo(double x, double y) =>
      _ch.invokeMethod('warpTo', {'x': x, 'y': y});

  // ---- Windows: bundled Virtual Display Driver ----

  Future<bool> vddInstalled() async {
    try {
      return await _ch.invokeMethod<bool>('vddInstalled') ?? false;
    } on Object {
      return false;
    }
  }

  /// Starts the elevated installer (UAC prompt). False if declined.
  /// [count]: monitors at once (one for a computer plus one per phone);
  /// [sizes]: extra resolutions, e.g. '1560x720' for a phone.
  Future<bool> vddInstall(
    int w,
    int h, {
    int count = 2,
    List<String> sizes = const [],
  }) async =>
      await _ch.invokeMethod<bool>('vddInstall', {
        'w': w,
        'h': h,
        'n': count,
        'sizes': sizes.join(' '),
      }) ??
      false;

  /// The installed driver has too few monitors or lacks one of [sizes].
  Future<bool> vddOutdated(int count, List<String> sizes) async {
    try {
      return await _ch.invokeMethod<bool>('vddOutdated', {
            'n': count,
            'sizes': sizes.join(' '),
          }) ??
          false;
    } on Object {
      return false;
    }
  }

  Future<bool> vddUninstall() async =>
      await _ch.invokeMethod<bool>('vddUninstall') ?? false;

  /// Waits for the elevated helper: 0 ok, 1 failed, 2 restart needed.
  Future<int> vddWait() async {
    while (true) {
      final r = await _ch.invokeMethod<int>('vddStatus');
      if (r != null) return r;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  @override
  Future<void> placeVirtual(List<List<double>> origins) async {
    try {
      await _ch.invokeMethod('placeVirtual', {'origins': origins});
    } on Object {
      // not supported on this platform
    }
  }

  @override
  Future<Map<String, dynamic>> debug() async {
    final r = await _ch.invokeMethod<Object?>('debug');
    return r is Map ? Map<String, dynamic>.from(r) : {};
  }

  @override
  Future<List<List<double>>> virtualScreens() async {
    final r = await _ch.invokeListMethod<Object?>('virtualScreens') ?? [];
    return [
      for (final s in r) [for (final v in s! as List) (v! as num).toDouble()],
    ];
  }

  @override
  Future<bool> setVirtual({
    required bool enable,
    List<List<double>> sizes = const [],
    String name = '',
    String? monitor,
    bool sharp = false,
  }) async =>
      await _ch.invokeMethod<bool>('setVirtual', {
        'enable': enable,
        'sizes': sizes,
        'name': name,
        'monitor': monitor,
        'sharp': sharp,
      }) ??
      false;

  @override
  Future<List<Map<String, dynamic>>> monitors() async {
    try {
      final r = await _ch.invokeListMethod<Object?>('monitors') ?? [];
      return [for (final m in r) Map<String, dynamic>.from(m! as Map)];
    } on MissingPluginException {
      return [];
    }
  }

  @override
  Future<String?> startCapture({
    int maxWidth = 1600,
    int fps = 20,
    String? ext,
  }) async {
    try {
      final r = await _ch.invokeMethod<String>('startCapture', {
        'maxWidth': maxWidth,
        'fps': fps,
        'ext': ?ext,
      });
      return _messages[r] ?? r;
    } on MissingPluginException {
      return 'Skärmdelning stöds inte på den här enheten';
    } on PlatformException catch (e) {
      return e.message;
    }
  }

  @override
  Future<void> stopCapture({String? ext}) async {
    try {
      await _ch.invokeMethod('stopCapture', {'ext': ?ext});
    } on Object {
      // not supported
    }
  }

  /// Windows reports short codes (its source files are kept ASCII).
  static const _messages = {
    'noext': 'Den extra skärmen finns inte längre',
    'badsize': 'Ogiltig skärmstorlek',
    'novdd':
        'PC:n behöver den virtuella skärmen: öppna OmniDrop på PC:n, '
        'musikonen → Virtuell skärm → Installera.',
    'inuse':
        'PC:ns virtuella skärm används redan för musdelningen. Stäng av '
        '"virtuell skärm" på PC:n först.',
    'nofree':
        'PC:ns virtuella skärmar används redan av andra enheter. Stäng en av '
        'dem först.',
  };

  @override
  Future<String?> extendStart(
    String id,
    int w,
    int h,
    double dpr,
    String name,
  ) async {
    try {
      final r = await _ch.invokeMethod<String>('extendStart', {
        'id': id,
        'w': w,
        'h': h,
        'dpr': dpr,
        'name': name,
      });
      return _messages[r] ?? r;
    } on MissingPluginException {
      return 'Utökad skärm stöds inte på den här datorn';
    } on PlatformException catch (e) {
      return e.message;
    }
  }

  @override
  Future<void> extendStop(String id) async {
    try {
      await _ch.invokeMethod('extendStop', {'id': id});
    } on Object {
      // not supported
    }
  }

  @override
  Future<bool> pointTo(
    double x,
    double y, {
    bool anywhere = false,
    bool window = false,
  }) async =>
      await _ch.invokeMethod<Object?>('pointTo', {
        'x': x,
        'y': y,
        'any': anywhere,
        'win': window,
      }) !=
      false;

  @override
  Future<void> pointBy(
    double dx,
    double dy, {
    String? ext,
    bool home = false,
  }) => _ch.invokeMethod('pointBy', {
    'dx': dx,
    'dy': dy,
    'ext': ext ?? '',
    'home': home,
  });

  @override
  Future<void> placeExtended(String id, double x, double y) async {
    try {
      await _ch.invokeMethod('placeExtended', {'id': id, 'x': x, 'y': y});
    } on Object {
      // not supported
    }
  }

  DateTime _scanErrorAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Seconds since the last mouse or keyboard input on this computer.
  Future<double> idleSeconds() async {
    try {
      return (await _ch.invokeMethod<num>('idleSeconds'))?.toDouble() ?? -1;
    } on Object {
      return -1; // unknown (older native part)
    }
  }

  @override
  Future<List<Map<String, dynamic>>> standInWindows() async {
    try {
      final r = await _ch.invokeListMethod<Object?>('standInWindows') ?? [];
      return [for (final m in r) Map<String, dynamic>.from(m! as Map)];
    } on Object catch (e, st) {
      // Asked four times a second: report a failure at most once a minute.
      final now = DateTime.now();
      if (now.difference(_scanErrorAt).inSeconds >= 60) {
        _scanErrorAt = now;
        Health.instance.error('standInWindows: $e', st);
      }
      return [];
    }
  }

  @override
  Future<List<String>> videoCodecs() async {
    try {
      return await _ch.invokeListMethod<String>('videoCodecs') ?? const [];
    } on Object {
      return const []; // an older app shell: pictures as JPEG
    }
  }

  @override
  Future<String?> startWindowCapture(
    int id, {
    int maxWidth = 4096,
    String? codec,
    double density = 2,
  }) async {
    try {
      return await _ch.invokeMethod<String>('startWindowCapture', {
        'id': id,
        'maxWidth': maxWidth,
        'codec': ?codec,
        'density': density,
      });
    } on PlatformException catch (e) {
      return e.message;
    } on Object catch (e) {
      return '$e';
    }
  }

  @override
  Future<void> bringBackWindow(int id) async {
    try {
      await _ch.invokeMethod('bringBackWindow', {'id': id});
    } on Object catch (e, st) {
      Health.instance.error('bringBackWindow: $e', st);
    }
  }

  @override
  Future<String?> moveWindow(
    int id,
    double x,
    double y, {
    double? w,
    double? h,
  }) async {
    try {
      return await _ch.invokeMethod<String>('moveWindow', {
        'id': id,
        'x': x,
        'y': y,
        'w': ?w,
        'h': ?h,
      });
    } on Object catch (e, st) {
      Health.instance.error('moveWindow: $e', st);
      return '$e';
    }
  }

  @override
  Future<void> focusWindow(int id) async {
    try {
      await _ch.invokeMethod('focusWindow', {'id': id});
    } on Object {
      // older app shell: keys go to the front window as before
    }
  }

  @override
  Future<void> stopWindowCapture(int id) async {
    try {
      await _ch.invokeMethod('stopWindowCapture', {'id': id});
    } on Object catch (e, st) {
      Health.instance.error('stopWindowCapture: $e', st);
    }
  }

  @override
  Future<void> proxyShow(String key, List<double> rect, String title) async {
    try {
      await _ch.invokeMethod('proxyShow', {
        'key': key,
        'rect': rect,
        'title': title,
      });
    } on Object catch (e, st) {
      Health.instance.error('proxyShow: $e', st);
    }
  }

  @override
  Future<void> proxyFrame(
    String key,
    Uint8List jpeg, {
    List<int>? patch,
    List<int>? size,
    String? codec,
  }) async {
    try {
      await _ch.invokeMethod('proxyFrame', {
        'key': key,
        'data': jpeg,
        'patch': ?patch,
        'size': ?size,
        'codec': ?codec,
      });
    } on Object catch (e, st) {
      Health.instance.error('proxyFrame: $e', st);
    }
  }

  @override
  Future<bool> lockScreen() async {
    try {
      return await _ch.invokeMethod<bool>('lockScreen') ?? false;
    } on Object {
      return false; // older app shell
    }
  }

  @override
  Future<void> captureControl(
    String key, {
    bool keyFrame = false,
    double? quality,
    bool ack = false,
  }) async {
    try {
      await _ch.invokeMethod('captureControl', {
        'key': key,
        'keyFrame': keyFrame,
        'quality': ?quality,
        if (ack) 'ack': true,
      });
    } on Object catch (e, st) {
      Health.instance.error('captureControl: $e', st);
    }
  }

  @override
  Future<void> proxyAct(String key, String act) async {
    try {
      await _ch.invokeMethod('proxyAct', {'key': key, 'act': act});
    } on Object {
      // older app shell
    }
  }

  @override
  Future<String> windowState(int id) async {
    try {
      return await _ch.invokeMethod<String>('windowState', {'id': id}) ?? 'ok';
    } on Object {
      return 'ok';
    }
  }

  @override
  Future<void> windowAct(int id, String act) async {
    try {
      await _ch.invokeMethod('windowAct', {'id': id, 'act': act});
    } on Object {
      // older app shell
    }
  }

  @override
  Future<String?> windowButton(int id) async {
    try {
      return await _ch.invokeMethod<String>('windowButton', {'id': id});
    } on Object {
      return null; // an ordinary click
    }
  }

  @override
  Future<void> proxyClose(String key) async {
    try {
      await _ch.invokeMethod('proxyClose', {'key': key});
    } on Object catch (e, st) {
      Health.instance.error('proxyClose: $e', st);
    }
  }

  @override
  Future<void> move(double dx, double dy) =>
      _ch.invokeMethod('move', {'dx': dx, 'dy': dy});

  @override
  Future<void> button(int b, bool down) =>
      _ch.invokeMethod('button', {'b': b, 'd': down});

  @override
  Future<void> wheel(double dx, double dy) =>
      _ch.invokeMethod('wheel', {'dx': dx, 'dy': dy});

  @override
  Future<void> typeText(String text) async {
    try {
      await _ch.invokeMethod('typeText', {'text': text});
    } on Object catch (e, st) {
      Health.instance.error('typeText: $e', st);
    }
  }

  @override
  Future<void> key(int code, bool down) =>
      _ch.invokeMethod('key', {'code': code, 'd': down});
}

/// For devices that can't share mouse/keyboard (phones, Linux for now):
/// they can still pair, watch and control other computers' screens.
class NullInputBackend implements InputBackend {
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
  @override
  Future<bool> start() async => false;
  @override
  Future<List<List<double>>> screens() async => [];
  @override
  Future<double> unitScale() async => 1;
  @override
  Future<void> arm(List<List<double>> peerRects) async {}
  @override
  Future<void> stopRemote(double x, double y) async {}
  @override
  Future<void> warpTo(double x, double y) async {}
  @override
  Future<List<List<double>>> virtualScreens() async => [];
  @override
  Future<bool> setVirtual({
    required bool enable,
    List<List<double>> sizes = const [],
    String name = '',
    String? monitor,
    bool sharp = false,
  }) async => false;
  @override
  Future<List<Map<String, dynamic>>> monitors() async => [];
  @override
  Future<void> placeVirtual(List<List<double>> origins) async {}
  @override
  Future<Map<String, dynamic>> debug() async => {};
  @override
  Future<String?> startCapture({
    int maxWidth = 1600,
    int fps = 20,
    String? ext,
  }) async => 'Skärmdelning stöds inte på den här enheten';
  @override
  Future<void> stopCapture({String? ext}) async {}
  @override
  Future<String?> extendStart(
    String id,
    int w,
    int h,
    double dpr,
    String name,
  ) async => 'Bara Mac- och Windows-datorer kan ge en utökad skärm';
  @override
  Future<void> extendStop(String id) async {}
  @override
  Future<bool> pointTo(
    double x,
    double y, {
    bool anywhere = false,
    bool window = false,
  }) async => true;
  @override
  Future<void> pointBy(
    double dx,
    double dy, {
    String? ext,
    bool home = false,
  }) async {}
  @override
  Future<void> placeExtended(String id, double x, double y) async {}
  @override
  Future<List<Map<String, dynamic>>> standInWindows() async => [];
  @override
  Future<String?> startWindowCapture(
    int id, {
    int maxWidth = 2560,
    String? codec,
    double density = 2,
  }) async => 'stöds inte';
  @override
  Future<List<String>> videoCodecs() async => const [];
  @override
  Future<void> stopWindowCapture(int id) async {}
  @override
  Future<void> focusWindow(int id) async {}
  @override
  Future<String?> moveWindow(
    int id,
    double x,
    double y, {
    double? w,
    double? h,
  }) async => null;
  @override
  Future<void> bringBackWindow(int id) async {}
  @override
  Future<void> proxyShow(String key, List<double> rect, String title) async {}
  @override
  Future<void> proxyFrame(
    String key,
    Uint8List jpeg, {
    List<int>? patch,
    List<int>? size,
    String? codec,
  }) async {}
  @override
  Future<void> captureControl(
    String key, {
    bool keyFrame = false,
    double? quality,
    bool ack = false,
  }) async {}
  @override
  Future<void> proxyClose(String key) async {}
  @override
  Future<bool> lockScreen() async => false;
  @override
  Future<void> proxyAct(String key, String act) async {}
  @override
  Future<String> windowState(int id) async => 'ok';
  @override
  Future<void> windowAct(int id, String act) async {}
  @override
  Future<String?> windowButton(int id) async => null;
  @override
  Future<void> move(double dx, double dy) async {}
  @override
  Future<void> button(int b, bool down) async {}
  @override
  Future<void> wheel(double dx, double dy) async {}
  @override
  Future<void> key(int code, bool down) async {}
  @override
  Future<void> typeText(String text) async {}
}
