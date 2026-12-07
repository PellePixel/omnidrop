import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'wire.dart';

enum TransferStatus { waiting, running, done, failed, declined, cancelled }

enum Direction { send, receive }

class FileEntry {
  FileEntry({
    required this.relPath,
    required this.size,
    this.localPath,
    this.modified,
  });
  final String relPath;
  final int size;
  final String? localPath; // sender side only

  /// When the file was last changed (ms). Part of the resume key: a file
  /// edited without changing size must not be finished with old pieces.
  int? modified;

  Map<String, dynamic> toJson() {
    var m = modified;
    if (m == null && localPath != null) {
      try {
        m = File(localPath!).lastModifiedSync().millisecondsSinceEpoch;
      } on Object {
        m = null;
      }
    }
    return {'path': relPath, 'size': size, 'mtime': ?m};
  }
}

/// Observable state of one transfer (either direction).
class Transfer {
  Transfer({
    required this.id,
    required this.direction,
    required this.peerName,
    required this.files,
  }) : totalBytes = files.fold(0, (a, f) => a + f.size);

  final String id;
  final Direction direction;
  final String peerName;
  final List<FileEntry> files;
  final int totalBytes;
  int bytesDone = 0;
  TransferStatus status = TransferStatus.waiting;
  String? error;
  String? savedTo;

  /// The connection broke and it is trying again (continues where it was).
  String? retrying;
  final _sw = Stopwatch();
  final _samples = <(int, int)>[]; // (ms, bytes) for moving speed average

  void Function()? _cancel;

  String get title => files.length == 1
      ? files.first.relPath.split('/').last
      : '${files.length} filer';

  double get progress => totalBytes == 0 ? 1 : bytesDone / totalBytes;

  /// Bytes per second over the last ~2 seconds.
  double get speed {
    if (_samples.length < 2) return 0;
    final a = _samples.first, b = _samples.last;
    final ms = b.$1 - a.$1;
    return ms <= 0 ? 0 : (b.$2 - a.$2) * 1000 / ms;
  }

  Duration get elapsed => _sw.elapsed;

  void _start() {
    status = TransferStatus.running;
    _sw.start();
  }

  void _sample() {
    final now = _sw.elapsedMilliseconds;
    _samples.add((now, bytesDone));
    while (_samples.length > 2 && now - _samples.first.$1 > 2000) {
      _samples.removeAt(0);
    }
  }

  void _finish(TransferStatus s, [String? err]) {
    if (status == TransferStatus.done ||
        status == TransferStatus.failed ||
        status == TransferStatus.cancelled ||
        status == TransferStatus.declined) {
      return;
    }
    status = s;
    error = err;
    retrying = null;
    _sw.stop();
  }

  void cancel() => _cancel?.call();
}

class IncomingOffer {
  IncomingOffer(
    this.transfer,
    this.senderId,
    this.remote, {
    this.verified = false,
  });
  final Transfer transfer;
  final String senderId;
  final InternetAddress remote;

  /// Signed with the pairing key of [senderId]: really that device. False:
  /// anyone on the network (who says who they are), or an older version.
  final bool verified;
}

/// Decides whether to accept an incoming offer.
typedef OfferHandler = Future<bool> Function(IncomingOffer offer);

/// A peer node: TCP server for receiving plus client for sending.
class Node {
  /// The pairing key shared with a paired device (null: not paired):
  /// offers to and from it are signed with it.
  List<int>? Function(String peerId)? pairKey;

  /// Which paired device is at [a] (to sign an offer sent there).
  String? Function(InternetAddress a)? idOf;

  static final _hmac = Hmac.sha256();

  /// Proof that an offer comes from [from] and is unchanged: HMAC under a
  /// key derived from the pairing key.
  static Future<String> offerAuth(
    List<int> pairKey,
    String tid,
    String from,
    String filesJson,
  ) async {
    final k = await _hmac.calculateMac(
      utf8.encode('omnidrop offer v1'),
      secretKey: SecretKey(pairKey),
    );
    final mac = await _hmac.calculateMac(
      utf8.encode('$tid|$from|$filesJson'),
      secretKey: SecretKey(k.bytes),
    );
    return base64Encode(mac.bytes);
  }

  Node({
    required this.id,
    required this.name,
    required this.downloadDir,
    required this.onOffer,
    this.port = kTcpPort,
  });

  final String id;
  String name;
  String downloadDir;
  OfferHandler onOffer;
  int port;

  /// A text message arrived ({id, from, name, text, time}); false if
  /// refused.
  bool Function(Map<String, dynamic>)? onMessage;

  final transfers = <Transfer>[];
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void _notify() => _changes.add(null);

  ServerSocket? _server;
  final _incoming = <String, _Incoming>{};

  /// Transfers accepted here (sender|tid): one coming back after a broken
  /// connection isn't asked about again.
  final _accepted = <String>{};

  /// Partial-file keys of transfers being received right now.
  final _receiving = <String>{};
  Timer? _ticker;

  Future<void> start() async {
    try {
      _server = await ServerSocket.bind(InternetAddress.anyIPv6, port);
    } on Object {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    }
    port = _server!.port;
    _server!.listen(_onConnection);
    unawaited(_cleanOldPartials());
    _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      var any = false;
      for (final t in transfers) {
        if (t.status == TransferStatus.running) {
          t._sample();
          any = true;
        }
      }
      if (any) _notify();
    });
  }

  /// Partial files of transfers never finished, older than two weeks.
  Future<void> _cleanOldPartials() async {
    try {
      final dir = Directory('$downloadDir/.omnidrop-partial');
      if (!await dir.exists()) return;
      final cutoff = DateTime.now().subtract(const Duration(days: 14));
      await for (final e in dir.list()) {
        if (e is File && (await e.lastModified()).isBefore(cutoff)) {
          await e.delete();
        }
      }
    } on Object {
      // best effort
    }
  }

  Future<void> stop() async {
    _ticker?.cancel();
    await _server?.close();
  }

  // ---------------------------------------------------------------- receive

  /// Connections still sending their first request, per address: anyone
  /// can connect, so not without limit (each may buffer megabytes).
  final _opening = <String, int>{};
  int get _openingTotal => _opening.values.fold(0, (a, b) => a + b);

  /// Offers waiting for an answer here, per address (one at a time: a
  /// stranger can't queue up dialogs).
  final _asking = <String, int>{};

  Future<void> _onConnection(Socket s) async {
    final ip = s.remoteAddress.address;
    if ((_opening[ip] ?? 0) >= 12 || _openingTotal >= 64) {
      s.destroy();
      return;
    }
    _opening[ip] = (_opening[ip] ?? 0) + 1;
    void opened() {
      final n = (_opening[ip] ?? 1) - 1;
      if (n <= 0) {
        _opening.remove(ip);
      } else {
        _opening[ip] = n;
      }
    }

    s.setOption(SocketOption.tcpNoDelay, true);
    final r = SocketReader(s);
    Map<String, dynamic>? first;
    try {
      // Anyone can connect: the first request may be big (an offer of a
      // large folder) but not unlimited.
      first = await r
          .readFrame(maxLen: 4 << 20)
          .timeout(const Duration(seconds: 15));
    } on Object {
      opened();
      s.destroy();
      return;
    }
    opened();
    if (first == null) {
      s.destroy();
      return;
    }
    try {
      await _route(s, r, first);
    } on Object {
      // A malformed request or a peer that vanished: drop just this one.
      s.destroy();
    }
  }

  Future<void> _route(
    Socket s,
    SocketReader r,
    Map<String, dynamic> first,
  ) async {
    switch (first['type']) {
      case 'offer':
        await _handleOffer(s, r, first);
      case 'msg':
        final ok = onMessage?.call({...first, 'secure': false}) ?? false;
        writeFrame(s, {'type': ok ? 'msgok' : 'msgno'});
        await s.flush();
        s.destroy();
      case 'data':
        final inc = _incoming[first['tid']];
        if (inc == null) {
          s.destroy();
          return;
        }
        await inc.handleData(s, r);
      default:
        s.destroy();
    }
  }

  Future<void> _handleOffer(
    Socket s,
    SocketReader r,
    Map<String, dynamic> m,
  ) async {
    final list = m['files'];
    if (list is! List || m['tid'] is! String || m['from'] is! String) {
      s.destroy();
      return;
    }
    // Who it really is: a paired device signs its offers. A wrong signature
    // is someone posing as it (refused); none at all is an older version or
    // a stranger (asked, never accepted by itself).
    var verified = false;
    final key = pairKey?.call(m['from'] as String);
    if (key != null && m['auth'] is String) {
      final want = await offerAuth(
        key,
        m['tid'] as String,
        m['from'] as String,
        jsonEncode(list),
      );
      if (want != m['auth']) {
        writeFrame(s, {
          'type': 'answer',
          'accept': false,
          'error': 'Fel signatur',
        });
        await s.flush();
        s.destroy();
        return;
      }
      verified = true;
    }
    // Same path twice (two files with one name, or names that only become
    // equal once cleaned up, or differ only in case): each gets its own.
    final used = <String>{};
    final files = <FileEntry>[];
    for (final f in list) {
      if (f is! Map || f['path'] is! String || f['size'] is! int) {
        s.destroy();
        return;
      }
      final size = f['size'] as int;
      if (size < 0) {
        s.destroy();
        return;
      }
      var rel = sanitizeRelPath(f['path'] as String);
      if (used.contains(rel.toLowerCase())) {
        final slash = rel.lastIndexOf('/');
        final dir = slash < 0 ? '' : rel.substring(0, slash + 1);
        final name = rel.substring(slash + 1);
        final dot = name.lastIndexOf('.');
        final stem = dot > 0 ? name.substring(0, dot) : name;
        final ext = dot > 0 ? name.substring(dot) : '';
        var n = 2;
        while (used.contains('$dir$stem ($n)$ext'.toLowerCase())) {
          n++;
        }
        rel = '$dir$stem ($n)$ext';
      }
      used.add(rel.toLowerCase());
      final mt = f['mtime'];
      files.add(
        FileEntry(relPath: rel, size: size, modified: mt is int ? mt : null),
      );
    }
    final t = Transfer(
      id: m['tid'] as String,
      direction: Direction.receive,
      peerName: m['name'] as String? ?? 'Okänd',
      files: files,
    );
    final accKey = '${m['from']}|${m['tid']}';
    // The same transfer again after its connection broke: it continues in
    // the same row, without asking again.
    final again = m['resume'] == true && verified && _accepted.contains(accKey);
    if (again) {
      final i = transfers.indexWhere(
        (o) => o.id == t.id && o.direction == Direction.receive,
      );
      if (i >= 0) {
        final old = transfers.removeAt(i);
        old.status = TransferStatus.cancelled; // not shown any more
      }
    }
    transfers.insert(0, t);
    _notify();

    final ip = s.remoteAddress.address;
    if (!again && !verified && (_asking[ip] ?? 0) >= 1) {
      // Already asking about one from there: no queue of dialogs.
      transfers.remove(t);
      writeFrame(s, {'type': 'answer', 'accept': false, 'error': 'Upptagen'});
      await s.flush();
      s.destroy();
      _notify();
      return;
    }
    bool ok;
    if (!again) _asking[ip] = (_asking[ip] ?? 0) + 1;
    try {
      ok =
          again ||
          await onOffer(
            IncomingOffer(
              t,
              m['from'] as String,
              s.remoteAddress,
              verified: verified,
            ),
          );
    } on Object {
      ok = false;
    } finally {
      if (!again) {
        final n = (_asking[ip] ?? 1) - 1;
        n <= 0 ? _asking.remove(ip) : _asking[ip] = n;
      }
    }
    if (ok) _accepted.add(accKey);
    if (!ok) {
      t._finish(TransferStatus.declined);
      writeFrame(s, {'type': 'answer', 'accept': false});
      await s.flush();
      s.destroy();
      _notify();
      return;
    }

    final inc = _Incoming(this, t, m['from'] as String, s);
    // The same file already on its way in another transfer (sent twice):
    // they would write into one partial file.
    // The same sender sends the same files again: the earlier transfer is
    // stuck (its connection half dead). Replace it.
    for (final old in _incoming.values.toList()) {
      if (old.senderId == inc.senderId && old.keys.any(inc.keys.contains)) {
        old.t._finish(TransferStatus.failed, 'Ersatt av en ny sändning');
        old._abort();
        _incoming.remove(old.t.id);
      }
    }
    if (inc.keys.any(_receiving.contains)) {
      t._finish(TransferStatus.failed, 'Tas redan emot');
      writeFrame(s, {
        'type': 'answer',
        'accept': false,
        'error': 'Samma fil tas redan emot',
      });
      s.destroy();
      _notify();
      return;
    }
    _receiving.addAll(inc.keys);
    try {
      await inc.prepare();
    } on Object catch (e) {
      _receiving.removeAll(inc.keys);
      t._finish(TransferStatus.failed, '$e');
      writeFrame(s, {'type': 'answer', 'accept': false, 'error': '$e'});
      s.destroy();
      _notify();
      return;
    }
    _incoming[t.id] = inc;
    t._start();
    writeFrame(s, {'type': 'answer', 'accept': true, 'have': inc.haveJson()});
    _notify();
    unawaited(
      inc.watchControl(r).whenComplete(() {
        _incoming.remove(t.id);
        _notify();
      }),
    );
    inc.checkComplete();
  }

  // ------------------------------------------------------------------- send

  /// Sends [files] to [host]:[port]. Returns the transfer immediately; watch
  /// [changes] for progress.
  Transfer send(
    InternetAddress host,
    int port,
    List<FileEntry> files, {
    String peerName = '',
  }) {
    final rnd = Random.secure();
    final tid = List.generate(
      16,
      (_) => rnd.nextInt(16).toRadixString(16),
    ).join();
    final t = Transfer(
      id: tid,
      direction: Direction.send,
      peerName: peerName.isEmpty ? host.address : peerName,
      files: files,
    );
    transfers.insert(0, t);
    _notify();
    unawaited(_runSend(t, host, port));
    return t;
  }

  /// Wi-Fi drops out now and then (a router on a radar channel goes quiet
  /// for up to a minute): a broken transfer tries again by itself and
  /// continues where it was, for a few minutes before it gives up.
  Future<void> _runSend(Transfer t, InternetAddress host, int port) async {
    var cancelled = false;
    final sockets = <Socket>[];
    t._cancel = () {
      cancelled = true;
      for (final s in sockets) {
        s.destroy();
      }
      t._finish(TransferStatus.cancelled);
      _notify();
    };
    final giveUp = DateTime.now().add(const Duration(minutes: 5));
    for (var attempt = 0; ; attempt++) {
      final err = await _sendOnce(
        t,
        host,
        port,
        sockets,
        () => cancelled,
        resume: attempt > 0,
      );
      if (err == null || cancelled) break;
      if (DateTime.now().isAfter(giveUp)) {
        t._finish(TransferStatus.failed, err);
        break;
      }
      t.retrying = '$err – försöker igen';
      _notify();
      await Future<void>.delayed(Duration(seconds: min(2 + attempt * 2, 10)));
      if (cancelled) break;
    }
    _notify();
  }

  /// One go. Null: finished (done, declined, failed for good); else why
  /// the connection broke (worth another try).
  Future<String?> _sendOnce(
    Transfer t,
    InternetAddress host,
    int port,
    List<Socket> sockets,
    bool Function() isCancelled, {
    required bool resume,
  }) async {
    sockets.clear();
    try {
      final ctrl = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 10),
      );
      sockets.add(ctrl);
      ctrl.setOption(SocketOption.tcpNoDelay, true);
      final cr = SocketReader(ctrl);
      final files = [for (final f in t.files) f.toJson()];
      final to = idOf?.call(host);
      final key = to == null ? null : pairKey?.call(to);
      writeFrame(ctrl, {
        'type': 'offer',
        'v': kProtocolVersion,
        'tid': t.id,
        'from': id,
        'name': name,
        'resume': resume, // accepted before: no need to ask again
        'files': files,
        if (key != null)
          'auth': await offerAuth(key, t.id, id, jsonEncode(files)),
      });
      final ans = await cr.readFrame().timeout(
        // A person may be answering the first time; a resume is automatic.
        resume ? const Duration(seconds: 20) : const Duration(minutes: 10),
      );
      if (ans == null && resume) {
        ctrl.destroy();
        return 'Mottagaren svarade inte';
      }
      if (ans == null || ans['accept'] != true) {
        t._finish(
          ans == null
              ? TransferStatus
                    .failed // gone, not a "no"
              : ans['error'] != null
              ? TransferStatus.failed
              : TransferStatus.declined,
          ans == null ? 'Mottagaren svarade inte' : ans['error'] as String?,
        );
        ctrl.destroy();
        _notify();
        return null;
      }
      // Build the work queue, skipping chunks the receiver already has.
      t.bytesDone = 0;
      t.retrying = null;
      final have = (ans['have'] as List)
          .map((e) => (e as List).cast<int>().toSet())
          .toList();
      final queue = <(int, int)>[];
      for (var fi = 0; fi < t.files.length; fi++) {
        final n = chunkCount(t.files[fi].size);
        for (var ci = 0; ci < n; ci++) {
          if (have[fi].contains(ci)) {
            t.bytesDone += _chunkLen(t.files[fi].size, ci);
          } else {
            queue.add((fi, ci));
          }
        }
      }
      t._start();
      _notify();

      // Control channel: wait for "complete" from receiver.
      final completed = Completer<void>();
      completed.future.ignore(); // may error before we await it
      unawaited(() async {
        try {
          while (true) {
            final m = await cr.readFrame();
            if (m == null) break;
            if (m['type'] == 'complete') {
              if (!completed.isCompleted) completed.complete();
              return;
            }
            if (m['type'] == 'error') {
              throw Exception(m['error']);
            }
          }
          throw const SocketException('Mottagaren kopplade ner');
        } on Object catch (e) {
          if (!completed.isCompleted) completed.completeError(e);
        }
      }());

      var next = 0;
      Future<void> worker() async {
        final s = await Socket.connect(
          host,
          port,
          timeout: const Duration(seconds: 10),
        );
        sockets.add(s);
        s.setOption(SocketOption.tcpNoDelay, true);
        writeFrame(s, {'type': 'data', 'tid': t.id});
        // One file open at a time (a folder of thousands of small files
        // would otherwise run out of file handles).
        RandomAccessFile? raf;
        var rafFor = -1;
        try {
          while (!isCancelled() && next < queue.length) {
            final (fi, ci) = queue[next++];
            final f = t.files[fi];
            if (rafFor != fi) {
              await raf?.close();
              raf = null;
              raf = await File(f.localPath!).open();
              rafFor = fi;
            }
            final off = ci * kChunkSize;
            final len = _chunkLen(f.size, ci);
            writeFrame(s, {'type': 'chunk', 'f': fi, 'c': ci, 'len': len});
            await s.addStream(
              _readRange(raf!, off, len, (n) => t.bytesDone += n),
            );
          }
          writeFrame(s, {'type': 'end'});
          await s.flush();
          await s.close();
        } finally {
          await raf?.close();
          s.destroy(); // fully closed, no handle left behind
        }
      }

      // Nothing moving for 20 s (Wi-Fi gone, the receiver asleep): TCP
      // would wait for ages; start over instead (it continues).
      var lastBytes = t.bytesDone;
      var still = 0;
      final watchdog = Timer.periodic(const Duration(seconds: 5), (_) {
        if (t.bytesDone != lastBytes) {
          lastBytes = t.bytesDone;
          still = 0;
        } else if (++still >= 4) {
          for (final s in sockets) {
            s.destroy();
          }
        }
      });
      try {
        // The first failing stream stops the transfer (eagerError).
        await Future.wait([
          for (var i = 0; i < min(kStreams, queue.length); i++) worker(),
        ], eagerError: true);
        await completed.future.timeout(
          const Duration(minutes: 2),
          onTimeout: () =>
              throw const SocketException('Mottagaren bekräftade aldrig'),
        );
      } finally {
        watchdog.cancel();
      }
      ctrl.destroy();
      t.bytesDone = t.totalBytes;
      t._finish(TransferStatus.done);
      return null;
    } on Object catch (e) {
      for (final s in sockets) {
        s.destroy();
      }
      if (isCancelled()) return null;
      return _errText(e);
    }
  }
}

int _chunkLen(int size, int ci) => min(kChunkSize, size - ci * kChunkSize);

/// Marks a received file as downloaded from another device, like a browser
/// does: macOS (Gatekeeper) and Windows (SmartScreen) then warn before an
/// app or script from it runs. Best effort.
Future<void> markDownloaded(String path, String from) async {
  try {
    if (Platform.isMacOS) {
      final secs = (DateTime.now().millisecondsSinceEpoch ~/ 1000)
          .toRadixString(16);
      await Process.run('/usr/bin/xattr', [
        '-w',
        'com.apple.quarantine',
        '0083;$secs;OmniDrop;',
        path,
      ]);
    } else if (Platform.isWindows) {
      // The "Mark of the Web": zone 3 = Internet.
      await File('$path:Zone.Identifier').writeAsString(
        '[ZoneTransfer]\r\nZoneId=3\r\nReferrerUrl=omnidrop://\r\n',
      );
    }
  } on Object {
    // a file system without attributes (FAT, network): nothing to mark
  }
}

Stream<List<int>> _readRange(
  RandomAccessFile raf,
  int off,
  int len,
  void Function(int) onRead,
) async* {
  await raf.setPosition(off);
  var left = len;
  while (left > 0) {
    final b = await raf.read(min(left, 1 << 20));
    if (b.isEmpty) throw const FileSystemException('Filen blev kortare');
    left -= b.length;
    onRead(b.length);
    yield b;
  }
}

String _errText(Object e) {
  if (e is SocketException) {
    return e.osError?.message.isNotEmpty == true
        ? e.osError!.message
        : e.message;
  }
  if (e is FileSystemException) return '${e.message} ${e.path ?? ''}';
  return '$e';
}

/// Receiver-side state for an accepted transfer.
class _Incoming {
  _Incoming(this.node, this.t, this.senderId, this.ctrl);

  final Node node;
  final Transfer t;
  final String senderId;
  final Socket ctrl;
  final _have = <Set<int>>[];
  final _parts = <File>[];
  // Opened when a file gets its first chunk, closed as soon as it is
  // complete: never one open log per file of a big folder.
  final _logs = <IOSink?>[];
  final _logFiles = <File>[];

  /// The partial-file key of each file.
  late final keys = [
    for (final f in t.files)
      fnv64(
        f.modified == null
            ? '$senderId|${f.relPath}|${f.size}'
            : '$senderId|${f.relPath}|${f.size}|${f.modified}',
      ),
  ];
  final _dataSockets = <Socket>{};
  int _activeData = 0;
  bool _finished = false;

  String get _partDir => '${node.downloadDir}/.omnidrop-partial';

  Future<void> prepare() async {
    await Directory(_partDir).create(recursive: true);
    for (var i = 0; i < t.files.length; i++) {
      final f = t.files[i];
      final key = keys[i];
      final part = File('$_partDir/$key.part');
      final log = File('$_partDir/$key.chunks');
      final have = <int>{};
      final count = chunkCount(f.size);
      if (await part.exists() &&
          await log.exists() &&
          await part.length() == f.size) {
        for (final l in await log.readAsLines()) {
          final n = int.tryParse(l.trim());
          if (n != null && n >= 0 && n < count) have.add(n);
        }
      } else {
        final raf = await part.open(mode: FileMode.write);
        await raf.truncate(f.size);
        await raf.close();
        await log.writeAsString('');
      }
      _have.add(have);
      _parts.add(part);
      _logs.add(null);
      _logFiles.add(log);
      for (final c in have) {
        t.bytesDone += _chunkLen(f.size, c);
      }
    }
    t._cancel = () {
      t._finish(TransferStatus.cancelled);
      _abort();
      node._notify();
    };
  }

  List<List<int>> haveJson() => [for (final h in _have) h.toList()];

  Future<void> handleData(Socket s, SocketReader r) async {
    if (_finished) {
      s.destroy();
      return;
    }
    _dataSockets.add(s);
    _activeData++;
    // Nothing for a minute: the sender is gone.
    r.idle = const Duration(seconds: 60);
    RandomAccessFile? raf;
    var rafFor = -1;
    try {
      while (true) {
        final m = await r.readFrame();
        if (m == null || m['type'] == 'end') break;
        if (m['type'] != 'chunk') throw const FormatException('Oväntad ram');
        final fi = m['f'], ci = m['c'], len = m['len'];
        if (fi is! int ||
            ci is! int ||
            len is! int ||
            fi < 0 ||
            fi >= t.files.length ||
            ci < 0 ||
            ci >= chunkCount(t.files[fi].size) ||
            len <= 0 ||
            len != _chunkLen(t.files[fi].size, ci)) {
          throw const FormatException('Ogiltig chunk');
        }
        // One file open at a time per stream.
        if (rafFor != fi) {
          await raf?.close();
          raf = null;
          raf = await _parts[fi].open(mode: FileMode.append);
          rafFor = fi;
        }
        final out = raf!;
        await out.setPosition(ci * kChunkSize);
        final bb = BytesBuilder(copy: false);
        var left = len;
        while (left > 0) {
          final b = await r.take(left);
          bb.add(b);
          left -= b.length;
          t.bytesDone += b.length;
          if (bb.length >= 4 << 20 || left == 0) {
            await out.writeFrom(bb.takeBytes());
          }
        }
        if (_have[fi].add(ci)) {
          final log = _logs[fi] ??= _logFiles[fi].openWrite(
            mode: FileMode.append,
          );
          log.writeln(ci);
          if (_have[fi].length == chunkCount(t.files[fi].size)) {
            _logs[fi] = null;
            await log.close();
          }
        }
      }
    } on Object catch (e) {
      if (!_finished) {
        t._finish(TransferStatus.failed, _errText(e));
        _abort();
      }
    } finally {
      try {
        await raf?.flush();
        await raf?.close();
      } on Object catch (e) {
        if (!_finished) {
          t._finish(TransferStatus.failed, _errText(e)); // disk full…
          _abort();
        }
      }
      _dataSockets.remove(s);
      s.destroy(); // never leave it half-closed (leaked handles)
      _activeData--;
      checkComplete();
    }
  }

  bool get _allHave {
    for (var i = 0; i < t.files.length; i++) {
      if (_have[i].length != chunkCount(t.files[i].size)) return false;
    }
    return true;
  }

  /// Finalises once every chunk is on disk and all writers have closed.
  void checkComplete() {
    if (_finished || _activeData > 0 || !_allHave) return;
    _finished = true;
    unawaited(_finalize());
  }

  Future<void> _finalize() async {
    try {
      for (final l in _logs) {
        await l?.close();
      }
      String? firstDest;
      final roots = <String>{};
      for (var i = 0; i < t.files.length; i++) {
        final rel = t.files[i].relPath;
        final top = rel.split('/').first;
        // Rename a colliding top-level folder/file once, then keep structure.
        final dest = await _uniqueDest(rel, roots, top);
        await File(dest).parent.create(recursive: true);
        await _parts[i].rename(dest);
        await markDownloaded(dest, t.peerName);
        await File('$_partDir/${keys[i]}.chunks')
            .delete()
            .catchError((_) => File(''));
        firstDest ??= dest;
      }
      t.savedTo = t.files.length == 1 ? firstDest : node.downloadDir;
      t.bytesDone = t.totalBytes;
      t._finish(TransferStatus.done);
      node._receiving.removeAll(keys);
      writeFrame(ctrl, {'type': 'complete'});
      await ctrl.flush();
    } on Object catch (e) {
      t._finish(TransferStatus.failed, _errText(e));
      node._receiving.removeAll(keys);
      try {
        writeFrame(ctrl, {'type': 'error', 'error': _errText(e)});
      } on Object {
        // ignore
      }
    }
    ctrl.destroy();
    node._notify();
  }

  final _topMap = <String, String>{};

  Future<String> _uniqueDest(String rel, Set<String> roots, String top) async {
    final base = node.downloadDir;
    if (!_topMap.containsKey(top)) {
      var candidate = top;
      var n = 1;
      while (await FileSystemEntity.type('$base/$candidate') !=
          FileSystemEntityType.notFound) {
        final dot = top.lastIndexOf('.');
        final isFile = rel == top && dot > 0;
        candidate = isFile
            ? '${top.substring(0, dot)} ($n)${top.substring(dot)}'
            : '$top ($n)';
        n++;
      }
      _topMap[top] = candidate;
    }
    final rest = rel.substring(top.length);
    return '$base/${_topMap[top]}$rest';
  }

  Future<void> watchControl(SocketReader r) async {
    try {
      while (true) {
        final m = await r.readFrame();
        if (m == null) break;
      }
    } on Object {
      // fallthrough
    }
    // Control closed. If we never finished, the sender went away.
    if (!_finished) {
      t._finish(TransferStatus.failed, 'Avsändaren kopplade ner');
      _abort();
    }
  }

  void _abort() {
    _finished = true;
    ctrl.destroy();
    for (final s in _dataSockets.toList()) {
      s.destroy();
    }
    for (final l in _logs) {
      unawaited(l?.close().catchError((_) {}));
    }
    node._receiving.removeAll(keys);
  }
}
