import 'dart:io';

import 'package:omnidrop/core/messages.dart';
import 'package:omnidrop/core/transfer.dart';

/// Text messages straight between two devices over the transfer port.
Future<void> main(List<String> args) async {
  final dir = await Directory.systemTemp.createTemp('omnidrop-msg');
  var failures = 0;
  void check(bool ok, String what) {
    stdout.writeln('${ok ? '✓' : '✗'} $what');
    if (!ok) failures++;
  }

  final b = Messenger(
    myId: 'bbb',
    myName: () => 'PC',
    file: File('${dir.path}/b.json'),
  );
  final node = Node(
    id: 'bbb',
    name: 'PC',
    downloadDir: dir.path,
    onOffer: (_) async => false,
    port: 0,
  )..onMessage = b.receive;
  await node.start();

  final a = Messenger(
    myId: 'aaa',
    myName: () => 'Mac',
    file: File('${dir.path}/a.json'),
  );
  final got = b.received.first;
  final m = await a.send(
    peer: 'bbb',
    peerName: 'PC',
    address: InternetAddress.loopbackIPv4,
    port: node.port,
    text: 'Hej från Macen 👋',
  );
  final r = await got.timeout(const Duration(seconds: 3));
  check(r.text == 'Hej från Macen 👋', 'meddelandet kommer fram, med emoji');
  check(r.peer == 'aaa' && r.peerName == 'Mac', 'med vem det är från');
  check(m.delivered && !m.failed, 'avsändaren ser att det levererats');
  check(b.unread['aaa'] == 1, 'olästa räknas');
  b.markRead('aaa');
  check(b.totalUnread == 0, 'och nollställs när det läses');

  // Same message again (e.g. retried): shown once.
  b.receive({'id': m.id, 'from': 'aaa', 'name': 'Mac', 'text': m.text});
  check(b.withPeer('aaa').length == 1, 'samma meddelande visas bara en gång');

  // Saved and loaded again.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  final b2 = Messenger(
    myId: 'bbb',
    myName: () => 'PC',
    file: File('${dir.path}/b.json'),
  );
  await b2.load();
  check(b2.withPeer('aaa').length == 1, 'historiken sparas');

  // Someone on the network pretending to be a paired device: refused.
  b.isPaired = (id) => id == 'ccc';
  final before = b.messages.length;
  final spoof = await a.send(
    peer: 'bbb',
    peerName: 'PC',
    address: InternetAddress.loopbackIPv4,
    port: node.port,
    text: 'jag är ccc',
  );
  check(spoof.delivered, 'vanligt meddelande går fram');
  b.receive({'id': 'x', 'from': 'ccc', 'name': 'Falsk', 'text': 'hej'});
  check(
    b.messages.length == before + 1 && b.withPeer('ccc').isEmpty,
    'okrypterat meddelande i en ihopkopplad enhets namn avvisas',
  );
  b.receive({
    'id': 'y',
    'from': 'ccc',
    'name': 'Äkta',
    'text': 'hej',
    'secure': true,
  });
  check(
    b.withPeer('ccc').length == 1,
    'samma enhet över krypterad länk går fram',
  );
  // Paired devices never get plain TCP, even if the link is down.
  a.isPaired = (id) => id == 'bbb';
  final noPlain = await a.send(
    peer: 'bbb',
    peerName: 'PC',
    address: InternetAddress.loopbackIPv4,
    port: node.port,
    text: 'hemligt',
  );
  check(noPlain.failed, 'till ihopkopplad enhet utan länk: aldrig okrypterat');
  a.isPaired = (_) => false;
  check(
    !b.receive({'id': 'z', 'from': 'q', 'text': 'x' * (Messenger.maxText + 1)}),
    'jättelånga meddelanden avvisas',
  );

  // Nobody there: reported as not delivered.
  final dead = await a.send(
    peer: 'zzz',
    peerName: 'Borta',
    address: InternetAddress.loopbackIPv4,
    port: 1,
    text: 'hallå?',
  );
  check(dead.failed, 'enhet som inte svarar: inte levererat');

  await node.stop();
  await dir.delete(recursive: true);
  stdout.writeln(failures == 0 ? 'ALLT OK' : '$failures FEL');
  exit(failures == 0 ? 0 : 1);
}
