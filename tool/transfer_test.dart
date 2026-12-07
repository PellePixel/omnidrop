// Edge cases of file transfer: many small files, same names, odd names,
// no leaked connections.
import 'dart:io';

import 'package:omnidrop/core/transfer.dart';
import 'package:omnidrop/core/wire.dart';

var failures = 0;
void check(bool ok, String what) {
  stdout.writeln('${ok ? '✓' : '✗'} $what');
  if (!ok) failures++;
}

Future<Transfer> run(Node s, Node r, List<FileEntry> files) async {
  final t = s.send(InternetAddress.loopbackIPv4, r.port, files);
  while (t.status == TransferStatus.waiting ||
      t.status == TransferStatus.running) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  await Future<void>.delayed(const Duration(milliseconds: 200));
  return t;
}

Future<void> main() async {
  final tmp = await Directory.systemTemp.createTemp('omnidrop-tt');
  final src = Directory('${tmp.path}/src')..createSync();
  final dst = Directory('${tmp.path}/dst')..createSync();
  final s = Node(
    id: 'aaa',
    name: 'A',
    downloadDir: src.path,
    onOffer: (_) async => false,
    port: 0,
  );
  final r = Node(
    id: 'bbb',
    name: 'B',
    downloadDir: dst.path,
    onOffer: (_) async => true,
    port: 0,
  );
  await s.start();
  await r.start();

  // 1. A folder of many small files.
  final many = <FileEntry>[];
  for (var i = 0; i < 600; i++) {
    final f = File('${src.path}/m/f$i.txt')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('fil $i');
    many.add(
      FileEntry(relPath: 'm/f$i.txt', size: f.lengthSync(), localPath: f.path),
    );
  }
  final t1 = await run(s, r, many);
  check(t1.status == TransferStatus.done, '600 små filer går fram');
  check(
    File('${dst.path}/m/f599.txt').readAsStringSync() == 'fil 599',
    'och innehållet stämmer',
  );

  // 2. Two files with the same name in one send: both kept.
  final a = File('${src.path}/c/y.txt')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('AAAA');
  final b = File('${src.path}/d/y.txt')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('BBBB');
  final t2 = await run(s, r, [
    FileEntry(relPath: 'y.txt', size: 4, localPath: a.path),
    FileEntry(relPath: 'Y.TXT', size: 4, localPath: b.path),
  ]);
  check(t2.status == TransferStatus.done, 'två filer med samma namn går fram');
  final names = dst.listSync().map((e) => e.path.split('/').last).toSet();
  check(
    names.contains('y.txt') && names.contains('Y (2).TXT'),
    'båda finns kvar (${names.where((n) => n.toLowerCase().startsWith('y')).join(', ')})',
  );

  // 3. Names Windows can't have.
  check(sanitizeRelPath('CON.txt') == '_CON.txt', 'CON blir _CON');
  check(
    sanitizeRelPath('a./b ') == 'a/b',
    'punkt och mellanslag sist tas bort',
  );
  check(sanitizeRelPath('../../etc/passwd') == 'etc/passwd', 'ingen väg ut');

  // 4. No connections left behind after many transfers.
  if (!Platform.isWindows) {
    for (var i = 0; i < 10; i++) {
      final f = File('${src.path}/l$i.txt')..writeAsStringSync('x' * 1000);
      await run(s, r, [
        FileEntry(relPath: 'l$i.txt', size: 1000, localPath: f.path),
      ]);
    }
    final res = await Process.run('lsof', [
      '-nP',
      '-a',
      '-p',
      '$pid',
      '-i',
      'TCP',
    ]);
    final open = '${res.stdout}'
        .split('\n')
        .where((l) => l.contains('TCP') && !l.contains('LISTEN'))
        .length;
    check(open == 0, 'inga anslutningar läcker ($open öppna)');
  }

  // 5. The connection breaks in the middle (Wi-Fi gone for a moment): it
  // continues by itself where it was, without asking the receiver again.
  var asked = 0;
  final dst2 = Directory('${tmp.path}/dst2')..createSync();
  final r2 = Node(
    id: 'ccc',
    name: 'C',
    downloadDir: dst2.path,
    onOffer: (_) async {
      asked++;
      return true;
    },
    port: 0,
  );
  await r2.start();
  // Paired: offers are signed, so a resume needs no new question.
  final pk = List<int>.generate(32, (i) => i);
  s.pairKey = (id) => id == 'ccc' ? pk : null;
  s.idOf = (_) => 'ccc';
  r2.pairKey = (id) => id == 'aaa' ? pk : null;
  final big = File('${src.path}/big.bin');
  final bytes = List<int>.generate(24 << 20, (i) => (i * 31) & 0xFF);
  big.writeAsBytesSync(bytes);
  // A relay that cuts every connection once 6 MB went through, then
  // refuses for 3 s.
  var through = 0;
  var cut = false;
  var down = false;
  final live = <Socket>[];
  final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  relay.listen((c) async {
    if (down) {
      c.destroy();
      return;
    }
    final up = await Socket.connect(InternetAddress.loopbackIPv4, r2.port);
    live
      ..add(c)
      ..add(up);
    c.listen(
      (d) {
        through += d.length;
        up.add(d);
        if (!cut && through > 6 << 20) {
          cut = true;
          down = true;
          for (final x in live) {
            x.destroy();
          }
          Future<void>.delayed(const Duration(seconds: 3), () => down = false);
        }
      },
      onDone: up.destroy,
      onError: (_) => up.destroy(),
    );
    up.listen(c.add, onDone: c.destroy, onError: (_) => c.destroy());
  });
  final t5 = s.send(InternetAddress.loopbackIPv4, relay.port, [
    FileEntry(relPath: 'big.bin', size: bytes.length, localPath: big.path),
  ]);
  var sawRetry = false;
  final until = DateTime.now().add(const Duration(seconds: 60));
  while ((t5.status == TransferStatus.waiting ||
          t5.status == TransferStatus.running) &&
      DateTime.now().isBefore(until)) {
    if (t5.retrying != null) sawRetry = true;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  await Future<void>.delayed(const Duration(milliseconds: 300));
  check(cut, 'anslutningen bröts mitt i');
  check(sawRetry, 'den försöker igen av sig själv');
  check(t5.status == TransferStatus.done, 'och blir klar (${t5.error ?? ''})');
  final got = File('${dst2.path}/big.bin');
  check(
    got.existsSync() && got.lengthSync() == bytes.length,
    'hela filen kom fram',
  );
  check(asked == 1, 'mottagaren tillfrågades bara en gång ($asked)');
  check(
    r2.transfers.where((x) => x.id == t5.id).length == 1,
    'en rad hos mottagaren, inte en per försök',
  );
  await relay.close();

  // 6. Someone posing as the paired device (wrong key): refused.
  var asked6 = 0;
  final r3 = Node(
    id: 'ddd',
    name: 'D',
    downloadDir: dst2.path,
    onOffer: (_) async {
      asked6++;
      return true;
    },
    port: 0,
  );
  await r3.start();
  r3.pairKey = (id) => id == 'aaa' ? pk : null;
  s.pairKey = (_) => List<int>.filled(32, 9); // not the real one
  s.idOf = (_) => 'ddd';
  final t6 = await run(s, r3, [
    FileEntry(relPath: 'y.txt', size: 4, localPath: a.path),
  ]);
  check(
    t6.status != TransferStatus.done && asked6 == 0,
    'en som utger sig för att vara den parkopplade enheten nekas',
  );
  await r3.stop();
  await r2.stop();

  await s.stop();
  await r.stop();
  await tmp.delete(recursive: true);
  stdout.writeln(failures == 0 ? 'ALLT OK' : '$failures FEL');
  exit(failures == 0 ? 0 : 1);
}
