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

  factory Message.fromJson(Map<String, dynamic> j) {
    final m = Message(
      id: j['id'] as String,
      peer: j['peer'] as String,
      peerName: j['peerName'] as String? ?? '',
      text: j['text'] as String,
      mine: j['mine'] == true,
      time: DateTime.fromMillisecondsSinceEpoch(j['time'] as int),
      delivered: j['delivered'] != false,
    );
    // Not delivered before the app closed: offer to try again.
    if (m.mine && !m.delivered) m.failed = true;
    return m;
  }

  final String id;
  final String peer; // the other device's id
  String peerName;
  final String text;
  final bool mine;
  final DateTime time;
  bool delivered;
  bool failed = false;

  /// Why it didn't go (shown under it).
  String? why;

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

  /// Sends over the encrypted link to [peer] if there is one and waits for
  /// the receipt; false when there is no link or no receipt.
  Future<bool> Function(String peer, Map<String, dynamic> msg)? secureSend;

  /// Whether [peer] is paired: then only the encrypted link may be used,
  /// never plain TCP (and plain messages claiming to be it are refused).
  bool Function(String peer) isPaired = (_) => false;

  final messages = <Message>[];
  final unread = <String, int>{};
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;

  /// Every received message (for a notice in the app).
  final _received = StreamController<Message>.broadcast();
  Stream<Message> get received => _received.stream;

  /// Conversations open on screen right now (not counted as unread).
  final _open = <String, int>{};
  bool isOpen(String peer) => (_open[peer] ?? 0) > 0;
  void opened(String peer) => _open[peer] = (_open[peer] ?? 0) + 1;
  void closed(String peer) {
    final n = (_open[peer] ?? 1) - 1;
    n <= 0 ? _open.remove(peer) : _open[peer] = n;
  }

  /// Longest text accepted (a message is not a file).
  static const maxText = 64 * 1024;

  static const _keep = 1000;
  final _rnd = Random();

  Future<void> load() async {
    if (!await file.exists()) return;
    List l;
    try {
      l = jsonDecode(await file.readAsString()) as List;
    } on Object {
      // Unreadable: keep it aside instead of overwriting the history.
      try {
        await file.rename('${file.path}.bad');
      } on Object {
        // leave it
      }
      return;
    }
    for (final m in l) {
      try {
        messages.add(Message.fromJson((m as Map).cast<String, dynamic>()));
      } on Object {
        // one broken entry doesn't cost the rest
      }
    }
    _trim();
  }

  void _trim() {
    if (messages.length > _keep) {
      messages.removeRange(0, messages.length - _keep);
    }
  }

  // Saves run one after another, never two writing the same file.
  Future<void> _saving = Future.value();
  bool _saveQueued = false;

  Future<void> _save() {
    if (_saveQueued) return _saving; // the queued one includes this change
    _saveQueued = true;
    return _saving = _saving.then((_) async {
      _saveQueued = false;
      try {
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(
          jsonEncode([for (final m in messages) m.toJson()]),
        );
        await tmp.rename(file.path);
      } on Object {
        // best effort
      }
    });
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
    _trim();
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
    } on Object {
      ok = false;
    }
    // Paired devices only ever over the encrypted link.
    if (!ok && address != null && !isPaired(m.peer)) {
      try {
        ok = await _sendTcp(address, port, wire);
      } on Object {
        ok = false;
      }
    }
    m
      ..delivered = ok
      ..failed = !ok
      ..why = ok
          ? null
          : isPaired(m.peer)
          ? 'Inte ansluten. Ihopkopplade enheter får meddelanden krypterat: '
                'slå på enheten under musikonen.'
          : 'Enheten svarade inte.';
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

  /// A message arrived ({id, from, name, text, time, secure}). Returns
  /// false if refused.
  bool receive(Map<String, dynamic> w) {
    final id = w['id'] as String? ?? '';
    final from = w['from'] as String? ?? '';
    final text = w['text'] as String? ?? '';
    if (from.isEmpty || text.isEmpty || text.length > maxText) return false;
    // Someone on the network claiming to be a paired device: those only
    // write over their encrypted link.
    if (w['secure'] != true && isPaired(from)) return false;
    if (messages.any((m) => m.id == id && m.peer == from)) return true; // twice
    final m = Message(
      id: id,
      peer: from,
      peerName: w['name'] as String? ?? '',
      text: text,
      mine: false,
      time: DateTime.now(),
      delivered: true,
    );
    // Names only from devices that proved who they are.
    if (w['secure'] == true) {
      for (final o in messages) {
        if (o.peer == from) o.peerName = m.peerName;
      }
    }
    messages.add(m);
    _trim();
    if (!isOpen(from)) unread[from] = (unread[from] ?? 0) + 1;
    _changes.add(null);
    _received.add(m);
    unawaited(_save());
    return true;
  }
}
