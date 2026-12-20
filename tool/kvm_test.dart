// Headless test of shared mouse/keyboard: two KvmService instances (one
// pretending to be a Mac, one a Windows PC with two monitors) with fake
// screens, over real encrypted TCP.
// Usage: dart run tool/kvm_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Hmac, SecretKey;
import 'package:omnidrop/core/keymap.dart';
import 'package:omnidrop/core/automation.dart';
import 'package:omnidrop/core/kvm.dart';
import 'package:omnidrop/core/secure_link.dart';
import 'package:omnidrop/core/wire.dart';

String _p(double x, double y) => '${x.round()},${y.round()}';

class FakeBackend implements InputBackend {
  FakeBackend(this.name, this.screenList);
  final String name;
  final List<List<double>> screenList;
  bool ok = true; // false = like a Mac without the Accessibility permission
  List<List<double>> virtual = [];
  final calls = <String>[];
  final _ev = StreamController<Map<String, dynamic>>.broadcast();
  void fire(Map<String, dynamic> e) => _ev.add(e);

  @override
  Stream<Map<String, dynamic>> get events => _ev.stream;
  @override
  Future<bool> start() async => ok;
  @override
  Future<List<List<double>>> screens() async => screenList;
  @override
  Future<double> unitScale() async => 1;
  @override
  Future<void> arm(List<List<double>> rs) async => calls.add(
    rs.isEmpty
        ? 'arm -'
        : 'arm ${rs.map((r) => r.map((v) => v.round()).join(',')).join(' ')}',
  );
  @override
  Future<void> stopRemote(double x, double y) async =>
      calls.add('stopRemote ${_p(x, y)}');
  @override
  Future<void> warpTo(double x, double y) async =>
      calls.add('warpTo ${_p(x, y)}');
  @override
  Future<List<List<double>>> virtualScreens() async => virtual;
  @override
  Future<bool> setVirtual({
    required bool enable,
    List<List<double>> sizes = const [],
    String name = '',
    String? monitor,
    bool sharp = false,
  }) async {
    calls.add(
      'setVirtual $enable ${sizes.map((s) => '${s[0].round()}x${s[1].round()}').join(' ')}',
    );
    // macOS puts new displays to the right, stacked from the top.
    var y = 0.0;
    virtual = enable
        ? [
            for (final s in sizes)
              [screenList[0][2], (y += s[1]) - s[1], s[0], s[1]],
          ]
        : [];
    return true;
  }

  @override
  Future<void> placeVirtual(List<List<double>> origins) async {
    calls.add('placeVirtual ${origins.map((o) => _p(o[0], o[1])).join(' ')}');
    virtual = [
      for (var i = 0; i < virtual.length; i++)
        [origins[i][0], origins[i][1], virtual[i][2], virtual[i][3]],
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> monitors() async => [];
  @override
  Future<Map<String, dynamic>> debug() async => {};
  @override
  Future<String?> startCapture({
    int maxWidth = 1600,
    int fps = 20,
    String? ext,
  }) async {
    calls.add(ext != null ? 'startCapture $ext $maxWidth' : 'startCapture');
    return null;
  }

  @override
  Future<String?> extendStart(
    String id,
    int w,
    int h,
    double dpr,
    String name,
  ) async {
    calls.add('extendStart $id ${w}x$h $dpr');
    return null;
  }

  @override
  Future<void> extendStop(String id) async => calls.add('extendStop $id');

  @override
  Future<void> stopCapture({String? ext}) async =>
      calls.add(ext != null ? 'stopCapture $ext' : 'stopCapture');
  @override
  Future<bool> pointTo(
    double x,
    double y, {
    bool anywhere = false,
    bool window = false,
  }) async {
    calls.add('pointTo ${x.round()},${y.round()}${anywhere ? ' any' : ''}');
    return !ownMouse;
  }

  /// This computer's own mouse is being used (set by the test).
  bool ownMouse = false;
  @override
  Future<void> pointBy(
    double dx,
    double dy, {
    String? ext,
    bool home = false,
  }) async => calls.add('pointBy ${dx.round()},${dy.round()} $ext');
  @override
  Future<void> placeExtended(String id, double x, double y) async =>
      calls.add('placeExtended $id ${x.round()},${y.round()}');

  /// Windows lying on the stand-in display (set by the test).
  List<Map<String, dynamic>> windows = [];
  @override
  Future<List<Map<String, dynamic>>> standInWindows() async => windows;
  @override
  Future<String?> startWindowCapture(
    int id, {
    int maxWidth = 2560,
    String? codec,
    double density = 2,
  }) async {
    calls.add('startWindowCapture $id${codec == null ? '' : ' $codec'}');
    return null;
  }

  /// What this fake can decode (set by the test).
  List<String> codecs = const [];
  @override
  Future<List<String>> videoCodecs() async => codecs;

  @override
  Future<void> stopWindowCapture(int id) async =>
      calls.add('stopWindowCapture $id');
  @override
  Future<void> focusWindow(int id) async => calls.add('focusWindow $id');
  @override
  Future<String?> moveWindow(
    int id,
    double x,
    double y, {
    double? w,
    double? h,
  }) async {
    calls.add('moveWindow $id ${x.round()},${y.round()}');
    return null;
  }

  @override
  Future<void> bringBackWindow(int id) async =>
      calls.add('bringBackWindow $id');
  @override
  Future<void> proxyShow(String key, List<double> rect, String title) async =>
      calls.add(
        'proxyShow $key ${rect.map((v) => v.round()).join(',')} $title',
      );
  @override
  Future<void> proxyFrame(
    String key,
    Uint8List jpeg, {
    List<int>? patch,
    List<int>? size,
    String? codec,
  }) async => calls.add(
    'proxyFrame $key ${jpeg.length}${patch == null ? '' : ' patch $patch'}'
    '${codec == null ? '' : ' $codec $size'}',
  );
  @override
  Future<void> captureControl(
    String key, {
    bool keyFrame = false,
    double? quality,
    bool ack = false,
  }) async => calls.add(
    'captureControl $key${keyFrame ? ' key' : ''}'
    '${quality == null ? '' : ' q${quality.toStringAsFixed(2)}'}'
    '${ack ? ' ack' : ''}',
  );
  @override
  Future<void> proxyClose(String key) async => calls.add('proxyClose $key');
  @override
  Future<bool> lockScreen() async {
    calls.add('lockScreen');
    return true;
  }
  @override
  Future<void> proxyAct(String key, String act) async =>
      calls.add('proxyAct $key $act');
  String winState = 'ok';
  String? winHit;
  @override
  Future<String> windowState(int id) async => winState;
  @override
  Future<void> windowAct(int id, String act) async =>
      calls.add('windowAct $id $act');
  @override
  Future<String?> windowButton(int id) async => winHit;
  @override
  Future<void> move(double dx, double dy) async => calls.add('move $dx $dy');
  @override
  Future<void> button(int b, bool down) async => calls.add('button $b $down');
  @override
  Future<void> wheel(double dx, double dy) async => calls.add('wheel $dx $dy');
  @override
  Future<void> typeText(String text) async => calls.add('typeText $text');
  @override
  Future<void> key(int code, bool down) async =>
      calls.add('key 0x${code.toRadixString(16)} $down');
}

var failures = 0;
void check(bool ok, String what) {
  stdout.writeln('${ok ? '✓' : '✗'} $what');
  if (!ok) failures++;
}

Future<void> until(bool Function() f, String what) async {
  for (var i = 0; i < 100 && !f(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
  check(f(), what);
}

bool near(List<double>? r, List<double> want) =>
    r != null &&
    r.length == 4 &&
    List.generate(4, (i) => (r[i] - want[i]).abs() < 1).every((b) => b);

Future<void> main() async {
  final ma = FakeBackend('mac', [
    [0, 0, 1440, 900],
  ]);
  final mb = FakeBackend('pc', [
    [0, 0, 1920, 1080], // main
    [1920, -1017, 1050, 1680], // portrait, sticking up
  ])..codecs = ['h264'];
  String? codeA, codeB, clipA, clipB;
  final a = KvmService(
    myId: 'aaa',
    myName: 'Mac',
    myOs: 'macos',
    backend: ma,
    port: 48822,
    portOf: (_) => 48823,
    addressOf: (_) => InternetAddress.loopbackIPv4,
    confirmPairing: (o) async {
      codeA = o.code;
      return true;
    },
    persist: () {},
    getClipboard: () async => 'hej från Mac',
    setClipboard: (t) async => clipA = t,
  );
  final b = KvmService(
    myId: 'bbb',
    myName: 'PC',
    myOs: 'windows',
    backend: mb,
    port: 48823,
    portOf: (_) => 48822,
    addressOf: (_) => InternetAddress.loopbackIPv4,
    confirmPairing: (o) async {
      codeB = o.code;
      return true;
    },
    persist: () {},
    setClipboard: (t) async => clipB = t,
    getClipboard: () async => 'kopierat på PC:n',
  );
  await a.start();
  await b.start();

  // 1. Pairing + default layout: PC to the right of the Mac, centred, real
  // size. The PC stores the exact mirror image.
  await a.pairWith('bbb', InternetAddress.loopbackIPv4);
  await until(() => b.connected && a.connected, 'båda anslutna');
  check(codeA != null && codeA == codeB, 'samma kod på båda ($codeA)');
  await until(
    () => near(a.pairs['bbb']!.rect, [1440, -598.5, 2970, 2097]),
    'Macen: PC:n till höger, centrerad, i rätt storlek',
  );
  await until(
    () => near(b.pairs['aaa']!.rect, [-1440, -418.5, 1440, 900]),
    'PC:n: Macen till vänster (spegelbild)',
  );
  await until(
    () => mb.calls.contains('arm -1440,-419,1440,900'),
    'PC:n bevakar området där Macen ligger',
  );

  // 2. Mac → PC at the matching point, landing a few px in from the edge
  //    so a wobble doesn't bounce it straight back.
  ma.fire({'t': 'edge', 'x': 1442.0, 'y': 700.0, 'src': 'local'});
  await until(
    () => mb.calls.contains('warpTo 6,282'),
    'pekaren dyker upp på exakt motsvarande punkt på PC:n',
  );
  check(
    a.role == KvmRole.controlling && b.role == KvmRole.controlled,
    'Macen styr PC:n',
  );
  await until(() => clipB == 'hej från Mac', 'urklipp följer med');

  // A wobble right after crossing doesn't send the cursor straight back.
  mb.fire({'t': 'edge', 'x': -1.0, 'y': 282.0, 'src': 'inject'});
  await Future<void>.delayed(const Duration(milliseconds: 60));
  check(
    b.role == KvmRole.controlled && a.role == KvmRole.controlling,
    'darr direkt efter överlämning skickar inte tillbaka musen',
  );

  // 3. Motion, clicks, scroll, ⌘C → Ctrl+C.
  ma.fire({'t': 'move', 'dx': 5.0, 'dy': -3.0});
  ma.fire({'t': 'btn', 'b': 0, 'd': true});
  ma.fire({'t': 'btn', 'b': 0, 'd': false});
  ma.fire({'t': 'wheel', 'dx': 0.0, 'dy': 12.0});
  ma.fire({'t': 'key', 'code': 0x37, 'd': true});
  ma.fire({'t': 'key', 'code': 0x08, 'd': true});
  ma.fire({'t': 'key', 'code': 0x08, 'd': false});
  ma.fire({'t': 'key', 'code': 0x37, 'd': false});
  await until(() => mb.calls.contains('move 5.0 -3.0'), 'rörelse');
  await until(() => mb.calls.contains('button 0 false'), 'klick');
  await until(() => mb.calls.contains('wheel 0.0 12.0'), 'scroll');
  await until(() => mb.calls.contains('key 0x1d true'), '⌘ blir Ctrl');
  await until(() => mb.calls.contains('key 0x2e true'), 'C rätt');

  // 4. Hold Shift, go back: released on the PC, Mac cursor at the exact spot.
  ma.fire({'t': 'key', 'code': 0x38, 'd': true});
  await until(() => mb.calls.contains('key 0x2a true'), 'Shift hålls');
  mb.calls.clear();
  await Future<void>.delayed(
    KvmService.kReturnGrace + const Duration(milliseconds: 50),
  );
  mb.fire({'t': 'edge', 'x': -3.0, 'y': 200.0, 'src': 'inject'});
  await until(
    () => ma.calls.contains('stopRemote 1433,619'),
    'tillbaka på Macen på exakt motsvarande punkt',
  );
  check(mb.calls.contains('key 0x2a false'), 'Shift släpps på PC:n');
  check(a.role == KvmRole.idle && b.role == KvmRole.idle, 'båda viloläge');
  await until(
    () => clipA == 'kopierat på PC:n',
    'urklipp från PC:n följer med tillbaka',
  );

  // 5. PC → Mac, Ctrl+C → ⌘C. The Mac is driving the PC just then (left
  // over from before): the PC's own mouse still goes over, it wins.
  ma.calls.clear();
  ma.fire({'t': 'edge', 'x': 1442.0, 'y': 700.0, 'src': 'local'});
  await until(() => b.role == KvmRole.controlled, 'Macen styr PC:n igen');
  mb.fire({'t': 'edge', 'x': -2.0, 'y': 100.0, 'src': 'local'});
  await until(() => ma.calls.contains('warpTo 1433,519'), 'PC → Mac');
  await until(
    () => b.role == KvmRole.controlling && a.role == KvmRole.controlled,
    'PC:ns egen mus tar över fast Macen styrde den',
  );
  mb.fire({'t': 'key', 'code': 0x1D, 'd': true});
  await until(() => ma.calls.contains('key 0x37 true'), 'Ctrl blir ⌘');

  // 6. Emergency exit on the PC releases the Mac's held keys.
  ma.calls.clear();
  mb.fire({'t': 'exit'});
  await until(() => ma.calls.contains('key 0x37 false'), 'nödutgång');

  // 7. Drag the PC on top of the Mac in the app: PC gets the mirror.
  await a.setRect('bbb', [0, -2097, 2970, 2097]);
  await until(
    () => near(b.pairs['aaa']!.rect, [0, 1080, 1440, 900]),
    'PC:n ovanför Macen ⇒ Macen under PC:n',
  );

  // 8. Virtual display: created at the PC's size, moved to where the PC
  // already is, and moving it in System Settings moves it everywhere.
  await a.setVirtualMode(true);
  await until(
    () => ma.calls.contains('setVirtual true 1920x1080 1050x1680'),
    'en virtuell skärm per PC-skärm, i rätt storlek',
  );
  await until(
    () => ma.calls.contains('placeVirtual 0,-1080 1920,-2097'),
    'de placeras exakt där PC-skärmarna står',
  );
  // The user drags the landscape one to the left of the Mac.
  ma.virtual = [
    [-2970, 0, 1920, 1080],
    ma.virtual[1],
  ];
  ma.fire({'t': 'screens'});
  await until(
    () => near(b.pairs['aaa']!.rect, [2970, 0, 1440, 900]),
    'flytt i Systeminställningar ⇒ PC:n ser Macen till höger',
  );
  await until(
    () => ma.calls.any((c) => c.startsWith('placeVirtual -2970,0 ')),
    'den andra virtuella skärmen följer med',
  );
  // What happened for real: a virtual display ends up on top of the Mac's
  // own screen. Must be ignored (else it could become the main display).
  final before = List<double>.from(a.pairs['bbb']!.rect!);
  ma.calls.clear();
  ma.virtual = [
    [0, 0, 1920, 1080],
    ma.virtual[1],
  ];
  ma.fire({'t': 'screens'});
  await until(
    () => ma.calls.any((c) => c.startsWith('placeVirtual')),
    'virtuell skärm ovanpå Macen läggs tillbaka',
  );
  check(near(a.pairs['bbb']!.rect, before), 'placeringen ändras inte');
  check(
    a.log.any((l) => l.contains('ignorerar flytt')),
    'loggen förklarar varför',
  );
  // Last night: macOS moved the virtual displays far away so the PC no
  // longer touched the Mac. Must be ignored.
  ma.virtual = [
    for (final v in ma.virtual) [v[0], v[1] - 2000, v[2], v[3]],
  ];
  ma.fire({'t': 'screens'});
  await until(
    () =>
        a.log.last.contains('ignorerar flytt') ||
        a.log.any((l) => l.contains('rör inte')),
    'flytt där skärmarna inte möts ignoreras',
  );
  check(near(a.pairs['bbb']!.rect, before), 'placeringen är kvar');

  // Divergent layouts after a reconnect (one side broken while the other
  // was offline): the newest VALID one wins on both.
  a.pairs['bbb']!
    ..rect =
        [-2160, -3780, 3341.25, 2359.125] // not touching the Mac
    ..layoutTime = 0;
  a.setEnabled('bbb', false);
  a.setEnabled('bbb', true);
  await until(() => a.connected && b.connected, 'återansluter');
  await until(
    () => near(
      a.pairs['bbb']!.rect,
      mirrorRect(
        b.pairs['aaa']!.rect!,
        unionOf(mb.screenList)!,
        unionOf(ma.screenList)!,
      ),
    ),
    'Macen tar PC:ns giltiga placering i stället för sin trasiga',
  );
  // The PC goes away for good: its stand-in displays must not stay, or
  // the Mac's windows open on screens nobody sees. Back: they return.
  a.virtualKeepFor = const Duration(milliseconds: 300);
  ma.calls.clear();
  b.setEnabled('aaa', false);
  await until(() => !a.peer('bbb').connected, 'PC:n försvinner');
  await until(
    () => ma.calls.contains('setVirtual false '),
    'PC:ns virtuella skärmar tas bort när den varit borta en stund',
  );
  b.setEnabled('aaa', true);
  await until(() => a.connected && b.connected, 'PC:n kommer tillbaka');
  await until(
    () => ma.calls.any((c) => c.startsWith('setVirtual true')),
    'och skärmarna kommer tillbaka',
  );
  a.virtualKeepFor = const Duration(minutes: 2);
  await a.setVirtualMode(false);
  await until(
    () => ma.calls.contains('setVirtual false '),
    'virtuella skärmar tas bort',
  );

  // 9. Remote diagnostics.
  await until(
    () => a.peer('bbb').diagnostics?['os'] == 'windows',
    'Macen ser PC:ns diagnostik',
  );

  // 9b. Screen sharing: the PC watches the Mac's screen and controls it.
  await b.watch('aaa', true);
  await until(
    () => ma.calls.contains('startCapture'),
    'Macen börjar fånga skärmen när PC:n tittar',
  );
  check(a.watchers.contains('bbb'), 'Macen vet att PC:n tittar');
  ma.fire({
    't': 'frame',
    'data': Uint8List.fromList([0xFF, 0xD8, 1, 2, 3]),
    'rect': [0.0, 0.0, 1440.0, 900.0],
  });
  await until(
    () => b.peer('aaa').frame?.jpeg.length == 5,
    'bilden kommer fram till PC:n',
  );
  check(
    b.peer('aaa').frame!.rect[2] == 1440,
    'med vilken del av skrivbordet den visar',
  );
  // A second picture right after: only sent once the first was received.
  ma.fire({
    't': 'frame',
    'data': Uint8List.fromList([0xFF, 0xD8, 9]),
    'rect': [0.0, 0.0, 1440.0, 900.0],
  });
  await until(
    () => b.peer('aaa').frame?.jpeg.length == 3,
    'nästa bild kommer också',
  );
  await b.viewPointer('aaa', 100, 200);
  await b.viewButton('aaa', 0, true);
  await b.viewButton('aaa', 0, false);
  await b.viewKey('aaa', 0xE0, true); // Ctrl on the PC keyboard
  await until(() => ma.calls.contains('pointTo 100,200'), 'klick hamnar rätt');
  await until(() => ma.calls.contains('button 0 false'), 'musknapp');
  await until(() => ma.calls.contains('key 0x37 true'), 'Ctrl blir ⌘ även här');
  await b.viewKey('aaa', 0xE0, false);

  // 9b2. A program on the PC (Claude via omnidrop-mcp) uses the Mac's
  // screen through the local automation API.
  final autoFile = File(
    '${Directory.systemTemp.createTempSync('od-auto').path}/automation.json',
  );
  final auto = Automation(b, autoFile);
  await auto.start();
  final cfg = jsonDecode(autoFile.readAsStringSync()) as Map<String, dynamic>;
  Future<Object?> api(String path, [Map<String, dynamic>? body]) async {
    final c = HttpClient();
    final rq = body == null
        ? await c.get('127.0.0.1', cfg['port'] as int, path)
        : await c.post('127.0.0.1', cfg['port'] as int, path);
    rq.headers.set('authorization', 'Bearer ${cfg['token']}');
    if (body != null) {
      rq.headers.contentType = ContentType.json;
      rq.write(jsonEncode(body));
    }
    final rs = await rq.close();
    final out = jsonDecode(await utf8.decodeStream(rs));
    c.close();
    return rs.statusCode == 200
        ? out
        : {'status': rs.statusCode, ...?out as Map?};
  }

  final devs = await api('/devices') as List;
  check(
    devs.any((d) => (d as Map)['name'] == 'Mac'),
    'programmet ser den parkopplade Macen',
  );
  final shotF = api('/screenshot', {'device': 'mac'});
  await Future<void>.delayed(const Duration(milliseconds: 300));
  // A tiny JPEG header: 200×100 pixels.
  ma.fire({
    't': 'frame',
    'data': Uint8List.fromList([
      0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x64, 0x00, 0xC8, //
      3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1, 0xFF, 0xD9,
    ]),
    'rect': [0.0, 0.0, 1440.0, 900.0],
  });
  final shot = await shotF as Map;
  check(
    shot['width'] == 200 && shot['height'] == 100,
    'skärmbilden kommer fram med sin storlek',
  );
  ma.calls.clear();
  await api('/click', {'x': 100, 'y': 50});
  await until(
    () => ma.calls.contains('pointTo 720,450'),
    'klick i skärmbilden hamnar på motsvarande punkt',
  );
  await api('/type', {'text': 'hej å'});
  await until(
    () => ma.calls.contains('typeText hej å'),
    'text skrivs som text',
  );
  await api('/key', {'keys': 'ctrl+s'});
  await until(
    () => ma.calls.contains('key 0x3b true'),
    'Ctrl skickas som Ctrl (ingen ⌘-växling för program)',
  );
  final denied = await (() async {
    final c = HttpClient();
    final rq = await c.get('127.0.0.1', cfg['port'] as int, '/devices');
    final rs = await rq.close();
    c.close();
    return rs.statusCode;
  })();
  check(denied == 401, 'utan nyckeln: nekas');
  await auto.stop();

  // 9b3. The PC asks the owner (on the Mac here, standing in for a phone)
  // to confirm with the fingerprint.
  a.confirmWithOwner = (from, title, detail) async => title == 'Lås upp';
  check(await b.askOwnerOn('aaa', 'Lås upp'), 'godkänt med fingret');
  check(!await b.askOwnerOn('aaa', 'Något annat'), 'nekat');
  a.confirmWithOwner = null;
  await b.watch('aaa', false);
  await until(
    () => ma.calls.contains('stopCapture'),
    'skärmfångsten stoppas när ingen tittar',
  );
  // 9a2. Messages over the encrypted link: the real sender, and a receipt.
  Map<String, dynamic>? gotMsg;
  a.onMessage = (m) {
    gotMsg = m;
    return true;
  };
  final delivered = await b.sendSecure('aaa', {
    't': 'msg',
    'id': 'm1',
    'from': 'zzz', // claims to be someone else
    'name': 'PC',
    'text': 'hej',
  });
  check(delivered, 'meddelandet kvitteras över länken');
  check(
    gotMsg?['from'] == 'bbb',
    'avsändaren är den länken säger, inte texten',
  );
  // An older version never answers with a receipt: sent counts as sent.
  b.peer('aaa').receipts = false;
  final sw = Stopwatch()..start();
  final toOld = await b.sendSecure('aaa', {
    't': 'msg',
    'id': 'm2',
    'name': 'PC',
    'text': 'till en äldre version',
  });
  check(
    toOld && sw.elapsedMilliseconds < 2000,
    'till en äldre version: räknas som skickat direkt',
  );
  b.peer('aaa').receipts = true;
  // Mouse sharing switched off at the other side: messages still arrive,
  // encrypted and with a receipt, but nothing else opens.
  gotMsg = null;
  a.enabled.remove('bbb');
  final kept = b.peer('aaa').link;
  b.peer('aaa').link = null;
  final once = await b.sendSecure('aaa', {
    't': 'msg',
    'id': 'm3',
    'from': 'zzz',
    'name': 'PC',
    'text': 'fast den är avstängd',
  });
  check(
    once && gotMsg?['from'] == 'bbb' && gotMsg?['secure'] == true,
    'meddelande fram även när musdelning är avstängd',
  );
  b.peer('aaa').link = kept;
  a.enabled.add('bbb');

  // 9b2. Only the changed part of the screen is sent.
  ma.calls.clear();
  await b.watch('aaa', true);
  await until(() => ma.calls.contains('startCapture'), 'delning igen');
  ma.fire({
    't': 'frame',
    'id': 'desk',
    'data': Uint8List.fromList([0xFF, 0xD8, 1, 2, 3, 4, 5]),
    'rect': [0.0, 0.0, 1440.0, 900.0],
    'px': [0, 0, 1440, 900],
    'pw': 1440,
    'ph': 900,
  });
  await until(
    () => b.peer('aaa').frame?.jpeg.length == 7,
    'hel bild kommer fram',
  );
  check(b.peer('aaa').frame!.whole, 'och räknas som hel');
  ma.fire({
    't': 'frame',
    'id': 'desk',
    'data': Uint8List.fromList([0xFF, 0xD8, 9]),
    'rect': [0.0, 0.0, 1440.0, 900.0],
    'px': [32, 48, 64, 16],
    'pw': 1440,
    'ph': 900,
  });
  await until(
    () => b.peer('aaa').frame?.patch?[0] == 32,
    'bara den ändrade biten skickas, med var den sitter',
  );
  check(b.peer('aaa').frame!.size?[0] == 1440, 'och hela bildens storlek');
  // A viewer that misses a part needs a whole picture next.
  final flow = FrameFlow();
  var keyAsks = 0;
  check(!flow.take(false, () => keyAsks++), 'ny tittare: väntar på hel bild');
  check(keyAsks == 1, 'och ber om en');
  check(flow.take(true, () => keyAsks++), 'hel bild går iväg');
  flow.ack();
  keyAsks = 0;
  for (var i = 0; i < FrameFlow().maxInFlight; i++) {
    check(flow.take(false, () => keyAsks++), 'del ${i + 1} skickas');
  }
  check(!flow.take(false, () => keyAsks++), 'för många på väg: väntar');
  check(keyAsks == 0, 'men ber inte om en stor bild mitt i trängseln');
  flow.ack();
  check(!flow.take(false, () => keyAsks++), 'delar hoppas över tills dess');
  check(keyAsks == 1, 'när det finns plats: ber om en hel bild');
  check(!flow.take(false, () => keyAsks++), 'en begäran i taget');
  check(keyAsks == 1, '(inte en till)');
  check(flow.take(true, () => keyAsks++), 'den hela bilden går iväg');
  await b.watch('aaa', false);
  await until(() => ma.calls.contains('stopCapture'), 'delning stoppad');

  // 9c. Extended screen: the Mac asks the PC to be its extra display.
  ma.calls.clear();
  final asked = b.extendRequests.first;
  await a.askExtend('bbb');
  check(
    await asked.timeout(const Duration(seconds: 3)) == 'aaa',
    'PC:n får frågan att bli Macens skärm',
  );
  await b.watch('aaa', true, extend: {'w': 2340, 'h': 1080, 'dpr': 2.5});
  await until(
    () => ma.calls.contains('startCapture bbb 2340'),
    'Macen skapar en skärm i rätt storlek och fångar bara den',
  );
  check(
    ma.calls.indexOf('extendStart bbb 2340x1080 2.5') <
        ma.calls.indexOf('startCapture bbb 2340'),
    'skärmen skapas innan den fångas',
  );
  check(a.extendedBy.contains('bbb'), 'Macen vet vem som är utökad skärm');
  // The device's screen as a touchpad: relative, also on that extra screen.
  check(b.peer('aaa').touchpad, 'Macen kan ta emot styrplattan');
  b.viewMove('aaa', 12, -7, home: true);
  await until(
    () => ma.calls.contains('pointBy 12,-7 bbb'),
    'styrplattan flyttar pekaren från där den är',
  );
  b.peer('aaa').frame = null;
  ma.fire({
    't': 'frame',
    'id': 'desk',
    'data': Uint8List.fromList([0xFF, 0xD8, 7]),
    'rect': [0.0, 0.0, 1440.0, 900.0],
  });
  ma.fire({
    't': 'frame',
    'id': 'bbb',
    'data': Uint8List.fromList([0xFF, 0xD8, 1, 1]),
    'rect': [1440.0, 0.0, 1170.0, 540.0],
  });
  await until(
    () => b.peer('aaa').frame?.rect[0] == 1440,
    'PC:n får bilden av sin egen extra skärm',
  );
  check(
    b.peer('aaa').frame?.jpeg.length == 4,
    'och inte bilden av Macens vanliga skärm',
  );
  await a.endExtend('bbb');
  await until(
    () => ma.calls.contains('extendStop bbb'),
    'Macen kan sluta använda PC:n som skärm',
  );
  await until(() => b.peer('aaa').viewEnded, 'PC:n får veta att det är slut');
  check(a.extendedBy.isEmpty, 'ingen utökad skärm kvar');
  b.watch('aaa', false);

  // 9d. A window dragged onto the PC's stand-in display shows on the PC,
  // keeps running on the Mac, and is used from the PC.
  ma.calls.clear();
  mb.calls.clear();
  final pr = a.pairs['bbb']!.rect!;
  a.virtualScreens = [pr];
  ma.windows = [
    {
      'id': 42,
      'rect': [pr[0] + 10, pr[1] + 1037, 400.0, 300.0], // on its 1st screen
      'title': 'Anteckningar',
    },
  ];
  await until(
    () => mb.calls.any((c) => c.startsWith('proxyShow aaa|42')),
    'fönstret dyker upp som eget fönster på PC:n',
  );
  check(
    ma.calls.contains('startWindowCapture 42 h264'),
    'Macen fångar fönstret, som video när PC:n kan visa det',
  );
  ma.fire({
    't': 'frame',
    'id': 'w42',
    'data': Uint8List.fromList([0xFF, 0xD8, 4, 2]),
    'rect': [0.0, 0.0, 400.0, 300.0],
  });
  await until(
    () => mb.calls.contains('proxyFrame aaa|42 4'),
    'bilden av fönstret kommer fram',
  );
  ma.fire({
    't': 'frame',
    'id': 'w42',
    'v': 'h264',
    'key': true,
    'pw': 800,
    'ph': 600,
    'data': Uint8List.fromList([0, 0, 0, 1, 0x65]),
    'rect': [0.0, 0.0, 400.0, 300.0],
  });
  await until(
    () => mb.calls.contains('proxyFrame aaa|42 5 h264 [800, 600]'),
    'videobilden av fönstret kommer fram',
  );
  check(
    a.peer('bbb').vlink != null && b.peer('aaa').vlink != null,
    'bilderna går i en egen anslutning (musen väntar aldrig bakom dem)',
  );
  // Dragged back so only a corner is still over there: it stays shown
  // there (that corner shows on the PC, the rest here).
  ma.windows = [
    {
      'id': 42,
      'rect': [pr[0] - 300, pr[1] + 1037, 400.0, 300.0],
      'title': 'Anteckningar',
    },
  ];
  await Future<void>.delayed(const Duration(milliseconds: 1600));
  check(
    !mb.calls.contains('proxyClose aaa|42'),
    'ett hörn kvar på PC:n räcker för att fönstret visas där',
  );
  ma.windows = [
    {
      'id': 42,
      'rect': [pr[0] + 10, pr[1] + 1037, 400.0, 300.0],
      'title': 'Anteckningar',
    },
  ];
  await Future<void>.delayed(const Duration(milliseconds: 700));
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'ptr', 'fx': 0.5, 'fy': 0.5});
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'btn', 'b': 0, 'd': true});
  final px = (pr[0] + 10 + 0.5 * 399).round(),
      py = (pr[1] + 1037 + 0.5 * 299).round();
  await until(
    () => ma.calls.contains('pointTo $px,$py any'),
    'klick i fönstret på PC:n hamnar i fönstret på Macen',
  );
  await until(() => ma.calls.contains('button 0 true'), 'och klickar där');
  mb.fire({
    't': 'wev',
    'key': 'aaa|42',
    'k': 'key',
    'code': fromHid(b.myOs, 4), // A
    'd': true,
  });
  await until(
    () => ma.calls.contains('focusWindow 42'),
    'tangenter i fönstret på PC:n går till just det fönstret på Macen',
  );
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'ptr', 'fx': 5.0, 'fy': -3.0});
  final ex = (pr[0] + 10 + 399).round(), ey = (pr[1] + 1037).round();
  await until(
    () => ma.calls.contains('pointTo $ex,$ey any'),
    'fönstret kan inte styra något utanför sig självt',
  );
  // Locking without a link (the phone's button in the background).
  {
    final pairKey = b.pairs[a.myId]!.key;
    Future<List<int>> msg({
      String? to,
      int? ts,
      String n = 'abc123',
      bool badMac = false,
    }) async {
      final t = '${ts ?? DateTime.now().millisecondsSinceEpoch ~/ 1000}';
      final dest = to ?? b.myId;
      final mac = (await Hmac.sha256().calculateMac(
        utf8.encode('lock!|${a.myId}|$dest|$t|$n'),
        secretKey: SecretKey(await KvmService.lockKey(badMac ? [1, 2, 3] : pairKey)),
      )).bytes;
      return utf8.encode(jsonEncode({
        't': 'lock!', 'from': a.myId, 'to': dest, 'ts': t, 'n': n,
        'm': base64Encode(mac),
      }));
    }
    final home = InternetAddress('192.168.1.5');
    mb.calls.clear();
    check(await b.onLockDatagram(await msg(), home), 'signerad låsning godtas');
    check(mb.calls.contains('lockScreen'), 'och datorn låser sig');
    check(!await b.onLockDatagram(await msg(), home), 'samma igen avvisas');
    check(!await b.onLockDatagram(await msg(n: 'x2', to: 'någon'), home), 'till en annan dator avvisas');
    check(!await b.onLockDatagram(await msg(n: 'x3'), InternetAddress('8.8.8.8')), 'från internet avvisas');
    check(!await b.onLockDatagram(await msg(n: 'x4', ts: 1000), home), 'gammal avvisas');
    check(!await b.onLockDatagram(await msg(n: 'x5', badMac: true), home), 'fel nyckel avvisas');
    check(await b.onLockDatagram(await msg(n: 'x6'), InternetAddress('100.101.1.2')), 'från Tailscale godtas');
  }
  // Locking from another device: the other one locks itself.
  mb.calls.clear();
  final locked = await a.lockComputers();
  await until(() => mb.calls.contains('lockScreen'), 'lås datorn från den andra enheten');
  check(locked.isNotEmpty, 'namnet på den låsta datorn kommer tillbaka');
  // The window's own buttons. Maximize: its copy does it, on the PC.
  ma.calls.clear();
  mb.calls.clear();
  ma.winHit = 'max';
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'btn', 'b': 0, 'd': false});
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'btn', 'b': 0, 'd': true});
  await until(
    () => mb.calls.contains('proxyAct aaa|42 max'),
    'maximera sker på den skärm man ser',
  );
  check(
    !ma.calls.contains('button 0 true'),
    'och knappen trycks inte också i det riktiga fönstret',
  );
  ma.winHit = null;
  // Minimized: the copy goes to the PC's taskbar and comes back.
  final windowsNow = ma.windows;
  ma
    ..winState = 'min'
    ..windows = [];
  await until(
    () => mb.calls.contains('proxyAct aaa|42 min'),
    'minimerat: kopian läggs i aktivitetsfältet',
  );
  await Future<void>.delayed(const Duration(milliseconds: 1600));
  check(
    !mb.calls.contains('proxyClose aaa|42'),
    'ett minimerat fönster försvinner inte',
  );
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'restored'});
  await until(
    () => ma.calls.contains('windowAct 42 restore'),
    'tas det fram på PC:n tas det fram på Macen',
  );
  ma
    ..winState = 'ok'
    ..windows = windowsNow;
  await until(
    () => mb.calls.contains('proxyAct aaa|42 show'),
    'och syns igen',
  );
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'close'});
  await until(
    () => ma.calls.contains('windowAct 42 close'),
    'stäng på PC:n stänger fönstret på Macen',
  );
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'btn', 'b': 0, 'd': true});
  await until(() => ma.calls.contains('button 0 true'), 'vanliga klick går fram');
  // Two cursors never pull at each other: the Mac's own mouse is in use.
  ma.calls.clear();
  ma.ownMouse = true;
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'ptr', 'fx': 0.2, 'fy': 0.2});
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'btn', 'b': 1, 'd': true});
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'btn', 'b': 1, 'd': false});
  await until(() => ma.calls.isNotEmpty, 'läget kommer fram');
  await Future<void>.delayed(const Duration(milliseconds: 200));
  check(
    !ma.calls.any((c) => c.startsWith('button')),
    'inget klick där Macens egen mus råkar vara',
  );
  ma.ownMouse = false;
  // Its copy dragged on the PC: the real window on the Mac goes to the
  // same place (here: dropped where it already was, so the same spot).
  final shown = mb.calls
      .lastWhere((c) => c.startsWith('proxyShow aaa|42'))
      .split(' ')[2]
      .split(',')
      .map(double.parse)
      .toList();
  mb.fire({'t': 'wev', 'key': 'aaa|42', 'k': 'moved', 'rect': shown});
  final mx = (pr[0] + 10).round(), my = (pr[1] + 1037).round();
  await until(
    () => ma.calls.any((c) {
      if (!c.startsWith('moveWindow 42 ')) return false;
      final xy = c.split(' ')[2].split(',').map(int.parse).toList();
      return (xy[0] - mx).abs() <= 2 && (xy[1] - my).abs() <= 2;
    }),
    'kopian dras på PC:n ⇒ det riktiga fönstret flyttas dit på Macen',
  );
  ma.calls.clear();
  ma.windows = [];
  await until(
    () => ma.calls.contains('button 0 false'),
    'en knapp som hölls nere släpps när fönstret försvinner',
  );
  await until(
    () => mb.calls.contains('proxyClose aaa|42'),
    'fönstret försvinner från PC:n när det dras tillbaka',
  );
  check(ma.calls.contains('stopWindowCapture 42'), 'fångsten stoppas');
  a.virtualScreens = [];

  ma.calls.clear();
  await a.viewPointer('bbb', 5, 5); // not watching: nothing may happen
  await Future<void>.delayed(const Duration(milliseconds: 200));
  check(
    !mb.calls.any((c) => c.startsWith('pointTo')),
    'den som inte tittar kan inte styra',
  );

  // 10. Unknown device rejected.
  Object? err;
  try {
    await SecureLink.connect(
      host: InternetAddress.loopbackIPv4,
      port: 48823,
      myId: 'zzz',
      myName: 'Inkräktare',
      myOs: 'linux',
      expectPeerId: 'bbb',
      lookup: (_) => List.filled(32, 7),
      confirm: (_) async => true,
    );
  } on Object catch (e) {
    err = e;
  }
  check(err != null, 'okänd enhet nekas');
  check(b.connected, 'riktiga länken lever');

  // 10b. Someone pairing with the id of a device already paired (to take
  // its place): refused without asking anyone.
  var pairAsked = false;
  err = null;
  try {
    await SecureLink.connect(
      host: InternetAddress.loopbackIPv4,
      port: 48823,
      myId: 'aaa', // the Mac's id, already paired with the PC
      myName: 'MacBookPro',
      myOs: 'macos',
      expectPeerId: 'bbb',
      lookup: (_) => null, // pairs anew
      confirm: (_) async {
        pairAsked = true;
        return true;
      },
    );
  } on Object catch (e) {
    err = e;
  }
  check(
    err != null && '$err'.contains('Redan ihopkopplad') && !pairAsked,
    'en ihopkopplad enhet kan inte bytas ut i smyg',
  );
  // 10c. An old-style pairing (key sent at once, no commitment): refused.
  final raw = await Socket.connect(InternetAddress.loopbackIPv4, 48823);
  writeFrame(raw, {
    't': 'hello',
    'v': 1,
    'id': 'yyy',
    'name': 'Gammal',
    'os': 'linux',
    'nonce': base64Encode(List.filled(16, 1)),
    'pub': base64Encode(List.filled(32, 9)),
  });
  final ans = await SocketReader(raw).readFrame();
  raw.destroy();
  check(ans?['error'] == 'update', 'parkoppling utan åtagande nekas');
  check(b.connected, 'riktiga länken lever fortfarande');

  // 11. Disconnect while the PC controls: its cursor comes back.
  final macOnPc = b.pairs['aaa']!.rect!;
  mb.fire({
    't': 'edge',
    'x': macOnPc[0] + 2,
    'y': macOnPc[1] + macOnPc[3] / 2,
    'src': 'local',
  });
  await until(() => b.role == KvmRole.controlling, 'PC styr igen');
  mb.calls.clear();
  await a.stop();
  await until(
    () => mb.calls.any((c) => c.startsWith('stopRemote')),
    'tappad anslutning ger tillbaka pekaren',
  );

  // 12. A Mac without permission: real size arrives, mouse never handed over.
  final mc = FakeBackend('mac2', [
    [0, 0, 1440, 900],
  ])..ok = false;
  final c = KvmService(
    myId: 'ccc',
    myName: 'Mac utan behörighet',
    myOs: 'macos',
    backend: mc,
    port: 48824,
    portOf: (_) => 48823,
    addressOf: (_) => InternetAddress.loopbackIPv4,
    confirmPairing: (_) async => true,
    persist: () {},
  );
  await c.start();
  b.portOf = (_) => 48824;
  await b.pairWith('ccc', InternetAddress.loopbackIPv4);
  await until(
    () =>
        b.peer('ccc').screens.isNotEmpty && b.peer('ccc').screens[0][2] == 1440,
    'storlek kommer fram trots saknad behörighet',
  );
  check(!b.peer('ccc').ready, 'PC:n vet att Macen inte kan ta emot musen');
  mb.calls.clear();
  mb.fire({'t': 'edge', 'x': 1922.0, 'y': 500.0, 'src': 'local'});
  await until(
    () => mb.calls.contains('stopRemote 1922,500'),
    'PC:n behåller musen',
  );
  check(b.role == KvmRole.idle, 'PC:n styr inte Macen');
  await c.stop();
  await b.stop();

  await multiTest();

  stdout.writeln(failures == 0 ? '\nALLT OK' : '\n$failures FEL');
  exit(failures == 0 ? 0 : 1);
}

/// Three computers in a row – Mac | PC | PC2 – all paired with each other.
/// The cursor travels on from computer to computer, stays at an outer edge
/// and comes home again.
Future<void> multiTest() async {
  stdout.writeln('\n— Tre datorer på rad —');
  const ports = {'m1': 48830, 'p2': 48831, 'p3': 48832};
  KvmService make(String id, String os, FakeBackend be) => KvmService(
    myId: id,
    myName: id,
    myOs: os,
    backend: be,
    port: ports[id]!,
    portOf: (peer) => ports[peer]!,
    addressOf: (_) => InternetAddress.loopbackIPv4,
    confirmPairing: (_) async => true,
    persist: () {},
  );
  final fa = FakeBackend('m1', [
    [0, 0, 1440, 900],
  ]);
  final fb = FakeBackend('p2', [
    [0, 0, 1920, 1080],
  ]);
  final fc = FakeBackend('p3', [
    [0, 0, 1920, 1080],
  ]);
  final a = make('m1', 'macos', fa);
  final b = make('p2', 'windows', fb);
  final c = make('p3', 'windows', fc);
  await a.start();
  await b.start();
  await c.start();
  await a.pairWith('p2', InternetAddress.loopbackIPv4);
  await a.pairWith('p3', InternetAddress.loopbackIPv4);
  await b.pairWith('p3', InternetAddress.loopbackIPv4);
  await until(
    () =>
        a.peer('p2').ready &&
        a.peer('p3').ready &&
        b.peer('p3').ready &&
        c.peer('p2').ready,
    'alla tre anslutna till varandra',
  );
  check(
    a.enabled.length == 2 && b.enabled.length == 2 && c.enabled.length == 2,
    'var och en delar med två andra',
  );

  // Arrange on the Mac: PC right of it, PC2 right of the PC (not touching
  // the Mac – allowed, it touches the PC).
  await until(() => a.pairs['p2']?.rect != null, 'PC har en placering');
  await a.setRect('p2', [1440, -90, 1920, 1080]);
  await a.setRect('p3', [3360, -90, 1920, 1080]);
  check(
    near(a.pairs['p3']!.rect, [3360, -90, 1920, 1080]),
    'PC2 får stå intill PC:n fast den inte rör Macen',
  );
  await until(
    () =>
        c.pairs['m1']?.rect != null &&
        near(
          c.pairs['m1']!.rect,
          mirrorRect(
            a.pairs['p3']!.rect!,
            unionOf(fa.screenList)!,
            unionOf(fc.screenList)!,
          ),
        ),
    'PC2 får spegelbilden av Macens placering',
  );
  await until(
    () => fa.calls.any((x) => x.startsWith('arm ') && x.split(' ').length == 3),
    'Macen bevakar båda datorerna',
  );

  // Mac → PC.
  fa.fire({'t': 'edge', 'x': 1442.0, 'y': 450.0, 'src': 'local'});
  await until(
    () => b.role == KvmRole.controlled && a.target == 'p2',
    'Mac → PC',
  );

  // PC → PC2: the PC's cursor is pushed off its right edge.
  await Future<void>.delayed(
    KvmService.kReturnGrace + const Duration(milliseconds: 50),
  );
  fb.fire({'t': 'edge', 'x': 1921.0, 'y': 500.0, 'src': 'inject'});
  await until(
    () =>
        a.target == 'p3' &&
        c.role == KvmRole.controlled &&
        b.role == KvmRole.idle,
    'musen går vidare från PC till PC2',
  );
  check(a.role == KvmRole.controlling, 'Macen styr fortfarande');
  check(
    fc.calls.any((x) => x.startsWith('warpTo 6,')),
    'PC2 tar emot den vid sin vänsterkant',
  );

  // PC2's outer edge: nothing there, the cursor stays.
  await Future<void>.delayed(
    KvmService.kReturnGrace + const Duration(milliseconds: 50),
  );
  fc.fire({'t': 'edge', 'x': 1921.0, 'y': 500.0, 'src': 'inject'});
  await Future<void>.delayed(const Duration(milliseconds: 200));
  check(
    c.role == KvmRole.controlled && a.target == 'p3',
    'ytterkant: musen stannar på PC2',
  );

  // PC2 → PC → Mac.
  fc.fire({'t': 'edge', 'x': -2.0, 'y': 500.0, 'src': 'inject'});
  await until(
    () => a.target == 'p2' && b.role == KvmRole.controlled,
    'PC2 → PC',
  );
  check(c.role == KvmRole.idle, 'PC2 släpper musen');
  await Future<void>.delayed(
    KvmService.kReturnGrace + const Duration(milliseconds: 50),
  );
  fa.calls.clear();
  fb.fire({'t': 'edge', 'x': -2.0, 'y': 500.0, 'src': 'inject'});
  await until(
    () => a.role == KvmRole.idle && b.role == KvmRole.idle,
    'PC → Mac',
  );
  check(
    fa.calls.any((x) => x.startsWith('stopRemote 1433,')),
    'pekaren kommer tillbaka vid Macens högerkant',
  );

  // At most 4 other computers (5 in all).
  for (final id in ['x1', 'x2']) {
    a.pairs[id] = PairInfo(
      id: id,
      name: id,
      os: 'windows',
      key: List.filled(32, 1),
    );
    a.setEnabled(id, true);
  }
  a.pairs['x3'] = PairInfo(
    id: 'x3',
    name: 'x3',
    os: 'windows',
    key: List.filled(32, 1),
  );
  a.setEnabled('x3', true);
  check(
    a.enabled.length == kMaxPeers && !a.enabled.contains('x3'),
    'högst ${kMaxPeers + 1} enheter',
  );

  await a.stop();
  await b.stop();
  await c.stop();
}
