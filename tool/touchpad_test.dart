// dart run tool/touchpad_test.dart needs Flutter's Offset: run with
// flutter test tool/touchpad_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:omnidrop/touchpad.dart';

void main() {
  var now = DateTime(2026);
  late List<String> log;
  late Offset sum;
  late Touchpad t;
  void wait(int ms) => now = now.add(Duration(milliseconds: ms));
  setUp(() {
    log = [];
    sum = Offset.zero;
    t = Touchpad(
      move: (x, y) {
        sum += Offset(x, y);
        log.add('move');
      },
      button: (b, d) => log.add('$b ${d ? 'ner' : 'upp'}'),
      wheel: (x, y) => log.add('wheel'),
      clock: () => now,
    );
  });
  void swipe(int id, Offset from, Offset step, int n) {
    for (var i = 1; i <= n; i++) {
      wait(8);
      t.moveTo(id, from + step * i.toDouble());
    }
  }

  test('touching does not move or press', () {
    t.down(1, const Offset(300, 100));
    wait(500);
    t.up(1);
    expect(log, isEmpty);
  });
  test('tap clicks, also with a slightly moving finger', () {
    t.down(1, const Offset(300, 100));
    wait(50);
    t.moveTo(1, const Offset(304, 102));
    t.up(1);
    expect(log, ['0 ner', '0 upp']);
  });
  test('one finger moves relatively and never clicks', () {
    t.down(1, const Offset(300, 100));
    swipe(1, const Offset(300, 100), const Offset(4, 0), 20);
    t.up(1);
    expect(log.toSet(), {'move'});
    expect(sum.dx, greaterThan(50));
    expect(sum.dy, 0);
  });
  test('double tap is a double click', () {
    for (var i = 0; i < 2; i++) {
      t.down(1, const Offset(300, 100));
      wait(40);
      t.up(1);
      wait(80);
    }
    expect(log, ['0 ner', '0 upp', '0 ner', '0 upp']);
  });
  test('tap and hold drags until released', () {
    t.down(1, const Offset(300, 100));
    wait(40);
    t.up(1);
    wait(80);
    t.down(2, const Offset(302, 101));
    swipe(2, const Offset(302, 101), const Offset(5, 0), 10);
    t.up(2);
    expect(log.sublist(0, 3), ['0 ner', '0 upp', '0 ner']);
    expect(log.last, '0 upp');
    expect(log, contains('move'));
  });
  test('two finger tap is a right click', () {
    t.down(1, const Offset(300, 100));
    t.down(2, const Offset(380, 100));
    wait(60);
    t.up(1);
    t.up(2);
    expect(log, ['1 ner', '1 upp']);
  });
  test('two fingers scroll, and lifting one moves nothing', () {
    t.down(1, const Offset(300, 100));
    t.down(2, const Offset(380, 100));
    swipe(1, const Offset(300, 100), const Offset(0, 5), 6);
    t.up(1);
    swipe(2, const Offset(380, 100), const Offset(0, 5), 6);
    t.up(2);
    t.cancel();
    expect(log.toSet(), {'wheel'});
  });
  test('cancel lets go of a drag', () {
    t.down(1, const Offset(300, 100));
    t.up(1);
    t.down(2, const Offset(300, 100));
    t.cancel();
    expect(log.last, '0 upp');
  });
}
