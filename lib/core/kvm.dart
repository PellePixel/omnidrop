import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Hmac, SecretKey;

import 'keymap.dart';
import 'discovery.dart';
import 'drives.dart';
import 'secure_link.dart';

/// Native side: captures this computer's mouse/keyboard and injects input.
///
/// Geometry works like extra monitors in the OS display settings: each other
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

  /// Where the other computers are ([x, y, w, h] each, in our coordinates);
  /// empty = don't let the cursor leave.
  Future<void> arm(List<List<double>> peerRects);

  /// Leave "controlling" mode: show our cursor at the nearest point on our
  /// screens to ([x], [y]).
  Future<void> stopRemote(double x, double y);

  /// Being controlled: put the cursor at the nearest on-screen point.
  Future<void> warpTo(double x, double y);

  /// The stand-in displays for the other computers ([x, y, w, h] each).
  Future<List<List<double>>> virtualScreens();

  /// macOS: create one virtual display per size in [sizes] ([w, h]), i.e.
  /// one per screen of the other computer. Windows: use [monitor] (from the
  /// virtual display driver) as stand-in, set to the first size if possible.
  /// [sharp] (Windows): the stand-in runs at twice the pixels and 200 %
  /// (for a computer with a retina screen: its windows there are drawn
  /// sharp for it).
  Future<bool> setVirtual({
    required bool enable,
    List<List<double>> sizes = const [],
    String name = '',
    String? monitor,
    bool sharp = false,
  });

  /// Windows: monitors that could be the stand-in
  /// ({device, adapter, w, h, primary}).
  Future<List<Map<String, dynamic>>> monitors();

  /// Moves the stand-in displays so their top-left corners are at
  /// [origins] ([x, y] each, same order as [virtualScreens]).
  Future<void> placeVirtual(List<List<double>> origins) async {}

  /// Native state for diagnostics.
  Future<Map<String, dynamic>> debug() async => {};

  // ---- Screen sharing (default: not available on this platform) ----

  /// Starts sending {t: frame, data: JPEG bytes, rect: [x, y, w, h]} events
  /// (rect = the desktop area the picture shows, in our coordinates).
  /// Returns null on success, else a reason to show the viewer.
  /// With [ext] (a device id), only that extended screen (see
  /// [extendStart]) is captured; its frames carry {id: ext}, the whole
  /// screen's {id: 'desk'}. Several captures can run at once.
  Future<String?> startCapture({
    int maxWidth = 1600,
    int fps = 20,
    String? ext,
  }) async => 'Skärmdelning stöds inte på den här enheten';
  Future<void> stopCapture({String? ext}) async {}

  /// Locks this computer's screen (asked by a paired phone).
  Future<bool> lockScreen() async => false;

  /// [key]: 'desk', a device id or 'w<id>'. Asks for a whole picture next
  /// and/or sets the JPEG quality (0.2-0.9).
  Future<void> captureControl(
    String key, {
    bool keyFrame = false,
    double? quality,
    bool ack = false,
  }) async {}

  /// Extended screen: creates an extra display on this computer for another
  /// device that is [w]×[h] pixels with [dpr] pixels per point. Returns null
  /// on success, else a reason to show on that device.
  Future<String?> extendStart(
    String id,
    int w,
    int h,
    double dpr,
    String name,
  ) async => 'Bara Mac- och Windows-datorer kan ge en utökad skärm';
  Future<void> extendStop(String id) async {}

  /// Moves the cursor to an absolute desktop point (viewer clicks there).
  /// With [anywhere], also onto the stand-in displays (a window there is
  /// being used from the other computer).
  /// With [window], it comes from a copy of one of our windows: ignored
  /// (returns false) while this computer's own mouse is being used.
  Future<bool> pointTo(
    double x,
    double y, {
    bool anywhere = false,
    bool window = false,
  }) async => true;

  /// Moves the cursor from where it is (a phone used as a touchpad), over
  /// our own screens and the extra screen of device [ext]. With [home],
  /// first onto that extra screen if it isn't there.
  Future<void> pointBy(
    double dx,
    double dy, {
    String? ext,
    bool home = false,
  }) async {}

  /// Moves the extra screen of device [id] in the system's arrangement.
  Future<void> placeExtended(String id, double x, double y) async {}

  // ---- Windows on the other computer (default: not available) ----

  /// Our windows that lie on a stand-in display, i.e. were dragged over to
  /// the other computer: [{id, rect: [x, y, w, h], title}].
  Future<List<Map<String, dynamic>>> standInWindows() async => [];

  /// Captures one window; frames carry {id: 'w<id>'}. With [codec]
  /// ('h264') its pictures come as video when this computer can encode it:
  /// {v: codec, key: whole picture, pw, ph}, else as JPEG as usual.
  /// [density]: pixels per point to send at most (1 for a computer whose
  /// screens are not retina: the window is still drawn sharp, then scaled
  /// down here instead of over there).
  Future<String?> startWindowCapture(
    int id, {
    int maxWidth = 4096,
    String? codec,
    double density = 2,
  }) async => 'stöds inte';

  /// Video formats this computer can show in a window of another computer
  /// ([proxyFrame] with codec).
  Future<List<String>> videoCodecs() async => const [];
  Future<void> stopWindowCapture(int id) async {}

  /// Moves our window [id] off a stand-in display back onto our own
  /// screens (the computer it was shown on is gone).
  Future<void> bringBackWindow(int id) async {}

  /// Moves our window [id] so its visible frame's top-left is at [x],[y]
  /// (its copy on another computer was dragged there).
  /// With [w]/[h], also resizes it (its copy was snapped or resized).
  /// Returns what happened, for the log (null: nothing to say).
  Future<String?> moveWindow(
    int id,
    double x,
    double y, {
    double? w,
    double? h,
  }) async => null;

  /// Brings our window [id] to the front, so typing in its copy on the
  /// other computer goes into it.
  Future<void> focusWindow(int id) async {}

  /// Shows another computer's window here as a window of its own ([rect]
  /// in our coordinates). Input in it arrives as {t: wev, key, k: ptr|btn|
  /// wheel|key, fx, fy, b, d, dx, dy, code}.
  Future<void> proxyShow(String key, List<double> rect, String title) async {}

  /// [patch]: only that part ([x, y, w, h]) of a picture of [size] changed.
  /// With [codec], [jpeg] is a piece of video (H.264) of a [size] picture.
  Future<void> proxyFrame(
    String key,
    Uint8List jpeg, {
    List<int>? patch,
    List<int>? size,
    String? codec,
  }) async {}
  Future<void> proxyClose(String key) async {}

  /// The copy [key] here follows what happened to the real window: 'min'
  /// (to the Dock or taskbar), 'show' (back) or 'max' (fills this screen, or
  /// back to its size). When the user brings a minimized copy back it
  /// arrives as {t: wev, key, k: restored}; closing it from here as 'close'.
  Future<void> proxyAct(String key, String act) async {}

  /// Our window [id]: 'gone' (closed), 'min' (minimized) or 'ok'.
  Future<String> windowState(int id) async => 'ok';

  /// 'restore' or 'close' our window [id].
  Future<void> windowAct(int id, String act) async {}

  /// Our window [id] was clicked (left button) where the cursor is. On its
  /// maximize button: 'max' (its copy does that, on the screen the user
  /// sees); another button handled here: 'done'; else null: click.
  Future<String?> windowButton(int id) async => null;

  Future<void> move(double dx, double dy);
  Future<void> button(int b, bool down);
  Future<void> wheel(double dx, double dy);
  Future<void> key(int code, bool down);

  /// Types [text] as text (Unicode, any keyboard layout).
  Future<void> typeText(String text) async {}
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
  List<double> recvUnion, {
  double? scale,
}) {
  // Sender units per receiver unit: from the two computers' real scales
  // when known (desktops can grow or shrink, so comparing their widths
  // could blow a computer up), else from the rectangle's size.
  final s = scale ?? recvInSender[2] / recvUnion[2];
  return [
    recvUnion[0] + (senderUnion[0] - recvInSender[0]) / s,
    recvUnion[1] + (senderUnion[1] - recvInSender[1]) / s,
    senderUnion[2] / s,
    senderUnion[3] / s,
  ];
}

/// This computer plus up to this many others share one mouse and keyboard.
const kMaxPeers = 4;

class PairInfo {
  PairInfo({
    required this.id,
    required this.name,
    required this.os,
    required this.key,
    this.rect,
    this.placed = false,
    this.layoutTime = 0,
    this.screenAt,
  });

  factory PairInfo.fromJson(Map<String, dynamic> j) => PairInfo(
    id: j['id'] as String,
    name: j['name'] as String? ?? '',
    os: j['os'] as String? ?? '',
    key: base64Decode(j['key'] as String),
    rect: (j['rect'] as List?)?.map((v) => (v as num).toDouble()).toList(),
    placed: j['placed'] as bool? ?? false,
    layoutTime: j['time'] as int? ?? 0,
    screenAt: (j['at'] as List?)?.map((v) => (v as num).toDouble()).toList(),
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

  /// Which computer made the current placement (equal times: the lowest
  /// origin wins, wherever it arrives from). Not saved.
  String? origin;

  /// When the layout was last changed (ms since epoch). On connect, the two
  /// computers keep the newest valid one.
  int layoutTime;

  /// Where the extra screen shown on this device was last ([x, y] in our
  /// coordinates), so it comes back there.
  List<double>? screenAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'os': os,
    'key': base64Encode(key),
    'rect': rect,
    'placed': placed,
    'time': layoutTime,
    if (screenAt != null) 'at': screenAt,
  };
}

/// Live state of the connection to one paired computer.
class PeerState {
  PeerState(this.id);
  final String id;
  SecureLink? link;
  bool connecting = false;

  /// A second connection only for pictures (windows, screens): the mouse
  /// and keys never wait behind a picture on the way. Null: pictures go on
  /// [link] (older versions, or not set up yet).
  SecureLink? vlink;
  bool vlane = false; // it can take such a connection
  bool vdialing = false;

  /// Where pictures go.
  SecureLink? get pictureLink => vlink ?? link;

  /// Its disks, shared with Windows'/macOS' own file sharing (null: none).
  DriveOffer? drives;

  /// It watches our screen wanting full detail (a program reading text).
  bool viewHd = false;

  /// Whether that computer can take over the mouse (e.g. a Mac without the
  /// Accessibility permission cannot). We never hand the mouse to a
  /// computer that can't move it.
  bool ready = false;
  List<List<double>> screens = [];
  double scale = 1;
  String? status;

  /// Our layout is sent once its screens are known (needed to express it),
  /// right after connecting.
  bool layoutSentOnConnect = false;

  /// Its diagnostics, fetched over the link (for troubleshooting).
  Map<String, dynamic>? diagnostics;

  /// Screen sharing: it is watching our screen / we are watching its screen.
  bool watchingUs = false;
  final flow = FrameFlow();
  bool watched = false;

  /// Extended screen: it uses us as an extra display ({w, h, dpr}) / we
  /// ask it for one.
  Map<String, dynamic>? extendsUs;
  Map<String, dynamic>? extendAsk;

  /// The other computer ended our extended-screen session on purpose.
  bool viewEnded = false;

  /// Buttons and keys it pressed here (viewer or window), released if it
  /// goes away mid-press.
  final heldButtons = <int>{};
  final heldKeys = <int>{};
  // The same for its use of our shared windows.
  final heldWinButtons = <int>{};
  final heldWinKeys = <int>{};

  /// Where the extra screen it uses is (only there may it point).
  List<double>? extRect;

  /// The size the extra screen was made for ({w, h, dpr}).
  String? extApplied;

  /// The link broke while it was our extra screen: the display is kept
  /// until then, so a quick reconnect finds its windows where they were.
  DateTime? extKeepUntil;

  /// When the link broke (null while connected, or never connected this
  /// run): its stand-in displays go after [KvmService.virtualKeepFor].
  DateTime? goneSince;
  ScreenFrame? frame;
  String? viewError;

  bool get connected => link != null;

  /// It understands pictures as raw bytes (see SecureLink.send).
  bool binary = false;

  /// It answers messages with a receipt (older versions don't).
  bool receipts = false;

  /// It can move its cursor relatively (a phone used as a touchpad).
  bool touchpad = false;

  /// It knows about minimized and maximized windows.
  bool winButtons = false;

  /// Video formats it can show our windows in (older versions: none).
  List<String> video = const [];

  /// When we last heard anything from it (both sides ask each other for
  /// diagnostics every 4 s, so a live link is never quiet for long).
  DateTime lastHeard = DateTime.now();
}

enum KvmRole { idle, controlling, controlled }

/// One of our windows shown on another computer.
class SharedWindow {
  SharedWindow(this.peer, this.local, this.remote, this.title);
  String peer;
  List<double> local; // on our stand-in display
  List<double> remote; // where it shows on [peer]
  String title;
  final flow = FrameFlow();

  /// The last pointer position from its copy was used (see pointTo).
  bool pointed = true;

  /// Minimized: its copy is in the other computer's Dock or taskbar.
  bool minimized = false;

  /// Captures refused in a row.
  int refused = 0;
}

/// One picture of another computer's screen.
class ScreenFrame {
  ScreenFrame(this.jpeg, this.rect, {this.patch, this.size});
  final Uint8List jpeg;

  /// The desktop area shown, in that computer's coordinates.
  final List<double> rect;

  /// Only part of the picture changed: [jpeg] is that part, at [patch]
  /// ([x, y, w, h] in pixels) of a picture of [size] ([w, h]). Null: whole.
  final List<int>? patch;
  final List<int>? size;

  bool get whole => patch == null;
}

/// Pictures in flight to one viewer. Only the changed part of the screen
/// is sent, so a viewer that missed one needs a whole picture next. A few
/// may be underway at once; the time to the receipt sets the JPEG quality.
class FrameFlow {
  int inFlight = 0;
  // A new viewer has no picture yet: the first one it gets must be whole.
  bool needKey = true;
  bool _asked = false;
  final _sent = <int>[];
  double rtt = 30; // ms, smoothed
  double quality = 0.8;
  int _tuned = 0;

  /// Pictures underway at once. Video needs more: a dropped piece costs a
  /// whole picture, and its pieces are small.
  int maxInFlight = 3;

  int _askedAt = 0;

  /// Whether to send this picture now; [askKey] is called when the viewer
  /// needs a whole picture and there is room to send one.
  bool take(bool whole, void Function() askKey) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (inFlight >= maxInFlight) {
      // No room: the sender already counts this picture as sent, so the
      // viewer needs a whole one (even if this one was whole), but asking
      // now would only add a big picture to the queue. Asked for once
      // there is room again.
      needKey = true;
      return false;
    }
    if (whole) {
      needKey = false;
      _asked = false;
    } else if (needKey) {
      // One request at a time; again only if nothing came of it.
      if (!_asked || now - _askedAt > 2000) {
        _asked = true;
        _askedAt = now;
        askKey();
      }
      return false;
    }
    inFlight++;
    _sent.add(now);
    return true;
  }

  /// The viewer asked for a whole picture (it couldn't use what it got).
  void wantWhole() {
    needKey = true;
    _asked = false;
  }

  /// A receipt came back. Returns a new quality when it should change.
  double? ack() {
    if (inFlight > 0) inFlight--;
    if (_sent.isEmpty) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    rtt = rtt * 0.8 + (now - _sent.removeAt(0)) * 0.2;
    if (now - _tuned < 1000) return null;
    // Wi-Fi often answers in 100-200 ms even when it has room to spare:
    // only a really slow link may cost picture quality, and never below
    // what still looks right (blurry colours were the complaint).
    final q = rtt > 300
        ? max(0.5, quality - 0.1)
        : rtt < 150
        ? min(0.85, quality + 0.05)
        : quality;
    if ((q - quality).abs() < 0.01) return null;
    _tuned = now;
    return quality = q;
  }

  void reset() {
    inFlight = 0;
    needKey = true;
    _asked = false;
    _sent.clear();
  }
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

  /// Link port of a peer (tests run several instances on one machine).
  int Function(String peerId)? portOf;
  ConfirmPairing confirmPairing;
  final void Function() persist;
  final Future<String?> Function()? getClipboard;
  final Future<void> Function(String)? setClipboard;

  final pairs = <String, PairInfo>{};

  /// The paired computers we share mouse/keyboard with right now.
  final enabled = <String>{};

  final _peers = <String, PeerState>{};
  PeerState peer(String id) => _peers.putIfAbsent(id, () => PeerState(id));

  KvmRole role = KvmRole.idle;

  /// Controlling: the computer our mouse is on. Controlled: who drives us.
  String? target;
  String? controller;

  bool nativeReady = false;
  String? status;
  List<List<double>> myScreens = [];
  double myScale = 1;

  /// Place the other computers via stand-in displays in OS settings.
  bool virtualMode = false;

  /// Windows: device name (\\.\DISPLAYn) of the virtual display driver's
  /// monitor. Windows has one such monitor, so it stands in for one
  /// computer ([virtualPeer]); the others are reached over screen edges.
  String? virtualMonitor;
  String? virtualPeerChoice;
  List<List<double>> virtualScreens = [];

  /// The stand-in displays are only there while a window is dragged to or
  /// shown on another computer. Having them all the time costs a lot: the
  /// system draws them, apps open windows there that nobody sees, and every
  /// reconnect rearranges the whole desktop.
  bool standInsOnDemand = false;
  DateTime _standInUntil = DateTime(0);

  void _keepStandIns(Duration d) {
    final t = DateTime.now().add(d);
    if (t.isAfter(_standInUntil)) _standInUntil = t;
  }

  bool get _standInsNeeded =>
      !standInsOnDemand ||
      shared.isNotEmpty ||
      DateTime.now().isBefore(_standInUntil);
  List<double>? get virtualRect => unionOf(virtualScreens);
  String? _virtualApplied;

  /// Where the stand-in displays were last seen/placed; a different position
  /// means the user moved one in the OS settings.
  List<List<double>>? _lastVirtual;

  /// The enabled computers in a stable order.
  List<String> get enabledIds => enabled.toList()..sort();

  bool get connected => _peers.values.any((p) => p.connected);
  Iterable<PeerState> get connectedPeers =>
      _peers.values.where((p) => p.connected);

  /// Windows: the computer the driver's monitor stands in for.
  String? get virtualPeer {
    if (virtualPeerChoice != null && enabled.contains(virtualPeerChoice)) {
      return virtualPeerChoice;
    }
    // The computer most likely meant: a Mac first (the usual pair), then
    // any placed computer.
    for (final id in enabledIds) {
      if (pairs[id]?.rect != null && pairs[id]?.os == 'macos') return id;
    }
    for (final id in enabledIds) {
      if (pairs[id]?.rect != null) return id;
    }
    return null;
  }

  static bool _sameScreens(List<List<double>>? a, List<List<double>>? b) {
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_sameRect(a[i], b[i])) return false;
    }
    return true;
  }

  /// Where each stand-in display should be, from the layout, with the
  /// computer it stands for: on macOS one per screen of every enabled
  /// computer (so nothing overlaps our own), on Windows one for the whole
  /// desktop of [virtualPeer].
  List<(String, List<double>)> _expectedVirtual() {
    if (myOs == 'windows') {
      final id = virtualPeer;
      final r = id == null ? null : pairs[id]?.rect;
      if (id == null || r == null || peer(id).screens.isEmpty) return [];
      if (!_wantsVirtual(id)) return [];
      return [(id, r)];
    }
    return [
      for (final id in enabledIds)
        if (pairs[id]?.rect != null &&
            peer(id).screens.isNotEmpty &&
            _wantsVirtual(id))
          for (final s in _mappedPeer(id, pairs[id]!.rect!))
            (id, [for (final v in s) v.roundToDouble()]),
    ];
  }

  /// A stand-in display only for a computer that is here, or was a moment
  /// ago: one that is off would leave a screen nobody sees, where windows
  /// (even ours) open and vanish.
  bool _wantsVirtual(String id) {
    if (!_standInsNeeded) return false;
    final p = peer(id);
    if (p.connected) return true;
    final g = p.goneSince;
    return g != null && DateTime.now().difference(g) < virtualKeepFor;
  }

  /// How long the stand-in displays of a computer that went away stay
  /// (longer than [windowRescueDelay], so our windows come back first).
  Duration virtualKeepFor = const Duration(minutes: 2);

  /// Logs [m] unless the same was logged within the last minute (errors
  /// that repeat many times a second must not push everything else out).
  void _logOnce(String m) {
    final now = DateTime.now();
    final last = _logged[m];
    if (last != null && now.difference(last).inSeconds < 60) return;
    if (_logged.length > 200) _logged.clear();
    _logged[m] = now;
    _log(m);
  }

  final _logged = <String, DateTime>{};

  /// Recent decisions, newest last (shown in diagnostics).
  final log = <String>[];
  void _log(String m) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    log.add('$t $m');
    if (log.length > 120) log.removeAt(0);
  }

  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void _notify() => _changes.add(null);

  /// New pictures from computers we are watching (peer id, picture), in
  /// order: parts must be painted onto the picture before them.
  final _frames = StreamController<(String, ScreenFrame)>.broadcast();
  Stream<(String, ScreenFrame)> get frames => _frames.stream;

  /// Computers currently watching our screen.
  List<String> get watchers => [
    for (final p in _peers.values)
      if (p.watchingUs && p.connected) p.id,
  ];

  /// Captures running now: 'desk' (whole screen) and one per device that
  /// uses us as extended screen (its peer id).
  final _captures = <String>{};

  /// Extra screens kept (without capture) for a peer that may come back.
  final _keptDisplays = <String>{};

  /// Macs and PCs share the mouse; other devices only show screens.
  static bool isComputer(String os) => os == 'macos' || os == 'windows';

  /// Whether this computer can make extra displays for linked devices.
  bool get canGiveScreens => isComputer(myOs) && nativeReady;

  /// Devices using us as extended screen.
  List<String> get extendedBy => [
    for (final id in watchers)
      if (peer(id).extendsUs != null) id,
  ];

  /// A computer asked us to become its extended screen (its peer id). The
  /// UI opens the full-screen view.
  final _extendRequests = StreamController<String>.broadcast();
  Stream<String> get extendRequests => _extendRequests.stream;

  /// Asks [peerId] to become our extended screen (it opens a full-screen
  /// view and asks us for a display of its size).
  Future<void> askExtend(String peerId) async {
    if (!enabled.contains(peerId)) setEnabled(peerId, true);
    final p = peer(peerId);
    for (var i = 0; i < 50 && p.link == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final link = p.link;
    if (link == null) throw StateError('${_name(peerId)} är inte ansluten');
    await link.send({'t': 'extend?'});
  }

  /// Moves the extra screen shown on [peerId] (dragged in our arrangement).
  Future<void> placeExtended(String peerId, double x, double y) =>
      backend.placeExtended(peerId, x, y);

  /// Makes the extra screens anew (the display driver was set up again).
  Future<void> remakeExtended() async {
    for (final id in extendedBy) {
      if (_captures.remove(id)) await backend.stopCapture(ext: id);
      _keptDisplays.remove(id);
      await backend.extendStop(id);
      peer(id).extRect = null;
    }
    await _updateCapture();
  }

  /// Stops [peerId] being our extended screen.
  Future<void> endExtend(String peerId) async {
    final p = peer(peerId);
    if (p.extendsUs == null && p.extKeepUntil == null) return;
    p
      ..watchingUs = false
      ..extendsUs = null
      ..extKeepUntil = null;
    await p.link?.send({
      't': 'viewerr',
      'ended': true,
      'error': '$myName använder inte längre den här skärmen',
    });
    await _updateCapture();
    _notify();
  }

  /// Stops everyone watching our screen.
  Future<void> stopSharing() async {
    for (final id in watchers) {
      peer(id)
        ..watchingUs = false
        ..extendsUs = null
        ..extKeepUntil = null;
      await peer(id).link
          ?.send({'t': 'viewerr', 'error': 'Delningen stoppades på $myName'});
    }
    await _updateCapture();
    _notify();
  }

  /// Starts/stops watching [peerId]'s screen. With [extend] ({w, h, dpr}:
  /// this device's screen in pixels) it instead makes an extra display for
  /// us on that computer and shows that one: we become its extended screen.
  Future<void> watch(
    String peerId,
    bool on, {
    Map<String, dynamic>? extend,
    bool hd = false,
  }) async {
    final p = peer(peerId);
    p
      ..watched = on
      ..extendAsk = on ? extend : null
      ..viewEnded = false
      ..viewError = null;
    if (!on) p.frame = null;
    await p.link?.send({
      't': 'view',
      'on': on,
      'ext': ?p.extendAsk,
      if (hd) 'hd': true,
    });
    _notify();
  }

  /// Viewer → watched computer: pointer at an absolute point of its desktop,
  /// buttons, wheel and keys (as USB HID usages).
  Future<void> viewPointer(String peerId, double x, double y) =>
      peer(peerId).link?.send({'t': 'vptr', 'x': x, 'y': y}) ?? Future.value();
  Future<void> viewMove(
    String peerId,
    double dx,
    double dy, {
    bool home = false,
  }) =>
      peer(peerId).link
          ?.send({'t': 'vrel', 'dx': dx, 'dy': dy, if (home) 'home': true}) ??
      Future.value();
  Future<void> viewButton(String peerId, int b, bool down) =>
      peer(peerId).link?.send({'t': 'vbtn', 'b': b, 'd': down}) ??
      Future.value();
  Future<void> viewWheel(String peerId, double dx, double dy) =>
      peer(peerId).link?.send({'t': 'vwheel', 'dx': dx, 'dy': dy}) ??
      Future.value();

  /// Viewer → watched computer: the last part couldn't be used, send a
  /// whole picture.
  Future<void> askWholePicture(String peerId) =>
      peer(peerId).link?.send({'t': 'vkey?'}) ?? Future.value();

  Future<void> viewKey(String peerId, int hid, bool down) =>
      peer(peerId).link?.send({'t': 'vkey', 'hid': hid, 'd': down}) ??
      Future.value();

  /// A key as that computer knows it (no ⌘→Ctrl swap: e.g. the Windows
  /// key itself), for programs driving it (automation).
  Future<void> viewKeyRaw(String peerId, int hid, bool down) =>
      peer(peerId).link
          ?.send({'t': 'vkey', 'hid': hid, 'd': down, 'raw': true}) ??
      Future.value();

  /// Types [text] there as text (any characters, whatever its keyboard
  /// layout).
  Future<void> viewType(String peerId, String text) =>
      peer(peerId).link?.send({'t': 'vtype', 'text': text}) ?? Future.value();

  // ------------------------------------------- windows on the other computer
  //
  // Dragging a window onto the stand-in display of another computer puts
  // it there: it keeps running here, and the other computer shows it as a
  // window of its own (picture + clicks and keys sent back).

  /// Our windows shown on other computers (our window id).
  final shared = <int, SharedWindow>{};

  /// Windows whose capture failed recently (not retried for a while).
  final _captureFailedAt = <int, DateTime>{};

  /// Other computers' windows shown here ('peer|id').
  final _proxies = <String>{};

  /// Where each copy's window really is (last update), and its title.
  final _proxyRect = <String, (List<double>, String)>{};
  bool get peersShowingWindows => _proxies.isNotEmpty;
  bool _scanBusy = false;
  bool _strandedChecked = false;

  /// [peerId]'s point for a point of ours inside its placed rectangle.
  List<double> _toPeerRect(String peerId, List<double> r) {
    final place = pairs[peerId]?.rect;
    final tu = unionOf(peer(peerId).screens);
    if (place == null || tu == null) return r;
    final k = place[2] / tu[2];
    return [
      tu[0] + (r[0] - place[0]) / k,
      tu[1] + (r[1] - place[1]) / k,
      r[2] / k,
      r[3] / k,
    ];
  }

  /// The middle of the biggest part of [r] that lies on a stand-in display.
  List<double>? _biggestPart(List<double> r) {
    List<double>? best;
    var area = 0.0;
    for (final v in virtualScreens) {
      final l = max(r[0], v[0]), t = max(r[1], v[1]);
      final rr = min(r[0] + r[2], v[0] + v[2]);
      final b = min(r[1] + r[3], v[1] + v[3]);
      if (rr - l < 32 || b - t < 32) continue;
      if ((rr - l) * (b - t) > area) {
        area = (rr - l) * (b - t);
        best = [(l + rr) / 2, (t + b) / 2];
      }
    }
    return best;
  }

  Future<void> _scanWindows() async {
    if (_scanBusy) return;
    _scanBusy = true;
    try {
      final found = nativeReady && virtualScreens.isNotEmpty
          ? await backend.standInWindows()
          : const <Map<String, dynamic>>[];
      if (myOs == 'windows' && !_strandedChecked && virtualScreens.isNotEmpty) {
        // Windows there when we have only just started were not put there
        // by anyone now: they were lost on it earlier. Home with them.
        _strandedChecked = true;
        for (final w in found) {
          _log('fönstret "${w['title']}" hade hamnat utanför – tas hem');
          await backend.bringBackWindow((w['id'] as num).toInt());
        }
        if (found.isNotEmpty) return;
      }
      final seen = <int>{};
      for (final w in found) {
        final id = (w['id'] as num).toInt();
        final local = [
          for (final v in w['rect'] as List) (v as num).toDouble(),
        ];
        // The computer whose stand-in holds the biggest part of it (a
        // corner dragged over already shows there).
        final at = _biggestPart(local);
        final to = at == null ? null : _peerAt(at[0], at[1]);
        if (to == null || !peer(to).connected) continue;
        final failed = _captureFailedAt[id];
        if (failed != null &&
            DateTime.now().difference(failed).inSeconds < 20 &&
            !shared.containsKey(id)) {
          continue;
        }
        seen.add(id);
        final remote = _toPeerRect(to, local);
        final title = w['title'] as String? ?? '';
        final old = shared[id];
        if (old != null && old.peer != to)
          await _unshare(id, 'flyttad till en annan dator');
        final cur = shared[id];
        // On its way into the Dock (or out of it) macOS shrinks the window:
        // that is not a new size to show over there.
        if (cur != null &&
            (cur.minimized || _resized(cur.local, local)) &&
            await backend.windowState(id) == 'min') {
          seen.remove(id);
          continue;
        }
        if (cur == null) {
          _winFast();
          shared[id] = SharedWindow(to, local, remote, title);
          await peer(to).link
              ?.send({'t': 'win', 'id': id, 'rect': remote, 'title': title});
          final err = await _startWindowCapture(id);
          if (err == null) {
            final video = peer(to).video.contains('h264');
            _log(
              'fönstret "$title" visas på ${_name(to)}'
              '${video ? ' (video)' : ' (JPEG)'}',
            );
          } else {
            // Not again for a while (no window flashing on the other side
            // four times a second), and not an empty window there.
            _logOnce('fönstret "$title": $err');
            _captureFailedAt[id] = DateTime.now();
            await _unshare(id, 'kunde inte fångas');
          }
        } else if (cur.minimized) {
          // Back from the Dock or taskbar, here or over there.
          _winFast();
          cur
            ..minimized = false
            ..local = local
            ..remote = remote
            ..title = title
            ..flow.reset();
          final link = peer(to).link;
          await link
              ?.send({'t': 'win', 'id': id, 'rect': remote, 'title': title});
          await link?.send({'t': 'wdo', 'id': id, 'a': 'show'});
          await _recapture(id, cur);
        } else if (!_sameRect(cur.remote, remote) || cur.title != title) {
          _winFast();
          final resized = _resized(cur.local, local);
          cur
            ..local = local
            ..remote = remote
            ..title = title;
          await peer(to).link
              ?.send({'t': 'win', 'id': id, 'rect': remote, 'title': title});
          // A new size needs a capture of the new size.
          if (resized) {
            await backend.stopWindowCapture(id);
            cur.flow.reset();
            await _recapture(id, cur);
          }
        }
      }
      for (final id in shared.keys.toList()) {
        if (seen.contains(id)) {
          _missed.remove(id);
          continue;
        }
        // One scan that misses it (moving, minimize animation, a title
        // change mid-list) must not close and reopen it over there: only
        // when it stayed away for about a second.
        final w = shared[id]!;
        final state = await backend.windowState(id);
        if (state == 'gone') {
          await _unshare(id, 'stängt');
          continue;
        }
        if (state == 'min' && peer(w.peer).winButtons) {
          _missed.remove(id);
          if (!w.minimized) {
            w.minimized = true;
            _log('fönstret "${w.title}" minimerades');
            await _releaseFrom(w.peer, windowsOnly: true);
            await backend.stopWindowCapture(id);
            await peer(w.peer).link?.send({'t': 'wdo', 'id': id, 'a': 'min'});
          }
          continue;
        }
        final since = _missed.putIfAbsent(id, DateTime.now);
        if (DateTime.now().difference(since).inMilliseconds >= 1000) {
          await _unshare(id, 'inte längre på den skärmen');
        }
      }
      _missed.removeWhere((id, _) => !shared.containsKey(id));
    } on Object catch (e) {
      _log('fönsterlistan: $e');
    } finally {
      _scanBusy = false;
    }
  }

  /// Since when a shared window has not been found on the stand-in.
  final _missed = <int, DateTime>{};

  /// When a stopped window capture was last restarted in place.
  final _captureRestartAt = <int, DateTime>{};

  static bool _resized(List<double> a, List<double> b) =>
      (a[2] - b[2]).abs() > 1 || (a[3] - b[3]).abs() > 1;

  /// Captures [id] anew after a change. A window in the middle of an
  /// animation can refuse: the next look tries again, a few times.
  Future<void> _recapture(int id, SharedWindow w) async {
    if (await _startWindowCapture(id) == null) {
      w.refused = 0;
    } else if (++w.refused >= 6) {
      await _unshare(id, 'kunde inte fångas i ny storlek');
    } else {
      w
        ..local = [w.local[0], w.local[1], 0, 0]
        ..remote = [0, 0, 0, 0];
    }
  }

  Future<void> _unshare(int id, [String? why]) async {
    final w = shared.remove(id);
    _missed.remove(id);
    if (w == null) return;
    _keepStandIns(const Duration(seconds: 10));
    _log(
      'fönstret "${w.title}" visas inte längre på ${_name(w.peer)}'
      '${why == null ? '' : ' ($why)'}',
    );
    await _releaseFrom(w.peer, windowsOnly: true);
    await backend.stopWindowCapture(id);
    await peer(w.peer).link?.send({'t': 'wclose', 'id': id});
  }

  List<String>? _codecs;

  /// The whole screen is captured at full detail (for a program reading it).
  bool _deskHd = false;

  /// Phone side: shows "[title]" and asks the owner to confirm with the
  /// fingerprint (or the phone's PIN). Set on phones.
  Future<bool> Function(String from, String title, String detail)?
  confirmWithOwner;

  final _approvals = <String, Completer<bool>>{};
  int _approvalSeq = 0;

  /// Computer side: asks phone [peerId]'s owner to confirm [title] with the
  /// fingerprint there. False when declined, not confirmed within
  /// [timeout], or the phone can't (an older version, no fingerprint).
  Future<bool> askOwnerOn(
    String peerId,
    String title, {
    String detail = '',
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final link = peer(peerId).link;
    if (link == null) return false;
    final id = '${DateTime.now().microsecondsSinceEpoch}-${_approvalSeq++}';
    final c = Completer<bool>();
    _approvals[id] = c;
    try {
      await link.send({
        't': 'approve?',
        'id': id,
        'title': title,
        'detail': detail,
      });
      return await c.future.timeout(timeout, onTimeout: () => false);
    } finally {
      _approvals.remove(id);
    }
  }

  /// Phone side: locks every linked computer. The names of those asked.
  Future<List<String>> lockComputers() async {
    final done = <String>[];
    for (final id in pairs.keys) {
      final os = pairs[id]!.os;
      if (os != 'windows' && os != 'macos' && os != 'linux') continue;
      final link = peer(id).link;
      if (link == null) continue;
      await link.send({'t': 'lockScreen'});
      done.add(pairs[id]!.name);
    }
    return done;
  }

  /// Phone side: keep computer [from]'s unlock key (Lås upp med telefonen)
  /// behind the owner's fingerprint. Set on phones.
  Future<bool> Function(String from, String name, String k, String rk)?
  storeUnlockKey;

  /// Computer side: gives phone [peerId] the key for "Lås upp med
  /// telefonen"; true once its owner confirmed and it is stored.
  Future<bool> sendUnlockKey(String peerId, String k, String rk) async {
    final link = peer(peerId).link;
    if (link == null) return false;
    final id = '${DateTime.now().microsecondsSinceEpoch}-${_approvalSeq++}';
    final c = Completer<bool>();
    _approvals[id] = c;
    try {
      await link.send({
        't': 'unlockKey',
        'id': id,
        'name': myName,
        'k': k,
        'rk': rk,
      });
      return await c.future.timeout(
        const Duration(minutes: 2),
        onTimeout: () => false,
      );
    } finally {
      _approvals.remove(id);
    }
  }

  /// Clipboard sent just before that computer hands us the mouse.
  final _pendingClip = <String, (String, DateTime)>{};

  /// What this computer's app shell can decode (asked once).
  Future<List<String>> _videoCodecs() async => _codecs ??= await backend
      .videoCodecs()
      .catchError((Object _) => <String>[]);

  /// Video (sharp at a fraction of the size) when both sides can.
  Future<String?> _startWindowCapture(int id) async {
    final to = shared[id]?.peer;
    final codec = to != null && peer(to).video.contains('h264') ? 'h264' : null;
    // Retina only for a Mac; others get the pixels their screens show.
    final density = to != null && pairs[to]?.os == 'macos' ? 2.0 : 1.0;
    return backend.startWindowCapture(id, codec: codec, density: density);
  }

  Future<void> _sendWindowFrame(int id, Map<String, dynamic> e) async {
    final w = shared[id];
    final data = e['data'];
    if (w == null || data is! Uint8List) return;
    final video = e['v'] as String?;
    final link = peer(w.peer).pictureLink;
    if (link == null) {
      if (video != null) unawaited(backend.captureControl('w$id', ack: true));
      return;
    }
    final bin = peer(w.peer).binary;
    if (video != null) {
      // The capture itself waits for receipts before it makes another
      // picture, so nothing made is thrown away here (that would cost a
      // whole picture, and those are big and slow).
      w.flow.maxInFlight = 8;
      if (!w.flow.take(e['key'] == true, () {
        unawaited(backend.captureControl('w$id', keyFrame: true));
      })) {
        unawaited(backend.captureControl('w$id', ack: true));
        return;
      }
      unawaited(
        link
            .send({
              't': 'wframe',
              'id': id,
              'v': video,
              'key': e['key'] == true,
              'pw': e['pw'],
              'ph': e['ph'],
            }, bin: data)
            .catchError((Object _) => w.flow.reset()),
      );
      return;
    }
    w.flow.maxInFlight = 3;
    // Older versions only understand whole pictures: ask for one.
    if (!bin && !_whole(e)) {
      w.flow.wantWhole();
      w.flow.take(false, () {
        unawaited(backend.captureControl('w$id', keyFrame: true));
      });
      return;
    }
    if (!w.flow.take(_whole(e), () {
      unawaited(backend.captureControl('w$id', keyFrame: true));
    })) {
      return;
    }
    unawaited(
      link
          .send({
            't': 'wframe',
            'id': id,
            ..._patchFields(e),
            if (!bin) 'jpg': base64Encode(data),
          }, bin: bin ? data : null)
          .catchError((Object _) => w.flow.reset()),
    );
  }

  /// Whether a captured picture is whole (not just the changed part).
  static bool _whole(Map<String, dynamic> e) {
    final px = e['px'] as List?;
    if (px == null) return true;
    return px[0] == 0 && px[1] == 0 && px[2] == e['pw'] && px[3] == e['ph'];
  }

  static Map<String, dynamic> _patchFields(Map<String, dynamic> e) =>
      _whole(e) ? const {} : {'px': e['px'], 'pw': e['pw'], 'ph': e['ph']};

  static List<int>? _ints(Object? v) =>
      v is List ? [for (final x in v) (x as num).toInt()] : null;

  /// Input in a window of another computer shown here → that computer.
  Future<void> _onProxyInput(Map<String, dynamic> e) async {
    final key = e['key'] as String? ?? '';
    final bar = key.lastIndexOf('|');
    if (bar < 0) return;
    final from = key.substring(0, bar);
    final id = int.tryParse(key.substring(bar + 1));
    final link = peer(from).link;
    if (id == null || link == null) return;
    // Our mouse is over on another computer: nobody is using the copy here.
    // What it says then (our parked cursor, or one that computer moved)
    // would only pull that computer's cursor away from the user.
    if (role == KvmRole.controlling &&
        const {'ptr', 'btn', 'wheel'}.contains(e['k'])) {
      return;
    }
    switch (e['k']) {
      case 'whole':
        await link.send({'t': 'wkey?', 'id': id});
      case 'ptr':
        await link.send({'t': 'wptr', 'id': id, 'fx': e['fx'], 'fy': e['fy']});
      case 'btn':
        await link.send({'t': 'wbtn', 'id': id, 'b': e['b'], 'd': e['d']});
      case 'wheel':
        await link.send({
          't': 'wwheel',
          'id': id,
          'dx': e['dx'],
          'dy': e['dy'],
        });
      case 'moved':
        // Its copy was dragged here: the real window goes to the same
        // place over there (back on its own screens when dropped on the
        // stand-in for that computer). Its updates then move the copy.
        final r = [for (final v in e['rect'] as List) (v as num).toDouble()];
        final there = _toPeerRect(from, r);
        // While being dragged ([live]) the real window follows along.
        if (e['live'] == true) {
          await link.send({
            't': 'wmove',
            'id': id,
            'x': there[0],
            'y': there[1],
            'live': true,
          });
          return;
        }
        _log('fönstret flyttas på ${_name(from)}');
        // With its size: it may have been snapped, maximized or resized.
        await link.send({
          't': 'wmove',
          'id': id,
          'x': there[0],
          'y': there[1],
          'w': there[2],
          'h': there[3],
        });
        // Nothing came of it (an older version, no permission there): the
        // copy goes back to where the window really is.
        Timer(const Duration(seconds: 3), () {
          final last = _proxyRect[key];
          if (_proxies.contains(key) && last != null) {
            unawaited(backend.proxyShow(key, last.$1, last.$2));
          }
        });
      case 'restored':
        await link.send({'t': 'wact', 'id': id, 'a': 'restore'});
      case 'close':
        await link.send({'t': 'wact', 'id': id, 'a': 'close'});
      case 'key':
        final hid = toHid(myOs, e['code'] as int);
        if (hid != null) {
          await link.send({'t': 'wkey', 'id': id, 'hid': hid, 'd': e['d']});
        }
    }
  }

  Future<void> _closeProxiesOf(String from) async {
    for (final k in _proxies.where((k) => k.startsWith('$from|')).toList()) {
      _proxies.remove(k);
      _proxyRect.remove(k);
      await backend.proxyClose(k);
    }
  }

  Future<void> _onWindowMessage(String from, Map<String, dynamic> m) async {
    final id = (m['id'] as num?)?.toInt() ?? -1;
    final key = '$from|$id';
    switch (m['t']) {
      // Shown here:
      case 'win':
        if (_proxies.add(key)) {
          _log('visar fönstret "${m['title']}" från ${_name(from)}');
        }
        final rect = [for (final v in m['rect'] as List) (v as num).toDouble()];
        final title = m['title'] as String? ?? '';
        _proxyRect[key] = (rect, title);
        await backend.proxyShow(key, rect, title);
      case 'wframe':
        if (_proxies.contains(key)) {
          final pw = (m['pw'] as num?)?.toInt();
          final video = m['v'] as String?;
          await backend.proxyFrame(
            key,
            _picture(m),
            patch: video == null ? _ints(m['px']) : null,
            size: pw == null ? null : [pw, (m['ph'] as num).toInt()],
            codec: video,
          );
        }
        await peer(from).link?.send({'t': 'wack', 'id': id});
      case 'wclose':
        _proxies.remove(key);
        _proxyRect.remove(key);
        await backend.proxyClose(key);
      case 'wdo':
        final act = m['a'];
        if (_proxies.contains(key) &&
            const {'min', 'max', 'show'}.contains(act)) {
          await backend.proxyAct(key, act as String);
        }
      // Ours, used from there:
      case 'wact':
        final act = m['a'];
        if (shared[id]?.peer != from) return;
        if (act != 'restore' && act != 'close') return;
        _winFast();
        await backend.windowAct(id, act as String);
      case 'wmove':
        if (shared[id]?.peer != from) return;
        _winFast();
        final how = await backend.moveWindow(
          id,
          (m['x'] as num).toDouble(),
          (m['y'] as num).toDouble(),
          w: (m['w'] as num?)?.toDouble(),
          h: (m['h'] as num?)?.toDouble(),
        );
        if (m['live'] == true) return;
        _log(
          'fönstret "${shared[id]?.title}" flyttas dit ${_name(from)} '
          'släppte det: ${how ?? 'klart'}',
        );
      case 'wack':
        if (shared[id]?.peer != from) return;
        final q = shared[id]?.flow.ack();
        await backend.captureControl('w$id', quality: q, ack: true);
      case 'wkey?':
        if (shared[id]?.peer != from) return;
        shared[id]!.flow.wantWhole();
        await backend.captureControl('w$id', keyFrame: true);
      case 'wptr':
        final w = shared[id];
        if (w == null || w.peer != from) return;
        // Another computer's mouse is moving our cursor already: two that
        // pull at it make it jump back and forth.
        if (role == KvmRole.controlled) {
          w.pointed = false;
          return;
        }
        // Only inside that window: never anywhere else on our desktop.
        final fx = (m['fx'] as num).toDouble().clamp(0.0, 1.0);
        final fy = (m['fy'] as num).toDouble().clamp(0.0, 1.0);
        w.pointed = await backend.pointTo(
          w.local[0] + fx * (w.local[2] - 1),
          w.local[1] + fy * (w.local[3] - 1),
          anywhere: true,
          window: true,
        );
      case 'wbtn':
        final w = shared[id];
        if (w != null && w.peer == from) {
          final down = m['d'] == true;
          // Never click where our own mouse happens to be.
          if (down && !w.pointed) return;
          if (!down && !peer(from).heldWinButtons.contains(m['b'])) return;
          if (down && m['b'] == 0 && peer(from).winButtons) {
            final hit = await backend.windowButton(id);
            if (hit != null) _winFast();
            if (hit == 'max') {
              await peer(from).link?.send({'t': 'wdo', 'id': id, 'a': 'max'});
            }
            if (hit != null) return; // done (its release is dropped above)
          }
          await _press(peer(from), m['b'] as int, down, window: true);
        }
      case 'wwheel':
        if (shared[id]?.peer == from) {
          await backend.wheel(
            (m['dx'] as num).toDouble(),
            (m['dy'] as num).toDouble(),
          );
        }
      case 'wkey':
        if (shared[id]?.peer == from) {
          final os = pairs[from]?.os ?? '';
          final hid = remapModifiers(m['hid'] as int, fromOs: os, toOs: myOs);
          final code = fromHid(myOs, hid);
          if (code != null) {
            if (m['d'] == true) await backend.focusWindow(id);
            await _pressKey(peer(from), code, m['d'] as bool, window: true);
          }
        }
    }
  }

  bool _captureBusy = false;
  bool _captureAgain = false;

  /// Starts, switches or stops our capture (and the extended screen)
  /// depending on who is watching.
  Future<void> _updateCapture() async {
    if (_captureBusy) {
      _captureAgain = true;
      return;
    }
    _captureBusy = true;
    do {
      _captureAgain = false;
      try {
        // Log a native call that takes long, but never start a second run
        // while it is still going (that could start or stop twice).
        final run = _applyCapture();
        var slow = false;
        await run.timeout(
          const Duration(seconds: 20),
          onTimeout: () {
            slow = true;
            _log('skärmfångsten svarar inte – väntar');
          },
        );
        if (slow) await run;
      } on Object catch (e) {
        _log('skärmfångst: $e');
      }
    } while (_captureAgain);
    _captureBusy = false;
  }

  Future<void> _fail(List<String> ids, String err) async {
    _log('skärmdelning: $err');
    for (final id in ids) {
      peer(id)
        ..watchingUs = false
        ..extendsUs = null
        ..extKeepUntil = null;
      await peer(id).link?.send({'t': 'viewerr', 'error': err});
    }
  }

  Future<void> _applyCapture() async {
    final want = <String>{
      if (watchers.any((id) => peer(id).extendsUs == null)) 'desk',
      ...extendedBy,
    };
    // A different size than the extra screen was made for (turned, new
    // device window): make it anew.
    for (final id in extendedBy) {
      final e = peer(id).extendsUs;
      if (e == null) continue; // went away during an earlier await
      final sig = '${e['w']}x${e['h']}@${e['dpr']}';
      final was = peer(id).extApplied;
      if (was != null &&
          was != sig &&
          (_captures.contains(id) || _keptDisplays.contains(id))) {
        if (_captures.remove(id)) await backend.stopCapture(ext: id);
        _keptDisplays.remove(id);
        await backend.extendStop(id);
      }
      peer(id).extApplied = sig;
    }
    final now = DateTime.now();
    bool keep(String id) {
      final until = peer(id).extKeepUntil;
      return until != null && now.isBefore(until);
    }

    for (final key in _captures.difference(want).toList()) {
      await backend.stopCapture(ext: key == 'desk' ? null : key);
      _captures.remove(key);
      if (key == 'desk') continue;
      if (keep(key)) {
        _keptDisplays.add(key);
        final left = peer(key).extKeepUntil!.difference(now);
        Timer(
          left + const Duration(seconds: 1),
          () => unawaited(_updateCapture()),
        );
        _log('${_name(key)} försvann – den extra skärmen sparas en stund');
      } else {
        await backend.extendStop(key);
        _log('${_name(key)} är inte längre utökad skärm');
      }
    }
    for (final key in _keptDisplays.toList()) {
      if (want.contains(key) || keep(key)) continue;
      _keptDisplays.remove(key);
      await backend.extendStop(key);
      _log('${_name(key)} kom inte tillbaka – den extra skärmen tas bort');
    }
    for (final key in want.difference(_captures)) {
      if (key == 'desk') {
        _deskHd = watchers.any((id) => peer(id).viewHd);
        final err = await backend.startCapture(maxWidth: _deskHd ? 3840 : 1600);
        if (err != null) {
          await _fail([
            for (final id in watchers)
              if (peer(id).extendsUs == null) id,
          ], err);
          continue;
        }
        _log('delar skärmen');
      } else {
        final e = peer(key).extendsUs;
        if (e == null) continue; // stopped meanwhile
        final w = (e['w'] as num?)?.toInt() ?? 0;
        final h = (e['h'] as num?)?.toInt() ?? 0;
        final dpr = (e['dpr'] as num?)?.toDouble() ?? 1;
        // Came back to the display kept for it: the same one again.
        final reuse = _keptDisplays.remove(key);
        peer(key).extKeepUntil = null;
        var err = w < 200 || h < 200
            ? 'Ogiltig skärmstorlek'
            : reuse
            ? null
            : await backend.extendStart(
                key,
                w,
                h,
                dpr,
                'OmniDrop – ${_name(key)}',
              );
        err ??= await backend.startCapture(
          maxWidth: min(2560, w),
          fps: 30,
          ext: key,
        );
        if (err != null) {
          await backend.extendStop(key);
          await _fail([key], err);
          continue;
        }
        final at = pairs[key]?.screenAt;
        if (!reuse && at != null && at.length == 2) {
          await backend.placeExtended(key, at[0], at[1]);
        }
        _log('${_name(key)} är utökad skärm (${w}x$h)');
      }
      _captures.add(key);
    }
    _notify();
  }

  static bool _same(List<double>? a, List<double> b) {
    if (a == null || a.length != b.length) return false;
    for (var i = 0; i < b.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Sends a captured picture to everyone watching who is ready for one
  /// (one in flight each, so a slow viewer only gets fewer pictures).
  Future<void> _sendFrame(Map<String, dynamic> e) async {
    final data = e['data'];
    if (data is! Uint8List) return;
    final rect = [for (final v in e['rect'] as List) (v as num).toDouble()];
    // Each picture goes to the viewers of that capture: 'desk' (or no id)
    // to plain viewers, an extended screen's to its device only.
    final key = e['id'] as String? ?? 'desk';
    final whole = _whole(e);
    for (final id in watchers) {
      final p = peer(id);
      if ((p.extendsUs != null ? id : 'desk') != key) continue;
      if (p.extendsUs != null && !_same(p.extRect, rect)) {
        // New, or moved in the system's settings: remembered for next time.
        p.extRect = rect;
        final pair = pairs[id];
        final at = [rect[0], rect[1]];
        if (pair != null && !_same(pair.screenAt, at)) {
          pair.screenAt = at;
          persist();
        }
        _notify();
      }
      // Older versions only understand whole pictures: ask for one.
      if (!p.binary && !whole) {
        p.flow.wantWhole();
        p.flow.take(false, () {
          unawaited(backend.captureControl(key, keyFrame: true));
        });
        continue;
      }
      if (!p.flow.take(whole, () {
        unawaited(backend.captureControl(key, keyFrame: true));
      })) {
        continue;
      }
      unawaited(
        p.pictureLink
                ?.send({
                  't': 'frame',
                  'rect': rect,
                  ..._patchFields(e),
                  if (!p.binary) 'jpg': base64Encode(data),
                }, bin: p.binary ? data : null)
                .catchError((Object _) => p.flow.reset()) ??
            Future.value(),
      );
    }
  }

  /// Lets go of everything [peerId] held down here.
  Future<void> _releaseFrom(String peerId, {bool windowsOnly = false}) async {
    final p = peer(peerId);
    final buttons = {...p.heldWinButtons, if (!windowsOnly) ...p.heldButtons};
    final keys = {...p.heldWinKeys, if (!windowsOnly) ...p.heldKeys};
    for (final b in buttons) {
      await backend.button(b, false);
    }
    for (final k in keys) {
      await backend.key(k, false);
    }
    p.heldWinButtons.clear();
    p.heldWinKeys.clear();
    if (!windowsOnly) {
      p.heldButtons.clear();
      p.heldKeys.clear();
    }
  }

  Future<void> _press(
    PeerState p,
    int b,
    bool down, {
    bool window = false,
  }) async {
    final set = window ? p.heldWinButtons : p.heldButtons;
    down ? set.add(b) : set.remove(b);
    await backend.button(b, down);
  }

  Future<void> _pressKey(
    PeerState p,
    int code,
    bool down, {
    bool window = false,
  }) async {
    final set = window ? p.heldWinKeys : p.heldKeys;
    down ? set.add(code) : set.remove(code);
    await backend.key(code, down);
  }

  /// A picture sent as raw bytes or (older versions) base64.
  static Uint8List _picture(Map<String, dynamic> m) =>
      m['bin'] as Uint8List? ?? base64Decode(m['jpg'] as String);

  Future<void> _onViewMessage(String from, Map<String, dynamic> m) async {
    final p = peer(from);
    switch (m['t']) {
      case 'view':
        _log(
          m['on'] != true
              ? '${_name(from)} slutar titta'
              : m['ext'] != null
              ? '${_name(from)} vill vara extra skärm ${m['ext']}'
              : '${_name(from)} tittar på skärmen',
        );
        if (m['on'] != true) await _releaseFrom(from);
        p
          ..watchingUs = m['on'] == true
          ..viewHd = m['on'] == true && m['hd'] == true
          ..extendsUs = m['on'] == true
              ? (m['ext'] as Map?)?.cast<String, dynamic>()
              : null
          ..flow.reset();
        // Full detail wanted now, the screen is captured smaller: again.
        if (p.viewHd && !_deskHd && _captures.remove('desk')) {
          await backend.stopCapture();
        }
        // Already capturing what it wants to see: a whole picture now, the
        // screen may be still and send nothing for a long time.
        final key = p.extendsUs != null ? from : 'desk';
        if (p.watchingUs && _captures.contains(key)) {
          unawaited(backend.captureControl(key, keyFrame: true));
        }
        // Starting a capture can take long (a permission prompt, a new
        // display): never stop reading this link meanwhile.
        unawaited(_updateCapture());
        _notify();
      case 'frame':
        if (!p.watched) {
          await p.link?.send({'t': 'vack'}); // late, after we stopped
          return;
        }
        final pw = (m['pw'] as num?)?.toInt();
        final f = ScreenFrame(
          _picture(m),
          [for (final v in m['rect'] as List) (v as num).toDouble()],
          patch: _ints(m['px']),
          size: pw == null ? null : [pw, (m['ph'] as num).toInt()],
        );
        p.frame = f;
        await p.link?.send({'t': 'vack'});
        _frames.add((from, f));
      case 'extend?':
        _extendRequests.add(from);
      case 'vack':
        final q = p.flow.ack();
        if (q != null) {
          await backend.captureControl(
            p.extendsUs != null ? from : 'desk',
            quality: q,
          );
        }
      case 'viewerr':
        p
          ..viewError = m['error'] as String?
          ..viewEnded = m['ended'] == true
          ..watched = false;
        _notify();
      case 'vkey?':
        // The viewer couldn't use a part: a whole picture next.
        p.flow.wantWhole();
        await backend.captureControl(
          p.extendsUs != null ? from : 'desk',
          keyFrame: true,
        );
      case 'vptr':
        if (p.watchingUs) {
          var x = (m['x'] as num).toDouble(), y = (m['y'] as num).toDouble();
          // A device using us as extra screen points only on that screen.
          final r = p.extRect;
          final onExtra = p.extendsUs != null && r != null;
          if (onExtra) {
            x = x.clamp(r[0], r[0] + r[2] - 1).toDouble();
            y = y.clamp(r[1], r[1] + r[3] - 1).toDouble();
          }
          // On its extra screen (not one of "our" screens to Windows).
          await backend.pointTo(x, y, anywhere: onExtra);
        }
      case 'vrel':
        if (p.watchingUs) {
          await backend.pointBy(
            (m['dx'] as num).toDouble(),
            (m['dy'] as num).toDouble(),
            ext: p.extendsUs != null ? from : null,
            home: m['home'] == true,
          );
        }
      case 'vbtn':
        if (p.watchingUs) await _press(p, m['b'] as int, m['d'] as bool);
      case 'vwheel':
        if (p.watchingUs) {
          await backend.wheel(
            (m['dx'] as num).toDouble(),
            (m['dy'] as num).toDouble(),
          );
        }
      case 'vtype':
        if (p.watchingUs) {
          final t = m['text'] as String? ?? '';
          if (t.isNotEmpty && t.length <= 10000) await backend.typeText(t);
        }
      case 'vkey':
        if (p.watchingUs) {
          final os = pairs[from]?.os ?? '';
          final hid = m['raw'] == true
              ? m['hid'] as int
              : remapModifiers(m['hid'] as int, fromOs: os, toOs: myOs);
          final code = fromHid(myOs, hid);
          if (code != null) await _pressKey(p, code, m['d'] as bool);
        }
    }
  }

  ServerSocket? _server;
  Timer? _timer;
  final _heldKeys = <int>{};
  final _heldButtons = <int>{};
  String? _lastClip;

  /// When another computer last handed us the cursor. Right after that,
  /// the cursor is held instead of sent straight back by a small wobble.
  DateTime? _enteredAt;

  /// Controlled: when we last told the controller the cursor was pushed off
  /// our screens (it answers 'released' if it takes the cursor away).
  DateTime? _leaveAskedAt;
  static const kReturnGrace = Duration(milliseconds: 150);
  StreamSubscription<Map<String, dynamic>>? _evSub;
  int _ticks = 0;

  String _name(String? id) => id == null ? '?' : (pairs[id]?.name ?? id);
  SecureLink? _linkOf(String? id) => id == null ? null : _peers[id]?.link;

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
    return _linkOf(target)?.send(m);
  }

  /// Everything needed to see why the mouse does or doesn't cross.
  /// A paired device asked us to update now (set by the app).
  void Function()? onUpdateRequest;

  /// Asks every connected device to update itself now.
  Future<void> askAllToUpdate() => _broadcast({'t': 'update?'});

  /// A text message arrived over a link (set by the app).
  bool Function(Map<String, dynamic>)? onMessage;

  final _msgAcks = <String, Completer<bool>>{};

  /// Sends [msg] over the encrypted link to [peerId] and waits for its
  /// receipt. False if not connected or no receipt came.
  Future<bool> sendSecure(String peerId, Map<String, dynamic> msg) async {
    final link = peer(peerId).link;
    if (link == null) return _sendOnce(peerId, msg);
    // Older versions show it but never answer: sent is as good as it gets.
    if (!peer(peerId).receipts) {
      await link.send(msg);
      return true;
    }
    final id = '${msg['id']}';
    final ack = _msgAcks[id] = Completer<bool>();
    try {
      await link.send(msg);
      return await ack.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => false,
      );
    } on Object {
      return false;
    } finally {
      _msgAcks.remove(id);
    }
  }

  /// No link to [peerId] (sharing the mouse with it is switched off, here
  /// or there): an encrypted connection for just this message.
  Future<bool> _sendOnce(String peerId, Map<String, dynamic> msg) async {
    final addr = addressOf(peerId);
    if (pairs[peerId] == null || addr == null) return false;
    SecureLink? v;
    try {
      v = await SecureLink.connect(
        host: addr,
        port: portOf?.call(peerId) ?? port,
        myId: myId,
        myName: myName,
        myOs: myOs,
        expectPeerId: peerId,
        lookup: (pid) => pairs[pid]?.key,
        confirm: (_) async => false,
      ).timeout(const Duration(seconds: 8));
      await v.send({'t': 'lane', 'kind': 'message'});
      await v.send(msg);
      final r = await v.receive().timeout(const Duration(seconds: 8));
      return r?['t'] == 'msgok' && r?['id'] == msg['id'];
    } on Object {
      return false; // not reachable, or a version that doesn't know this
    } finally {
      v?.close();
    }
  }

  /// Whether [peerId] is paired (its messages must come encrypted).
  bool isPaired(String peerId) => pairs.containsKey(peerId);

  /// Version, why it last stopped, recent errors (set by the app).
  Map<String, dynamic> Function() appInfo = () => {};

  Future<Map<String, dynamic>> diagnostics({bool includePeer = true}) async {
    Map<String, dynamic> native = {};
    try {
      native = await backend.debug();
    } on Object catch (e) {
      native = {'error': '$e'};
    }
    return {
      'time': DateTime.now().toIso8601String(),
      'app': appInfo(),
      'os': myOs,
      'nativeReady': nativeReady,
      'role': role.name,
      'target': target,
      'controller': controller,
      'status': status,
      'enabled': enabledIds,
      'peers': [
        for (final id in enabledIds)
          {
            'id': id,
            'name': pairs[id]?.name,
            'os': pairs[id]?.os,
            'rect': pairs[id]?.rect,
            'placed': pairs[id]?.placed,
            'connected': peer(id).connected,
            'ready': peer(id).ready,
            'screens': peer(id).screens,
            'scale': peer(id).scale,
            'status': peer(id).status,
            if (includePeer) 'diagnostics': peer(id).diagnostics,
          },
      ],
      'myScreens': myScreens,
      'myScale': myScale,
      'virtualMode': virtualMode,
      'virtualScreens': virtualScreens,
      'native': native,
      'log': log,
    };
  }

  /// "Lock" from a paired phone without a link (its button runs in the
  /// background, too briefly to connect): UDP [kLockPort],
  /// {"t":"lock!","from","to","ts","n","m"} with m = HMAC-SHA256(lk,
  /// "lock!|from|to|ts|n"), lk = HMAC-SHA256(pair key, "omnidrop-lock-v1").
  /// Home network and Tailscale only, within 30 s, each n once.
  static const kLockPort = 47825;
  RawDatagramSocket? _lockSock;
  final _lockSeen = <String>[];
  final _lockTries = <DateTime>[];

  static bool lockSourceAllowed(InternetAddress a) {
    if (a.type != InternetAddressType.IPv4) return false;
    final b = a.rawAddress;
    return b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] < 32) ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 169 && b[1] == 254) ||
        (b[0] == 100 && b[1] >= 64 && b[1] < 128) ||
        b[0] == 127;
  }

  static Future<List<int>> lockKey(List<int> pairKey) async => (await Hmac.sha256()
          .calculateMac(utf8.encode('omnidrop-lock-v1'), secretKey: SecretKey(pairKey)))
      .bytes;

  Future<void> _listenForLock() async {
    if (!const {'macos', 'windows', 'linux'}.contains(myOs)) return;
    try {
      final s = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        kLockPort,
        reuseAddress: true,
      );
      _lockSock = s;
      s.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        final dg = s.receive();
        if (dg != null) unawaited(onLockDatagram(dg.data, dg.address));
      });
    } on Object {
      // the port is taken: locking then needs the app on the phone
    }
  }

  /// True when it locked (public for the tests).
  Future<bool> onLockDatagram(List<int> data, InternetAddress from) async {
    final now = DateTime.now();
    _lockTries.removeWhere((t) => now.difference(t).inSeconds > 60);
    if (!lockSourceAllowed(from) || _lockTries.length >= 20) return false;
    _lockTries.add(now);
    final Object? m;
    try {
      if (data.length > 1024) return false;
      m = jsonDecode(utf8.decode(data));
    } on Object {
      return false;
    }
    if (m is! Map || m['t'] != 'lock!' || m['to'] != myId) return false;
    final sender = m['from'], ts = m['ts'], n = m['n'], mac = m['m'];
    if (sender is! String || ts is! String || n is! String || mac is! String) {
      return false;
    }
    final pair = pairs[sender];
    final t = int.tryParse(ts);
    if (pair == null || t == null || n.length > 64 || _lockSeen.contains(n)) {
      return false;
    }
    if ((t - now.millisecondsSinceEpoch ~/ 1000).abs() > 30) return false;
    final List<int> got;
    try {
      got = base64Decode(mac);
    } on Object {
      return false;
    }
    final want = (await Hmac.sha256().calculateMac(
      utf8.encode('lock!|$sender|$myId|$ts|$n'),
      secretKey: SecretKey(await lockKey(pair.key)),
    )).bytes;
    if (got.length != want.length) return false;
    var diff = 0;
    for (var i = 0; i < want.length; i++) {
      diff |= got[i] ^ want[i];
    }
    if (diff != 0) return false;
    _lockSeen.add(n);
    if (_lockSeen.length > 64) _lockSeen.removeAt(0);
    _log('${pair.name} låser skärmen');
    await backend.lockScreen();
    return true;
  }

  Future<void> start() async {
    unawaited(_listenForLock());
    _server = await ServerSocket.bind(
      InternetAddress.anyIPv4,
      port,
      shared: true,
    );
    _server!.listen(_onAccept);
    _evSub = backend.events.listen(_onLocalEvent);
    await _ensureNative();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
    // 60 times a second while a shared window is moving (its copy over
    // there follows the mouse smoothly), else 4 times a second.
    _winTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      _winTick++;
      if (_winTick % 15 == 0 || DateTime.now().isBefore(_winFastUntil)) {
        unawaited(_scanWindows());
      }
    });
  }

  Timer? _winTimer;
  int _winTick = 0;
  DateTime _winFastUntil = DateTime(0);
  void _winFast() =>
      _winFastUntil = DateTime.now().add(const Duration(milliseconds: 1500));

  Future<void> stop() async {
    _lockSock?.close();
    _timer?.cancel();
    _winTimer?.cancel();
    await _evSub?.cancel();
    for (final p in _peers.values) {
      p.link?.close();
    }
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
        await _broadcast({'t': 'ready', 'ok': true});
      } else if (myScreens.isEmpty) {
        // Screen sizes need no permission; peers need them to draw us.
        await _readScreens();
      }
    } on Object {
      nativeReady = false;
    }
    _notify();
  }

  Future<void> _broadcast(Map<String, dynamic> m) async {
    for (final p in connectedPeers.toList()) {
      await p.link?.send(m);
    }
  }

  Future<void> _tick() async {
    await _ensureNative();
    if (myScreens.isEmpty) await _readScreens();
    if (++_ticks % 2 == 0) await _broadcast({'t': 'diag?'});
    if (_ticks % 30 == 0) {
      for (final p in _peers.values) {
        final l = p.link;
        if (l != null && isComputer(l.peerOs)) unawaited(_sendDrives(l));
      }
    }
    // A computer that went to sleep or lost the network doesn't close its
    // connection: TCP keeps waiting for minutes. Quiet for 15 s = gone, so
    // we reconnect as soon as it is back.
    final now = DateTime.now();
    if (standInsOnDemand &&
        virtualScreens.isNotEmpty &&
        !_standInsNeeded &&
        !_standInBusy) {
      await _applyVirtual();
    }
    for (final p in _peers.values) {
      final link = p.link;
      // A phone used as screen may doze a little: give it longer.
      final limit = p.extendsUs != null || p.extendAsk != null ? 45 : 15;
      if (link != null && now.difference(p.lastHeard).inSeconds > limit) {
        _log('${_name(p.id)} har varit tyst i $limit s – kopplar ner');
        link.close();
      }
    }
    for (final id in enabledIds) {
      _moveToCable(id);
      unawaited(_dial(id));
      unawaited(_dialPictures(id));
    }
  }

  /// A cable straight to it appeared while connected another way (Wi-Fi,
  /// Tailscale): connect again over the cable (the dialing side does).
  void _moveToCable(String id) {
    final link = peer(id).link;
    final addr = addressOf(id);
    if (link == null || addr == null || myId.compareTo(id) > 0) return;
    if (addressRank(addr) <= addressRank(link.remoteAddress)) return;
    final last = _cableMoveAt[id];
    if (last != null && DateTime.now().difference(last).inSeconds < 60) return;
    _cableMoveAt[id] = DateTime.now();
    _log('${_name(id)}: kabel hittad – ansluter över den');
    link.close();
  }

  final _cableMoveAt = <String, DateTime>{};

  /// Connected to [id] by a cable straight between us.
  bool viaCable(String id) {
    final l = peer(id).link;
    return l != null && isCable(l.remoteAddress);
  }

  Future<void> _dial(String id) async {
    final p = peer(id), pair = pairs[id];
    if (pair == null || p.link != null || p.connecting) return;
    // Only the side with the lower id dials, so the two never race.
    if (myId.compareTo(id) > 0) return;
    final addr = addressOf(id);
    if (addr == null) {
      p.status = 'Letar efter ${pair.name}…';
      _notify();
      return;
    }
    p.connecting = true;
    try {
      final link = await SecureLink.connect(
        host: addr,
        port: portOf?.call(id) ?? port,
        myId: myId,
        myName: myName,
        myOs: myOs,
        expectPeerId: id,
        lookup: (pid) => pairs[pid]?.key,
        confirm: (_) async => false,
      );
      if (!enabled.contains(id)) {
        link.close(); // switched off meanwhile
      } else {
        await _adopt(link);
      }
    } on Object catch (e) {
      p.status = 'Kunde inte ansluta: $e';
      _notify();
    } finally {
      p.connecting = false;
    }
  }

  /// Pairs with a computer and starts sharing with it.
  Future<void> pairWith(String peerId, InternetAddress addr) async {
    if (!enabled.contains(peerId) && enabled.length >= kMaxPeers) {
      throw StateError(
        'Högst ${kMaxPeers + 1} enheter kan dela mus och tangentbord. '
        'Stäng av en först.',
      );
    }
    status = 'Parkopplar…';
    _notify();
    try {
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
      enabled.add(peerId);
      persist();
      await _adopt(link);
    } finally {
      status = null;
      _notify();
    }
  }

  /// Starts or stops sharing with a paired computer.
  void setEnabled(String peerId, bool on) {
    if (on) {
      if (!pairs.containsKey(peerId)) return;
      if (!enabled.contains(peerId) && enabled.length >= kMaxPeers) {
        status =
            'Högst ${kMaxPeers + 1} enheter samtidigt – stäng av en först.';
        _notify();
        return;
      }
      enabled.add(peerId);
      status = null;
    } else {
      enabled.remove(peerId);
      _peers[peerId]?.link?.close();
    }
    persist();
    unawaited(_applyVirtual());
    unawaited(_arm());
    _notify();
  }

  /// Stops sharing with everyone.
  void disableAll() {
    for (final id in enabled.toList()) {
      setEnabled(id, false);
    }
  }

  void forget(String peerId) {
    pairs.remove(peerId);
    enabled.remove(peerId);
    final p = _peers.remove(peerId);
    p?.link?.close();
    if (p != null) {
      p
        ..watchingUs = false
        ..extendsUs = null
        ..extKeepUntil = null;
      if (target == peerId || controller == peerId) unawaited(_dropRole());
      unawaited(() async {
        for (final b in p.heldButtons) {
          await backend.button(b, false);
        }
        for (final k in p.heldKeys) {
          await backend.key(k, false);
        }
        await _cleanUpAfter(peerId);
      }());
    }
    if (virtualPeerChoice == peerId) virtualPeerChoice = null;
    persist();
    unawaited(_applyVirtual());
    unawaited(_arm());
    _notify();
  }

  Future<void> setVirtualMode(bool on, {String? monitor}) async {
    virtualMode = on;
    virtualMonitor = monitor ?? virtualMonitor;
    persist();
    await _applyVirtual();
    _notify();
  }

  /// Windows: which computer the virtual display stands in for.
  Future<void> setVirtualPeer(String? id) async {
    virtualPeerChoice = id;
    persist();
    await _applyVirtual();
    _notify();
  }

  // ---------------------------------------------------------------- layout

  /// Places [peerId]'s desktop at [rect] (our coordinates), e.g. after the
  /// user dragged it. Synced to that computer, which stores the mirror image.
  Future<void> setRect(
    String peerId,
    List<double> rect, {
    bool placed = true,
  }) async {
    final p = pairs[peerId];
    if (p == null || rect[2] <= 0 || rect[3] <= 0) return;
    final mapped = _mappedPeer(peerId, rect);
    if (_overlapsReal(mapped)) {
      _log('vägrar placering ovanpå egen skärm: ${_fmt(rect)}');
      return;
    }
    final other = _overlapsOther(peerId, mapped);
    if (other != null) {
      _log('vägrar placering ovanpå ${_name(other)}: ${_fmt(rect)}');
      return;
    }
    if (!_touchesAny(peerId, rect)) {
      _log('vägrar placering där skärmarna inte möts: ${_fmt(rect)}');
      return;
    }
    p
      ..rect = rect
      ..placed = placed
      ..origin = myId
      ..layoutTime = placed ? _nextLayoutTime() : 0;
    persist();
    _log('placering av ${p.name}: ${_fmt(rect)}${placed ? '' : ' (standard)'}');
    await _applyVirtual();
    await _placeVirtualFromLayout();
    await _arm();
    await _sendLayout(peerId);
    // One arrangement for everyone: the others learn where this computer
    // now is relative to them (a placement made here must hold everywhere,
    // not only between this pair). Defaults only from the decider.
    if (placed || _decidesDefaults) await _broadcastArrangement();
    _notify();
  }

  /// Computers (devices that share their screens) connected now.
  Iterable<String> get _connectedComputers => [
    for (final id in enabledIds)
      if (peer(id).connected && peer(id).screens.isNotEmpty) id,
  ];

  /// The lowest id among the computers decides default placements for all
  /// (else each pair decides its own and three of them can form a ring
  /// that can't exist on a desk).
  bool get _decidesDefaults =>
      myScreens.isNotEmpty &&
      _connectedComputers.every((id) => myId.compareTo(id) < 0);

  /// [r] (in our coordinates) in [to]'s own coordinates.
  List<double>? _inPeerCoords(String to, List<double> r) {
    final place = pairs[to]?.rect;
    final tu = unionOf(peer(to).screens);
    if (place == null || tu == null) return null;
    final k = place[2] / tu[2]; // our units per its unit
    return [
      tu[0] + (r[0] - place[0]) / k,
      tu[1] + (r[1] - place[1]) / k,
      r[2] / k,
      r[3] / k,
    ];
  }

  /// Tells every connected computer where all the others (and we) are, in
  /// its own coordinates.
  Future<void> _broadcastArrangement() async {
    final mine = unionOf(myScreens);
    if (mine == null) return;
    for (final to in _connectedComputers) {
      final rects = <String, Object>{};
      final times = <String, Object>{};
      final placedMap = <String, Object>{};
      final origins = <String, Object>{};
      // Where we are, seen from [to].
      final me = _inPeerCoords(to, mine);
      final toPair = pairs[to];
      if (me != null && toPair != null) {
        rects[myId] = me;
        times[myId] = toPair.layoutTime;
        placedMap[myId] = toPair.placed;
        origins[myId] = toPair.origin ?? myId;
      }
      for (final q in enabledIds) {
        final qp = pairs[q];
        if (q == to || qp?.rect == null || peer(q).screens.isEmpty) continue;
        final r = _inPeerCoords(to, qp!.rect!);
        if (r == null) continue;
        // Where q is relative to [to] depends on both their placements:
        // it is as new as the newer of the two.
        final newer = toPair != null && toPair.layoutTime > qp.layoutTime
            ? toPair
            : qp;
        rects[q] = r;
        times[q] = newer.layoutTime;
        placedMap[q] = qp.placed || (toPair?.placed ?? false);
        origins[q] = newer.origin ?? myId;
      }
      if (rects.isEmpty) continue;
      await _linkOf(to)?.send({
        't': 'arrangement',
        'rects': rects,
        'times': times,
        'placed': placedMap,
        'origins': origins,
      });
    }
  }

  /// A time later than every placement we know: two placements in the same
  /// millisecond must still be told apart (the later must win everywhere).
  int _nextLayoutTime() {
    var t = DateTime.now().millisecondsSinceEpoch;
    for (final p in pairs.values) {
      if (p.layoutTime >= t) t = p.layoutTime + 1;
    }
    return t;
  }

  static String _fmt(List<double> r) => r.map((v) => v.round()).join(',');

  Future<void> _sendLayout(String peerId) async {
    final p = pairs[peerId],
        mine = unionOf(myScreens),
        theirs = unionOf(peer(peerId).screens);
    if (p?.rect == null || mine == null || theirs == null) return;
    await _linkOf(peerId)?.send({
      't': 'layout',
      'rect': p!.rect,
      'from': mine,
      'to': theirs,
      'placed': p.placed,
      'time': p.layoutTime,
      'origin': p.origin ?? myId,
    });
  }

  /// Until placed by hand: next to us at its real size – to the right,
  /// else left, below or above, wherever no other computer is yet. Only the
  /// lower id decides; the other gets the mirror image.
  Future<void> _ensureDefaultRect(String peerId) async {
    final p = pairs[peerId];
    final mine = unionOf(myScreens), theirs = unionOf(peer(peerId).screens);
    if (p == null || p.placed || mine == null || theirs == null) return;
    if (myId.compareTo(p.id) > 0) return;
    // A default already given by a lower computer (the decider) stands.
    final o = p.origin;
    if (p.rect != null && o != null && o.compareTo(myId) < 0) return;
    final s = myScale / peer(peerId).scale; // our units per peer unit
    final w = theirs[2] * s, h = theirs[3] * s;
    final cx = mine[0] + (mine[2] - w) / 2, cy = mine[1] + (mine[3] - h) / 2;
    final options = [
      [mine[0] + mine[2], cy, w, h],
      [mine[0] - w, cy, w, h],
      [cx, mine[1] + mine[3], w, h],
      [cx, mine[1] - h, w, h],
    ];
    if (p.rect != null && options.any((o) => _sameRect(p.rect, o))) {
      if (_overlapsOther(peerId, _mappedPeer(peerId, p.rect!)) == null) return;
    }
    for (final want in options) {
      if (_overlapsOther(peerId, _mappedPeer(peerId, want)) != null) continue;
      if (_overlapsReal(_mappedPeer(peerId, want))) continue;
      if (p.rect != null && _sameRect(p.rect, want)) return;
      await setRect(peerId, want, placed: false);
      return;
    }
  }

  /// A computer's arrangement (where we and others are, in our
  /// coordinates). Newer wins; equal (e.g. defaults) goes to the lower id.
  Future<void> _onArrangement(String from, Map<String, dynamic> m) async {
    final rects = (m['rects'] as Map?)?.cast<String, dynamic>() ?? {};
    final times = (m['times'] as Map?)?.cast<String, dynamic>() ?? {};
    final placedMap = (m['placed'] as Map?)?.cast<String, dynamic>() ?? {};
    final origins = (m['origins'] as Map?)?.cast<String, dynamic>() ?? {};
    var changed = false;
    for (final e in rects.entries) {
      final q = e.key;
      final pq = pairs[q];
      if (pq == null || q == myId || !enabled.contains(q)) continue;
      if (peer(q).screens.isEmpty) continue;
      final r = [for (final v in e.value as List) (v as num).toDouble()];
      if (r.length != 4 || r[2] <= 0 || r[3] <= 0) continue;
      final t = (times[q] as num?)?.toInt() ?? 0;
      final origin = origins[q] as String? ?? from;
      final newer =
          t > pq.layoutTime ||
          (t == pq.layoutTime && origin.compareTo(pq.origin ?? myId) < 0);
      if (!newer || _sameRect(pq.rect, r)) continue;
      // Never on top of our own screens; anything else holds (it may touch
      // another computer instead of us: a row of three).
      if (_overlapsReal(_mappedPeer(q, r))) continue;
      pq
        ..rect = r
        ..placed = placedMap[q] as bool? ?? true
        ..origin = origin
        ..layoutTime = t;
      changed = true;
      _log('placering av ${pq.name} via ${_name(from)}: ${_fmt(r)}');
    }
    if (!changed) return;
    persist();
    await _applyVirtual();
    await _placeVirtualFromLayout();
    await _arm();
    _notify();
  }

  static bool _sameRect(List<double>? a, List<double>? b) {
    if (a == null || b == null || a.length < 4 || b.length < 4) return false;
    for (var i = 0; i < 4; i++) {
      if ((a[i] - b[i]).abs() > 0.5) return false;
    }
    return true;
  }

  /// A point in [peerId]'s coordinates → ours.
  (double, double)? _fromPeer(String peerId, double x, double y) {
    final r = pairs[peerId]?.rect, theirs = unionOf(peer(peerId).screens);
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

  /// On (or within a few units of) one of our real screens.
  bool _nearMyScreens(double x, double y) =>
      myScreens.any((s) => _inRect(s, x, y, 8));

  static bool _inRect(List<double> r, double x, double y, [double grow = 0]) =>
      x >= r[0] - grow &&
      x < r[0] + r[2] + grow &&
      y >= r[1] - grow &&
      y < r[1] + r[3] + grow;

  /// The computer (other than [except]) whose screens are at our point
  /// ([x], [y]) – where the cursor goes next. Must be ready to take it.
  String? _peerAt(double x, double y, {String? except}) {
    String? best;
    var bestD = double.infinity;
    for (final id in enabledIds) {
      if (id == except) continue;
      final p = peer(id), r = pairs[id]?.rect;
      if (!p.connected || !p.ready || r == null) continue;
      if (!_inRect(r, x, y, 3)) continue;
      // Prefer the one whose actual screens are there (rects of computers
      // with differently shaped screens may overlap at their corners).
      for (final s in _mappedPeer(id, r)) {
        final cx = (x).clamp(s[0], s[0] + s[2]).toDouble();
        final cy = (y).clamp(s[1], s[1] + s[3]).toDouble();
        final d = (cx - x) * (cx - x) + (cy - y) * (cy - y);
        if (d < bestD) {
          bestD = d;
          best = id;
        }
      }
    }
    return bestD <= 9 ? best : null;
  }

  // ------------------------------------------------------- virtual display

  /// Creates/removes the stand-in displays to match the current settings.
  Future<void> _applyVirtual({bool force = false}) async {
    if (!nativeReady) return;
    var key = 'off';
    var sizes = <List<double>>[];
    var label = 'OmniDrop';
    var sharp = false;
    if (virtualMode) {
      final want = _expectedVirtual();
      if (want.isNotEmpty) {
        if (myOs == 'windows') {
          // The driver's monitor gets the peer's real size (1:1).
          final id = want.first.$1;
          final tu = unionOf(peer(id).screens)!;
          final s = myScale / peer(id).scale;
          sizes = [
            [(tu[2] * s).roundToDouble(), (tu[3] * s).roundToDouble()],
          ];
          label = 'OmniDrop – ${_name(id)}';
          // Retina Macs: windows dragged there are drawn at 2x for them.
          sharp = pairs[id]?.os == 'macos';
          key = 'mon:$virtualMonitor:$id:${sizes.first}:$sharp';
        } else {
          sizes = [
            for (final v in want) [v.$2[2], v.$2[3]],
          ];
          final names = {for (final v in want) _name(v.$1)};
          label = 'OmniDrop – ${names.join(', ')}';
          key = '$sizes:${[for (final v in want) v.$1]}';
        }
      } else if ((myOs == 'windows' ? [?virtualPeer] : enabledIds).any(
        _wantsVirtual,
      )) {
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
          name: label,
          monitor: virtualMonitor,
          sharp: sharp,
        );
      } on Object {
        // unsupported here
      }
    }
    await _refreshScreens();
  }

  /// Puts the stand-in displays where the layout says the computers are.
  Future<void> _placeVirtualFromLayout() async {
    final want = _expectedVirtual();
    if (want.isEmpty || virtualScreens.length != want.length) return;
    final origins = [
      for (final w in want) [w.$2[0], w.$2[1]],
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
        if (_overlap(r, m)) return true;
      }
    }
    return false;
  }

  static bool _overlap(List<double> r, List<double> m) =>
      r[0] < m[0] + m[2] - 1 &&
      r[0] + r[2] > m[0] + 1 &&
      r[1] < m[1] + m[3] - 1 &&
      r[1] + r[3] > m[1] + 1;

  /// Another enabled computer whose screens [rects] would cover, if any.
  String? _overlapsOther(String peerId, List<List<double>> rects) {
    for (final id in enabledIds) {
      if (id == peerId) continue;
      final r = pairs[id]?.rect;
      if (r == null) continue;
      for (final a in _mappedPeer(id, r)) {
        for (final b in rects) {
          if (_overlap(a, b)) return id;
        }
      }
    }
    return null;
  }

  List<List<double>> _prevMyScreens = [];

  /// [peerId]'s screens mapped into our coordinates for a given placement.
  List<List<double>> _mappedPeer(String peerId, List<double> r) {
    final screens = peer(peerId).screens;
    final tu = unionOf(screens);
    if (tu == null) return [r];
    final k = r[2] / tu[2];
    return [
      for (final s in screens)
        [
          r[0] + (s[0] - tu[0]) * k,
          r[1] + (s[1] - tu[1]) * k,
          s[2] * k,
          s[3] * k,
        ],
    ];
  }

  /// A placement is only valid if one of its screens shares an edge with
  /// one of ours – otherwise the cursor could leave but never come back.
  bool _touchesReal(String peerId, List<double>? r) {
    if (r == null) return false;
    if (myScreens.isEmpty || peer(peerId).screens.isEmpty) return true;
    const gap = 3.0, minShared = 20.0;
    for (final a in _mappedPeer(peerId, r)) {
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

  /// Whether two screens share a stretch of edge (≥ 20 units).
  static bool _shareEdge(List<double> a, List<double> b) {
    const gap = 3.0, minShared = 20.0;
    final vShared = min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1]);
    final hShared = min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0]);
    final sideBySide =
        ((a[0] + a[2]) - b[0]).abs() <= gap ||
        ((b[0] + b[2]) - a[0]).abs() <= gap;
    final stacked =
        ((a[1] + a[3]) - b[1]).abs() <= gap ||
        ((b[1] + b[3]) - a[1]).abs() <= gap;
    return (sideBySide && vShared >= minShared) ||
        (stacked && hShared >= minShared);
  }

  /// A placement is valid if it touches our screens or another computer's
  /// (computers can stand in a row: A | B | C). The cursor can't get
  /// trapped either way: the computer with the mouse decides where it goes
  /// whenever it is pushed off a screen.
  bool _touchesAny(String peerId, List<double>? r) {
    if (r == null) return false;
    if (_touchesReal(peerId, r)) return true;
    final mine = _mappedPeer(peerId, r);
    for (final id in enabledIds) {
      final o = pairs[id]?.rect;
      if (id == peerId || o == null || peer(id).screens.isEmpty) continue;
      for (final a in mine) {
        for (final b in _mappedPeer(id, o)) {
          if (_shareEdge(a, b)) return true;
        }
      }
    }
    return false;
  }

  /// Windows: the driver's monitor may end up a different size than the
  /// layout (e.g. the mode didn't exist); then its real size is the layout.
  Future<bool> _adoptVirtualSize() async {
    final id = virtualPeer;
    final r = id == null ? null : pairs[id]?.rect;
    if (myOs != 'windows' || r == null || virtualScreens.isEmpty) return false;
    final v = virtualScreens.first;
    if ((v[2] - r[2]).abs() <= 2 && (v[3] - r[3]).abs() <= 2) return false;
    _log(
      'virtuell skärm är ${v[2].round()}×${v[3].round()} – använder den storleken',
    );
    await setRect(id!, [r[0], r[1], v[2], v[3]]);
    return true;
  }

  /// Re-reads our screens; a moved stand-in display moves its computer.
  Future<void> _refreshScreens() async {
    final before = _prevMyScreens;
    await _readScreens();
    _prevMyScreens = myScreens;
    // Our own screens moved (OS rearranged, or a real monitor was moved):
    // not a move of another computer – just put the stand-ins back.
    final realMoved = before.isNotEmpty && !_sameScreens(before, myScreens);
    virtualScreens = nativeReady && virtualMode
        ? await backend.virtualScreens()
        : [];
    final want = _expectedVirtual();
    if (virtualScreens.isEmpty) _lastVirtual = null;
    if (want.isNotEmpty && virtualScreens.isNotEmpty) {
      final last = _lastVirtual;
      if (last == null || last.length != virtualScreens.length) {
        // Just created: put them where the computers are already arranged.
        await _placeVirtualFromLayout();
        if (await _adoptVirtualSize()) return;
      } else if (realMoved) {
        _log('egna skärmar flyttade – lägger tillbaka virtuella skärmar');
        _lastVirtual = null;
        await _placeVirtualFromLayout();
        if (await _adoptVirtualSize()) return;
      } else if (!_sameScreens(virtualScreens, last) &&
          want.length == virtualScreens.length) {
        // The user moved one in the OS display settings: move the computer
        // it stands for by the same amount (Windows: adopt its rect as is).
        _lastVirtual = virtualScreens;
        String? id;
        List<double>? rect;
        if (myOs == 'windows') {
          id = want.first.$1;
          rect = virtualScreens.first;
        } else {
          for (var i = 0; i < last.length && rect == null; i++) {
            final dx = virtualScreens[i][0] - last[i][0];
            final dy = virtualScreens[i][1] - last[i][1];
            if (dx.abs() > 0.5 || dy.abs() > 0.5) {
              id = want[i].$1;
              final r = pairs[id]!.rect!;
              rect = [r[0] + dx, r[1] + dy, r[2], r[3]];
            }
          }
        }
        if (id != null && rect != null) {
          final mapped = _mappedPeer(id, rect);
          final bad =
              _overlapsReal(mapped) ||
              _overlapsOther(id, mapped) != null ||
              !_touchesAny(id, rect);
          if (bad) {
            _log(
              'ignorerar flytt (överlappar eller rör inte egen skärm) → ${_fmt(rect)}',
            );
            _lastVirtual = null;
            await _placeVirtualFromLayout();
          } else {
            _log(
              'virtuell skärm för ${_name(id)} flyttad i inställningarna → ${_fmt(rect)}',
            );
            await setRect(id, rect);
            return;
          }
        }
      }
    }
    for (final id in enabledIds) {
      await _ensureDefaultRect(id);
    }
    await _arm();
    _notify();
  }

  // -------------------------------------------------------------- linking

  /// Handshakes with not-yet-known devices in progress (anyone on the
  /// network can open many connections; only a few are served at once).
  int _handshaking = 0;

  Future<void> _onAccept(Socket s) async {
    if (_handshaking >= 8) {
      s.destroy();
      return;
    }
    _handshaking++;
    var counted = true;
    void done() {
      if (counted) _handshaking--;
      counted = false;
    }

    try {
      final link = await SecureLink.accept(
        s,
        myId: myId,
        myName: myName,
        myOs: myOs,
        lookup: (id) => pairs[id]?.key,
        confirm: (o) async {
          if (!enabled.contains(o.peerId) && enabled.length >= kMaxPeers) {
            return false;
          }
          // Someone else started it: the code has to be typed here, read
          // from their screen (a click alone could pair a stranger).
          o.incoming = true;
          return confirmPairing(o);
        },
      );
      done();
      final id = link.peerId;
      // A paired computer's connection for pictures (see PeerState.vlink)
      // says so first; a normal one starts with 'ready'.
      Map<String, dynamic>? first;
      try {
        first = await link.receive().timeout(const Duration(seconds: 15));
      } on Object {
        first = null;
      }
      if (first == null) {
        link.close();
        return;
      }
      if (first['t'] == 'lane' && first['kind'] == 'message') {
        // One message from a paired device whose mouse sharing is off:
        // it proved who it is, and gets nothing but this message through.
        try {
          if (link.newPairKey == null) {
            final m = await link.receive().timeout(const Duration(seconds: 8));
            if (m != null && m['t'] == 'msg') {
              onMessage?.call({...m, 'from': id, 'secure': true});
              await link.send({'t': 'msgok', 'id': m['id']});
              // Read it before we hang up (the other side closes first).
              await link.receive().timeout(const Duration(seconds: 3));
            }
          }
        } on Object {
          // gone: the sender sees no receipt
        } finally {
          link.close();
        }
        return;
      }
      if (first['t'] == 'lane') {
        final p = peer(id);
        if (link.newPairKey != null ||
            p.link == null ||
            !enabled.contains(id)) {
          link.close();
          return;
        }
        p.vlink?.close();
        p.vlink = link;
        unawaited(_pictureLoop(id, link));
        return;
      }
      if (link.newPairKey != null) {
        pairs[id] = PairInfo(
          id: id,
          name: link.peerName,
          os: link.peerOs,
          key: link.newPairKey!,
        );
        enabled.add(id);
        persist();
      } else if (!enabled.contains(id)) {
        // Switched off here: off means off (it may not switch itself back
        // on by connecting). Switching it on here dials it again.
        _logOnce('${_name(id)} är avstängd här – ansluter inte');
        link.close();
        return;
      }
      await _adopt(link, first: first);
    } on Object catch (e) {
      done();
      status = '$e';
      _notify();
    }
  }

  /// Tells [link]'s computer what we share as disks (or that we don't).
  Future<void> _sendDrives(SecureLink link) async {
    if (!isComputer(myOs)) return;
    final d = await Drives.mine();
    await link.send({'t': 'drives', 'offer': d?.toJson()});
  }

  /// Shares this computer's disks (one administrator prompt on Windows; on
  /// a Mac it opens File Sharing in System Settings), then tells the others.
  Future<bool> shareDisks() async {
    final ok = await Drives.setUpSharing();
    for (final p in _peers.values) {
      final l = p.link;
      if (l != null) unawaited(_sendDrives(l));
    }
    return ok;
  }

  /// Opens [share] of computer [id] as a disk here (Finder / Explorer).
  Future<String?> openDisk(String id, String share, {String? password}) async {
    final d = peer(id).drives;
    if (d == null) return 'delar inga diskar';
    final err = await Drives.mount(d, share, password: password);
    _log(
      err == null
          ? '${_name(id)}: disken "$share" öppnad'
          : '${_name(id)}: disken "$share" kunde inte öppnas: $err',
    );
    return err;
  }

  /// Opens the connection for pictures (the side that dials the main one).
  Future<void> _dialPictures(String id) async {
    final p = peer(id), pair = pairs[id];
    if (pair == null || !p.vlane || p.vlink != null || p.vdialing) return;
    if (p.link == null || myId.compareTo(id) > 0) return;
    final addr = addressOf(id);
    if (addr == null) return;
    p.vdialing = true;
    try {
      final v = await SecureLink.connect(
        host: addr,
        port: portOf?.call(id) ?? port,
        myId: myId,
        myName: myName,
        myOs: myOs,
        expectPeerId: id,
        lookup: (pid) => pairs[pid]?.key,
        confirm: (_) async => false,
      );
      await v.send({'t': 'lane', 'kind': 'pictures'});
      if (p.link == null) {
        v.close();
        return;
      }
      p.vlink?.close();
      p.vlink = v;
      unawaited(_pictureLoop(id, v));
    } on Object {
      // Pictures keep going on the main connection; tried again later.
    } finally {
      p.vdialing = false;
    }
  }

  Future<void> _pictureLoop(String id, SecureLink v) async {
    try {
      while (true) {
        final m = await v.receive();
        if (m == null) break;
        _peers[id]?.lastHeard = DateTime.now();
        try {
          await _onRemote(id, m);
        } on Object catch (e) {
          _logOnce('bild från ${v.peerName}: $e');
        }
      }
    } on Object {
      // closed or broken: pictures go on the main connection again
    }
    v.close();
    final p = _peers[id];
    if (p != null && p.vlink == v) p.vlink = null;
  }

  Future<void> _adopt(SecureLink link, {Map<String, dynamic>? first}) async {
    final id = link.peerId;
    final p = peer(id);
    final old = p.link;
    p
      ..link = link
      ..goneSince = null;
    p.lastHeard = DateTime.now();
    old?.close();
    p.vlink?.close();
    p
      ..vlink = null
      ..vlane = false;
    final pair = pairs[id];
    if (pair != null) {
      pair
        ..name = link.peerName
        ..os = link.peerOs;
    }
    p
      ..status = null
      ..ready = false
      ..layoutSentOnConnect = false;
    if (target == id || controller == id) await _dropRole();
    // A new link to the same device (it reconnected): what it showed of
    // ours and we of its is gone there. Start over: our windows are sent
    // again on the next scan, and it sends its own again.
    for (final e in shared.entries.toList()) {
      if (e.value.peer == id) {
        _keepStandIns(const Duration(seconds: 20));
        shared.remove(e.key);
        await backend.stopWindowCapture(e.key);
      }
    }
    await _closeProxiesOf(id);
    // It re-sends 'view' if it still watches.
    await _releaseFrom(id);
    if (p.watchingUs) {
      if (p.extendsUs != null) {
        p.extKeepUntil = DateTime.now().add(const Duration(seconds: 90));
      }
      p
        ..watchingUs = false
        ..extendsUs = null
        ..extRect = null;
      unawaited(_updateCapture());
    }
    p.flow.reset();
    _log('ansluten till ${link.peerName}');
    _notify();
    // Its first message, already read to tell this from a picture link.
    if (first != null) {
      try {
        await _onRemote(id, first);
      } on Object catch (e) {
        _logOnce('meddelande "${first['t']}" från ${link.peerName}: $e');
      }
    }
    unawaited(_readLoop(link));
    if (myScreens.isEmpty) await _readScreens();
    await link.send({
      't': 'ready',
      'ok': nativeReady,
      'bin': true,
      'msgok': true, // we answer messages with a receipt
      'vid': await _videoCodecs(),
      'wbtns': true, // minimize, maximize and close of shared windows
      'rel': true, // relative pointer movement (touchpad)
      'vlane': true, // pictures may come on a connection of their own
    });
    await link.send({'t': 'screens', 'screens': myScreens, 'scale': myScale});
    await link.send({'t': 'diag?'});
    unawaited(_sendDrives(link));
    // Keep watching its screen across reconnects.
    if (p.watched) {
      await link.send({'t': 'view', 'on': true, 'ext': ?p.extendAsk});
    }
    // A phone (or Linux) linked to this Mac/PC can't take the mouse, so it
    // becomes one of its screens instead: an extra display shown there.
    if (canGiveScreens && !isComputer(link.peerOs)) {
      await link.send({'t': 'extend?'});
    }
    await _arm();
  }

  Future<void> _arm() async {
    if (!nativeReady) return;
    final rects = [
      for (final id in enabledIds)
        if (peer(id).connected && peer(id).ready && pairs[id]?.rect != null)
          // Its screens, not the box around them: where it has no screen
          // there is nothing to cross to.
          ..._mappedPeer(id, pairs[id]!.rect!),
    ];
    await backend.arm(rects);
  }

  Future<void> _readLoop(SecureLink link) async {
    String? why;
    try {
      while (true) {
        final m = await link.receive();
        if (m == null) break;
        _peers[link.peerId]?.lastHeard = DateTime.now();
        try {
          await _onRemote(link.peerId, m);
        } on Object catch (e) {
          // One message we couldn't handle (a bug, or a newer version's
          // message) must not drop the whole connection.
          _logOnce('meddelande "${m['t']}" från ${link.peerName}: $e');
        }
      }
    } on Object catch (e) {
      why = '$e';
    }
    if (why != null) _log('länken till ${link.peerName}: $why');
    link.close(); // also after a failed decrypt: no half-open socket
    final p = _peers[link.peerId];
    if (p != null && p.link == link) {
      p.vlink?.close();
      p.vlink = null;
      // Keep `watched`/`extendAsk`: watching resumes when it reconnects.
      p
        ..link = null
        ..ready = false
        ..goneSince = DateTime.now()
        ..extKeepUntil = p.extendsUs != null
            ? DateTime.now().add(const Duration(seconds: 90))
            : p.extKeepUntil
        ..watchingUs = false
        ..extendsUs = null
        ..extRect = null
        ..flow.reset();
      _log('anslutningen till ${link.peerName} bröts');
      // The cursor first: never left hidden while cleaning up.
      if (target == link.peerId || controller == link.peerId) {
        await _dropRole();
      }
      await _arm();
      await _releaseFrom(link.peerId);
      await _cleanUpAfter(link.peerId);
      final gone = link.peerId;
      Timer(virtualKeepFor + const Duration(seconds: 1), () {
        if (!peer(gone).connected) unawaited(_applyVirtual());
      });
      _notify();
    }
  }

  /// What [peerId] showed of ours and we of its, and what we captured for
  /// it: gone with the link.
  Future<void> _cleanUpAfter(String peerId) async {
    await _closeProxiesOf(peerId);
    final ours = <int>[];
    for (final e in shared.entries.toList()) {
      if (e.value.peer == peerId) {
        // Until they have been brought back (or it is here again).
        _keepStandIns(windowRescueDelay + const Duration(seconds: 15));
        shared.remove(e.key);
        ours.add(e.key);
        await backend.stopWindowCapture(e.key);
      }
    }
    // Still gone after a while: our windows that were over there would
    // stay on a display nobody sees. Bring them back here.
    if (ours.isNotEmpty) {
      Timer(windowRescueDelay, () async {
        if (peer(peerId).connected) return; // back: shared again by a scan
        for (final id in ours) {
          _log('fönster $id tas tillbaka från ${_name(peerId)}');
          await backend.bringBackWindow(id);
        }
      });
    }
    await _updateCapture();
  }

  /// How long a computer may be gone before our windows shown there come
  /// back to our own screens.
  Duration windowRescueDelay = const Duration(seconds: 60);

  /// Back to idle: our cursor shows here again, nothing stays held.
  Future<void> _dropRole() async {
    if (role == KvmRole.controlling) await _giveBackHere(target);
    if (role == KvmRole.controlled) await _releaseHeld();
    role = KvmRole.idle;
    target = null;
    controller = null;
  }

  /// Shows our cursor again on the edge nearest to [peerId].
  Future<void> _giveBackHere(String? peerId) async {
    final r = peerId == null ? null : pairs[peerId]?.rect;
    final mine = unionOf(myScreens);
    if (r == null || mine == null) {
      await backend.stopRemote(0, 0);
      return;
    }
    // Nearest point of our desktop to the peer's centre.
    final cx = r[0] + r[2] / 2, cy = r[1] + r[3] / 2;
    final land = _onMyScreen((
      cx.clamp(mine[0], mine[0] + mine[2]).toDouble(),
      cy.clamp(mine[1], mine[1] + mine[3]).toDouble(),
    ));
    await backend.stopRemote(land.$1, land.$2);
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

  /// Hands the cursor (at our point [x], [y]) to [peerId].
  Future<void> _handTo(String peerId, double x, double y) async {
    final first = role != KvmRole.controlling;
    role = KvmRole.controlling;
    target = peerId;
    _mx = _my = 0;
    _notify();
    if (!first) _log('musen vidare till ${_name(peerId)}');
    final link = _linkOf(peerId);
    await link?.send({'t': 'enter', 'x': x, 'y': y});
    final clip = await getClipboard?.call();
    if (clip != null && clip != _lastClip) {
      _lastClip = clip;
      await link?.send({'t': 'clip', 'text': clip});
    }
  }

  // ------------------------------------------------- events from this machine

  bool _standInBusy = false;
  DateTime _lastEdgeLog = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _onLocalEvent(Map<String, dynamic> e) async {
    if (e['t'] == 'frame') {
      final id = e['id'] as String? ?? '';
      if (id.startsWith('w')) {
        final n = int.tryParse(id.substring(1));
        if (n != null) return _sendWindowFrame(n, e);
      }
      return _sendFrame(e);
    }
    if (e['t'] == 'wev') return _onProxyInput(e);
    if (e['t'] == 'captureStopped') {
      final id = e['id'] as String? ?? '';
      final n = id.startsWith('w') ? int.tryParse(id.substring(1)) : null;
      if (n != null) {
        // Try again in place first: closing and reopening it over there
        // is what makes it flicker. Gone for real: a later scan re-adds it.
        final w = shared[n];
        final last = _captureRestartAt[n];
        final again =
            last == null || DateTime.now().difference(last).inSeconds >= 5;
        _captureRestartAt[n] = DateTime.now();
        if (w != null && again && await _startWindowCapture(n) == null) {
          w.flow.reset();
          _logOnce('fönstret "${w.title}": fångsten startades om');
        } else {
          await _unshare(n, 'fångsten slutade');
        }
      } else if (_captures.remove(id)) {
        _log('skärmfångsten "$id" slutade av sig själv – startar om');
        await _updateCapture();
      }
      return;
    }
    final link = _linkOf(target);
    switch (e['t']) {
      case 'standin':
        // A window is being dragged against the edge towards another
        // computer: now the display it can go on to is needed.
        if (!standInsOnDemand || !virtualMode) return;
        final had = virtualScreens.isNotEmpty;
        _keepStandIns(const Duration(seconds: 15));
        if (had || _standInBusy) return;
        _standInBusy = true;
        try {
          await _applyVirtual();
        } finally {
          _standInBusy = false;
        }
        _log('ett fönster dras över: ${virtualScreens.length} skärm(ar) för det');
      case 'edge':
        final x = (e['x'] as num).toDouble(), y = (e['y'] as num).toDouble();
        if (e['src'] == 'inject') {
          // Cursor we are driving for another computer went back over to it
          // (or on to the next one – that computer decides).
          // The computer with the mouse decides: back to it, on to a third
          // one, or stay here (nothing there). We keep the cursor until it
          // answers 'released'.
          if (role == KvmRole.controlled) {
            final now = DateTime.now();
            final since = _enteredAt == null
                ? null
                : now.difference(_enteredAt!);
            if (since != null && since < kReturnGrace) return;
            final asked = _leaveAskedAt;
            if (asked != null && now.difference(asked) < kReturnGrace) return;
            _leaveAskedAt = now;
            final back = _linkOf(controller);
            // Whatever was copied here while being controlled goes along.
            final clip = await getClipboard?.call();
            if (clip != null && clip != _lastClip) {
              _lastClip = clip;
              await back?.send({'t': 'clip', 'text': clip});
            }
            await back?.send({'t': 'leave', 'x': x, 'y': y});
          }
          return;
        }
        // Local cursor left our screens (native already captures input).
        final to = _peerAt(x, y);
        // Being controlled, every injected move at the edge lands here:
        // log at most once a second so the log keeps what matters.
        final now = DateTime.now();
        if (role != KvmRole.controlled ||
            now.difference(_lastEdgeLog).inMilliseconds > 1000) {
          _lastEdgeLog = now;
          _log(
            'pekaren lämnar skärmen vid ${x.round()},${y.round()} → '
            '${to == null ? 'ingen' : _name(to)} (roll=${role.name})',
          );
        }
        // Being controlled, but our own mouse crossed (someone at this
        // computer, not the one driving it): ours wins. The driver gets its
        // cursor back, and ours goes over as usual. (Otherwise our mouse
        // stays stuck here as long as the other side thinks it drives us.)
        if (role == KvmRole.controlled && e['src'] == 'local' && to != null) {
          final ctl = controller;
          await _releaseHeld();
          role = KvmRole.idle;
          controller = null;
          _log('egna musen tar över från ${_name(ctl)}');
          await _linkOf(ctl)?.send({'t': 'leave', 'x': x, 'y': y});
          await _handTo(to, x, y);
          return;
        }
        if (to == null || role == KvmRole.controlled) {
          await backend.stopRemote(x, y);
          return;
        }
        await _handTo(to, x, y);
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
          target = null;
          await link?.send({'t': 'abort'});
          _notify();
        }
      case 'screens':
        await _refreshScreens();
        await _broadcast({
          't': 'screens',
          'screens': myScreens,
          'scale': myScale,
        });
        // Our desktop changed: the mirrored layouts depend on it.
        for (final id in _connectedComputers) {
          await _sendLayout(id);
        }
        _notify();
    }
  }

  // ------------------------------------------------- messages from peers

  static const _windowTypes = {
    'win',
    'wframe',
    'wclose',
    'wack',
    'wptr',
    'wbtn',
    'wwheel',
    'wkey',
    'wmove',
    'wdo',
    'wact', //
    'wkey?',
  };
  static const _viewTypes = {
    'view',
    'frame',
    'vack',
    'extend?',
    'viewerr',
    'vptr',
    'vrel',
    'vbtn',
    'vwheel',
    'vkey', //
    'vkey?',
    'vtype',
  };

  Future<void> _onRemote(String from, Map<String, dynamic> m) async {
    if (m['t'] == 'msg') {
      // The sender is who the encrypted link says, not what the message
      // claims. A receipt tells the sender it really arrived.
      onMessage?.call({...m, 'from': from, 'secure': true});
      await _linkOf(from)?.send({'t': 'msgok', 'id': m['id']});
      return;
    }
    if (m['t'] == 'msgok') {
      _msgAcks.remove(m['id'])?.complete(true);
      return;
    }
    // A paired device asks us to fetch and install the latest version.
    if (m['t'] == 'update?') return onUpdateRequest?.call();
    if (_viewTypes.contains(m['t'])) return _onViewMessage(from, m);
    if (_windowTypes.contains(m['t'])) return _onWindowMessage(from, m);
    final pair = pairs[from];
    final p = peer(from);
    final fromLink = p.link;
    switch (m['t']) {
      case 'enter':
        final at = _fromPeer(
          from,
          (m['x'] as num).toDouble(),
          (m['y'] as num).toDouble(),
        );
        _log('${pair?.name} för över musen hit → $at');
        if (pair == null) return;
        if (at == null) await fromLink?.send({'t': 'layout?'});
        // No layout yet: land in the middle rather than refuse (the sender
        // has already hidden its cursor).
        final mid = unionOf(myScreens);
        final land = _onMyScreen(
          at ??
              (mid == null
                  ? (0.0, 0.0)
                  : (mid[0] + mid[2] / 2, mid[1] + mid[3] / 2)),
        );
        if (role == KvmRole.controlling) {
          // Both pushed at once: incoming side wins.
          await _linkOf(target)?.send({'t': 'abort'});
          await _giveBackHere(target);
          target = null;
        } else if (role == KvmRole.controlled && controller != from) {
          // Someone else was driving us: give them their cursor back.
          await _releaseHeld();
          await _linkOf(controller)
              ?.send({'t': 'leave', 'x': land.$1, 'y': land.$2});
        }
        role = KvmRole.controlled;
        controller = from;
        _enteredAt = DateTime.now();
        final clip = _pendingClip.remove(from);
        if (clip != null &&
            DateTime.now().difference(clip.$2) < const Duration(seconds: 5)) {
          _lastClip = clip.$1;
          await setClipboard?.call(clip.$1);
        }
        _leaveAskedAt = null;
        await backend.warpTo(land.$1, land.$2);
        _notify();
      case 'move':
        if (role == KvmRole.controlled && controller == from) {
          await backend.move(
            (m['dx'] as num).toDouble(),
            (m['dy'] as num).toDouble(),
          );
        }
      case 'btn':
        if (role == KvmRole.controlled && controller == from) {
          final b = m['b'] as int, d = m['d'] as bool;
          d ? _heldButtons.add(b) : _heldButtons.remove(b);
          await backend.button(b, d);
        }
      case 'wheel':
        if (role == KvmRole.controlled && controller == from) {
          await backend.wheel(
            (m['dx'] as num).toDouble(),
            (m['dy'] as num).toDouble(),
          );
        }
      case 'key':
        if (role == KvmRole.controlled && controller == from && pair != null) {
          final hid = remapModifiers(
            m['hid'] as int,
            fromOs: pair.os,
            toOs: myOs,
          );
          final code = fromHid(myOs, hid);
          if (code == null) return;
          final d = m['d'] as bool;
          d ? _heldKeys.add(code) : _heldKeys.remove(code);
          await backend.key(code, d);
        }
      case 'leave':
        if (role == KvmRole.controlling && target == from) {
          final at = _fromPeer(
            from,
            (m['x'] as num).toDouble(),
            (m['y'] as num).toDouble(),
          );
          // Left that computer towards a third one? Then it goes on there.
          final next = at == null ? null : _peerAt(at.$1, at.$2, except: from);
          if (at != null && next != null) {
            await fromLink?.send({'t': 'released'});
            await _handTo(next, at.$1, at.$2);
            return;
          }
          // Back here – unless nothing is there (an outer edge): then the
          // cursor simply stays where it is.
          if (at != null && !_nearMyScreens(at.$1, at.$2)) return;
          await fromLink?.send({'t': 'released'});
          role = KvmRole.idle;
          target = null;
          _log('musen tillbaka från ${pair?.name}');
          if (at == null) {
            await _giveBackHere(from);
          } else {
            final land = _onMyScreen(at);
            await backend.stopRemote(land.$1, land.$2);
          }
          _notify();
        }
      case 'released':
        if (role == KvmRole.controlled && controller == from) {
          role = KvmRole.idle;
          controller = null;
          await _releaseHeld();
          _log('musen tillbaka till ${pair?.name}');
          _notify();
        }
      case 'abort':
        if (role == KvmRole.controlled && controller == from) {
          role = KvmRole.idle;
          controller = null;
          await _releaseHeld();
          _notify();
        } else if (role == KvmRole.controlling && target == from) {
          role = KvmRole.idle;
          target = null;
          await _giveBackHere(from);
          _notify();
        }
      case 'ready':
        p.ready = m['ok'] == true;
        p.binary = m['bin'] == true;
        p.receipts = m['msgok'] == true;
        p.vlane = m['vlane'] == true;
        p.touchpad = m['rel'] == true;
        p.winButtons = m['wbtns'] == true;
        if (p.vlane) unawaited(_dialPictures(from));
        p.video = [
          for (final c in m['vid'] as List? ?? const [])
            if (c is String) c,
        ];
        _log('${pair?.name} kan ta emot musen: ${p.ready}');
        if (!p.ready && role == KvmRole.controlling && target == from) {
          role = KvmRole.idle;
          target = null;
          await _giveBackHere(from);
        }
        await _arm();
        _notify();
      case 'approve?':
        final ask = confirmWithOwner;
        final id = m['id'];
        // Not awaited here: the owner may take a while, and everything else
        // from that computer must keep coming meanwhile.
        unawaited(() async {
          var ok = false;
          if (ask != null && id is String) {
            _log('${pair?.name ?? from} ber om godkännande: ${m['title']}');
            ok = await ask(from, '${m['title'] ?? ''}', '${m['detail'] ?? ''}');
          }
          await p.link?.send({'t': 'approve', 'id': id, 'ok': ok});
        }());
      case 'lockScreen':
        // Any paired device that is linked may lock (it can't open).
        if (pair == null) return;
        _log('${pair.name} låser skärmen');
        await backend.lockScreen();
      case 'unlockKey':
        final store = storeUnlockKey;
        final id = m['id'];
        unawaited(() async {
          var ok = false;
          if (store != null && pair != null) {
            ok = await store(
              from,
              '${m['name'] ?? pair.name}',
              '${m['k']}',
              '${m['rk']}',
            );
            _log(
              '${pair.name}: nyckel för att låsa upp ${ok ? 'sparad' : 'inte sparad'}',
            );
          }
          await p.link?.send({'t': 'approve', 'id': id, 'ok': ok});
        }());
      case 'approve':
        final c = _approvals[m['id']];
        if (c != null && !c.isCompleted) c.complete(m['ok'] == true);
      case 'drives':
        final o = m['offer'];
        p.drives = o is Map<String, dynamic> ? DriveOffer.fromJson(o) : null;
        _notify();
      case 'clip':
        final t = m['text'] as String;
        // Only as part of the mouse going over (from the computer driving
        // us or the one we drive, or right before it hands us the mouse):
        // a paired computer can't replace what's on our clipboard whenever
        // it likes.
        if (from == controller || from == target) {
          _lastClip = t;
          await setClipboard?.call(t);
        } else {
          _pendingClip[from] = (t, DateTime.now());
        }
      case 'screens':
        final oldUnion = unionOf(p.screens);
        final got = [
          for (final s in m['screens'] as List)
            [for (final v in s as List) (v as num).toDouble()],
        ];
        // None at all (a Mac with its lid closed and no monitor of its own):
        // keep where it was rather than lose its place in the layout.
        if (got.isEmpty && p.screens.isNotEmpty) return;
        p.screens = got;
        if (got.isEmpty) return;
        p.scale = (m['scale'] as num?)?.toDouble() ?? 1;
        if (pair != null && pair.placed && pair.rect != null) {
          // Keep its screens where they were but always at true size (1:1
          // in points): its desktop can grow or shrink (a monitor or virtual
          // display added), and keeping the old width would stretch it. If
          // it grew to the left or up, its old screens stay put.
          final theirs = unionOf(p.screens)!;
          final r = pair.rect!;
          final k = myScale / p.scale;
          final w = theirs[2] * k, h = theirs[3] * k;
          final dx = oldUnion == null ? 0.0 : (theirs[0] - oldUnion[0]) * k;
          final dy = oldUnion == null ? 0.0 : (theirs[1] - oldUnion[1]) * k;
          if ((w - r[2]).abs() > 1 ||
              (h - r[3]).abs() > 1 ||
              dx.abs() > 1 ||
              dy.abs() > 1) {
            pair.rect = [r[0] + dx, r[1] + dy, w, h];
            // Now on top of our screens, or touching nothing at all: place
            // it anew, or the cursor and stand-ins end up elsewhere.
            if (_overlapsReal(_mappedPeer(from, pair.rect!)) ||
                !_touchesAny(from, pair.rect)) {
              _log(
                '${pair.name} ändrade storlek (${_fmt(r)} → '
                '${_fmt(pair.rect!)}, skala ${p.scale}): placeras om',
              );
              pair
                ..rect = null
                ..placed = false;
            }
          }
        }
        await _ensureDefaultRect(from);
        await _applyVirtual();
        if (!p.layoutSentOnConnect) {
          p.layoutSentOnConnect = true;
          await _sendLayout(from);
        }
        // A computer joined or changed: the decider shares the whole
        // arrangement so all agree.
        if (_decidesDefaults) await _broadcastArrangement();
        _notify();
      case 'layout':
        final mine = unionOf(myScreens);
        if (pair == null || mine == null) return;
        final rect = mirrorRect(
          [for (final v in m['rect'] as List) (v as num).toDouble()],
          [for (final v in m['from'] as List) (v as num).toDouble()],
          [for (final v in m['to'] as List) (v as num).toDouble()],
          scale: p.scale > 0 && myScale > 0 ? p.scale / myScale : null,
        );
        final theirTime = m['time'] as int? ?? 0;
        // Only refused if it lands on our own screens: it may touch
        // another computer rather than us (a row), and our own placements
        // of third computers may be older than the sender's.
        bool valid(List<double>? r) =>
            r != null && !_overlapsReal(_mappedPeer(from, r));
        final mineValid = valid(pair.rect);
        final theirsValid = valid(rect);
        final theirOrigin = m['origin'] as String? ?? from;
        final takeTheirs =
            theirsValid &&
            (!mineValid ||
                theirTime > pair.layoutTime ||
                (theirTime == pair.layoutTime &&
                    theirOrigin.compareTo(pair.origin ?? myId) < 0));
        // Same place as we already have: nothing to do or say.
        if (!takeTheirs && _sameRect(rect, pair.rect)) return;
        if (!takeTheirs) {
          _log(
            'behåller egen placering (${pair.name}s är '
            '${theirsValid ? 'äldre' : 'ogiltig'})',
          );
          // Make sure the peer ends up with our newer layout. (Only when
          // ours is newer: two computers that each find the other's layout
          // invalid would otherwise bounce them back and forth forever.)
          if (mineValid && theirTime < pair.layoutTime) {
            await _sendLayout(from);
          }
          return;
        }
        pair
          ..rect = rect
          ..placed = m['placed'] as bool? ?? true
          ..origin = theirOrigin
          ..layoutTime = theirTime;
        persist();
        _log('placering från ${pair.name}: ${_fmt(rect)}');
        await _applyVirtual(); // size may have changed
        await _placeVirtualFromLayout();
        await _arm();
        _notify();
      case 'layout?':
        await _sendLayout(from);
      case 'arrangement':
        await _onArrangement(from, m);
      case 'diag?':
        await fromLink?.send({
          't': 'diag',
          'd': await diagnostics(includePeer: false),
        });
      case 'diag':
        p.diagnostics = (m['d'] as Map?)?.cast<String, dynamic>();
    }
  }
}
