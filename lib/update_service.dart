import 'health.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'core/updater.dart';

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
    _applyTimer?.cancel();
    _applyTimer = Timer.periodic(const Duration(seconds: 15), (t) {
      if (isBusy()) return;
      t.cancel();
      unawaited(applyNow());
    });
    if (!isBusy()) {
      _applyTimer?.cancel();
      unawaited(applyNow());
    }
  }

  Future<void> applyNow() async {
    final f = updater?.file;
    if (f == null) return;
    if (Platform.isAndroid) {
      await _channel.invokeMethod('installApk', {'path': f.path});
    } else if (Platform.isWindows) {
      await _applyWindows(f);
    } else if (Platform.isLinux) {
      await _applyLinux(f);
    }
  }

  /// A small batch file waits for us to exit, unpacks the zip over the app
  /// folder and starts the new version.
  Future<void> _applyWindows(File zip) async {
    final exe = Platform.resolvedExecutable;
    final dir = File(exe).parent.path;
    final script = File('${zip.parent.path}\\apply-update.cmd');
    await script.writeAsString('''
@echo off
chcp 65001 >nul
setlocal
set "L=%TEMP%\\omnidrop-update.log"
echo %DATE% %TIME% väntar på att appen stänger >> "%L%"
:wait
tasklist /FI "PID eq $pid" 2>nul | find "$pid" >nul && (ping -n 2 127.0.0.1 >nul & goto wait)
set "T=%TEMP%\\omnidrop-update-%RANDOM%%RANDOM%"
mkdir "%T%"
tar -xf "${zip.path}" -C "%T%"
if errorlevel 1 (echo %TIME% uppackning misslyckades >> "%L%" & goto restart)
robocopy "%T%" "$dir" /E /R:10 /W:1 /NFL /NDL /NJH /NJS /NP >nul
echo %TIME% kopierat, robocopy %ERRORLEVEL% >> "%L%"
rmdir /s /q "%T%"
del "${zip.path}"
:restart
start "" /D "$dir" "$exe"
echo %TIME% startar om, %ERRORLEVEL% >> "%L%"
''');
    await Process.start('cmd', [
      '/c',
      script.path,
    ], mode: ProcessStartMode.detached);
    Health.instance.exiting('uppdaterar till ${updater?.latest?.tag ?? '?'}');
    exit(0);
  }

  Future<void> _applyLinux(File tgz) async {
    final exe = Platform.resolvedExecutable;
    final dir = File(exe).parent.path;
    final script = File('${tgz.parent.path}/apply-update.sh');
    await script.writeAsString('''
#!/bin/sh
while kill -0 $pid 2>/dev/null; do sleep 1; done
tar -xzf "${tgz.path}" -C "$dir" && rm -f "${tgz.path}"
nohup "$exe" >/dev/null 2>&1 &
''');
    await Process.run('chmod', ['+x', script.path]);
    await Process.start('sh', [script.path], mode: ProcessStartMode.detached);
    Health.instance.exiting('uppdaterar till ${updater?.latest?.tag ?? '?'}');
    exit(0);
  }

  void dispose() {
    _timer?.cancel();
    _applyTimer?.cancel();
  }
}
