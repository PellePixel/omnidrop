import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'wire.dart';

enum TransferStatus { waiting, running, done, failed, declined, cancelled }

enum Direction { send, receive }

class FileEntry {
  FileEntry({required this.relPath, required this.size, this.localPath});
  final String relPath;
  final int size;
  final String? localPath; // sender side only

  Map<String, dynamic> toJson() => {'path': relPath, 'size': size};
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
    _sw.stop();
  }

  void cancel() => _cancel?.call();
}

class IncomingOffer {
  IncomingOffer(this.transfer, this.senderId, this.remote);
  final Transfer transfer;
  final String senderId;
  final InternetAddress remote;
}

/// Decides whether to accept an incoming offer.
typedef OfferHandler = Future<bool> Function(IncomingOffer offer);

/// A peer node: TCP server for receiving plus client for sending.
class Node {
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
  Timer? _ticker;

  Future<void> start() async {
    try {
      _server = await ServerSocket.bind(InternetAddress.anyIPv6, port);
    } on Object {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    }
    port = _server!.port;
    _server!.listen(_onConnection);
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

  Future<void> stop() async {
    _ticker?.cancel();
    await _server?.close();
  }

  // ---------------------------------------------------------------- receive

  Future<void> _onConnection(Socket s) async {
    s.setOption(SocketOption.tcpNoDelay, true);
    final r = SocketReader(s);
    Map<String, dynamic>? first;
    try {
      first = await r.readFrame().timeout(const Duration(seconds: 15));
    } on Object {
      s.destroy();
      return;
    }
    if (first == null) {
      s.destroy();
      return;
    }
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
    final files = [
      for (final f in (m['files'] as List).cast<Map<String, dynamic>>())
        FileEntry(
          relPath: sanitizeRelPath(f['path'] as String),
          size: f['size'] as int,
        ),
    ];
    final t = Transfer(
      id: m['tid'] as String,
      direction: Direction.receive,
      peerName: m['name'] as String? ?? 'Okänd',
      files: files,
    );
    transfers.insert(0, t);
    _notify();

    bool ok;
    try {
      ok = await onOffer(
        IncomingOffer(t, m['from'] as String, s.remoteAddress),
      );
    } on Object {
      ok = false;
    }
    if (!ok) {
      t._finish(TransferStatus.declined);
      writeFrame(s, {'type': 'answer', 'accept': false});
      await s.flush();
      s.destroy();
      _notify();
      return;
    }

    final inc = _Incoming(this, t, m['from'] as String, s);
    try {
      await inc.prepare();
    } on Object catch (e) {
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

  Future<void> _runSend(Transfer t, InternetAddress host, int port) async {
    final sockets = <Socket>[];
    var cancelled = false;
    t._cancel = () {
      cancelled = true;
      for (final s in sockets) {
        s.destroy();
      }
      t._finish(TransferStatus.cancelled);
      _notify();
    };
    try {
      final ctrl = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 10),
      );
      sockets.add(ctrl);
      ctrl.setOption(SocketOption.tcpNoDelay, true);
      final cr = SocketReader(ctrl);
      writeFrame(ctrl, {
        'type': 'offer',
        'v': kProtocolVersion,
        'tid': t.id,
        'from': id,
        'name': name,
        'files': [for (final f in t.files) f.toJson()],
      });
      final ans = await cr.readFrame();
      if (ans == null || ans['accept'] != true) {
        t._finish(
          ans?['error'] != null
              ? TransferStatus.failed
              : TransferStatus.declined,
          ans?['error'] as String?,
        );
        ctrl.destroy();
        _notify();
        return;
      }
      // Build the work queue, skipping chunks the receiver already has.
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
        final rafs = <int, RandomAccessFile>{};
        try {
          while (!cancelled && next < queue.length) {
            final (fi, ci) = queue[next++];
            final f = t.files[fi];
            final raf = rafs[fi] ??= await File(f.localPath!).open();
            final off = ci * kChunkSize;
            final len = _chunkLen(f.size, ci);
            writeFrame(s, {'type': 'chunk', 'f': fi, 'c': ci, 'len': len});
            await s.addStream(
              _readRange(raf, off, len, (n) => t.bytesDone += n),
            );
          }
          writeFrame(s, {'type': 'end'});
          await s.flush();
          await s.close();
        } finally {
          for (final r in rafs.values) {
            await r.close();
          }
        }
      }

      await Future.wait([
        for (var i = 0; i < min(kStreams, queue.length); i++) worker(),
      ]);
      await completed.future;
      ctrl.destroy();
      t.bytesDone = t.totalBytes;
      t._finish(TransferStatus.done);
    } on Object catch (e) {
      for (final s in sockets) {
        s.destroy();
      }
      if (!cancelled) t._finish(TransferStatus.failed, _errText(e));
    }
    _notify();
  }
}

int _chunkLen(int size, int ci) => min(kChunkSize, size - ci * kChunkSize);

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
  final _logs = <IOSink>[];
  final _dataSockets = <Socket>{};
  int _activeData = 0;
  bool _finished = false;

  String get _partDir => '${node.downloadDir}/.omnidrop-partial';

  Future<void> prepare() async {
    await Directory(_partDir).create(recursive: true);
    for (final f in t.files) {
      final key = fnv64('$senderId|${f.relPath}|${f.size}');
      final part = File('$_partDir/$key.part');
      final log = File('$_partDir/$key.chunks');
      final have = <int>{};
      if (await part.exists() &&
          await log.exists() &&
          await part.length() == f.size) {
        for (final l in await log.readAsLines()) {
          final n = int.tryParse(l.trim());
          if (n != null) have.add(n);
        }
      } else {
        final raf = await part.open(mode: FileMode.write);
        await raf.truncate(f.size);
        await raf.close();
        await log.writeAsString('');
      }
      _have.add(have);
      _parts.add(part);
      _logs.add(log.openWrite(mode: FileMode.append));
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
    final rafs = <int, RandomAccessFile>{};
    try {
      while (true) {
        final m = await r.readFrame();
        if (m == null || m['type'] == 'end') break;
        if (m['type'] != 'chunk') throw const FormatException('Oväntad ram');
        final fi = m['f'] as int, ci = m['c'] as int, len = m['len'] as int;
        if (fi < 0 ||
            fi >= t.files.length ||
            len != _chunkLen(t.files[fi].size, ci)) {
          throw const FormatException('Ogiltig chunk');
        }
        final raf = rafs[fi] ??= await _parts[fi].open(mode: FileMode.append);
        await raf.setPosition(ci * kChunkSize);
        final bb = BytesBuilder(copy: false);
        var left = len;
        while (left > 0) {
          final b = await r.take(left);
          bb.add(b);
          left -= b.length;
          t.bytesDone += b.length;
          if (bb.length >= 4 << 20 || left == 0) {
            await raf.writeFrom(bb.takeBytes());
          }
        }
        if (_have[fi].add(ci)) _logs[fi].writeln(ci);
      }
    } on Object catch (e) {
      if (!_finished) {
        t._finish(TransferStatus.failed, _errText(e));
        _abort();
      }
    } finally {
      for (final raf in rafs.values) {
        await raf.flush();
        await raf.close();
      }
      _dataSockets.remove(s);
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
        await l.close();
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
        final key = fnv64('$senderId|$rel|${t.files[i].size}');
        await File('$_partDir/$key.chunks')
            .delete()
            .catchError((_) => File(''));
        firstDest ??= dest;
      }
      t.savedTo = t.files.length == 1 ? firstDest : node.downloadDir;
      t.bytesDone = t.totalBytes;
      t._finish(TransferStatus.done);
      writeFrame(ctrl, {'type': 'complete'});
      await ctrl.flush();
    } on Object catch (e) {
      t._finish(TransferStatus.failed, _errText(e));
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
      unawaited(l.close().catchError((_) {}));
    }
  }
}
