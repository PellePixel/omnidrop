// Headless test of shared mouse/keyboard: two KvmService instances (one
// pretending to be a Mac, one Windows) with fake screens, over real TCP.
// Usage: dart run tool/kvm_test.dart
import 'dart:async';
import 'dart:io';

import 'package:omnidrop/core/kvm.dart';
import 'package:omnidrop/core/secure_link.dart';

class FakeBackend implements InputBackend {
  FakeBackend(this.name, this.size);
  final String name;
  final List<double> size;
  bool ok = true; // false = like a Mac without the Accessibility permission
  final calls = <String>[];
  final _ev = StreamController<Map<String, dynamic>>.broadcast();
  void fire(Map<String, dynamic> e) => _ev.add(e);

  @override
  Stream<Map<String, dynamic>> get events => _ev.stream;
  @override
  Future<bool> start() async => ok;
  @override
  Future<Map<String, dynamic>> debug() async => {};
  @override
  Future<void> placeVirtual(double x, double y) async {
    calls.add('placeVirtual ${x.round()},${y.round()}');
    if (virtual != null) virtual = [x, y, virtual![2], virtual![3]];
  }

  @override
  Future<List<List<double>>> screens() async => [
    [0, 0, ...size],
  ];
  @override
  Future<void> arm(Map<String, List<double>> edges) async => calls.add(
    'arm ${edges.entries.map((e) => '${e.key} ${e.value.map((v) => v.toStringAsFixed(2)).join('-')}').join(',')}',
  );
  @override
  Future<void> stopRemote(String side, double pos) async =>
      calls.add('stopRemote $side ${pos.toStringAsFixed(2)}');
  @override
  Future<void> warpEdge(String side, double pos) async =>
      calls.add('warpEdge $side ${pos.toStringAsFixed(2)}');
  List<double>? virtual;
  @override
  Future<List<double>?> virtualScreen() async => virtual;
  @override
  Future<bool> setVirtual({
    required bool enable,
    double w = 0,
    double h = 0,
    String name = '',
    String? monitor,
  }) async {
    calls.add('setVirtual $enable ${w.round()}x${h.round()}');
    virtual = enable ? [size[0], 0, w, h] : null; // macOS puts it to the right
    return true;
  }

  @override
  Future<List<Map<String, dynamic>>> monitors() async => [];
  @override
  Future<void> move(double dx, double dy) async => calls.add('move $dx $dy');
  @override
  Future<void> button(int b, bool down) async => calls.add('button $b $down');
  @override
  Future<void> wheel(double dx, double dy) async => calls.add('wheel $dx $dy');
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

Future<void> main() async {
  final ma = FakeBackend('mac', [1512, 982]); // MacBook
  final mb = FakeBackend('win', [1920, 1080]); // PC
  String? codeA, codeB;
  String? clipB;
  late KvmService a, b;
  a = KvmService(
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
  );
  b = KvmService(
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
  );
  await a.start();
  await b.start();

  // 1. Pairing: PC placed to the right of the Mac.
  await a.pairWith('bbb', InternetAddress.loopbackIPv4, 'right');
  await until(
    () => b.connected && a.connected,
    'båda anslutna efter parkoppling',
  );
  check(codeA != null && codeA == codeB, 'samma kod visas på båda ($codeA)');
  await until(
    () => b.pairs['aaa']?.side == 'left',
    'PC:n vet att Macen är till vänster',
  );
  await until(
    () => mb.calls.contains('arm left 0.05-0.95'),
    'PC:n bevakar sin vänsterkant',
  );

  // 2. Mac cursor goes off the right edge → PC cursor appears at its left.
  ma.fire({'t': 'edge', 'side': 'right', 'pos': 0.4, 'src': 'local'});
  await until(
    () => mb.calls.contains('warpEdge left 0.41'),
    'pekaren dyker upp på PC:ns vänsterkant',
  );
  check(
    a.role == KvmRole.controlling && b.role == KvmRole.controlled,
    'Macen styr PC:n',
  );
  await until(() => clipB == 'hej från Mac', 'urklipp följer med');

  // 3. Motion, clicks, scroll and ⌘C → Ctrl+C.
  ma.fire({'t': 'move', 'dx': 5.0, 'dy': -3.0});
  ma.fire({'t': 'btn', 'b': 0, 'd': true});
  ma.fire({'t': 'btn', 'b': 0, 'd': false});
  ma.fire({'t': 'wheel', 'dx': 0.0, 'dy': 12.0});
  ma.fire({'t': 'key', 'code': 0x37, 'd': true}); // ⌘
  ma.fire({'t': 'key', 'code': 0x08, 'd': true}); // C
  ma.fire({'t': 'key', 'code': 0x08, 'd': false});
  ma.fire({'t': 'key', 'code': 0x37, 'd': false});
  await until(() => mb.calls.contains('move 5.0 -3.0'), 'rörelse kommer fram');
  await until(() => mb.calls.contains('button 0 false'), 'klick kommer fram');
  await until(() => mb.calls.contains('wheel 0.0 12.0'), 'scroll kommer fram');
  await until(
    () => mb.calls.contains('key 0x1d true'),
    '⌘ blir Ctrl på Windows',
  );
  await until(() => mb.calls.contains('key 0x2e true'), 'C blir rätt scancode');

  // 4. Hold a key, then go back: the PC must release it (no stuck keys).
  ma.fire({'t': 'key', 'code': 0x38, 'd': true}); // Shift held
  await until(
    () => mb.calls.contains('key 0x2a true'),
    'Shift hålls nere på PC:n',
  );
  mb.calls.clear();
  mb.fire({'t': 'edge', 'side': 'left', 'pos': 0.7, 'src': 'inject'});
  await until(
    () => ma.calls.contains('stopRemote right 0.72'),
    'tillbaka på Macens högerkant, samma höjd',
  );
  check(
    mb.calls.contains('key 0x2a false'),
    'PC:n släpper Shift när musen lämnar',
  );
  check(a.role == KvmRole.idle && b.role == KvmRole.idle, 'båda viloläge');

  // 5. The other way round: PC mouse into the Mac, Ctrl+C → ⌘C.
  mb.fire({'t': 'edge', 'side': 'left', 'pos': 0.2, 'src': 'local'});
  await until(
    () => ma.calls.contains('warpEdge right 0.17'),
    'PC → Mac fungerar',
  );
  mb.fire({'t': 'key', 'code': 0x1D, 'd': true}); // Ctrl
  await until(() => ma.calls.contains('key 0x37 true'), 'Ctrl blir ⌘ på Macen');

  // 6. Emergency exit on the PC (Esc ×3) releases the Mac's held keys.
  ma.calls.clear();
  mb.fire({'t': 'exit'});
  await until(
    () => ma.calls.contains('key 0x37 false'),
    'nödutgång släpper hållna tangenter',
  );

  // 7. Custom placement: PC moved down so it only touches the lower half
  // of the Mac's right edge. The PC must get the mirror image.
  await a.setLayout('right', 0.5, 1.0);
  await until(
    () => ma.calls.contains('arm right 0.50-1.00'),
    'Macen bevakar bara nedre halvan av kanten',
  );
  await until(
    () => b.pairs['aaa']!.start == -1.0 && b.pairs['aaa']!.end == 1.0,
    'PC:n får spegelvänd placering',
  );
  ma.fire({'t': 'edge', 'side': 'right', 'pos': 0.75, 'src': 'local'});
  await until(
    () => mb.calls.contains('warpEdge left 0.50'),
    '3/4 ner på Macen blir mitten på PC:n',
  );
  mb.fire({'t': 'edge', 'side': 'left', 'pos': 0.0, 'src': 'inject'});
  await until(
    () => ma.calls.contains('stopRemote right 0.50'),
    'PC:ns överkant leder tillbaka till Macens mitt',
  );

  // 8. Virtual display: the Mac creates a stand-in the size of the PC, the
  // user drags it in System Settings, and both computers follow.
  await a.setVirtualMode(true);
  await until(
    () => ma.calls.contains('setVirtual true 1920x1080'),
    'Macen skapar en virtuell skärm i PC:ns storlek',
  );
  // Step 7 put the PC at the lower half of the Mac's right edge: the new
  // virtual display must be moved there instead of macOS' default spot.
  await until(
    () => ma.calls.contains('placeVirtual 1512,491'),
    'virtuella skärmen placeras där PC:n redan står',
  );
  check(a.activePair!.side == 'right', 'befintlig placering behålls');
  ma.virtual = [
    -1920,
    982 - 1080,
    1920,
    1080,
  ]; // dragged to the left, bottom-aligned
  ma.fire({'t': 'screens'});
  await until(
    () => a.activePair!.side == 'left' && b.pairs['aaa']!.side == 'right',
    'flytt i Systeminställningar syns på båda datorerna',
  );
  check(
    (a.activePair!.end - 1).abs() < 0.001,
    'nederkanterna i linje (${a.activePair!.start.toStringAsFixed(3)}–${a.activePair!.end.toStringAsFixed(3)})',
  );
  await a.setVirtualMode(false);
  await until(
    () => ma.calls.contains('setVirtual false 0x0'),
    'virtuell skärm tas bort när den stängs av',
  );

  // 9. An unpaired / wrong-key device is rejected.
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
  check(err != null, 'okänd enhet nekas ($err)');
  check(b.activePeer == 'aaa' && b.connected, 'den riktiga länken lever kvar');

  // 10. Disconnect while controlling: cursor must come back.
  final pcSide = b.pairs['aaa']!.side; // moved by step 8
  mb.fire({'t': 'edge', 'side': pcSide, 'pos': 0.5, 'src': 'local'});
  await until(() => b.role == KvmRole.controlling, 'PC styr igen');
  mb.calls.clear();
  await a.stop();
  await until(
    () => mb.calls.any((c) => c.startsWith('stopRemote $pcSide')),
    'tappad anslutning ger tillbaka pekaren',
  );

  // 11. A Mac without permission: it still shows its real size, but the PC
  // must never hand the mouse over to it.
  final mc = FakeBackend('mac2', [1440, 900])..ok = false;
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
  await b.pairWith('ccc', InternetAddress.loopbackIPv4, 'right');
  await until(
    () => b.peerScreens.isNotEmpty && b.peerScreens[0][2] == 1440,
    'Macens riktiga storlek kommer fram trots saknad behörighet',
  );
  check(!b.peerReady, 'PC:n vet att Macen inte kan ta emot musen');
  mb.calls.clear();
  mb.fire({'t': 'edge', 'side': 'right', 'pos': 0.5, 'src': 'local'});
  await until(
    () => mb.calls.contains('stopRemote right 0.50'),
    'PC:n behåller musen i stället för att tappa den',
  );
  check(b.role == KvmRole.idle, 'PC:n styr inte Macen');
  await c.stop();

  await b.stop();
  stdout.writeln(failures == 0 ? '\nALLT OK' : '\n$failures FEL');
  exit(failures == 0 ? 0 : 1);
}
