// Finds a running OmniDrop app via discovery and sends it a file.
import 'dart:io';

import 'package:omnidrop/core/discovery.dart';
import 'package:omnidrop/core/transfer.dart';

Future<void> main(List<String> a) async {
  final file = File(a.first);
  final node = Node(
    id: 'e2e',
    name: 'Testskript',
    downloadDir: Directory.systemTemp.path,
    onOffer: (_) async => false,
    port: 0,
  );
  await node.start();
  final d = Discovery(
    id: 'e2e',
    name: 'Testskript',
    tcpPort: node.port,
    udpPort: 0,
  );
  await d.start();
  d.probe(InternetAddress.loopbackIPv4);
  for (var i = 0; i < 50 && d.peers.isEmpty; i++) {
    d.probe(InternetAddress('127.0.0.1'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  if (d.peers.isEmpty) {
    stdout.writeln('hittade ingen app');
    exit(1);
  }
  final p = d.peers.values.first;
  stdout.writeln(
    'hittade "${p.name}" (${p.os}) på ${p.address.address}:${p.port}',
  );
  final t = node.send(p.address, p.port, [
    FileEntry(
      relPath: 'e2e-test.bin',
      size: file.lengthSync(),
      localPath: file.path,
    ),
  ], peerName: p.name);
  while (t.status == TransferStatus.waiting ||
      t.status == TransferStatus.running) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  stdout.writeln(
    '${t.status} ${t.error ?? ''} på ${t.elapsed.inMilliseconds} ms',
  );
  exit(t.status == TransferStatus.done ? 0 : 1);
}
