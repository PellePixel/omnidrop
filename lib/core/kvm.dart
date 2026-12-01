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

  /// Edges where pushing the cursor out should leave this computer:
  /// side → [from, to] as fractions along that edge (where the other
  /// computer's screens touch ours).
  Future<void> arm(Map<String, List<double>> edges);

  /// Leave "controlling" mode: show the cursor just inside [side] at [pos].
  Future<void> stopRemote(String side, double pos);

  /// Being controlled: place the cursor just inside [side] at [pos].
  Future<void> warpEdge(String side, double pos);

  /// The stand-in display for the other computer, if any ([x, y, w, h]).
  Future<List<double>?> virtualScreen();

  /// macOS: create/remove a virtual display of [w]×[h] points.
  /// Windows: use [monitor] (from a virtual display driver) as stand-in.
  Future<bool> setVirtual({
    required bool enable,
    double w = 0,
    double h = 0,
    String name = '',
    String? monitor,
  });

  /// Windows: monitors that could be the stand-in
  /// ({device, adapter, x, y, w, h, primary}).
  Future<List<Map<String, dynamic>>> monitors();

  /// Moves the stand-in display so its top-left is at [x], [y].
  Future<void> placeVirtual(double x, double y) async {}

  /// Native state for diagnostics.
  Future<Map<String, dynamic>> debug() async => {};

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
    this.start = 0,
    this.end = 1,
    this.spanSet = false,
  });

  factory PairInfo.fromJson(Map<String, dynamic> j) => PairInfo(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    os: j['os'] as String? ?? '',
    key: base64Decode(j['key'] as String),
    side: j['side'] as String? ?? 'right',
    start: (j['start'] as num?)?.toDouble() ?? 0,
    end: (j['end'] as num?)?.toDouble() ?? 1,
    spanSet: j['spanSet'] as bool? ?? false,
  );

  final String id;
  String name;
  String os;
  final List<int> key;

  /// Where this peer's screens sit relative to ours.
  String side;

  /// The peer's edge expressed in fractions of OUR edge on [side]: e.g.
  /// 0.25..0.75 means it is half as tall as us and centred. Values may go
  /// outside 0..1 when the peer is bigger.
  double start;
  double end;

  /// False until the user (or the peer) placed it; then sizes decide.
  bool spanSet;

  /// Converts a fraction along the PEER's edge to one along ours.
  double fromPeer(double f) => (start + f * (end - start)).clamp(0.0, 1.0);

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'os': os,
    'key': base64Encode(key),
    'side': side,
    'start': start,
    'end': end,
    'spanSet': spanSet,
  };
}

enum KvmRole { idle, controlling, controlled }

/// Side and span of a stand-in display [v] next to the [real] screens, i.e.
/// where the user put the other computer in the OS display settings.
(String, double, double)? layoutFromVirtual(
  List<List<double>> real,
  List<double> v,
) {
  if (real.isEmpty || v.length < 4) return null;
  var l = double.infinity, t = double.infinity;
  var r = double.negativeInfinity, b = double.negativeInfinity;
  for (final s in real) {
    l = s[0] < l ? s[0] : l;
    t = s[1] < t ? s[1] : t;
    r = s[0] + s[2] > r ? s[0] + s[2] : r;
    b = s[1] + s[3] > b ? s[1] + s[3] : b;
  }
  final vl = v[0], vt = v[1], vr = v[0] + v[2], vb = v[1] + v[3];
  String side;
  if (vl >= r - 1) {
    side = 'right';
  } else if (vr <= l + 1) {
    side = 'left';
  } else if (vt >= b - 1) {
    side = 'bottom';
  } else if (vb <= t + 1) {
    side = 'top';
  } else {
    final dx = (vl + vr) / 2 - (l + r) / 2, dy = (vt + vb) / 2 - (t + b) / 2;
    side = dx.abs() / (r - l) > dy.abs() / (b - t)
        ? (dx > 0 ? 'right' : 'left')
        : (dy > 0 ? 'bottom' : 'top');
  }
  return side == 'left' || side == 'right'
      ? (side, (vt - t) / (b - t), (vb - t) / (b - t))
      : (side, (vl - l) / (r - l), (vr - l) / (r - l));
}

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

  /// Whether the other computer can take over the mouse (e.g. a Mac
  /// without the Accessibility permission cannot). We never hand over the
  /// mouse to a computer that can't move it.
  bool peerReady = false;

  /// Recent decisions, newest last (shown in diagnostics).
  final log = <String>[];
  void _log(String m) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    log.add('$t $m');
    if (log.length > 40) log.removeAt(0);
  }

  /// Everything needed to see why the mouse does or doesn't cross.
  Future<Map<String, dynamic>> diagnostics() async {
    Map<String, dynamic> native = {};
    try {
      native = await backend.debug();
    } on Object catch (e) {
      native = {'error': '$e'};
    }
    final p = activePair;
    return {
      'time': DateTime.now().toIso8601String(),
      'os': myOs,
      'nativeReady': nativeReady,
      'connected': connected,
      'peerReady': peerReady,
      'role': role.name,
      'status': status,
      'activePeer': activePeer,
      'pair': p == null
          ? null
          : {
              'name': p.name,
              'os': p.os,
              'side': p.side,
              'start': p.start,
              'end': p.end,
            },
      'myScreens': myScreens,
      'peerScreens': peerScreens,
      'virtualMode': virtualMode,
      'virtualRect': virtualRect,
      'native': native,
      'log': log,
    };
  }

  String? status;
  List<List<double>> myScreens = [];
  List<List<double>> peerScreens = [];

  /// Place the other computer via a stand-in display in OS settings.
  bool virtualMode = false;

  /// Windows: device name (\\.\DISPLAYn) of the virtual display driver's monitor.
  String? virtualMonitor;
  List<double>? virtualRect;
  String? _virtualApplied;

  /// Where the stand-in display was last seen/placed; a different position
  /// means the user moved it in the OS settings.
  List<double>? _lastVirtualRect;

  static bool _sameRect(List<double>? a, List<double>? b) {
    if (a == null || b == null || a.length < 4 || b.length < 4) return false;
    for (var i = 0; i < 4; i++) {
      if ((a[i] - b[i]).abs() > 0.5) return false;
    }
    return true;
  }

  /// Puts the stand-in display where the current layout says the peer is.
  Future<void> _placeVirtualFromLayout() async {
    final p = activePair, v = virtualRect;
    if (p == null || v == null || myScreens.isEmpty) return;
    var l = double.infinity, t = double.infinity;
    var r = double.negativeInfinity, b = double.negativeInfinity;
    for (final s in myScreens) {
      l = s[0] < l ? s[0] : l;
      t = s[1] < t ? s[1] : t;
      r = s[0] + s[2] > r ? s[0] + s[2] : r;
      b = s[1] + s[3] > b ? s[1] + s[3] : b;
    }
    final w = v[2], h = v[3];
    final (x, y) = switch (p.side) {
      'right' => (r, t + p.start * (b - t)),
      'left' => (l - w, t + p.start * (b - t)),
      'top' => (l + p.start * (r - l), t - h),
      _ => (l + p.start * (r - l), b),
    };
    final want = [x.roundToDouble(), y.roundToDouble(), w, h];
    if (_sameRect(want, v)) {
      _lastVirtualRect = v;
      return;
    }
    _lastVirtualRect = want; // so the resulting screen event isn't a "move"
    _log('placerar virtuell skärm vid ${want[0]},${want[1]}');
    await backend.placeVirtual(want[0], want[1]);
    virtualRect = await backend.virtualScreen();
    _lastVirtualRect = virtualRect ?? want;
  }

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
      if (nativeReady) {
        await _applyVirtual(force: true);
        await _link?.send({'t': 'ready', 'ok': true});
      } else if (myScreens.isEmpty) {
        // Screen sizes need no permission; the peer needs them to draw us.
        myScreens = await backend.screens();
      }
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
    await _sendLayout();
  }

  void setActive(String? peerId) {
    activePeer = peerId;
    if (peerId == null || _link?.peerId != peerId) {
      _dropLink();
    }
    persist();
    unawaited(_applyVirtual());
    _notify();
  }

  Future<void> setVirtualMode(bool on, {String? monitor}) async {
    virtualMode = on;
    virtualMonitor = monitor ?? virtualMonitor;
    persist();
    await _applyVirtual();
    _notify();
  }

  /// Creates/removes the stand-in display to match the current settings.
  Future<void> _applyVirtual({bool force = false}) async {
    if (!nativeReady) return;
    final p = activePair;
    var key = 'off';
    var w = 0.0, h = 0.0;
    if (virtualMode && p != null) {
      if (myOs == 'windows') {
        key = 'mon:$virtualMonitor';
      } else if (peerScreens.isNotEmpty) {
        w = _span(peerScreens, false);
        h = _span(peerScreens, true);
        key = '${w.round()}x${h.round()}:${p.name}';
      } else {
        key = _virtualApplied ?? 'off'; // wait for the peer's screen sizes
      }
    }
    if (force || key != _virtualApplied) {
      _virtualApplied = key;
      try {
        await backend.setVirtual(
          enable: key != 'off',
          w: w,
          h: h,
          name: p == null ? 'OmniDrop' : 'OmniDrop – ${p.name}',
          monitor: virtualMonitor,
        );
      } on Object {
        // unsupported here
      }
    }
    await _refreshScreens();
  }

  /// Re-reads our screens; in virtual mode the OS arrangement is the layout.
  Future<void> _refreshScreens() async {
    if (!nativeReady) return;
    myScreens = await backend.screens();
    virtualRect = virtualMode ? await backend.virtualScreen() : null;
    final p = activePair;
    final v = virtualRect;
    if (v == null) _lastVirtualRect = null;
    if (p != null && v != null) {
      if (_lastVirtualRect == null && p.spanSet) {
        // Just created: put it where the computers are already arranged.
        await _placeVirtualFromLayout();
      } else if (!_sameRect(v, _lastVirtualRect)) {
        // The user moved it in the display settings: that is the layout now.
        _lastVirtualRect = v;
        final l = layoutFromVirtual(myScreens, v);
        if (l != null) {
          _log(
            'virtuell skärm flyttad → ${l.$1} ${l.$2.toStringAsFixed(2)}–${l.$3.toStringAsFixed(2)}',
          );
          await setLayout(l.$1, l.$2, l.$3);
          return;
        }
      }
    }
    _defaultSpan();
    await _arm();
    _notify();
  }

  void forget(String peerId) {
    pairs.remove(peerId);
    if (activePeer == peerId) activePeer = null;
    if (_link?.peerId == peerId) _dropLink();
    persist();
    unawaited(_applyVirtual());
    _notify();
  }

  /// Places the peer's screens on [side] of ours, covering [start]..[end]
  /// of our edge (synced to the peer, which stores the mirror image).
  Future<void> setLayout(String side, double start, double end) async {
    final p = activePair;
    if (p == null || end - start < 0.01) return;
    p
      ..side = side
      ..start = start
      ..end = end
      ..spanSet = true;
    persist();
    await _arm();
    await _sendLayout();
    _notify();
  }

  Future<void> _sendLayout() async {
    final p = activePair;
    if (p == null) return;
    await _link?.send({
      't': 'layout',
      'side': p.side,
      'start': p.start,
      'end': p.end,
      'set': p.spanSet,
    });
  }

  static double _span(List<List<double>> screens, bool vertical) {
    if (screens.isEmpty) return 0;
    var lo = double.infinity, hi = double.negativeInfinity;
    for (final s in screens) {
      final a = vertical ? s[1] : s[0];
      final b = a + (vertical ? s[3] : s[2]);
      if (a < lo) lo = a;
      if (b > hi) hi = b;
    }
    return hi - lo;
  }

  /// Until placed by hand, size the peer by real screen sizes, centred.
  void _defaultSpan() {
    final p = activePair;
    if (p == null || p.spanSet) return;
    final vertical = p.side == 'left' || p.side == 'right';
    final mine = _span(myScreens, vertical),
        theirs = _span(peerScreens, vertical);
    if (mine <= 0 || theirs <= 0) return;
    final r = theirs / mine;
    p
      ..start = (1 - r) / 2
      ..end = (1 + r) / 2;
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
    peerReady = false;
    _notify();
    unawaited(_readLoop(link));
    if (myScreens.isEmpty) {
      try {
        myScreens = await backend.screens();
      } on Object {
        // not available
      }
    }
    await link.send({'t': 'ready', 'ok': nativeReady});
    await link.send({'t': 'screens', 'screens': myScreens});
    if (pairs[link.peerId]?.spanSet ?? false) await _sendLayout();
    await _arm();
  }

  Future<void> _arm() async {
    final p = activePair;
    if (!nativeReady) return;
    if (_link == null || p == null || !peerReady) {
      await backend.arm({});
      return;
    }
    final edges = {
      p.side: [p.start.clamp(0.0, 1.0), p.end.clamp(0.0, 1.0)],
    };
    _log('bevakar kant: $edges');
    await backend.arm(edges);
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
      peerReady = false;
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
        _log(
          'kant $side ${pos.toStringAsFixed(2)} (lokal) – ansluten=${link != null} '
          'redo=$peerReady sida=${p?.side} roll=${role.name}',
        );
        if (link == null ||
            p == null ||
            side != p.side ||
            !peerReady ||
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
        await _refreshScreens();
        await link?.send({'t': 'screens', 'screens': myScreens});
        _notify();
    }
  }

  // ------------------------------------------------- messages from the peer

  Future<void> _onRemote(Map<String, dynamic> m) async {
    final p = activePair;
    switch (m['t']) {
      case 'enter':
        _log('motparten för över musen hit (${m['pos']})');
        if (p == null) return;
        if (role == KvmRole.controlling) {
          // Both pushed at once: let the incoming side win.
          await backend.stopRemote(p.side, 0.5);
        }
        role = KvmRole.controlled;
        await backend.warpEdge(
          p.side,
          p.fromPeer((m['pos'] as num).toDouble()),
        );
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
          await backend.stopRemote(
            p.side,
            p.fromPeer((m['pos'] as num).toDouble()),
          );
          _notify();
        }
      case 'abort':
        if (role == KvmRole.controlled) {
          role = KvmRole.idle;
          await _releaseHeld();
          _notify();
        }
      case 'ready':
        peerReady = m['ok'] == true;
        _log('motparten kan ta emot musen: $peerReady');
        if (!peerReady && role == KvmRole.controlling && p != null) {
          role = KvmRole.idle;
          await backend.stopRemote(p.side, 0.5);
        }
        await _arm();
        _notify();
      case 'clip':
        final t = m['text'] as String;
        _lastClip = t;
        await setClipboard?.call(t);
      case 'screens':
        peerScreens = [
          for (final s in m['screens'] as List)
            [for (final v in s as List) (v as num).toDouble()],
        ];
        _defaultSpan();
        await _applyVirtual();
        _notify();
      case 'layout':
        if (p != null) {
          // The peer sent where WE are on ITS side; store the mirror image.
          final s0 = (m['start'] as num?)?.toDouble() ?? 0;
          final e0 = (m['end'] as num?)?.toDouble() ?? 1;
          final len = e0 - s0;
          if (len <= 0) return;
          p
            ..side = oppositeSide(m['side'] as String)
            ..start = -s0 / len
            ..end = (1 - s0) / len
            ..spanSet = m['set'] as bool? ?? true;
          // Not placed by hand yet: derive from real screen sizes instead.
          _defaultSpan();
          persist();
          _log(
            'placering från ${p.name}: ${p.side} ${p.start.toStringAsFixed(2)}–${p.end.toStringAsFixed(2)}',
          );
          await _placeVirtualFromLayout();
          await _arm();
          _notify();
        }
    }
  }
}
