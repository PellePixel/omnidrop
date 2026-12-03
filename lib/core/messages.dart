import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'wire.dart';

/// One text message, sent or received.
class Message {
  Message({
    required this.id,
    required this.peer,
    required this.peerName,
    required this.text,
    required this.mine,
    required this.time,
    this.delivered = false,
  });

  factory Message.fromJson(Map<String, dynamic> j) => Message(
    id: j['id'] as String,
    peer: j['peer'] as String,
    peerName: j['peerName'] as String? ?? '',
    text: j['text'] as String,
    mine: j['mine'] == true,
    time: DateTime.fromMillisecondsSinceEpoch(j['time'] as int),
    delivered: j['delivered'] != false,
  );

  final String id;
  final String peer; // the other device's id
  String peerName;
  final String text;
  final bool mine;
  final DateTime time;
  bool delivered;
  bool failed = false;

  Map<String, dynamic> toJson() => {
    'id': id,
    'peer': peer,
    'peerName': peerName,
    'text': text,
    'mine': mine,
    'time': time.millisecondsSinceEpoch,
    'delivered': delivered,
  };
}

/// Text messages between devices, straight from one to the other like
/// files. Paired devices get them over their encrypted link; others over
/// the transfer port.
class Messenger {
  Messenger({
    required this.myId,
    required this.myName,
    required this.file,
    this.secureSend,
  });

  final String myId;
  String Function() myName;
  final File file;

  /// Sends over the encrypted link to [peer] if there is one; returns
  /// false when there isn't.
  Future<bool> Function(String peer, Map<String, dynamic> msg)? secureSend;

  final messages = <Message>[];
  final unread = <String, int>{};
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;

  /// Every received message (for a notice in the app).
  final _received = StreamController<Message>.broadcast();
  Stream<Message> get received => _received.stream;

  /// The conversation open on screen right now (not counted as unread).
  String? open;

  static const _keep = 1000;
  final _rnd = Random();

  Future<void> load() async {
    try {
      final l = jsonDecode(await file.readAsString()) as List;
      messages.addAll([
        for (final m in l) Message.fromJson((m as Map).cast<String, dynamic>()),
      ]);
    } on Object {
      // none yet
    }
  }

  Future<void> _save() async {
    try {
      final keep = messages.length > _keep
          ? messages.sublist(messages.length - _keep)
          : messages;
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(jsonEncode([for (final m in keep) m.toJson()]));
      await tmp.rename(file.path);
    } on Object {
      // best effort
    }
  }

  List<Message> withPeer(String peer) => [
    for (final m in messages)
      if (m.peer == peer) m,
  ];

  int get totalUnread => unread.values.fold(0, (a, b) => a + b);

  void markRead(String peer) {
    if (unread.remove(peer) != null) _changes.add(null);
  }

  /// Sends [text] to the device [peer] at [address]:[port].
  Future<Message> send({
    required String peer,
    required String peerName,
    required InternetAddress? address,
    required int port,
    required String text,
  }) async {
    final m = Message(
      id: '${DateTime.now().microsecondsSinceEpoch}-${_rnd.nextInt(1 << 30)}',
      peer: peer,
      peerName: peerName,
      text: text,
      mine: true,
      time: DateTime.now(),
    );
    messages.add(m);
    _changes.add(null);
    await _deliver(m, address, port);
    return m;
  }

  /// Tries again to deliver [m].
  Future<void> retry(Message m, InternetAddress? address, int port) async {
    m.failed = false;
    _changes.add(null);
    await _deliver(m, address, port);
  }

  Future<void> _deliver(Message m, InternetAddress? address, int port) async {
    final wire = {
      'id': m.id,
      'from': myId,
      'name': myName(),
      'text': m.text,
      'time': m.time.millisecondsSinceEpoch,
    };
    var ok = false;
    try {
      ok = await secureSend?.call(m.peer, {'t': 'msg', ...wire}) ?? false;
      if (!ok && address != null) ok = await _sendTcp(address, port, wire);
    } on Object {
      ok = false;
    }
    m
      ..delivered = ok
      ..failed = !ok;
    _changes.add(null);
    await _save();
  }

  static Future<bool> _sendTcp(
    InternetAddress address,
    int port,
    Map<String, dynamic> wire,
  ) async {
    final s = await Socket.connect(
      address,
      port,
      timeout: const Duration(seconds: 5),
    );
    try {
      writeFrame(s, {'type': 'msg', ...wire});
      await s.flush();
      final reply = await SocketReader(s)
          .readFrame()
          .timeout(const Duration(seconds: 5));
      return reply?['type'] == 'msgok';
    } finally {
      s.destroy();
    }
  }

  /// A message arrived ({id, from, name, text, time}).
  void receive(Map<String, dynamic> w) {
    final id = w['id'] as String? ?? '';
    final from = w['from'] as String? ?? '';
    final text = w['text'] as String? ?? '';
    if (from.isEmpty || text.isEmpty) return;
    if (messages.any((m) => m.id == id && m.peer == from)) return; // twice
    final m = Message(
      id: id,
      peer: from,
      peerName: w['name'] as String? ?? '',
      text: text,
      mine: false,
      time: DateTime.now(),
      delivered: true,
    );
    for (final o in messages) {
      if (o.peer == from) o.peerName = m.peerName;
    }
    messages.add(m);
    if (open != from) unread[from] = (unread[from] ?? 0) + 1;
    _changes.add(null);
    _received.add(m);
    unawaited(_save());
  }
}
