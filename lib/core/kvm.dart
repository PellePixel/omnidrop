import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'keymap.dart';
import 'secure_link.dart';

/// Native side: captures this computer's mouse/keyboard and injects input.
///
/// Geometry works like an extra monitor in the OS display settings: the other
/// computer's whole desktop is a rectangle placed on ours (in our own desktop
/// coordinates). The cursor crosses wherever it leaves one of our real screens
/// into that rectangle, and points are converted exactly between the two.
/// Motion deltas are in logical points so speed feels the same everywhere.
abstract class InputBackend {
  /// Events: {t:edge, x, y, src: local|inject}, {t:move, dx, dy},
  /// {t:btn, b, d}, {t:wheel, dx, dy}, {t:key, code, d}, {t:exit},
  /// {t:screens}.
  Stream<Map<String, dynamic>> get events;

  /// Installs hooks. False if the OS has not granted permission yet.
  Future<bool> start();

  /// Each real screen as [x, y, w, h] in desktop coordinates.
  Future<List<List<double>>> screens();

  /// Desktop coordinate units per logical point (Windows: DPI scale of the
  /// main screen; macOS: 1).
  Future<double> unitScale() async => 1;

  /// Where the other computer is ([x, y, w, h] in our coordinates); null =
  /// don't let the cursor leave.
  Future<void> arm(List<double>? peerRect);

  /// Leave "controlling" mode: show our cursor at the nearest point on our
  /// screens to ([x], [y]).
  Future<void> stopRemote(double x, double y);

  /// Being controlled: put the cursor at the nearest on-screen point.
  Future<void> warpTo(double x, double y);

  /// The stand-in displays for the other computer ([x, y, w, h] each).
  Future<List<List<double>>> virtualScreens();

  /// macOS: create one virtual display per size in [sizes] ([w, h]), i.e.
  /// one per screen of the other computer. Windows: use [monitor] (from the
  /// virtual display driver) as stand-in, set to the first size if possible.
  Future<bool> setVirtual({
    required bool enable,
    List<List<double>> sizes = const [],
    String name = '',
    String? monitor,
  });

  /// Windows: monitors that could be the stand-in
  /// ({device, adapter, w, h, primary}).
  Future<List<Map<String, dynamic>>> monitors();

  /// Moves the stand-in displays so their top-left corners are at
  /// [origins] ([x, y] each, same order as [virtualScreens]).
  Future<void> placeVirtual(List<List<double>> origins) async {}

  /// Native state for diagnostics.
  Future<Map<String, dynamic>> debug() async => {};

  Future<void> move(double dx, double dy);
  Future<void> button(int b, bool down);
  Future<void> wheel(double dx, double dy);
  Future<void> key(int code, bool down);
}

/// Bounding box [x, y, w, h] of a list of screens.
List<double>? unionOf(List<List<double>> screens) {
  if (screens.isEmpty) return null;
  var l = double.infinity, t = double.infinity;
  var r = double.negativeInfinity, b = double.negativeInfinity;
  for (final s in screens) {
    l = min(l, s[0]);
    t = min(t, s[1]);
    r = max(r, s[0] + s[2]);
    b = max(b, s[1] + s[3]);
  }
  return [l, t, r - l, b - t];
}

/// Given where the receiver's desktop is in the sender's coordinates
/// ([recvInSender]), returns where the sender's desktop is in the receiver's
/// coordinates – the mirror image of a layout.
List<double> mirrorRect(
  List<double> recvInSender,
  List<double> senderUnion,
  List<double> recvUnion,
) {
  final s = recvInSender[2] / recvUnion[2]; // sender units per receiver unit
  return [
    recvUnion[0] + (senderUnion[0] - recvInSender[0]) / s,
    recvUnion[1] + (senderUnion[1] - recvInSender[1]) / s,
    senderUnion[2] / s,
    senderUnion[3] / s,
  ];
}

class PairInfo {
  PairInfo({
    required this.id,
    required this.name,
    required this.os,
    required this.key,
    this.rect,
    this.placed = false,
    this.layoutTime = 0,
  });

  factory PairInfo.fromJson(Map<String, dynamic> j) => PairInfo(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    os: j['os'] as String? ?? '',
    key: base64Decode(j['key'] as String),
    rect: (j['rect'] as List?)?.map((v) => (v as num).toDouble()).toList(),
    placed: j['placed'] as bool? ?? false,
    layoutTime: j['time'] as int? ?? 0,
  );

  final String id;
  String name;
  String os;
  final List<int> key;

  /// The peer's whole desktop, placed on ours: [x, y, w, h] in OUR
  /// coordinates. Its size sets the scale between the two.
  List<double>? rect;

  /// True once the user placed it (else it follows real sizes).
  bool placed;

  /// When the layout was last changed (ms since epoch). On connect, the two
  /// computers keep the newest valid one.
  int layoutTime;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'os': os,
    'key': base64Encode(key),
    'rect': rect,
    'placed': placed,
    'time': layoutTime,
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
  ConfirmPairing confirmPairing;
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

  String? status;
  List<List<double>> myScreens = [];
  List<List<double>> peerScreens = [];
  double myScale = 1;
  double peerScale = 1;

  /// Place the other computer via a stand-in display in OS settings.
  bool virtualMode = false;

  /// Windows: device name (\\.\DISPLAYn) of the virtual display driver's monitor.
  String? virtualMonitor;
  List<List<double>> virtualScreens = [];
  List<double>? get virtualRect => unionOf(virtualScreens);
  String? _virtualApplied;

  /// Where the stand-in displays were last seen/placed; a different position
  /// means the user moved one in the OS settings.
  List<List<double>>? _lastVirtual;

  static bool _sameScreens(List<List<double>>? a, List<List<double>>? b) {
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_sameRect(a[i], b[i])) return false;
    }
    return true;
  }

  /// Where each stand-in display should be, from the layout: on macOS one
  /// per peer screen (so nothing overlaps our own), on Windows one for the
  /// peer's whole desktop.
  List<List<double>> _expectedVirtual() {
    final p = activePair, r = p?.rect, tu = unionOf(peerScreens);
    if (r == null || tu == null) return [];
    if (myOs == 'windows') return [r];
    final k = r[2] / tu[2];
    return [
      for (final s in peerScreens)
        [
          (r[0] + (s[0] - tu[0]) * k).roundToDouble(),
          (r[1] + (s[1] - tu[1]) * k).roundToDouble(),
          (s[2] * k).roundToDouble(),
          (s[3] * k).roundToDouble(),
        ],
    ];
  }

  /// The peer's diagnostics, fetched over the link (for troubleshooting).
  Map<String, dynamic>? peerDiagnostics;

  /// Recent decisions, newest last (shown in diagnostics).
  final log = <String>[];
  void _log(String m) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    log.add('$t $m');
    if (log.length > 40) log.removeAt(0);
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

  /// When the other computer last handed us the cursor. Right after that,
  /// the cursor is held instead of sent straight back by a small wobble.
  DateTime? _enteredAt;
  static const kReturnGrace = Duration(milliseconds: 150);
  StreamSubscription<Map<String, dynamic>>? _evSub;
  int _ticks = 0;

  /// Our layout is sent once the peer's screens are known (needed to
  /// express it), right after connecting.
  bool _layoutSentOnConnect = false;

  // Motion is merged while the previous packet is on its way, so a 1000 Hz
  // mouse never builds a queue (that is what makes it feel choppy).
  double _mx = 0, _my = 0;
  bool _moveInFlight = false;

  void _queueMove(double dx, double dy) {
    _mx += dx;
    _my += dy;
    if (_moveInFlight) return;
    _moveInFlight = true;
    unawaited(() async {
      try {
        while (_mx != 0 || _my != 0) {
          final f = _sendPendingMove();
          if (f != null) await f;
        }
      } finally {
        _moveInFlight = false;
      }
    }());
  }

  /// Sends merged motion now (before a click/key, to keep the order).
  Future<void>? _sendPendingMove() {
    if (_mx == 0 && _my == 0) return null;
    final m = {'t': 'move', 'dx': _mx, 'dy': _my};
    _mx = 0;
    _my = 0;
    return _link?.send(m);
  }

  PairInfo? get activePair => activePeer == null ? null : pairs[activePeer];

  /// Everything needed to see why the mouse does or doesn't cross.
  Future<Map<String, dynamic>> diagnostics({bool includePeer = true}) async {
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
          : {'name': p.name, 'os': p.os, 'rect': p.rect, 'placed': p.placed},
      'myScreens': myScreens,
      'myScale': myScale,
      'peerScreens': peerScreens,
      'peerScale': peerScale,
      'virtualMode': virtualMode,
      'virtualRect': virtualRect,
      'native': native,
      'log': log,
      if (includePeer) 'peer': peerDiagnostics,
    };
  }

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

  Future<void> _readScreens() async {
    try {
      myScreens = await backend.screens();
      myScale = await backend.unitScale();
    } on Object {
      // not available
    }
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
        await _readScreens();
      }
    } on Object {
      nativeReady = false;
    }
    _notify();
  }

  Future<void> _tick() async {
    await _ensureNative();
    if (myScreens.isEmpty) await _readScreens();
    if (_link != null && ++_ticks % 2 == 0) {
      await _link?.send({'t': 'diag?'});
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

  /// Pairs with a peer and makes it the active link.
  Future<void> pairWith(String peerId, InternetAddress addr) async {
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
    );
    activePeer = peerId;
    persist();
    await _adopt(link);
  }

  void setActive(String? peerId) {
    activePeer = peerId;
    if (peerId == null || _link?.peerId != peerId) {
      _link?.close();
    }
    persist();
    unawaited(_applyVirtual());
    _notify();
  }

  void forget(String peerId) {
    pairs.remove(peerId);
    if (activePeer == peerId) activePeer = null;
    if (_link?.peerId == peerId) _link?.close();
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

  // ---------------------------------------------------------------- layout

  /// Places the peer's desktop at [rect] (our coordinates), e.g. after the
  /// user dragged it. Synced to the peer, which stores the mirror image.
  Future<void> setRect(List<double> rect, {bool placed = true}) async {
    final p = activePair;
    if (p == null || rect[2] <= 0 || rect[3] <= 0) return;
    final old = p.rect;
    p.rect = rect;
    final overlaps = _overlapsReal(_mappedPeer(rect));
    p.rect = old;
    if (overlaps) {
      _log('vägrar placering ovanpå egen skärm: ${_fmt(rect)}');
      return;
    }
    if (!_touchesReal(rect)) {
      _log('vägrar placering där skärmarna inte möts: ${_fmt(rect)}');
      return;
    }
    p
      ..rect = rect
      ..placed = placed
      ..layoutTime = placed ? DateTime.now().millisecondsSinceEpoch : 0;
    persist();
    _log('placering: ${_fmt(rect)}${placed ? '' : ' (standard)'}');
    await _placeVirtualFromLayout();
    await _arm();
    await _sendLayout();
    _notify();
  }

  static String _fmt(List<double> r) => r.map((v) => v.round()).join(',');

  Future<void> _sendLayout() async {
    final p = activePair,
        mine = unionOf(myScreens),
        theirs = unionOf(peerScreens);
    if (p?.rect == null || mine == null || theirs == null) return;
    await _link?.send({
      't': 'layout',
      'rect': p!.rect,
      'from': mine,
      'to': theirs,
      'placed': p.placed,
      'time': p.layoutTime,
    });
  }

  /// Until placed by hand: the peer to the right of us, centred, at its real
  /// size. Only the lower id decides; the other gets the mirror image.
  Future<void> _ensureDefaultRect() async {
    final p = activePair;
    final mine = unionOf(myScreens), theirs = unionOf(peerScreens);
    if (p == null || p.placed || mine == null || theirs == null) return;
    if (myId.compareTo(p.id) > 0) return;
    final s = myScale / peerScale; // our units per peer unit, by real size
    final w = theirs[2] * s, h = theirs[3] * s;
    final want = [mine[0] + mine[2], mine[1] + (mine[3] - h) / 2, w, h];
    if (p.rect != null && _sameRect(p.rect, want)) return;
    await setRect(want, placed: false);
  }

  static bool _sameRect(List<double>? a, List<double>? b) {
    if (a == null || b == null || a.length < 4 || b.length < 4) return false;
    for (var i = 0; i < 4; i++) {
      if ((a[i] - b[i]).abs() > 0.5) return false;
    }
    return true;
  }

  /// A point in the peer's coordinates → ours.
  (double, double)? _fromPeer(double x, double y) {
    final r = activePair?.rect, theirs = unionOf(peerScreens);
    if (r == null || theirs == null) return null;
    final k = r[2] / theirs[2];
    return (r[0] + (x - theirs[0]) * k, r[1] + (y - theirs[1]) * k);
  }

  /// How far inside our screens a crossing cursor lands. The point where it
  /// left the other computer maps to exactly our edge, so without a margin
  /// the slightest wobble sends it straight back.
  static const kEntryInset = 6.0;

  /// [p] moved onto the nearest of our real screens, [kEntryInset] in from
  /// its edges (a point between screens could otherwise strand the cursor).
  (double, double) _onMyScreen((double, double) p) {
    if (myScreens.isEmpty) return p;
    (double, double)? best;
    var bestD = double.infinity;
    for (final s in myScreens) {
      final inset = min(kEntryInset, min(s[2], s[3]) / 4);
      final x = p.$1.clamp(s[0] + inset, s[0] + s[2] - 1 - inset).toDouble();
      final y = p.$2.clamp(s[1] + inset, s[1] + s[3] - 1 - inset).toDouble();
      final d = (x - p.$1) * (x - p.$1) + (y - p.$2) * (y - p.$2);
      if (d < bestD) {
        bestD = d;
        best = (x, y);
      }
    }
    return best!;
  }

  // ------------------------------------------------------- virtual display

  /// Creates/removes the stand-in displays to match the current settings.
  Future<void> _applyVirtual({bool force = false}) async {
    if (!nativeReady) return;
    final p = activePair;
    var key = 'off';
    var sizes = <List<double>>[];
    if (virtualMode && p != null) {
      final want = _expectedVirtual();
      final tu = unionOf(peerScreens);
      if (want.isNotEmpty && tu != null) {
        // Windows: the driver's monitor gets the peer's real size (1:1).
        final s = myScale / peerScale;
        sizes = myOs == 'windows'
            ? [
                [(tu[2] * s).roundToDouble(), (tu[3] * s).roundToDouble()],
              ]
            : [
                for (final v in want)
                  [v[2].roundToDouble(), v[3].roundToDouble()],
              ];
        key = myOs == 'windows'
            ? 'mon:$virtualMonitor:${sizes.first}'
            : '$sizes:${p.name}';
      } else {
        key = _virtualApplied ?? 'off'; // wait until we know the sizes
      }
    }
    if (force || key != _virtualApplied) {
      _virtualApplied = key;
      _lastVirtual = null;
      try {
        await backend.setVirtual(
          enable: key != 'off',
          sizes: sizes,
          name: p == null ? 'OmniDrop' : 'OmniDrop – ${p.name}',
          monitor: virtualMonitor,
        );
      } on Object {
        // unsupported here
      }
    }
    await _refreshScreens();
  }

  /// Puts the stand-in displays where the layout says the peer is.
  Future<void> _placeVirtualFromLayout() async {
    final want = _expectedVirtual();
    if (want.isEmpty || virtualScreens.length != want.length) return;
    final origins = [
      for (final w in want) [w[0], w[1]],
    ];
    var same = true;
    for (var i = 0; i < want.length; i++) {
      if ((origins[i][0] - virtualScreens[i][0]).abs() > 0.5 ||
          (origins[i][1] - virtualScreens[i][1]).abs() > 0.5) {
        same = false;
      }
    }
    if (!same) {
      _log(
        'flyttar virtuell skärm till '
        '${origins.map((o) => o.map((v) => v.round()).join(',')).join(' ')}',
      );
      await backend.placeVirtual(origins);
      virtualScreens = await backend.virtualScreens();
    }
    _lastVirtual = virtualScreens;
  }

  /// True if any of [rects] covers part of one of our real screens.
  bool _overlapsReal(List<List<double>> rects) {
    for (final r in rects) {
      for (final m in myScreens) {
        if (r[0] < m[0] + m[2] - 1 &&
            r[0] + r[2] > m[0] + 1 &&
            r[1] < m[1] + m[3] - 1 &&
            r[1] + r[3] > m[1] + 1) {
          return true;
        }
      }
    }
    return false;
  }

  List<List<double>> _prevMyScreens = [];

  /// Peer screens mapped into our coordinates for a given placement.
  List<List<double>> _mappedPeer(List<double> r) {
    final tu = unionOf(peerScreens);
    if (tu == null) return [r];
    final k = r[2] / tu[2];
    return [
      for (final s in peerScreens)
        [
          r[0] + (s[0] - tu[0]) * k,
          r[1] + (s[1] - tu[1]) * k,
          s[2] * k,
          s[3] * k,
        ],
    ];
  }

  /// A placement is only valid if a peer screen shares an edge with one of
  /// ours – otherwise the cursor could leave but never come back.
  bool _touchesReal(List<double>? r) {
    if (r == null) return false;
    if (myScreens.isEmpty || peerScreens.isEmpty) return true; // unknown yet
    const gap = 3.0, minShared = 20.0;
    for (final a in _mappedPeer(r)) {
      for (final b in myScreens) {
        final vShared = min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1]);
        final hShared = min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0]);
        final sideBySide =
            ((a[0] + a[2]) - b[0]).abs() <= gap ||
            ((b[0] + b[2]) - a[0]).abs() <= gap;
        final stacked =
            ((a[1] + a[3]) - b[1]).abs() <= gap ||
            ((b[1] + b[3]) - a[1]).abs() <= gap;
        if ((sideBySide && vShared >= minShared) ||
            (stacked && hShared >= minShared)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Windows: the driver's monitor may end up a different size than the
  /// layout (e.g. the mode didn't exist); then its real size is the layout.
  Future<bool> _adoptVirtualSize() async {
    final p = activePair, r = p?.rect;
    if (myOs != 'windows' || r == null || virtualScreens.isEmpty) return false;
    final v = virtualScreens.first;
    if ((v[2] - r[2]).abs() <= 2 && (v[3] - r[3]).abs() <= 2) return false;
    _log(
      'virtuell skärm är ${v[2].round()}×${v[3].round()} – använder den storleken',
    );
    await setRect([r[0], r[1], v[2], v[3]]);
    return true;
  }

  /// Re-reads our screens; a moved stand-in display moves the layout.
  Future<void> _refreshScreens() async {
    final before = _prevMyScreens;
    await _readScreens();
    _prevMyScreens = myScreens;
    // Our own screens moved (OS rearranged, or a real monitor was moved):
    // not a move of the other computer – just put the stand-ins back.
    final realMoved = before.isNotEmpty && !_sameScreens(before, myScreens);
    virtualScreens = nativeReady && virtualMode
        ? await backend.virtualScreens()
        : [];
    final p = activePair;
    if (virtualScreens.isEmpty) _lastVirtual = null;
    if (p != null && virtualScreens.isNotEmpty) {
      final last = _lastVirtual;
      if ((last == null || last.length != virtualScreens.length) &&
          p.rect != null) {
        // Just created: put them where the computers are already arranged.
        await _placeVirtualFromLayout();
        if (await _adoptVirtualSize()) return;
      } else if (realMoved && p.rect != null) {
        _log('egna skärmar flyttade – lägger tillbaka virtuella skärmar');
        _lastVirtual = null;
        await _placeVirtualFromLayout();
        if (await _adoptVirtualSize()) return;
      } else if (last != null && !_sameScreens(virtualScreens, last)) {
        // The user moved one in the OS display settings: shift the whole
        // layout by the same amount (Windows: adopt its rect as is).
        _lastVirtual = virtualScreens;
        List<double>? rect;
        if (myOs == 'windows') {
          rect = virtualScreens.first;
        } else {
          for (var i = 0; i < last.length && rect == null; i++) {
            final dx = virtualScreens[i][0] - last[i][0];
            final dy = virtualScreens[i][1] - last[i][1];
            if (dx.abs() > 0.5 || dy.abs() > 0.5) {
              final r = p.rect!;
              rect = [r[0] + dx, r[1] + dy, r[2], r[3]];
            }
          }
        }
        if (rect != null) {
          final bad = _overlapsReal(_mappedPeer(rect)) || !_touchesReal(rect);
          if (bad) {
            // Would put the other computer on top of our own screen.
            _log(
              'ignorerar flytt (överlappar eller rör inte egen skärm) → ${_fmt(rect)}',
            );
            _lastVirtual = null;
            await _placeVirtualFromLayout();
          } else {
            _log('virtuell skärm flyttad i inställningarna → ${_fmt(rect)}');
            await setRect(rect);
            return;
          }
        }
      }
    }
    await _ensureDefaultRect();
    await _arm();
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
    peerReady = false;
    _log('ansluten till ${link.peerName}');
    _notify();
    unawaited(_readLoop(link));
    if (myScreens.isEmpty) await _readScreens();
    await link.send({'t': 'ready', 'ok': nativeReady});
    await link.send({'t': 'screens', 'screens': myScreens, 'scale': myScale});
    await link.send({'t': 'diag?'});
    _layoutSentOnConnect = false;
    await _arm();
  }

  Future<void> _arm() async {
    final p = activePair;
    if (!nativeReady) return;
    final ok = _link != null && p?.rect != null && peerReady;
    await backend.arm(ok ? p!.rect : null);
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
      _log('anslutningen bröts');
      await _resetRole();
      await _arm();
      _notify();
    }
  }

  Future<void> _resetRole() async {
    if (role == KvmRole.controlling) await _giveBackHere();
    if (role == KvmRole.controlled) await _releaseHeld();
    role = KvmRole.idle;
  }

  /// Shows our cursor again in the middle of the edge it left from.
  Future<void> _giveBackHere() async {
    final r = activePair?.rect, mine = unionOf(myScreens);
    if (r == null || mine == null) {
      await backend.stopRemote(0, 0);
      return;
    }
    // Nearest point of our desktop to the peer's centre.
    final cx = r[0] + r[2] / 2, cy = r[1] + r[3] / 2;
    await backend.stopRemote(
      cx.clamp(mine[0], mine[0] + mine[2]),
      cy.clamp(mine[1], mine[1] + mine[3]),
    );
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
        final x = (e['x'] as num).toDouble(), y = (e['y'] as num).toDouble();
        if (e['src'] == 'inject') {
          // Cursor we are driving for the peer went back over to it.
          if (role == KvmRole.controlled) {
            final since = _enteredAt == null
                ? null
                : DateTime.now().difference(_enteredAt!);
            if (since != null && since < kReturnGrace) return;
            role = KvmRole.idle;
            await _releaseHeld();
            _log(
              'musen tillbaka till ${p?.name} vid ${x.round()},${y.round()}',
            );
            await link?.send({'t': 'leave', 'x': x, 'y': y});
            // Whatever was copied here while being controlled goes along.
            final clip = await getClipboard?.call();
            if (clip != null && clip != _lastClip) {
              _lastClip = clip;
              await link?.send({'t': 'clip', 'text': clip});
            }
            _notify();
          }
          return;
        }
        // Local cursor left our screens (native already captures input).
        _log(
          'pekaren lämnar skärmen vid ${x.round()},${y.round()} – '
          'ansluten=${link != null} redo=$peerReady roll=${role.name}',
        );
        if (link == null ||
            p == null ||
            !peerReady ||
            role == KvmRole.controlled) {
          await backend.stopRemote(x, y);
          return;
        }
        role = KvmRole.controlling;
        _notify();
        await link.send({'t': 'enter', 'x': x, 'y': y});
        final clip = await getClipboard?.call();
        if (clip != null && clip != _lastClip) {
          _lastClip = clip;
          await link.send({'t': 'clip', 'text': clip});
        }
      case 'move':
        if (role == KvmRole.controlling) {
          _queueMove((e['dx'] as num).toDouble(), (e['dy'] as num).toDouble());
        }
      case 'btn':
        if (role == KvmRole.controlling) {
          unawaited(_sendPendingMove());
          await link?.send({'t': 'btn', 'b': e['b'], 'd': e['d']});
        }
      case 'wheel':
        if (role == KvmRole.controlling) {
          unawaited(_sendPendingMove());
          await link?.send({'t': 'wheel', 'dx': e['dx'], 'dy': e['dy']});
        }
      case 'key':
        if (role == KvmRole.controlling) {
          final hid = toHid(myOs, e['code'] as int);
          if (hid != null) {
            unawaited(_sendPendingMove());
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
        await link?.send({
          't': 'screens',
          'screens': myScreens,
          'scale': myScale,
        });
        _notify();
    }
  }

  // ------------------------------------------------- messages from the peer

  Future<void> _onRemote(Map<String, dynamic> m) async {
    final p = activePair;
    switch (m['t']) {
      case 'enter':
        final at = _fromPeer(
          (m['x'] as num).toDouble(),
          (m['y'] as num).toDouble(),
        );
        _log('${p?.name} för över musen hit → $at');
        if (p == null || at == null) return;
        if (!_touchesReal(p.rect)) {
          // Our layout says there is no way back: refuse instead of trapping
          // the cursor here, and resync the layout.
          _log('vägrar ta emot musen – placeringen saknar väg tillbaka');
          await _link?.send({'t': 'leave', 'x': at.$1, 'y': at.$2});
          await _link?.send({'t': 'layout?'});
          return;
        }
        if (role == KvmRole.controlling) {
          await _giveBackHere(); // both pushed at once: incoming side wins
        }
        role = KvmRole.controlled;
        _enteredAt = DateTime.now();
        final land = _onMyScreen(at);
        await backend.warpTo(land.$1, land.$2);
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
        if (role == KvmRole.controlling) {
          role = KvmRole.idle;
          final at = _fromPeer(
            (m['x'] as num).toDouble(),
            (m['y'] as num).toDouble(),
          );
          if (at == null) {
            await _giveBackHere();
          } else {
            final land = _onMyScreen(at);
            await backend.stopRemote(land.$1, land.$2);
          }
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
        _log('${p?.name} kan ta emot musen: $peerReady');
        if (!peerReady && role == KvmRole.controlling) {
          role = KvmRole.idle;
          await _giveBackHere();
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
        peerScale = (m['scale'] as num?)?.toDouble() ?? 1;
        if (p != null && p.placed && p.rect != null) {
          // Keep its position; adopt a changed aspect (e.g. new monitor).
          final theirs = unionOf(peerScreens)!;
          final r = p.rect!;
          final k = r[2] / theirs[2];
          final h = theirs[3] * k;
          if ((h - r[3]).abs() > 1) p.rect = [r[0], r[1], r[2], h];
        }
        await _ensureDefaultRect();
        await _applyVirtual();
        if (!_layoutSentOnConnect) {
          _layoutSentOnConnect = true;
          await _sendLayout();
        }
        _notify();
      case 'layout':
        final mine = unionOf(myScreens);
        if (p == null || mine == null) return;
        final rect = mirrorRect(
          [for (final v in m['rect'] as List) (v as num).toDouble()],
          [for (final v in m['from'] as List) (v as num).toDouble()],
          [for (final v in m['to'] as List) (v as num).toDouble()],
        );
        final theirTime = m['time'] as int? ?? 0;
        final mineValid = p.rect != null && _touchesReal(p.rect);
        final theirsValid = _touchesReal(rect);
        final takeTheirs =
            theirsValid &&
            (!mineValid ||
                theirTime > p.layoutTime ||
                (theirTime == p.layoutTime && p.id.compareTo(myId) < 0));
        if (!takeTheirs) {
          _log(
            'behåller egen placering (${p.name}s är '
            '${theirsValid ? 'äldre' : 'ogiltig'})',
          );
          // Make sure the peer ends up with the same layout as us.
          if (mineValid && theirTime != p.layoutTime) await _sendLayout();
          return;
        }
        p
          ..rect = rect
          ..placed = m['placed'] as bool? ?? true
          ..layoutTime = theirTime;
        persist();
        _log('placering från ${p.name}: ${_fmt(rect)}');
        await _applyVirtual(); // size may have changed
        await _placeVirtualFromLayout();
        await _arm();
        _notify();
      case 'layout?':
        await _sendLayout();
      case 'diag?':
        await _link?.send({
          't': 'diag',
          'd': await diagnostics(includePeer: false),
        });
      case 'diag':
        peerDiagnostics = (m['d'] as Map?)?.cast<String, dynamic>();
    }
  }
}
