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

  await s.stop();
  await r.stop();
  await tmp.delete(recursive: true);
  stdout.writeln(failures == 0 ? 'ALLT OK' : '$failures FEL');
  exit(failures == 0 ? 0 : 1);
}
