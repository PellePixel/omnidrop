// Three computers (Mac, PC with two screens, laptop) and a phone, as the
// user has them: one arrangement for all, the mouse around in a ring and a
// row from every computer, reconnects and screen changes.
// Probe: Mac + Pelles_pc + dator (+ phone) as in the user's real setup.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:omnidrop/core/kvm.dart';

String _p(double x, double y) => '${x.round()},${y.round()}';

class FakeBackend implements InputBackend {
  FakeBackend(this.name, this.screenList, {this.windows = false});
  final String name;
  List<List<double>> screenList;
  final bool windows;
  bool ok = true;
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
      'setVirtual $enable ${sizes.map((s) => '${s[0].round()}x${s[1].round()}').join(' ')} $name',
    );
    final u = unionOf(screenList)!;
    var y = 0.0;
    virtual = enable
        ? [
            for (final s in sizes)
              [u[0] + u[2], (y += s[1]) - s[1], s[0], s[1]],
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
  }) async => null;
  @override
  Future<String?> extendStart(
    String id,
    int w,
    int h,
    double dpr,
    String name,
  ) async => null;
  @override
  Future<void> extendStop(String id) async {}
  @override
  Future<void> stopCapture({String? ext}) async {}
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
  }) async => null;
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
  Future<void> move(double dx, double dy) async => calls.add('move $dx $dy');
  @override
  Future<void> button(int b, bool down) async => calls.add('button $b $down');
  @override
  Future<void> wheel(double dx, double dy) async => calls.add('wheel $dx $dy');
  @override
  Future<void> typeText(String text) async => null;
  @override
  Future<void> key(int code, bool down) async =>
      calls.add('key 0x${code.toRadixString(16)} $down');
}

var failures = 0;
void check(bool ok, String what) {
  stdout.writeln('${ok ? 'OK  ' : 'FAIL'} $what');
  if (!ok) failures++;
}

Future<bool> until(bool Function() f, String what, {int ms = 3000}) async {
  for (var i = 0; i < ms ~/ 30 && !f(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
  check(f(), what);
  return f();
}

Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

bool near(List<double>? r, List<double>? want, [double tol = 1]) =>
    r != null &&
    want != null &&
    List.generate(4, (i) => (r[i] - want[i]).abs() < tol).every((b) => b);

String f(List<double>? r) =>
    r == null ? 'null' : r.map((v) => v.round()).join(',');

// Real ids (prefixes) and names.
const mac = '9ea1', pc = 'a5a6', lap = '7220', phone = '58eb';
const names = {
  mac: 'MacBookPro',
  pc: 'Pelles_pc',
  lap: 'dator',
  phone: 'phone',
};

late Map<String, KvmService> svc;
late Map<String, FakeBackend> be;
late Map<String, int> ports;

KvmService make(String id, String os, FakeBackend b) => KvmService(
  myId: id,
  myName: names[id]!,
  myOs: os,
  backend: b,
  port: ports[id]!,
  portOf: (peer) => ports[peer]!,
  addressOf: (_) => InternetAddress.loopbackIPv4,
  confirmPairing: (_) async => true,
  persist: () {},
);

/// A's view of B must be the mirror of B's view of A.
bool consistent(String a, String b) {
  final ra = svc[a]!.pairs[b]?.rect, rb = svc[b]!.pairs[a]?.rect;
  if (ra == null || rb == null) return false;
  final ua = unionOf(be[a]!.screenList)!, ub = unionOf(be[b]!.screenList)!;
  return near(ra, mirrorRect(rb, ub, ua, scale: 1), 2);
}

void dump(String title) {
  stdout.writeln('--- $title');
  for (final a in svc.keys) {
    final s = svc[a]!;
    stdout.writeln(
      '  ${names[a]} role=${s.role.name} target=${names[s.target]} '
      'controller=${names[s.controller]} virtualPeer=${names[s.virtualPeer]}',
    );
    for (final b in s.enabledIds) {
      final pi = s.pairs[b]!;
      stdout.writeln(
        '    ${names[b]}: rect=${f(pi.rect)} placed=${pi.placed} '
        't=${pi.layoutTime} conn=${s.peer(b).connected} ready=${s.peer(b).ready}',
      );
    }
  }
}

void dumpLogs(Map<String, int> from) {
  for (final a in svc.keys) {
    final l = svc[a]!.log;
    for (var i = from[a] ?? 0; i < l.length; i++) {
      stdout.writeln('  [${names[a]}] ${l[i]}');
    }
  }
}

Map<String, int> logMark() => {for (final a in svc.keys) a: svc[a]!.log.length};

int countLog(String a, Map<String, int> from, String needle) {
  final l = svc[a]!.log;
  var n = 0;
  for (var i = from[a] ?? 0; i < l.length; i++) {
    if (l[i].contains(needle)) n++;
  }
  return n;
}

Future<void> setup({
  required int basePort,
  bool withPhone = true,
  bool pcVirtual = false,
  List<(String, String)> pairOrder = const [(mac, pc), (lap, mac), (lap, pc)],
}) async {
  // Free ports from the system (fixed ones can be taken on CI machines);
  // [basePort] only tells the scenarios apart.
  Future<int> free() async {
    final s = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    final p = s.port;
    await s.close();
    return p;
  }

  ports = {
    mac: await free(),
    pc: await free(),
    lap: await free(),
    phone: await free(),
  };
  be = {
    mac: FakeBackend('mac', [
      [0, 0, 1440, 900],
    ]),
    pc: FakeBackend('pc', [
      [1920, -1017, 1050, 1680],
      [0, 0, 1920, 1080],
    ], windows: true),
    lap: FakeBackend('lap', [
      [0, 0, 1536, 864],
    ], windows: true),
    if (withPhone) phone: FakeBackend('phone', [])..ok = false,
  };
  svc = {
    mac: make(mac, 'macos', be[mac]!),
    pc: make(pc, 'windows', be[pc]!),
    lap: make(lap, 'windows', be[lap]!),
    if (withPhone) phone: make(phone, 'android', be[phone]!),
  };
  for (final s in svc.values) {
    await s.start();
  }
  if (pcVirtual) await svc[pc]!.setVirtualMode(true);
  for (final (a, b) in pairOrder) {
    await svc[a]!.pairWith(b, InternetAddress.loopbackIPv4);
  }
  if (withPhone) {
    for (final b in [mac, pc, lap]) {
      await svc[phone]!.pairWith(b, InternetAddress.loopbackIPv4);
    }
  }
  final comps = [mac, pc, lap];
  await until(
    () => [
      for (final a in comps)
        for (final b in comps)
          if (a != b) svc[a]!.peer(b).ready,
    ].every((x) => x),
    'alla tre datorer anslutna och redo',
  );
}

Future<void> teardown() async {
  for (final s in svc.values) {
    await s.stop();
  }
  await wait(200);
}

/// Pushes the controlled computer's cursor off its edge at its point (x,y).
Future<void> pushInjected(String who, double x, double y) async {
  await wait(KvmService.kReturnGrace.inMilliseconds + 60);
  be[who]!.fire({'t': 'edge', 'x': x, 'y': y, 'src': 'inject'});
}

Future<void> scenarioDefaults({
  required bool phoneOn,
  required int port,
}) async {
  stdout.writeln(
    '\n===== Standardplacering efter anslutning (telefon: $phoneOn) =====',
  );
  await setup(basePort: port, withPhone: phoneOn);
  await wait(1500);
  dump('efter anslutning');
  final m0 = logMark();
  // Native screen-change events happen all the time on Windows (VDD etc).
  for (var i = 0; i < 3; i++) {
    for (final a in [mac, pc, lap]) {
      be[a]!.fire({'t': 'screens'});
    }
    await wait(300);
  }
  await wait(500);
  for (final a in [mac, pc, lap]) {
    for (final b in [mac, pc, lap]) {
      if (a == b) continue;
      check(
        svc[a]!.pairs[b]?.rect != null,
        '${names[a]} har en placering för ${names[b]} (${f(svc[a]!.pairs[b]?.rect)})',
      );
    }
  }
  check(consistent(mac, pc), 'Mac och PC överens');
  check(consistent(mac, lap), 'Mac och dator överens');
  check(consistent(pc, lap), 'PC och dator överens');
  var flips = 0;
  for (final a in [mac, pc, lap]) {
    flips += countLog(a, m0, 'placering');
  }
  check(flips == 0, 'inga placeringar ändras av skärm-händelser ($flips)');
  dumpLogs(m0);
  await teardown();
}

Future<void> scenarioRing({required int port, bool phoneOn = true}) async {
  stdout.writeln('\n===== Ring Mac→PC→dator→Mac och tillbaka =====');
  await setup(basePort: port, withPhone: phoneOn);
  await wait(1000);
  final m = svc[mac]!;
  final mk = logMark();
  // User arranges on the Mac: PC to the right, its main screen's bottom
  // level with the Mac's; the laptop below, touching both.
  await m.setRect(pc, [1440, -1197, 2970, 2097]);
  await m.setRect(lap, [800, 900, 1536, 864]);
  await wait(800);
  dump('efter användarens placering på Macen');
  dumpLogs(mk);
  check(near(m.pairs[pc]!.rect, [1440, -1197, 2970, 2097]), 'Mac: PC placerad');
  check(near(m.pairs[lap]!.rect, [800, 900, 1536, 864]), 'Mac: dator placerad');
  check(consistent(mac, pc), 'Mac och PC överens');
  check(consistent(mac, lap), 'Mac och dator överens');
  // What the PC should think: laptop below its main screen, x 1440-800=640 left.
  // In PC coords: Mac rect on PC = mirror; laptop on PC = Mac's laptop rect
  // shifted by (PC origin in Mac coords).
  final pcOrigin = [1440.0, -1197.0 + 1017.0]; // PC (0,0) in Mac coords
  final expLapOnPc = [800 - pcOrigin[0], 900 - pcOrigin[1], 1536.0, 864.0];
  check(
    near(svc[pc]!.pairs[lap]?.rect, expLapOnPc, 2),
    'PC ser datorn där Macen placerade den (${f(svc[pc]!.pairs[lap]?.rect)} vs ${f(expLapOnPc)})',
  );

  // Mac → PC.
  be[mac]!.fire({'t': 'edge', 'x': 1442.0, 'y': 800.0, 'src': 'local'});
  await until(
    () => m.target == pc && svc[pc]!.role == KvmRole.controlled,
    'Mac → PC',
  );
  // PC → laptop: PC bottom edge at PC x=300 (Mac x 1740, below = laptop).
  await pushInjected(pc, 300, 1081);
  await until(
    () => m.target == lap && svc[lap]!.role == KvmRole.controlled,
    'PC → dator (Macen styr)',
  );
  check(svc[pc]!.role == KvmRole.idle, 'PC släpper');
  // Mac point (1740, 900) is the laptop's top edge at x=940.
  check(
    be[lap]!.calls.contains('warpTo 940,6'),
    'datorn tar emot pekaren rätt (${be[lap]!.calls.where((c) => c.startsWith('warpTo')).toList()})',
  );
  // laptop → Mac: laptop top edge at x=200 (Mac x 1000).
  await pushInjected(lap, 200, -1);
  await until(
    () => m.role == KvmRole.idle && svc[lap]!.role == KvmRole.idle,
    'dator → Mac',
  );
  // And back: Mac → laptop (Mac bottom), laptop → PC (laptop top right part),
  // PC → Mac (PC left edge).
  be[mac]!.fire({'t': 'edge', 'x': 1000.0, 'y': 902.0, 'src': 'local'});
  await until(
    () => m.target == lap && svc[lap]!.role == KvmRole.controlled,
    'Mac → dator',
  );
  await pushInjected(lap, 1200, -1);
  await until(
    () => m.target == pc && svc[pc]!.role == KvmRole.controlled,
    'dator → PC',
  );
  await pushInjected(pc, -1, 900);
  await until(
    () => m.role == KvmRole.idle && svc[pc]!.role == KvmRole.idle,
    'PC → Mac',
  );

  // Now driven from the PC's own mouse: PC → Mac → laptop.
  final p = svc[pc]!;
  final macOnPc = p.pairs[mac]!.rect!;
  stdout.writeln(
    '  PC ser Macen vid ${f(macOnPc)}, datorn vid ${f(p.pairs[lap]?.rect)}',
  );
  be[pc]!.fire({'t': 'edge', 'x': -2.0, 'y': 900.0, 'src': 'local'});
  await until(
    () => p.target == mac && m.role == KvmRole.controlled,
    'PC (egen mus) → Mac',
  );
  await pushInjected(mac, 1000, 901);
  await until(
    () => p.target == lap && svc[lap]!.role == KvmRole.controlled,
    'Mac → dator med PC:ns mus',
  );
  await pushInjected(lap, 1200, -1);
  await until(
    () => p.role == KvmRole.idle && svc[lap]!.role == KvmRole.idle,
    'dator → PC (hem)',
  );

  // From the laptop's own mouse: laptop → Mac → PC.
  final l = svc[lap]!;
  stdout.writeln(
    '  datorn ser Macen vid ${f(l.pairs[mac]?.rect)}, PC vid ${f(l.pairs[pc]?.rect)}',
  );
  be[lap]!.fire({'t': 'edge', 'x': 200.0, 'y': -2.0, 'src': 'local'});
  await until(
    () => l.target == mac && m.role == KvmRole.controlled,
    'dator (egen mus) → Mac',
  );
  await pushInjected(mac, 1441, 800);
  await until(
    () => l.target == pc && p.role == KvmRole.controlled,
    'Mac → PC med datorns mus',
  );
  await teardown();
}

Future<void> scenarioReconnect({required int port}) async {
  stdout.writeln('\n===== Återanslutning av en dator =====');
  await setup(basePort: port);
  await wait(1000);
  final m = svc[mac]!;
  await m.setRect(pc, [1440, -1197, 2970, 2097]);
  await m.setRect(lap, [800, 900, 1536, 864]);
  await wait(800);
  final before = {
    for (final a in [mac, pc, lap])
      for (final b in [mac, pc, lap])
        if (a != b) '$a>$b': svc[a]!.pairs[b]?.rect,
  };
  final m0 = logMark();
  // The laptop drops off and comes back (e.g. sleep).
  svc[lap]!.setEnabled(mac, false);
  svc[lap]!.setEnabled(pc, false);
  await wait(300);
  svc[lap]!.setEnabled(mac, true);
  svc[lap]!.setEnabled(pc, true);
  // The lower id dials on tick (2 s).
  await until(
    () =>
        svc[lap]!.peer(mac).ready &&
        svc[lap]!.peer(pc).ready &&
        svc[pc]!.peer(lap).ready,
    'datorn återansluten',
    ms: 6000,
  );
  await wait(1000);
  for (final k in before.keys) {
    final a = k.substring(0, 4), b = k.substring(5);
    check(
      near(svc[a]!.pairs[b]?.rect, before[k], 2),
      '${names[a]}:s placering av ${names[b]} oförändrad '
      '(${f(before[k])} → ${f(svc[a]!.pairs[b]?.rect)})',
    );
  }
  dumpLogs(m0);

  // PC restarts with its VDD on: its screens briefly change (e.g. Windows
  // shows the VDD as a third screen while it is being created).
  final m1 = logMark();
  final saved = be[pc]!.screenList;
  be[pc]!.screenList = [
    ...saved,
    [2970, 0, 1440, 900],
  ];
  be[pc]!.fire({'t': 'screens'});
  await wait(500);
  be[pc]!.screenList = saved;
  be[pc]!.fire({'t': 'screens'});
  await wait(800);
  dump('efter att PC:ns skärmar ändrats och ändrats tillbaka');
  check(consistent(mac, pc), 'Mac och PC överens efter skärmändring');
  check(
    near(svc[mac]!.pairs[pc]?.rect, before['$mac>$pc'], 2),
    'Macens placering av PC återställd (${f(svc[mac]!.pairs[pc]?.rect)})',
  );
  check(
    near(svc[lap]!.pairs[pc]?.rect, before['$lap>$pc'], 2),
    'datorns placering av PC återställd (${f(svc[lap]!.pairs[pc]?.rect)})',
  );
  dumpLogs(m1);
  await teardown();
}

Future<void> scenarioPcVirtual({required int port}) async {
  stdout.writeln('\n===== PC med VDD som ställföreträdare för Macen =====');
  await setup(basePort: port, pcVirtual: true);
  await wait(1500);
  final p = svc[pc]!;
  dump('PC med virtuellt läge');
  stdout.writeln('  PC virtualScreens: ${p.virtualScreens}');
  check(
    p.virtualPeer == mac,
    'VDD står för Macen (är ${names[p.virtualPeer]})',
  );
  final m0 = logMark();
  for (var i = 0; i < 3; i++) {
    be[pc]!.fire({'t': 'screens'});
    await wait(300);
  }
  var n = countLog(pc, m0, 'placering') + countLog(mac, m0, 'placering');
  check(n == 0, 'inga placeringsändringar av skärmhändelser ($n)');
  dumpLogs(m0);
  await teardown();
}

Future<void> scenarioChain({required int port}) async {
  stdout.writeln('\n===== Kedja på Macen: Mac | dator | PC =====');
  await setup(basePort: port);
  await wait(1000);
  final m = svc[mac]!;
  final mk = logMark();
  await m.setRect(pc, [-765, 900, 2970, 2097]); // out of the way, below
  await m.setRect(lap, [1440, 18, 1536, 864]);
  // PC right of the laptop: its main screen level with the laptop.
  await m.setRect(pc, [2976, 18 - 1017 + 0, 2970, 2097]);
  await wait(800);
  dump('kedja');
  dumpLogs(mk);
  check(consistent(mac, lap), 'Mac och dator överens');
  check(consistent(mac, pc), 'Mac och PC överens');
  check(
    svc[pc]!.log.every((l) => !l.contains('MacBookPros är ogiltig')),
    'PC godtar Macens placering (rör datorn, inte Macen)',
  );
  // Mac → laptop → PC with the Mac's mouse.
  be[m.myId]!.fire({'t': 'edge', 'x': 1442.0, 'y': 400.0, 'src': 'local'});
  await until(() => m.target == lap, 'Mac → dator');
  await pushInjected(lap, 1537, 400);
  await until(
    () => m.target == pc && svc[pc]!.role == KvmRole.controlled,
    'dator → PC',
  );
  // PC's own mouse: left edge should reach the laptop, not the Mac.
  await pushInjected(pc, -1, 400);
  await pushInjected(lap, -1, 400);
  await until(() => m.role == KvmRole.idle, 'tillbaka hem till Macen');
  final p = svc[pc]!;
  stdout.writeln(
    '  PC ser Macen ${f(p.pairs[mac]?.rect)}, datorn ${f(p.pairs[lap]?.rect)}',
  );
  be[pc]!.fire({'t': 'edge', 'x': -2.0, 'y': 400.0, 'src': 'local'});
  await until(() => p.target == lap, 'PC (egen mus) vänster → dator');
  await teardown();
}

Future<void> scenarioVddDrag({required int port}) async {
  stdout.writeln('\n===== PC: användaren drar VDD (tror den är Macen) =====');
  await setup(basePort: port, pcVirtual: true);
  await wait(1200);
  final p = svc[pc]!;
  final mk = logMark();
  // The user drags the stand-in to the left of the main screen, top aligned.
  be[pc]!.virtual = [
    [-be[pc]!.virtual[0][2], 0, be[pc]!.virtual[0][2], be[pc]!.virtual[0][3]],
  ];
  be[pc]!.fire({'t': 'screens'});
  await wait(800);
  dumpLogs(mk);
  stdout.writeln(
    '  PC ser Macen ${f(p.pairs[mac]?.rect)}, datorn ${f(p.pairs[lap]?.rect)}',
  );
  await teardown();
}

Future<void> scenarioResize({required int port}) async {
  stdout.writeln('\n===== Macen får en extra skärm till vänster =====');
  await setup(basePort: port, withPhone: false);
  await wait(1000);
  final m = svc[mac]!;
  await m.setRect(pc, [1440, -1197, 2970, 2097]); // user-placed
  await m.setRect(lap, [-1536, 18, 1536, 864]);
  await wait(500);
  final mk = logMark();
  be[mac]!.screenList = [
    [0, 0, 1440, 900],
    [-1920, 0, 1920, 1080],
  ];
  be[mac]!.fire({'t': 'screens'});
  await wait(1500);
  dump('efter ny Mac-skärm');
  dumpLogs(mk);
  check(
    svc[pc]!.pairs[mac]?.rect != null,
    'PC har fortfarande en placering för Macen',
  );
  check(consistent(mac, pc), 'Mac och PC överens');
  await teardown();
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty && args.first == 'resize')
    await scenarioResize(port: 48970);
  if (args.isNotEmpty && args.first == 'chain')
    await scenarioChain(port: 48950);
  if (args.isNotEmpty && args.first == 'vdd')
    await scenarioVddDrag(port: 48960);
  final only = args.isEmpty ? null : args.first;
  if (only == null || only == 'defaults') {
    await scenarioDefaults(phoneOn: false, port: 48900);
    await scenarioDefaults(phoneOn: true, port: 48910);
  }
  if (only == null || only == 'ring') await scenarioRing(port: 48920);
  if (only == null || only == 'reconnect') await scenarioReconnect(port: 48930);
  if (only == null || only == 'virtual') await scenarioPcVirtual(port: 48940);
  stdout.writeln(failures == 0 ? '\nALLT OK' : '\n$failures FEL');
  exit(failures == 0 ? 0 : 1);
}
