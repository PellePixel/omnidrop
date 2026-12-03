import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'core/updater.dart';
import 'health.dart';

/// Keeps OmniDrop up to date from GitHub Releases.
///
/// Windows/Linux: downloads in the background, verifies the SHA-256 and
/// restarts into the new version as soon as nothing is going on (no file
/// transfer, mouse not shared at that moment).
/// Android: downloads, then opens the system installer (Android always asks).
/// macOS/iOS: not handled here (the Mac app is built and signed locally).
class UpdateService {
  UpdateService({required this.isBusy});

  /// True while restarting would interrupt something.
  final bool Function() isBusy;

  static const _channel = MethodChannel('omnidrop/update');

  Updater? updater;
  bool autoApply = true;
  Timer? _timer;
  Timer? _applyTimer;

  static bool get supported =>
      Platform.isWindows || Platform.isLinux || Platform.isAndroid;

  static String? get _asset => Platform.isWindows
      ? 'OmniDrop-Windows.zip'
      : Platform.isLinux
      ? 'OmniDrop-Linux.tar.gz'
      : Platform.isAndroid
      ? 'OmniDrop-Android.apk'
      : null;

  Stream<void> get changes => updater?.changes ?? const Stream.empty();

  Future<void> start() async {
    final asset = _asset;
    if (!supported || asset == null || kAppBuild == 0) return;
    final tmp = await getTemporaryDirectory();
    updater = Updater(
      assetName: asset,
      downloadDir: '${tmp.path}${Platform.pathSeparator}omnidrop-update',
    );
    // First look shortly after start, then every 30 minutes (a request
    // to GitHub of a few hundred bytes).
    _timer = Timer(const Duration(seconds: 20), () {
      unawaited(checkNow());
      _timer = Timer.periodic(const Duration(minutes: 30), (_) => checkNow());
    });
  }

  Future<void> checkNow() async {
    final u = updater;
    if (u == null) return;
    if (await u.check() && autoApply && !Platform.isAndroid) {
      _scheduleApply();
    }
  }

  /// Restarts into the update as soon as nothing is going on.
  void _scheduleApply() {
    final build = updater?.latest?.build;
    // This version was tried and the app came back old: don't loop.
    if (build != null && _failedTries(build) >= 2) return;
    _applyTimer?.cancel();
    _applyTimer = Timer.periodic(const Duration(seconds: 15), (t) {
      if (isBusy()) return;
      t.cancel();
      unawaited(applyNow().then((_) {}));
    });
    if (!isBusy()) {
      _applyTimer?.cancel();
      unawaited(applyNow().then((_) {}));
    }
  }

  bool _applying = false;

  // --- tries per version, kept next to the download -----------------------

  File? get _triesFile {
    final f = updater?.file;
    return f == null
        ? null
        : File('${f.parent.path}${Platform.pathSeparator}tries.json');
  }

  int _failedTries(int build) {
    try {
      final m =
          jsonDecode(_triesFile!.readAsStringSync()) as Map<String, dynamic>;
      return m['build'] == build ? (m['tries'] as int? ?? 0) : 0;
    } on Object {
      return 0;
    }
  }

  void _countTry(int build) {
    try {
      _triesFile!.writeAsStringSync(
        jsonEncode({'build': build, 'tries': _failedTries(build) + 1}),
      );
    } on Object {
      // best effort
    }
  }

  /// Installs the downloaded update now (also the "Uppdatera nu" button).
  /// Returns null when it went ahead, else why not (shown to the user).
  Future<String?> applyNow() async {
    if (_applying) return null; // never twice (two scripts, two instances)
    final f = updater?.file;
    if (f == null || !f.existsSync()) {
      return 'Uppdateringen finns inte längre – den hämtas igen.';
    }
    _applying = true;
    _applyTimer?.cancel();
    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod('installApk', {'path': f.path});
        _applying = false; // Android asks; we keep running and checking
      } else if (Platform.isWindows) {
        _timer?.cancel();
        await _applyWindows(f);
      } else if (Platform.isLinux) {
        _timer?.cancel();
        await _applyLinux(f);
      }
      return null;
    } on Object catch (e, st) {
      _applying = false;
      Health.instance.error('uppdatering: $e', st);
      return 'Kunde inte installera: $e';
    }
  }

  /// A small batch file waits for us to exit, unpacks the zip next to the
  /// app folder, copies it over and starts the new version. Pure ASCII with
  /// CRLF, and every path comes in through the environment: user and folder
  /// names with å/ä/ö, spaces or brackets can't break it.
  Future<void> _applyWindows(File zip) async {
    final exe = Platform.resolvedExecutable;
    final dir = File(exe).parent.path;
    final script = File('${zip.parent.path}\\apply-update.cmd');
    const lines = [
      '@echo off',
      'setlocal',
      'set "L=%TEMP%\\omnidrop-update.log"',
      'set "SYS=%SystemRoot%\\System32"',
      'echo %DATE% %TIME% waiting for the app to close >> "%L%"',
      ':wait',
      '"%SYS%\\tasklist.exe" /FI "PID eq %OD_PID%" 2>nul | "%SYS%\\find.exe" "%OD_PID%" >nul && ("%SYS%\\ping.exe" -n 2 127.0.0.1 >nul & goto wait)',
      'set "T=%TEMP%\\omnidrop-update-%RANDOM%%RANDOM%"',
      'mkdir "%T%"',
      '"%SYS%\\tar.exe" -xf "%OD_ZIP%" -C "%T%"',
      'if errorlevel 1 (echo %TIME% unpack failed >> "%L%" & goto restart)',
      'if not exist "%T%\\omnidrop.exe" (echo %TIME% zip has no omnidrop.exe >> "%L%" & goto restart)',
      'robocopy "%T%" "%OD_DIR%." /E /R:20 /W:1 /NFL /NDL /NJH /NJS /NP >nul',
      'set RC=%ERRORLEVEL%',
      'echo %TIME% copied, robocopy %RC% >> "%L%"',
      'rmdir /s /q "%T%"',
      'if %RC% GEQ 8 goto restart',
      'del "%OD_ZIP%"',
      ':restart',
      'start "" /D "%OD_DIR%" "%OD_EXE%"',
      'echo %TIME% restarted, %ERRORLEVEL% >> "%L%"',
    ];
    await script.writeAsString('${lines.join('\r\n')}\r\n');
    final build = updater?.latest?.build;
    if (build != null) _countTry(build);
    await Process.start(
      'cmd',
      ['/d', '/c', script.path],
      environment: {
        'OD_PID': '$pid',
        'OD_ZIP': zip.path.replaceAll('/', '\\'),
        // A trailing backslash would escape the closing quote: the script
        // appends "." instead.
        'OD_DIR': dir.endsWith('\\') ? dir : '$dir\\',
        'OD_EXE': exe,
      },
      mode: ProcessStartMode.detached,
    );
    Health.instance.exiting('uppdaterar till ${updater?.latest?.tag ?? '?'}');
    exit(0);
  }

  Future<void> _applyLinux(File tgz) async {
    final exe = Platform.resolvedExecutable;
    final dir = File(exe).parent.path;
    final script = File('${tgz.parent.path}/apply-update.sh');
    // Paths as arguments: quotes, $ or backticks in them can't break it.
    await script.writeAsString(r'''
#!/bin/sh
while kill -0 "$1" 2>/dev/null; do sleep 1; done
if tar -xzf "$2" -C "$3"; then rm -f "$2"; else echo "unpack failed" >> /tmp/omnidrop-update.log; fi
nohup "$4" >/dev/null 2>&1 &
''');
    await Process.run('chmod', ['+x', script.path]);
    final build = updater?.latest?.build;
    if (build != null) _countTry(build);
    await Process.start('sh', [
      script.path,
      '$pid',
      tgz.path,
      dir,
      exe,
    ], mode: ProcessStartMode.detached);
    Health.instance.exiting('uppdaterar till ${updater?.latest?.tag ?? '?'}');
    exit(0);
  }

  void dispose() {
    _timer?.cancel();
    _applyTimer?.cancel();
  }
}
