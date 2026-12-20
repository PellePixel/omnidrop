import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'app_state.dart';
import 'core/kvm.dart';
import 'touchpad.dart';

/// Shows another computer's screen and lets you control it: mouse, wheel,
/// keyboard, or touch on phones. On computers it can shrink to an
/// always-on-top picture-in-picture window or go full screen.
///
/// With [extend], that computer instead gets an extra display the size of
/// this device's screen, and this device shows it full screen: it becomes
/// an extended screen you drag windows to.
class ScreenViewPage extends StatefulWidget {
  const ScreenViewPage({
    super.key,
    required this.app,
    required this.peerId,
    this.extend = false,
  });
  final AppState app;
  final String peerId;
  final bool extend;

  /// A view of [peerId]'s screen is open right now.
  static bool isOpen(String peerId) => _ScreenViewPageState.isOpenFor(peerId);

  @override
  State<ScreenViewPage> createState() => _ScreenViewPageState();
}

/// Window tricks for the viewer (macOS: MainFlutterWindow.swift,
/// Windows: flutter_window.cpp).
class ViewerWindow {
  static const _ch = MethodChannel('omnidrop/window');
  static bool get supported => Platform.isMacOS || Platform.isWindows;

  static Future<void> pip(bool on) async {
    if (!supported) return;
    try {
      await _ch.invokeMethod('pip', {'on': on});
    } on Object {
      // not available
    }
  }

  static Future<void> fullscreen(bool on) async {
    if (!supported) return;
    try {
      await _ch.invokeMethod('fullscreen', {'on': on});
    } on Object {
      // not available
    }
  }
}

class _ScreenViewPageState extends State<ScreenViewPage> {
  KvmService get kvm => widget.app.kvm!;
  PeerState get peer => kvm.peer(widget.peerId);
  String get name => kvm.pairs[widget.peerId]?.name ?? 'Datorn';

  final _subs = <StreamSubscription<Object?>>[];
  final _focus = FocusNode();
  bool _pip = false;
  bool _full = false;
  bool _control = true;
  bool _hover = false;
  final _down = <int>{};
  final _keys = <int>{}; // held keys, released when the view closes
  DateTime _lastMove = DateTime.fromMillisecondsSinceEpoch(0);
  int _frames = 0;
  int _fps = 0;
  Timer? _fpsTimer;

  static bool get _phone => Platform.isAndroid || Platform.isIOS;

  /// Open viewers per computer: watching only stops when the last closes.
  static final _open = <String, int>{};
  static bool isOpenFor(String peerId) => (_open[peerId] ?? 0) > 0;

  /// We switched the computer on to watch it: switch it off again after.
  bool _enabledByUs = false;
  String? _startError;

  // Zoom on phones (a desktop is hard to read and hit at phone size).
  double _zoom = 1;
  Offset _pan = Offset.zero;

  /// Phones: the screen works like a laptop's touchpad (else the pointer
  /// jumps to the finger). Remembered while the app runs.
  static bool _padOn = true;
  static bool _padHintSeen = false;
  bool get _usePad => _phone && widget.extend && _padOn && peer.touchpad;
  late final _pad = Touchpad(
    move: _padMove,
    button: (b, down) {
      _flushPad();
      if (!_control) return;
      down ? _down.add(b) : _down.remove(b);
      unawaited(kvm.viewButton(widget.peerId, b, down));
    },
    wheel: (dx, dy) {
      if (_control) {
        unawaited(kvm.viewWheel(widget.peerId, dx * _padK, dy * _padK));
      }
    },
  );
  double _padK = 1; // that computer's units per point here
  Offset _padRest = Offset.zero;
  Timer? _padTimer;
  bool _padHome = true; // first movement: fetch the pointer to this screen

  // Movements are sent at most ~120 times a second, none is lost.
  void _padMove(double dx, double dy) {
    _padRest += Offset(dx, dy) * _padK;
    _padTimer ??= Timer(const Duration(milliseconds: 8), _flushPad);
  }

  void _flushPad() {
    _padTimer?.cancel();
    _padTimer = null;
    final d = _padRest;
    if (!_control || (d == Offset.zero && !_padHome)) return;
    _padRest = Offset.zero;
    unawaited(kvm.viewMove(widget.peerId, d.dx, d.dy, home: _padHome));
    _padHome = false;
  }

  bool _padHint = false;

  // Two-finger scrolling on touch screens.
  final _touches = <int, Offset>{};
  bool _scrolling = false;

  @override
  void initState() {
    super.initState();
    _open[widget.peerId] = (_open[widget.peerId] ?? 0) + 1;
    // Watching needs a live link: switch the computer on if it was off.
    if (!kvm.enabled.contains(widget.peerId)) {
      if (kvm.enabled.length >= kMaxPeers) {
        _startError =
            'Max antal enheter är påslagna. Stäng av en under musikonen '
            'först.';
      } else {
        kvm.setEnabled(widget.peerId, true);
        _enabledByUs = true;
      }
    }
    // Leaving the view (another app, ⌘/Alt+Tab): nothing may stay held
    // down on the other computer.
    _focus.addListener(() {
      if (!_focus.hasFocus) _releaseAll();
    });
    if (widget.extend) {
      unawaited(_startExtend());
    } else {
      unawaited(kvm.watch(widget.peerId, true));
    }
    _subs
      ..add(
        kvm.frames.where((e) => e.$1 == widget.peerId).listen((e) {
          // In order: a part is painted onto the picture before it.
          // One failure must never stop all later pictures.
          _paintChain = _paintChain
              .then((_) => _paint(e.$2))
              .catchError((Object _) => _askWhole());
        }),
      )
      ..add(
        kvm.changes.listen((_) {
          if (!mounted) return;
          // The computer stopped using us as its screen: close the view.
          if (widget.extend && peer.viewEnded) {
            peer.viewEnded = false;
            Navigator.of(context).maybePop();
            return;
          }
          setState(() {});
        }),
      );
    _fpsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _fps = _frames;
      _frames = 0;
      // A whole picture comes at least every ~10 s, even from a still
      // screen: none for long means something got lost on the way.
      final now = DateTime.now();
      if (!peer.connected) {
        _lastFrameAt = now;
      } else if (now.difference(_lastFrameAt).inSeconds > 25) {
        _lastFrameAt = now;
        _askWhole();
      }
    });
  }

  void _releaseAll() {
    for (final b in _down) {
      unawaited(kvm.viewButton(widget.peerId, b, false));
    }
    for (final k in _keys) {
      unawaited(kvm.viewKey(widget.peerId, k, false));
    }
    _down.clear();
    _keys.clear();
  }

  static Future<void> _keepScreenOn(bool on) async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      await MethodChannel(Platform.isIOS ? 'omnidrop/screen' : 'omnidrop/net')
          .invokeMethod<void>('keepScreenOn', {'on': on});
    } on Object {
      // older app shell
    }
  }

  /// Fills this device's screen first (landscape on phones), then asks for
  /// a display of exactly that size.
  Future<void> _startExtend() async {
    if (_phone) {
      if (!_padHintSeen) {
        _padHintSeen = _padHint = true;
        Timer(const Duration(seconds: 9), () {
          if (mounted) setState(() => _padHint = false);
        });
      }
      unawaited(_keepScreenOn(true));
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      // Wait until it has actually turned (up to 3 s), not a fixed time.
      for (var i = 0; i < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (!mounted) return;
        final s = View.of(context).physicalSize;
        if (s.width > s.height && i >= 3) break;
      }
    } else {
      await ViewerWindow.fullscreen(true);
      _full = true;
    }
    if (!mounted) return;
    final view = View.of(context);
    var size = view.physicalSize;
    if (!_phone) {
      // The whole display this window is on, not just the window.
      size = view.display.size;
    } else if (size.height > size.width) {
      size = Size(size.height, size.width); // still turning
    }
    await kvm.watch(
      widget.peerId,
      true,
      extend: {
        'w': size.width.round(),
        'h': size.height.round(),
        'dpr': view.devicePixelRatio,
      },
    );
  }

  DateTime _askedWhole = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastFrameAt = DateTime.now();

  void _askWhole() {
    final now = DateTime.now();
    if (now.difference(_askedWhole).inMilliseconds < 500) return;
    _askedWhole = now;
    unawaited(kvm.askWholePicture(widget.peerId));
  }

  // The picture shown: whole pictures replace it, changed parts are
  // painted onto it.
  ui.Image? _image;
  ui.Image? _retired;
  List<double>? _rect;
  Future<void> _paintChain = Future.value();

  Future<void> _paint(ScreenFrame f) async {
    final ui.Image img;
    try {
      final codec = await ui.instantiateImageCodec(f.jpeg);
      img = (await codec.getNextFrame()).image;
      codec.dispose();
    } on Object {
      _askWhole(); // couldn't decode it: start over from a whole picture
      return;
    }
    if (!mounted) {
      img.dispose();
      return;
    }
    ui.Image next;
    final base = _image, size = f.size, at = f.patch;
    if (f.whole) {
      next = img;
    } else if (base == null ||
        size == null ||
        at == null ||
        base.width != size[0] ||
        base.height != size[1]) {
      img.dispose(); // doesn't fit what we have: ask for a whole picture
      _askWhole();
      return;
    } else {
      final rec = ui.PictureRecorder();
      Canvas(rec)
        ..drawImage(base, Offset.zero, Paint())
        ..drawImage(img, Offset(at[0].toDouble(), at[1].toDouble()), Paint());
      final pic = rec.endRecording();
      next = pic.toImageSync(size[0], size[1]);
      pic.dispose();
      img.dispose();
    }
    // The old picture may still be on screen this frame: free it later.
    _retired?.dispose();
    _retired = _image;
    _image = next;
    _rect = f.rect;
    _frames++;
    _lastFrameAt = DateTime.now();
    setState(() {});
  }

  @override
  void dispose() {
    _image?.dispose();
    _retired?.dispose();
    if (widget.extend && _phone) {
      unawaited(_keepScreenOn(false));
      unawaited(
        SystemChrome.setPreferredOrientations(DeviceOrientation.values),
      );
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _fpsTimer?.cancel();
    _pad.cancel();
    _padTimer?.cancel();
    _releaseAll();
    final left = (_open[widget.peerId] ?? 1) - 1;
    if (left <= 0) {
      _open.remove(widget.peerId);
      unawaited(kvm.watch(widget.peerId, false));
      if (_enabledByUs) kvm.setEnabled(widget.peerId, false);
    } else {
      _open[widget.peerId] = left;
    }
    if (_pip) unawaited(ViewerWindow.pip(false));
    if (_full) unawaited(ViewerWindow.fullscreen(false));
    _focus.dispose();
    super.dispose();
  }

  Future<void> _setPip(bool on) async {
    if (on && _full) await _setFull(false);
    await ViewerWindow.pip(on);
    if (mounted) setState(() => _pip = on);
  }

  Future<void> _setFull(bool on) async {
    if (on && _pip) await _setPip(false);
    await ViewerWindow.fullscreen(on);
    if (mounted) setState(() => _full = on);
  }

  // ------------------------------------------------------------- input

  /// Local position in the picture → point on the other computer's desktop.
  (double, double)? _remote(
    Offset local,
    Rect shown,
    List<double> rect, {
    bool clamp = false,
  }) {
    if (!clamp && !shown.contains(local)) return null;
    // While dragging past the edge of the picture: stay on its edge.
    final fx = ((local.dx - shown.left) / shown.width).clamp(0.0, 1.0);
    final fy = ((local.dy - shown.top) / shown.height).clamp(0.0, 1.0);
    return (rect[0] + fx * rect[2], rect[1] + fy * rect[3]);
  }

  void _pointer(
    Offset local,
    Rect shown,
    List<double> rect, {
    bool force = false,
  }) {
    final at = _remote(local, shown, rect, clamp: _down.isNotEmpty);
    if (at == null || !_control) return;
    // Pointer moves are sent at most ~120 times a second.
    final now = DateTime.now();
    if (!force && now.difference(_lastMove).inMilliseconds < 8) return;
    _lastMove = now;
    unawaited(kvm.viewPointer(widget.peerId, at.$1, at.$2));
  }

  static int _button(int buttons) {
    if (buttons & kSecondaryMouseButton != 0) return 1;
    if (buttons & kMiddleMouseButton != 0) return 2;
    if (buttons & kBackMouseButton != 0) return 3;
    if (buttons & kForwardMouseButton != 0) return 4;
    return 0;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (!_control) return KeyEventResult.ignored;
    final usage = e.physicalKey.usbHidUsage;
    if (usage >> 16 != 0x07)
      return KeyEventResult.ignored; // not a keyboard key
    final hid = usage & 0xFFFF;
    if (e is KeyDownEvent || e is KeyRepeatEvent) {
      _keys.add(hid);
      unawaited(kvm.viewKey(widget.peerId, hid, true));
    } else if (e is KeyUpEvent) {
      _keys.remove(hid);
      unawaited(kvm.viewKey(widget.peerId, hid, false));
    }
    return KeyEventResult.handled;
  }

  // ------------------------------------------------------------- UI

  Widget _picture(ui.Image image, List<double> rect) {
    return LayoutBuilder(
      builder: (context, c) {
        // Fit the picture (aspect of the shared desktop area) into the view.
        final aspect = rect[2] / rect[3];
        var w = c.maxWidth, h = w / aspect;
        if (h > c.maxHeight) {
          h = c.maxHeight;
          w = h * aspect;
        }
        var shown = Rect.fromLTWH(
          (c.maxWidth - w) / 2,
          (c.maxHeight - h) / 2,
          w,
          h,
        );
        // Zoomed in (phones): a bigger picture, moved by _pan but never
        // past its edges.
        if (_zoom > 1) {
          final zw = w * _zoom, zh = h * _zoom;
          double place(double size, double view, double pan) {
            if (size <= view) return (view - size) / 2;
            return ((view - size) / 2 + pan).clamp(view - size, 0.0);
          }

          final left = place(zw, c.maxWidth, _pan.dx);
          final top = place(zh, c.maxHeight, _pan.dy);
          // Keep _pan within what can be shown, so moving back is direct.
          _pan = Offset(
            left - (c.maxWidth - zw) / 2,
            top - (c.maxHeight - zh) / 2,
          );
          shown = Rect.fromLTWH(left, top, zw, zh);
        }
        _padK = rect[2] / shown.width;
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerHover: (e) => _pointer(e.localPosition, shown, rect),
          onPointerMove: (e) {
            if (_usePad && e.kind == PointerDeviceKind.touch) {
              _pad.moveTo(e.pointer, e.localPosition);
              return;
            }
            if (e.kind == PointerDeviceKind.touch &&
                _touches.containsKey(e.pointer)) {
              _touches[e.pointer] = e.localPosition;
              if (_scrolling) {
                // Zoomed in: two fingers move the view instead.
                if (_zoom > 1) {
                  if (e.pointer == _touches.keys.first) {
                    setState(() => _pan += e.delta);
                  }
                  return;
                }
                // Two fingers: scroll, in the other computer's units.
                if (_control && e.pointer == _touches.keys.first) {
                  final k = rect[2] / shown.width;
                  unawaited(
                    kvm.viewWheel(
                      widget.peerId,
                      e.delta.dx * k,
                      e.delta.dy * k,
                    ),
                  );
                }
                return;
              }
            }
            _pointer(e.localPosition, shown, rect);
          },
          onPointerCancel: (e) {
            // A system gesture or call took the touch: let go everywhere.
            _pad.cancel();
            _touches.remove(e.pointer);
            if (_touches.isEmpty) _scrolling = false;
            for (final b in _down.toList()) {
              unawaited(kvm.viewButton(widget.peerId, b, false));
            }
            _down.clear();
          },
          // Trackpads scroll with pan gestures, not wheel events.
          onPointerPanZoomUpdate: (e) {
            if (!_control) return;
            unawaited(
              kvm.viewWheel(widget.peerId, e.panDelta.dx, e.panDelta.dy),
            );
          },
          onPointerDown: (e) {
            _focus.requestFocus();
            if (_usePad && e.kind == PointerDeviceKind.touch) {
              _pad.down(e.pointer, e.localPosition);
              return;
            }
            if (e.kind == PointerDeviceKind.touch) {
              _touches[e.pointer] = e.localPosition;
              if (_touches.length >= 2) {
                // Second finger: it's a scroll, not a drag.
                _scrolling = true;
                for (final b in _down) {
                  unawaited(kvm.viewButton(widget.peerId, b, false));
                }
                _down.clear();
                return;
              }
            }
            if (!_control || _remote(e.localPosition, shown, rect) == null) {
              return;
            }
            _pointer(e.localPosition, shown, rect, force: true);
            final b = e.kind == PointerDeviceKind.touch
                ? 0
                : _button(e.buttons);
            _down.add(b);
            unawaited(kvm.viewButton(widget.peerId, b, true));
          },
          onPointerUp: (e) {
            if (_pad.touched) {
              _pad.up(e.pointer);
              return;
            }
            _touches.remove(e.pointer);
            if (_touches.isEmpty) _scrolling = false;
            // Exactly where it was let go (moves are thinned out).
            if (_down.isNotEmpty) {
              _pointer(e.localPosition, shown, rect, force: true);
            }
            for (final b in _down.toList()) {
              unawaited(kvm.viewButton(widget.peerId, b, false));
            }
            _down.clear();
          },
          onPointerSignal: (e) {
            if (e is PointerScrollEvent && _control) {
              _pointer(e.localPosition, shown, rect, force: true);
              unawaited(
                kvm.viewWheel(
                  widget.peerId,
                  -e.scrollDelta.dx,
                  -e.scrollDelta.dy,
                ),
              );
            }
          },
          child: Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              Positioned.fromRect(
                rect: shown,
                child: RawImage(
                  image: image,
                  fit: BoxFit.fill,
                  filterQuality: FilterQuality.medium,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _waiting(ColorScheme cs) {
    final err = _startError ?? peer.viewError;
    final connected = peer.connected;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (err == null) const CircularProgressIndicator(),
            if (err != null)
              Icon(Icons.desktop_access_disabled, size: 48, color: cs.error),
            const SizedBox(height: 16),
            Text(
              err ??
                  (!connected
                      ? 'Ansluter till $name…'
                      : widget.extend
                      ? 'Skapar en extra skärm på $name…'
                      : 'Väntar på bild från $name…'),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70),
            ),
            if (err != null) ...[
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => widget.extend
                    ? _startExtend()
                    : kvm.watch(widget.peerId, true),
                child: const Text('Försök igen'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _toolbar() {
    final desktop = ViewerWindow.supported && !widget.extend;
    return Material(
      color: Colors.black54,
      borderRadius: BorderRadius.circular(8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_phone && !widget.extend)
            IconButton(
              tooltip: _zoom > 1
                  ? 'Zoom ${_zoom.round()}× (två fingrar flyttar)'
                  : 'Zooma in',
              color: Colors.white,
              icon: Icon(_zoom >= 3 ? Icons.zoom_out_map : Icons.zoom_in),
              onPressed: () => setState(() {
                _zoom = _zoom >= 3 ? 1 : _zoom + 1;
                _pan = Offset.zero;
              }),
            ),
          IconButton(
            tooltip: _control
                ? 'Styr (klicka för att bara titta)'
                : 'Bara titta',
            color: Colors.white,
            icon: Icon(_control ? Icons.mouse : Icons.visibility),
            onPressed: () => setState(() => _control = !_control),
          ),
          if (desktop)
            IconButton(
              tooltip: _pip ? 'Större fönster' : 'Bild-i-bild (alltid överst)',
              color: Colors.white,
              icon: Icon(
                _pip ? Icons.open_in_full : Icons.picture_in_picture_alt,
              ),
              onPressed: () => _setPip(!_pip),
            ),
          if (desktop)
            IconButton(
              tooltip: _full ? 'Avsluta helskärm' : 'Helskärm',
              color: Colors.white,
              icon: Icon(_full ? Icons.fullscreen_exit : Icons.fullscreen),
              onPressed: () => _setFull(!_full),
            ),
          IconButton(
            tooltip: 'Stäng',
            color: Colors.white,
            icon: const Icon(Icons.close),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final img = _image, rect = _rect;
    final bare = _pip || _full || widget.extend;
    final body = Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: MouseRegion(
        onHover: (e) {
          final near = e.localPosition.dy < 60;
          if (near != _hover) setState(() => _hover = near);
        },
        onExit: (_) => setState(() => _hover = false),
        child: Stack(
          children: [
            Positioned.fill(
              child: img == null || rect == null
                  ? _waiting(cs)
                  : _picture(img, rect),
            ),
            // Controls: in the app bar normally; in PiP/full screen only
            // while the mouse is near the top, so they cover nothing.
            if (bare && _hover && !(widget.extend && _phone))
              Positioned(top: 8, right: 8, child: _toolbar()),
            if (img != null && !peer.connected)
              Positioned(
                left: 0,
                right: 0,
                top: 0,
                child: Container(
                  color: Colors.black87,
                  padding: const EdgeInsets.all(8),
                  child: Text(
                    'Anslutningen till $name bröts – ansluter igen…',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              ),
            // Touch screens have no hover: a close button instead, bottom
            // right (top left is where a Mac's menu is), clear of rounded
            // corners and the home bar.
            if (widget.extend && _phone)
              Positioned(
                bottom: 0,
                right: 0,
                child: SafeArea(
                  child: Container(
                    margin: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(24),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (peer.touchpad)
                          IconButton(
                            tooltip: _padOn
                                ? 'Styrplatta (tryck för direkt pekning)'
                                : 'Direkt pekning (tryck för styrplatta)',
                            color: Colors.white,
                            icon: Icon(
                              _padOn ? Icons.mouse_outlined : Icons.touch_app,
                            ),
                            onPressed: () => setState(() {
                              _pad.cancel();
                              _padOn = !_padOn;
                            }),
                          ),
                        IconButton(
                          tooltip: 'Sluta vara skärm',
                          color: Colors.white,
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.of(context).maybePop(),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            if (_padHint && _usePad && img != null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 24,
                child: IgnorePointer(
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Text(
                        'Skärmen är en styrplatta: dra med ett finger, tryck '
                        'för att klicka.\nTvå fingrar rullar eller '
                        'högerklickar. Tryck två gånger och håll för att dra.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ),
            if (!bare && img != null)
              Positioned(
                left: 12,
                bottom: 8,
                child: Text(
                  '$_fps bilder/s',
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
              ),
          ],
        ),
      ),
    );
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: bare
          ? null
          : AppBar(
              title: Text(widget.extend ? 'Skärm till $name' : '$name – skärm'),
              backgroundColor: Colors.black,
              foregroundColor: Colors.white,
              actions: [_toolbar(), const SizedBox(width: 8)],
            ),
      // An extra screen uses all of the phone's screen (it was made that
      // size); a normal view stays clear of notches.
      body: widget.extend ? body : SafeArea(child: body),
    );
  }
}
