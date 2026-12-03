import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Default ports. TCP carries transfers, UDP carries discovery.
const int kTcpPort = 47821;
const int kUdpPort = 47820;
const int kProtocolVersion = 1;

/// Files are split into chunks that are sent in parallel over several TCP
/// connections and can be resumed individually.
const int kChunkSize = 8 * 1024 * 1024;

/// Number of parallel TCP data connections per transfer.
const int kStreams = 4;

int chunkCount(int size) => (size + kChunkSize - 1) ~/ kChunkSize;

/// Writes a length-prefixed JSON frame.
void writeFrame(Socket s, Map<String, dynamic> msg) {
  final body = utf8.encode(jsonEncode(msg));
  final head = ByteData(4)..setUint32(0, body.length);
  s.add(head.buffer.asUint8List());
  s.add(body);
}

/// Pull-based reader over a socket with backpressure.
///
/// Lets us interleave JSON frames and raw bytes on the same connection
/// without ever buffering more than a few MB in memory.
class SocketReader {
  SocketReader(this.socket) {
    // A peer that goes away mid-write fails the socket's done future
    // ("broken pipe", "reset by peer"). The reader already reports the end;
    // don't let it surface as an unhandled error as well.
    unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
    _sub = socket.listen(
      (d) {
        _chunks.add(d);
        _available += d.length;
        if (_available > _highWater && !_sub.isPaused) _sub.pause();
        _wake();
      },
      onError: (Object e) {
        _error = e;
        _done = true;
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
      cancelOnError: true,
    );
  }

  static const _highWater = 16 * 1024 * 1024;
  static const _lowWater = 4 * 1024 * 1024;

  final Socket socket;
  late final StreamSubscription<Uint8List> _sub;
  final _chunks = ListQueue<Uint8List>();
  int _available = 0;
  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;

  bool get isDone => _done && _available == 0;

  void _wake() {
    final w = _waiter;
    _waiter = null;
    w?.complete();
  }

  /// If set: nothing at all arriving for this long fails the read (a
  /// peer that went to sleep or lost the network never closes the socket).
  Duration? idle;

  Future<void> _need(int n) async {
    while (_available < n) {
      if (_done) {
        throw _error ?? const SocketException('Anslutningen stängdes');
      }
      if (_sub.isPaused) _sub.resume();
      final w = _waiter = Completer<void>();
      final limit = idle;
      if (limit == null) {
        await w.future;
      } else {
        await w.future.timeout(
          limit,
          onTimeout: () =>
              throw const SocketException('Inget svar från den andra enheten'),
        );
      }
    }
  }

  void _maybeResume() {
    if (_sub.isPaused && _available < _lowWater) _sub.resume();
  }

  /// Returns between 1 and [max] bytes.
  Future<Uint8List> take(int max) async {
    await _need(1);
    final first = _chunks.first;
    if (first.length <= max) {
      _chunks.removeFirst();
      _available -= first.length;
      _maybeResume();
      return first;
    }
    final out = Uint8List.sublistView(first, 0, max);
    _chunks
      ..removeFirst()
      ..addFirst(Uint8List.sublistView(first, max));
    _available -= max;
    _maybeResume();
    return out;
  }

  Future<Uint8List> takeExact(int n) async {
    await _need(n);
    final bb = BytesBuilder(copy: false);
    var left = n;
    while (left > 0) {
      final b = await take(left);
      bb.add(b);
      left -= b.length;
    }
    return bb.takeBytes();
  }

  /// Reads the next JSON frame, or null when the peer closed cleanly.
  Future<Map<String, dynamic>?> readFrame({int maxLen = 64 << 20}) async {
    try {
      await _need(1);
    } on Object {
      if (_available == 0 && _error == null) return null;
      rethrow;
    }
    final head = await takeExact(4);
    final len = ByteData.sublistView(head).getUint32(0);
    if (len > maxLen) {
      throw const FormatException('För stor ram');
    }
    final body = await takeExact(len);
    return jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
  }

  Future<void> cancel() => _sub.cancel();
}

/// Short stable hash used for naming partial files.
String fnv64(String s) {
  var h = 0xcbf29ce484222325;
  for (final c in utf8.encode(s)) {
    h ^= c;
    h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return h.toUnsigned(64).toRadixString(16).padLeft(16, '0');
}

/// Strips anything that could escape the download folder, and makes every
/// part a valid name on Windows too (no reserved names like CON, no
/// trailing dots or spaces, at most 200 characters).
String sanitizeRelPath(String p) {
  final parts = p
      .replaceAll('\\', '/')
      .split('/')
      .map((s) => s.replaceAll(RegExp(r'[<>:"|?*\x00-\x1f]'), '_').trim())
      .where((s) => s.isNotEmpty && s != '.' && s != '..')
      .map(_windowsSafe)
      .where((s) => s.isNotEmpty)
      .toList();
  return parts.isEmpty ? 'fil' : parts.join('/');
}

final _reserved = RegExp(
  r'^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?$',
  caseSensitive: false,
);

String _windowsSafe(String s) {
  var n = s.replaceAll(RegExp(r'[. ]+$'), '');
  if (n.isEmpty) n = '_';
  if (_reserved.hasMatch(n)) n = '_$n';
  if (n.length > 200) {
    final dot = n.lastIndexOf('.');
    final ext = dot > 0 && n.length - dot <= 16 ? n.substring(dot) : '';
    n = n.substring(0, 200 - ext.length) + ext;
  }
  return n;
}
