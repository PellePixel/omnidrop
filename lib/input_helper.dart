// Windows: OmniDrop's elevated input helper (windows/runner/input_helper.cpp)
// so the other computer (and programs driving it) can also use windows that
// run as administrator. Set up once, from Settings, with the user's consent.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'core/win_scripts.dart';

class InputHelper {
  static const _ch = MethodChannel('omnidrop/input');

  static bool get supported => Platform.isWindows;

  static Future<bool> running() async {
    if (!supported) return false;
    try {
      return await _ch.invokeMethod<bool>('inputHelperRunning') ?? false;
    } on Object {
      return false;
    }
  }

  /// One administrator prompt. Returns whether it runs afterwards.
  static Future<bool> install() async {
    final exe = Platform.resolvedExecutable;
    final dir = File(exe).parent.path;
    final user =
        '${Platform.environment['USERDOMAIN'] ?? ''}\\${Platform.environment['USERNAME'] ?? ''}';
    await _elevated(
      WinScripts.inputHelperInstall('$dir\\omnidrop_input.exe', exe, user),
    );
    for (var i = 0; i < 20; i++) {
      if (await running()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return false;
  }

  static Future<void> uninstall() => _elevated(WinScripts.inputHelperUninstall);

  static Future<void> _elevated(String script) async {
    final enc = base64.encode([
      for (final u in script.codeUnits) ...[u & 0xFF, u >> 8],
    ]);
    try {
      await Process.run('powershell.exe', [
        '-NoProfile',
        '-Command',
        "Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden "
            "-ArgumentList '-NoProfile','-EncodedCommand','$enc'",
      ]);
    } on Object {
      // declined
    }
  }
}
