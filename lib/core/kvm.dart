import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'keymap.dart';
import 'secure_link.dart';

/// Native side: captures this computer's mouse/keyboard and injects input.
///
/// Positions along an edge are fractions 0..1 of the whole desktop's edge, and
/// motion is in logical points, so machines with different resolutions and
/// scaling line up naturally.
abstract class InputBackend {
  /// Events: {t:edge, side, pos, src: local|inject}, {t:move, dx, dy},
  /// {t:btn, b, d}, {t:wheel, dx, dy}, {t:key, code, d}, {t:exit}.
  Stream<Map<String, dynamic>> get events;

  /// Installs hooks. False if the OS has not granted permission yet.
  Future<bool> start();

  /// Each screen as [x, y, w, h] in desktop coordinates.
  Future<List<List<double>>> screens();

  /// Sides where pushing the cursor past the edge should leave this computer.
  Future<void> arm(Set<String> sides);

  /// Leave "controlling" mode: show the cursor just inside [side] at [pos].
  Future<void> stopRemote(String side, double pos);

  /// Being controlled: place the cursor just inside [side] at [pos].
  Future<void> warpEdge(String side, double pos);

  Future<void> move(double dx, double dy);
  Future<void> button(int b, bool down);
  Future<void> wheel(double dx, double dy);
  Future<void> key(int code, bool down);
}

String oppositeSide(String s) => switch (s) {
  'left' => 'right',
  'right' => 'left',
  'top' => 'bottom',
  _ => 'top',
};

class PairInfo {
  PairInfo({
    required this.id,
    required this.name,
    required this.os,
    required this.key,
    this.side = 'right',
  });

  factory PairInfo.fromJson(Map<String, dynamic> j) => PairInfo(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    os: j['os'] as String? ?? '',
    key: base64Decode(j['key'] as String),
    side: j['side'] as String? ?? 'right',
  );

  final String id;
  String name;
  String os;
  final List<int> key;

  /// Where this peer's screens sit relative to ours.
  String side;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'os': os,
    'key': base64Encode(key),
    'side': side,
  };
}

enum KvmRole { idle, controlling, controlled }

class KvmService {
  KvmService({
    required this.myId,
    required this.myName,
    required this.backend,
    required this.addressOf,
    required this.confirmPairing,
    required this.persist,
    this.getClipboard,
    this.setClipboard,
    this.myOs = '',
    this.port = kLinkPort,
    this.portOf,
  });

  final String myId;
  String myName;
  final String myOs;
  final InputBackend backend;
  final int port;

  /// Current address of a discovered peer (null if not seen).
  final InternetAddress? Function(String peerId) addressOf;

  /// Link port of a peer (tests run two instances on one machine).
  int Function(String peerId)? portOf;
  final ConfirmPairing confirmPairing;
  final void Function() persist;
  final Future<String?> Function()? getClipboard;
  final Future<void> Function(String)? setClipboard;

  final pairs = <String, PairInfo>{};

  /// The peer we share mouse/keyboard with (null = feature off).
  String? activePeer;

  KvmRole role = KvmRole.idle;
  bool nativeReady = false;
  String? status;
  List<List<double>> myScreens = [];
  List<List<double>> peerScreens = [];

  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void _notify() => _changes.add(null);

  SecureLink? _link;
  bool get connected => _link != null;
  ServerSocket? _server;
  Timer? _timer;
  bool _connecting = false;
  final _heldKeys = <int>{};
  final _heldButtons = <int>{};
  String? _lastClip;
  StreamSubscription<Map<String, dynamic>>? _evSub;

  PairInfo? get activePair => activePeer == null ? null : pairs[activePeer];

  Future<void> start() async {
    _server = await ServerSocket.bind(
      InternetAddress.anyIPv4,
      port,
      shared: true,
    );
    _server!.listen(_onAccept);
    _evSub = backend.events.listen(_onLocalEvent);
    await _ensureNative();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
  }

  Future<void> stop() async {
    _timer?.cancel();
    await _evSub?.cancel();
    _link?.close();
    await _server?.close();
  }

  Future<void> _ensureNative() async {
    if (nativeReady) return;
    try {
      nativeReady = await backend.start();
      if (nativeReady) myScreens = await backend.screens();
    } on Object {
      nativeReady = false;
    }
    _notify();
  }

  Future<void> _tick() async {
    await _ensureNative();
    if (nativeReady && myScreens.isEmpty) {
      myScreens = await backend.screens();
    }
    final peer = activePeer;
    if (peer == null || _link != null || _connecting) return;
    final pair = pairs[peer];
    if (pair == null) return;
    // Only the side with the lower id dials, so the two never race.
    if (myId.compareTo(peer) > 0) return;
    final addr = addressOf(peer);
    if (addr == null) {
      status = 'Letar efter ${pair.name}…';
      _notify();
      return;
    }
    _connecting = true;
    try {
      final link = await SecureLink.connect(
        host: addr,
        port: portOf?.call(peer) ?? port,
        myId: myId,
        myName: myName,
        myOs: myOs,
        expectPeerId: peer,
        lookup: (id) => pairs[id]?.key,
        confirm: (_) async => false,
      );
      await _adopt(link);
    } on Object catch (e) {
      status = 'Kunde inte ansluta: $e';
      _notify();
    } finally {
      _connecting = false;
    }
  }

  /// Pairs with a peer and makes it the active link. [side] is where the
  /// peer's screens should be relative to ours.
  Future<void> pairWith(
    String peerId,
    InternetAddress addr,
    String side,
  ) async {
    status = 'Parkopplar…';
    _notify();
    final link = await SecureLink.connect(
      host: addr,
      port: portOf?.call(peerId) ?? port,
      myId: myId,
      myName: myName,
      myOs: myOs,
      expectPeerId: peerId,
      lookup: (_) => null, // force a fresh pairing
      confirm: confirmPairing,
    );
    pairs[peerId] = PairInfo(
      id: peerId,
      name: link.peerName,
      os: link.peerOs,
      key: link.newPairKey!,
      side: side,
    );
    activePeer = peerId;
    persist();
    await _adopt(link);
    await link.send({'t': 'layout', 'side': side});
  }

  void setActive(String? peerId) {
    activePeer = peerId;
    if (peerId == null || _link?.peerId != peerId) {
      _dropLink();
    }
    persist();
    _notify();
  }

  void forget(String peerId) {
    pairs.remove(peerId);
    if (activePeer == peerId) activePeer = null;
    if (_link?.peerId == peerId) _dropLink();
    persist();
    _notify();
  }

  /// Moves the peer to another side of our screens (synced to the peer).
  Future<void> setSide(String side) async {
    final p = activePair;
    if (p == null) return;
    p.side = side;
    persist();
    await _arm();
    await _link?.send({'t': 'layout', 'side': side});
    _notify();
  }

  // -------------------------------------------------------------- linking

  Future<void> _onAccept(Socket s) async {
    try {
      final link = await SecureLink.accept(
        s,
        myId: myId,
        myName: myName,
        myOs: myOs,
        lookup: (id) => pairs[id]?.key,
        confirm: confirmPairing,
      );
      if (link.newPairKey != null) {
        pairs[link.peerId] = PairInfo(
          id: link.peerId,
          name: link.peerName,
          os: link.peerOs,
          key: link.newPairKey!,
        );
        activePeer = link.peerId;
        persist();
      } else if (activePeer == null) {
        activePeer = link.peerId;
        persist();
      } else if (activePeer != link.peerId) {
        link.close();
        return;
      }
      await _adopt(link);
    } on Object catch (e) {
      status = '$e';
      _notify();
    }
  }

  Future<void> _adopt(SecureLink link) async {
    final old = _link;
    _link = link;
    old?.close();
    final p = pairs[link.peerId];
    if (p != null) {
      p
        ..name = link.peerName
        ..os = link.peerOs;
    }
    status = null;
    role = KvmRole.idle;
    _notify();
    unawaited(_readLoop(link));
    if (myScreens.isEmpty && nativeReady) myScreens = await backend.screens();
    await link.send({'t': 'screens', 'screens': myScreens});
    await _arm();
  }

  Future<void> _arm() async {
    final p = activePair;
    if (!nativeReady) return;
    await backend.arm(_link != null && p != null ? {p.side} : {});
  }

  void _dropLink() {
    _link?.close();
  }

  Future<void> _readLoop(SecureLink link) async {
    try {
      while (true) {
        final m = await link.receive();
        if (m == null) break;
        await _onRemote(m);
      }
    } on Object {
      // fall through to cleanup
    }
    if (_link == link) {
      _link = null;
      await _resetRole();
      peerScreens = [];
      await _arm();
      _notify();
    }
  }

  Future<void> _resetRole() async {
    final p = activePair;
    if (role == KvmRole.controlling && p != null) {
      await backend.stopRemote(p.side, 0.5);
    }
    if (role == KvmRole.controlled) await _releaseHeld();
    role = KvmRole.idle;
  }

  Future<void> _releaseHeld() async {
    for (final k in _heldKeys.toList()) {
      await backend.key(k, false);
    }
    for (final b in _heldButtons.toList()) {
      await backend.button(b, false);
    }
    _heldKeys.clear();
    _heldButtons.clear();
  }

  // ------------------------------------------------- events from this machine

  Future<void> _onLocalEvent(Map<String, dynamic> e) async {
    final link = _link;
    final p = activePair;
    switch (e['t']) {
      case 'edge':
        final side = e['side'] as String;
        final pos = (e['pos'] as num).toDouble();
        if (e['src'] == 'inject') {
          // Cursor we are driving for the peer went back over its edge.
          if (role == KvmRole.controlled && p != null && side == p.side) {
            role = KvmRole.idle;
            await _releaseHeld();
            await link?.send({'t': 'leave', 'pos': pos});
            _notify();
          }
          return;
        }
        // Local cursor left our screens (native already captures input).
        if (link == null ||
            p == null ||
            side != p.side ||
            role == KvmRole.controlled) {
          await backend.stopRemote(side, pos);
          return;
        }
        role = KvmRole.controlling;
        _notify();
        await link.send({'t': 'enter', 'pos': pos});
        final clip = await getClipboard?.call();
        if (clip != null && clip != _lastClip) {
          _lastClip = clip;
          await link.send({'t': 'clip', 'text': clip});
        }
      case 'move':
        if (role == KvmRole.controlling) {
          await link?.send({'t': 'move', 'dx': e['dx'], 'dy': e['dy']});
        }
      case 'btn':
        if (role == KvmRole.controlling) {
          await link?.send({'t': 'btn', 'b': e['b'], 'd': e['d']});
        }
      case 'wheel':
        if (role == KvmRole.controlling) {
          await link?.send({'t': 'wheel', 'dx': e['dx'], 'dy': e['dy']});
        }
      case 'key':
        if (role == KvmRole.controlling) {
          final hid = toHid(myOs, e['code'] as int);
          if (hid != null) {
            await link?.send({'t': 'key', 'hid': hid, 'd': e['d']});
          }
        }
      case 'exit':
        // Emergency exit (Esc ×3); native already released the cursor.
        if (role == KvmRole.controlling) {
          role = KvmRole.idle;
          await link?.send({'t': 'abort'});
          _notify();
        }
      case 'screens':
        myScreens = await backend.screens();
        await link?.send({'t': 'screens', 'screens': myScreens});
        _notify();
    }
  }

  // ------------------------------------------------- messages from the peer

  Future<void> _onRemote(Map<String, dynamic> m) async {
    final p = activePair;
    switch (m['t']) {
      case 'enter':
        if (p == null) return;
        if (role == KvmRole.controlling) {
          // Both pushed at once: let the incoming side win.
          await backend.stopRemote(p.side, 0.5);
        }
        role = KvmRole.controlled;
        await backend.warpEdge(p.side, (m['pos'] as num).toDouble());
        _notify();
      case 'move':
        if (role == KvmRole.controlled) {
          await backend.move(
            (m['dx'] as num).toDouble(),
            (m['dy'] as num).toDouble(),
          );
        }
      case 'btn':
        if (role == KvmRole.controlled) {
          final b = m['b'] as int, d = m['d'] as bool;
          d ? _heldButtons.add(b) : _heldButtons.remove(b);
          await backend.button(b, d);
        }
      case 'wheel':
        if (role == KvmRole.controlled) {
          await backend.wheel(
            (m['dx'] as num).toDouble(),
            (m['dy'] as num).toDouble(),
          );
        }
      case 'key':
        if (role == KvmRole.controlled && p != null) {
          final hid = remapModifiers(m['hid'] as int, fromOs: p.os, toOs: myOs);
          final code = fromHid(myOs, hid);
          if (code == null) return;
          final d = m['d'] as bool;
          d ? _heldKeys.add(code) : _heldKeys.remove(code);
          await backend.key(code, d);
        }
      case 'leave':
        if (role == KvmRole.controlling && p != null) {
          role = KvmRole.idle;
          await backend.stopRemote(p.side, (m['pos'] as num).toDouble());
          _notify();
        }
      case 'abort':
        if (role == KvmRole.controlled) {
          role = KvmRole.idle;
          await _releaseHeld();
          _notify();
        }
      case 'clip':
        final t = m['text'] as String;
        _lastClip = t;
        await setClipboard?.call(t);
      case 'screens':
        peerScreens = [
          for (final s in m['screens'] as List)
            [for (final v in s as List) (v as num).toDouble()],
        ];
        _notify();
      case 'layout':
        if (p != null) {
          p.side = oppositeSide(m['side'] as String);
          persist();
          await _arm();
          _notify();
        }
    }
  }
}
