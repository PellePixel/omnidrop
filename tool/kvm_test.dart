// Headless test of shared mouse/keyboard: two KvmService instances (one
// pretending to be a Mac, one Windows) with fake screens, over real TCP.
// Usage: dart run tool/kvm_test.dart
import 'dart:async';
import 'dart:io';

import 'package:omnidrop/core/kvm.dart';
import 'package:omnidrop/core/secure_link.dart';

class FakeBackend implements InputBackend {
  FakeBackend(this.name);
  final String name;
  final calls = <String>[];
  final _ev = StreamController<Map<String, dynamic>>.broadcast();
  void fire(Map<String, dynamic> e) => _ev.add(e);

  @override
  Stream<Map<String, dynamic>> get events => _ev.stream;
  @override
  Future<bool> start() async => true;
  @override
  Future<List<List<double>>> screens() async => [
    [0, 0, 1920, 1080],
  ];
  @override
  Future<void> arm(Set<String> sides) async =>
      calls.add('arm ${sides.join(',')}');
  @override
  Future<void> stopRemote(String side, double pos) async =>
      calls.add('stopRemote $side ${pos.toStringAsFixed(2)}');
  @override
  Future<void> warpEdge(String side, double pos) async =>
      calls.add('warpEdge $side ${pos.toStringAsFixed(2)}');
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
  final ma = FakeBackend('mac'), mb = FakeBackend('win');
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
    () => mb.calls.contains('arm left'),
    'PC:n bevakar sin vänsterkant',
  );

  // 2. Mac cursor goes off the right edge → PC cursor appears at its left.
  ma.fire({'t': 'edge', 'side': 'right', 'pos': 0.4, 'src': 'local'});
  await until(
    () => mb.calls.contains('warpEdge left 0.40'),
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
    () => ma.calls.contains('stopRemote right 0.70'),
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
    () => ma.calls.contains('warpEdge right 0.20'),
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

  // 7. An unpaired / wrong-key device is rejected.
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

  // 8. Disconnect while controlling: cursor must come back.
  mb.fire({'t': 'edge', 'side': 'left', 'pos': 0.5, 'src': 'local'});
  await until(() => b.role == KvmRole.controlling, 'PC styr igen');
  mb.calls.clear();
  await a.stop();
  await until(
    () => mb.calls.any((c) => c.startsWith('stopRemote left')),
    'tappad anslutning ger tillbaka pekaren',
  );

  await b.stop();
  stdout.writeln(failures == 0 ? '\nALLT OK' : '\n$failures FEL');
  exit(failures == 0 ? 0 : 1);
}
