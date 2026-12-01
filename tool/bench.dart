// Loopback test: sends files between two nodes in one process and verifies
// them byte-for-byte. Usage: dart run tool/bench.dart [sizeMB]
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:omnidrop/core/transfer.dart';

Future<void> main(List<String> args) async {
  final mb = args.isEmpty ? 1024 : int.parse(args.first);
  final tmp = await Directory.systemTemp.createTemp('omnidrop_bench');
  final src = Directory('${tmp.path}/src')..createSync();
  final dst = Directory('${tmp.path}/dst')..createSync();

  final sizes = <String, int>{
    'big.bin': mb * 1024 * 1024 + 12345, // not chunk-aligned
    'empty.txt': 0,
    'mapp/liten.txt': 17,
    'mapp/under/mellan.bin': 9 * 1024 * 1024 + 1,
  };
  final rnd = Random(1);
  for (final e in sizes.entries) {
    final f = File('${src.path}/${e.key}')..parent.createSync(recursive: true);
    final sink = f.openSync(mode: FileMode.write);
    var left = e.value;
    final block = Uint8List(1 << 20);
    while (left > 0) {
      for (var i = 0; i < block.length; i += 4096) {
        block[i] = rnd.nextInt(256);
      }
      final n = min(left, block.length);
      sink.writeFromSync(block, 0, n);
      left -= n;
    }
    sink.closeSync();
  }

  final receiver = Node(
    id: 'recv',
    name: 'Mottagare',
    downloadDir: dst.path,
    onOffer: (_) async => true,
    port: 0,
  );
  await receiver.start();
  final sender = Node(
    id: 'send',
    name: 'Avsändare',
    downloadDir: tmp.path,
    onOffer: (_) async => false,
    port: 0,
  );
  await sender.start();

  final files = [
    for (final e in sizes.entries)
      FileEntry(
        relPath: e.key,
        size: e.value,
        localPath: '${src.path}/${e.key}',
      ),
  ];
  // Phase 1: start, cancel at ~40 %, so the receiver keeps a partial file.
  final t0 = sender.send(InternetAddress.loopbackIPv4, receiver.port, files);
  while (t0.progress < 0.4 && t0.status != TransferStatus.done) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  t0.cancel();
  await Future<void>.delayed(const Duration(milliseconds: 300));
  print('avbröt vid ${(t0.progress * 100).toStringAsFixed(0)} %');

  // Phase 2: send again; it should resume and skip finished chunks.
  final sw = Stopwatch()..start();
  final t = sender.send(InternetAddress.loopbackIPv4, receiver.port, files);
  await Future<void>.delayed(const Duration(milliseconds: 100));
  print('återupptog från ${(t.progress * 100).toStringAsFixed(0)} %');
  while (t.status == TransferStatus.waiting ||
      t.status == TransferStatus.running) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  sw.stop();
  // Give receiver a moment to finish renaming.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  final rt = receiver.transfers.first;
  print('sender: ${t.status} ${t.error ?? ''}');
  print('receiver: ${rt.status} ${rt.error ?? ''}');
  final total = sizes.values.reduce((a, b) => a + b);
  print(
    '${(total / 1e6).toStringAsFixed(0)} MB på '
    '${sw.elapsedMilliseconds} ms = '
    '${(total / 1e6 / sw.elapsedMilliseconds * 1000).toStringAsFixed(0)} MB/s',
  );

  var ok = t.status == TransferStatus.done && rt.status == TransferStatus.done;
  for (final k in sizes.keys) {
    final a = File('${src.path}/$k'), b = File('${dst.path}/$k');
    if (!b.existsSync() || !await _same(a, b)) {
      print('FEL: $k skiljer sig');
      ok = false;
    }
  }
  print(ok ? 'ALLT OK – filerna är identiska' : 'TEST MISSLYCKADES');
  await sender.stop();
  await receiver.stop();
  await tmp.delete(recursive: true);
  exit(ok ? 0 : 1);
}

Future<bool> _same(File a, File b) async {
  if (a.lengthSync() != b.lengthSync()) return false;
  final ra = a.openSync(), rb = b.openSync();
  try {
    while (true) {
      final x = ra.readSync(1 << 20), y = rb.readSync(1 << 20);
      if (x.length != y.length) return false;
      if (x.isEmpty) return true;
      for (var i = 0; i < x.length; i++) {
        if (x[i] != y[i]) return false;
      }
    }
  } finally {
    ra.closeSync();
    rb.closeSync();
  }
}
