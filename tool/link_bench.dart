// How long the main isolate stalls while big pictures go over a link.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:omnidrop/core/secure_link.dart';

Future<void> main() async {
  final key = List<int>.generate(32, (i) => i);
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final accepted = Completer<SecureLink>();
  server.listen((s) async {
    accepted.complete(
      await SecureLink.accept(
        s,
        myId: 'b',
        myName: 'B',
        myOs: 'x',
        lookup: (_) => key,
        confirm: (_) async => false,
      ),
    );
  });
  final a = await SecureLink.connect(
    host: InternetAddress.loopbackIPv4,
    port: server.port,
    myId: 'a',
    myName: 'A',
    myOs: 'x',
    expectPeerId: 'b',
    lookup: (_) => key,
    confirm: (_) async => false,
  );
  final b = await accepted.future;
  var worst = 0;
  var last = DateTime.now();
  final t = Timer.periodic(const Duration(milliseconds: 2), (_) {
    final now = DateTime.now();
    final gap = now.difference(last).inMilliseconds;
    if (gap > worst) worst = gap;
    last = now;
  });
  final pic = Uint8List(300 * 1024);
  final sw = Stopwatch()..start();
  for (var i = 0; i < 30; i++) {
    unawaited(a.send({'t': 'frame'}, bin: pic));
    final m = await b.receive();
    if ((m!['bin'] as Uint8List).length != pic.length) throw 'fel';
  }
  t.cancel();
  stdout.writeln(
    '30 bilder à 300 kB: ${sw.elapsedMilliseconds} ms, '
    'längsta stopp i huvudtråden: $worst ms',
  );
  exit(0);
}
