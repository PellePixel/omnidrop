import 'dart:async';
import 'dart:math';
import 'dart:ui' show Offset;

/// What the fingers on a phone's screen mean when it works like a laptop's
/// touchpad: one finger moves the pointer from where it is, a tap clicks,
/// a tap followed by a touch that stays drags, two fingers scroll and a tap
/// with two fingers is a right click (three: the middle button).
class Touchpad {
  Touchpad({
    required this.move,
    required this.button,
    required this.wheel,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  /// Pointer movement, in points of this phone's screen.
  final void Function(double dx, double dy) move;
  final void Function(int button, bool down) button;
  final void Function(double dx, double dy) wheel;
  final DateTime Function() _now;

  static const _tapTime = Duration(milliseconds: 220);
  static const _againTime = Duration(milliseconds: 280);
  static const _tapSlop = 10.0;

  final _fingers = <int, Offset>{};
  final _from = <int, Offset>{};
  int _most = 0; // fingers down at once in this touch
  bool _moved = false;
  bool _dragging = false;
  DateTime _downAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _tappedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Offset _tappedWhere = Offset.zero;
  DateTime _movedAt = DateTime.fromMillisecondsSinceEpoch(0);
  double _speed = 0; // points per ms, smoothed
  Offset _fling = Offset.zero; // scroll speed, points per 16 ms
  DateTime _scrolledAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _coast;

  bool get touched => _fingers.isNotEmpty;

  void down(int id, Offset at) {
    _stopCoasting();
    final now = _now();
    if (_fingers.isEmpty) {
      _most = 0;
      _moved = false;
      _downAt = now;
      _speed = 0;
      _movedAt = now;
      _fling = Offset.zero;
      // Right after a tap, about there: hold to drag (or let go at once,
      // which makes it a double click).
      if (now.difference(_tappedAt) < _againTime &&
          (at - _tappedWhere).distance < 60) {
        _dragging = true;
        button(0, true);
      }
    } else if (_dragging) {
      _dragging = false;
      button(0, false);
    }
    _fingers[id] = at;
    _from[id] = at;
    _most = max(_most, _fingers.length);
  }

  void moveTo(int id, Offset at) {
    final was = _fingers[id];
    if (was == null) return;
    if (!_moved) {
      // A finger is never quite still: small movements are still a tap.
      if ((at - _from[id]!).distance < _tapSlop) return;
      _moved = true;
      _fingers[id] = at;
      _movedAt = _now();
      return; // starts from here, without a jump
    }
    _fingers[id] = at;
    final d = at - was;
    final now = _now();
    if (_fingers.length == 1) {
      // Lifted one of two fingers: the rest of that touch moves nothing.
      if (_most > 1) return;
      final ms = max(1, now.difference(_movedAt).inMicroseconds / 1000);
      _movedAt = now;
      _speed += (d.distance / ms - _speed) * 0.35;
      final g = gain(_speed);
      move(d.dx * g, d.dy * g);
    } else if (_fingers.length == 2) {
      // Each finger reports its own movement: half each.
      final s = d / 2;
      wheel(s.dx, s.dy);
      final ms = max(1, now.difference(_scrolledAt).inMicroseconds / 1000);
      _scrolledAt = now;
      _fling = ms > 100 ? Offset.zero : _fling * 0.7 + s * (16 / ms) * 0.3;
    }
  }

  void up(int id) {
    final at = _fingers.remove(id);
    _from.remove(id);
    if (at == null || _fingers.isNotEmpty) return;
    final now = _now();
    if (_dragging) {
      _dragging = false;
      button(0, false);
      return;
    }
    if (!_moved && now.difference(_downAt) < _tapTime) {
      final b = switch (_most) {
        1 => 0,
        2 => 1,
        _ => 2,
      };
      button(b, true);
      button(b, false);
      if (b == 0) {
        _tappedAt = now;
        _tappedWhere = at;
      }
      return;
    }
    if (_most == 2 &&
        now.difference(_scrolledAt).inMilliseconds < 60 &&
        _fling.distance > 2) {
      _coast = Timer.periodic(const Duration(milliseconds: 16), (_) {
        _fling *= 0.95;
        if (_fling.distance < 0.5) return _stopCoasting();
        wheel(_fling.dx, _fling.dy);
      });
    }
  }

  /// The system took the touch (a gesture, a call), or the page closes.
  void cancel() {
    _stopCoasting();
    _fingers.clear();
    _from.clear();
    if (_dragging) {
      _dragging = false;
      button(0, false);
    }
  }

  void _stopCoasting() {
    _coast?.cancel();
    _coast = null;
  }

  /// Slow fingers point exactly, fast ones cross the screen.
  static double gain(double speed) =>
      0.9 + 2.1 * ((speed - 0.15) / 1.35).clamp(0.0, 1.0);
}
