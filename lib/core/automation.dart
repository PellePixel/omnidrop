// Lets programs on this computer (e.g. Claude Code through tool/omnidrop_mcp)
// see and use a paired computer's screen: screenshots, pointer, clicks,
// keys and text, over OmniDrop's encrypted link. Off until the user turns
// it on. Only this computer can reach it (127.0.0.1), and only with the
// secret in automation.json, which only this user account can read.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'keymap.dart';
import 'kvm.dart';

class Automation {
  Automation(this.kvm, this.file);

  final KvmService kvm;

  /// {port, token}: where programs find it.
  final File file;
  HttpServer? _server;
  String _token = '';

  bool get running => _server != null;

  Future<void> start() async {
    if (_server != null) return;
    final rnd = Random.secure();
    _token = base64Url.encode(List.generate(32, (_) => rnd.nextInt(256)));
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = s;
    await file.writeAsString(jsonEncode({'port': s.port, 'token': _token}));
    // Phones keep each app's files to itself, and start no programs.
    if (!Platform.isWindows && !Platform.isIOS && !Platform.isAndroid) {
      try {
        await Process.run('chmod', ['600', file.path]);
      } on Object {
        // best effort
      }
    }
    s.listen((r) => unawaited(_handle(r)));
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    try {
      await file.delete();
    } on Object {
      // gone already
    }
  }

  Future<void> _handle(HttpRequest r) async {
    Object? out;
    var code = 200;
    try {
      if (r.headers.value('authorization') != 'Bearer $_token') {
        code = 401;
        out = {'error': 'unauthorized'};
      } else {
        final body = r.method == 'POST'
            ? jsonDecode(await utf8.decodeStream(r)) as Map<String, dynamic>
            : <String, dynamic>{};
        out = await _do(r.uri.path, body);
      }
    } on _Bad catch (e) {
      code = 400;
      out = {'error': e.why};
    } on Object catch (e) {
      code = 500;
      out = {'error': '$e'};
    }
    r.response
      ..statusCode = code
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(out));
    await r.response.close();
  }

  /// That computer takes input from us only while we watch its screen:
  /// start watching if needed (and stop a while after the last step).
  Future<String> _use(Map<String, dynamic> b) async {
    final id = _device(b);
    if (!kvm.peer(id).watched) {
      _ours.add(id);
      await kvm.watch(id, true, hd: true);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    _stopLater(id);
    return id;
  }

  Future<Object?> _do(String path, Map<String, dynamic> b) async {
    if (path != '/devices' && path != '/screenshot') {
      await _use(b);
    }
    switch (path) {
      case '/devices':
        return [
          for (final id in kvm.enabledIds)
            {
              'id': id,
              'name': kvm.pairs[id]?.name,
              'os': kvm.pairs[id]?.os,
              'connected': kvm.peer(id).connected,
              'screens': kvm.peer(id).screens,
            },
        ];
      case '/screenshot':
        return _screenshot(_device(b));
      case '/move':
        final id = _device(b);
        final (x, y) = _point(id, b);
        await kvm.viewPointer(id, x, y);
        return {'ok': true};
      case '/click':
        final id = _device(b);
        final (x, y) = _point(id, b);
        final button = switch (b['button']) {
          'right' => 1,
          'middle' => 2,
          _ => 0,
        };
        final times = (b['count'] as num?)?.toInt().clamp(1, 3) ?? 1;
        await kvm.viewPointer(id, x, y);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        for (var i = 0; i < times; i++) {
          await kvm.viewButton(id, button, true);
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await kvm.viewButton(id, button, false);
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
        return {'ok': true};
      case '/drag':
        final id = _device(b);
        final (x1, y1) = _point(id, b);
        final (x2, y2) = _point(id, {...b, 'x': b['toX'], 'y': b['toY']});
        await kvm.viewPointer(id, x1, y1);
        await kvm.viewButton(id, 0, true);
        for (var i = 1; i <= 10; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await kvm.viewPointer(
            id,
            x1 + (x2 - x1) * i / 10,
            y1 + (y2 - y1) * i / 10,
          );
        }
        await kvm.viewButton(id, 0, false);
        return {'ok': true};
      case '/scroll':
        final id = _device(b);
        if (b['x'] != null) {
          final (x, y) = _point(id, b);
          await kvm.viewPointer(id, x, y);
        }
        await kvm.viewWheel(
          id,
          ((b['dx'] as num?) ?? 0).toDouble(),
          ((b['dy'] as num?) ?? 0).toDouble(),
        );
        return {'ok': true};
      case '/type':
        final id = _device(b);
        final text = b['text'] as String? ?? '';
        if (text.isEmpty) throw _Bad('text saknas');
        await kvm.viewType(id, text);
        return {'ok': true};
      case '/key':
        final id = _device(b);
        final combo = b['keys'] as String? ?? '';
        final hids = [for (final k in combo.split('+')) _hid(k.trim())];
        for (final h in hids) {
          await kvm.viewKeyRaw(id, h, true);
        }
        for (final h in hids.reversed) {
          await kvm.viewKeyRaw(id, h, false);
        }
        return {'ok': true};
    }
    throw _Bad('okänt: $path');
  }

  /// The paired, connected computer named or id'd in [b]['device'] (or the
  /// only one).
  String _device(Map<String, dynamic> b) {
    final want = (b['device'] as String? ?? '').trim().toLowerCase();
    final on = [
      for (final id in kvm.enabledIds)
        if (kvm.peer(id).connected) id,
    ];
    for (final id in on) {
      if (id == want || (kvm.pairs[id]?.name ?? '').toLowerCase() == want) {
        return id;
      }
    }
    if (want.isEmpty && on.length == 1) return on.first;
    throw _Bad(
      'ingen ansluten enhet "${b['device'] ?? ''}" '
      '(anslutna: ${on.map((i) => kvm.pairs[i]?.name).join(', ')})',
    );
  }

  /// Last screenshot per device: its pixel size and the desktop area it
  /// showed, to turn screenshot pixels into desktop points.
  final _shots = <String, (int, int, List<double>)>{};

  (double, double) _point(String id, Map<String, dynamic> b) {
    final x = (b['x'] as num?)?.toDouble(), y = (b['y'] as num?)?.toDouble();
    if (x == null || y == null) throw _Bad('x och y saknas');
    final s = _shots[id];
    if (s == null) throw _Bad('ta en skärmbild först (koordinater i den)');
    final (w, h, r) = s;
    return (r[0] + x * r[2] / w, r[1] + y * r[3] / h);
  }

  Future<Map<String, dynamic>> _screenshot(String id) async {
    final p = kvm.peer(id);
    final wasWatched = p.watched;
    if (!wasWatched) {
      _ours.add(id);
      await kvm.watch(id, true, hd: true);
    }
    try {
      // A whole picture (not just the part that changed).
      final next = kvm.frames
          .where((e) => e.$1 == id && e.$2.whole)
          .first
          .timeout(const Duration(seconds: 8));
      await kvm.askWholePicture(id);
      final (_, f) = await next;
      final (w, h) = _jpegSize(f.jpeg) ?? (0, 0);
      if (w == 0) throw StateError('okänd bild');
      _shots[id] = (w, h, f.rect);
      return {
        'jpeg': base64Encode(f.jpeg),
        'width': w,
        'height': h,
        'desktop': f.rect,
      };
    } finally {
      // Keep watching a little while: the next steps come right after.
      _stopLater(id);
    }
  }

  final _stopTimers = <String, Timer>{};

  /// Stops watching 30 s after the last step (unless the user watches it
  /// too: then it was on before and stays on).
  final _ours = <String>{};

  void _stopLater(String id) {
    if (!_ours.contains(id)) return;
    _stopTimers[id]?.cancel();
    _stopTimers[id] = Timer(const Duration(seconds: 30), () {
      _stopTimers.remove(id);
      if (!_ours.remove(id)) return;
      unawaited(kvm.watch(id, false));
    });
  }

  static int _hid(String name) {
    final k = name.toLowerCase();
    const named = {
      'ctrl': hidLCtrl,
      'control': hidLCtrl,
      'shift': hidLShift,
      'alt': hidLAlt,
      'option': hidLAlt,
      'win': hidLGui,
      'cmd': hidLGui,
      'command': hidLGui,
      'super': hidLGui,
      'meta': hidLGui,
      'enter': 0x28,
      'return': 0x28,
      'esc': 0x29,
      'escape': 0x29,
      'backspace': 0x2A,
      'tab': 0x2B,
      'space': 0x2C,
      'delete': 0x4C,
      'del': 0x4C,
      'insert': 0x49,
      'home': 0x4A,
      'end': 0x4D,
      'pageup': 0x4B,
      'pagedown': 0x4E,
      'right': 0x4F,
      'left': 0x50,
      'down': 0x51,
      'up': 0x52,
      'capslock': 0x39,
      'printscreen': 0x46,
    };
    final n = named[k];
    if (n != null) return n;
    final f = RegExp(r'^f(\d{1,2})$').firstMatch(k);
    if (f != null) {
      final i = int.parse(f.group(1)!);
      if (i >= 1 && i <= 12) return 0x3A + i - 1;
      if (i >= 13 && i <= 24) return 0x68 + i - 13;
    }
    if (k.length == 1) {
      final c = k.codeUnitAt(0);
      if (c >= 0x61 && c <= 0x7A) return 0x04 + c - 0x61; // a-z
      if (c >= 0x31 && c <= 0x39) return 0x1E + c - 0x31; // 1-9
      if (c == 0x30) return 0x27; // 0
    }
    throw _Bad('okänd tangent "$name"');
  }

  /// A JPEG's width and height (from its SOF marker).
  static (int, int)? _jpegSize(Uint8List b) {
    var i = 2;
    while (i + 9 < b.length) {
      if (b[i] != 0xFF) return null;
      final m = b[i + 1];
      final len = (b[i + 2] << 8) | b[i + 3];
      if (m >= 0xC0 && m <= 0xCF && m != 0xC4 && m != 0xC8 && m != 0xCC) {
        final h = (b[i + 5] << 8) | b[i + 6];
        final w = (b[i + 7] << 8) | b[i + 8];
        return (w, h);
      }
      i += 2 + len;
    }
    return null;
  }
}

class _Bad implements Exception {
  _Bad(this.why);
  final String why;
}
