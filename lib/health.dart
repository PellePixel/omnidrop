import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'core/updater.dart';

/// Why the app last stopped, and errors since: written to small files in
/// the support folder and shown in the diagnostics other computers read.
class Health {
  Health._();
  static final instance = Health._();

  File? _errors, _exit, _running;
  Map<String, dynamic> info = {};

  Future<void> init() async {
    final dir = await getApplicationSupportDirectory();
    _errors = File('${dir.path}/errors.log');
    _exit = File('${dir.path}/last-exit.txt');
    _running = File('${dir.path}/running.txt');
    String? read(File? f) {
      try {
        return f != null && f.existsSync() ? f.readAsStringSync().trim() : null;
      } on Object {
        return null;
      }
    }

    final exit = read(_exit);
    final wasRunning = read(_running);
    // Still "running" and no recorded exit: the last run ended abruptly
    // (crash, killed, power off). Windows' native crash handler writes
    // the details next to it.
    final abrupt = wasRunning != null && exit == null;
    String? crash, update;
    if (Platform.isWindows) {
      final local = Platform.environment['LOCALAPPDATA'];
      if (local != null) crash = read(File('$local\\omnidrop-crash.log'));
      final temp = Platform.environment['TEMP'];
      if (temp != null) update = read(File('$temp\\omnidrop-update.log'));
    }
    info = {
      'version': appVersion,
      'started': DateTime.now().toIso8601String(),
      'lastExit': exit ?? (abrupt ? 'oväntat (startad $wasRunning)' : null),
      'lastCrash': ?crash,
      'errors': _tail(read(_errors), 8),
      if (update != null) 'update': _tail(update, 6),
    };
    try {
      _exit?.deleteSync();
    } on Object {
      // none
    }
    try {
      await _running?.writeAsString(DateTime.now().toIso8601String());
    } on Object {
      // support folder not writable: diagnostics only
    }
    // Keep the crash in the error log, so it's reported once.
    if (crash != null) {
      error('förra körningen: $crash', null);
      try {
        File('${Platform.environment['LOCALAPPDATA']}\\omnidrop-crash.log')
            .deleteSync();
      } on Object {
        // keep
      }
    }
  }

  static List<String> _tail(String? s, int n) {
    if (s == null || s.isEmpty) return [];
    final lines = s.split('\n');
    return lines.sublist(lines.length > n ? lines.length - n : 0);
  }

  /// Call right before the app exits on purpose.
  void exiting(String why) {
    try {
      _exit?.writeAsStringSync('$why (${DateTime.now().toIso8601String()})');
      _running?.deleteSync();
    } on Object {
      // best effort
    }
  }

  void error(Object e, StackTrace? st) {
    final line =
        '${DateTime.now().toIso8601String().substring(0, 19)} $e '
        '${st.toString().split('\n').take(3).join(' | ')}';
    info['errors'] = [...(info['errors'] as List? ?? []), line];
    try {
      final f = _errors;
      if (f == null) return;
      final old = f.existsSync() ? f.readAsStringSync() : '';
      f.writeAsStringSync('${_tail(old, 30).join('\n')}\n$line');
    } on Object {
      // best effort
    }
  }
}
