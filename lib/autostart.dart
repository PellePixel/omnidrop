import 'dart:io';

import 'package:flutter/services.dart';

/// Starting OmniDrop when the user logs in.
/// Windows: the user's Run key. macOS: a login item (macOS 13+).
/// Linux: ~/.config/autostart. Off unless the user turns it on.
class Autostart {
  static const _win = MethodChannel('omnidrop/window');
  static const _runKey = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const _name = 'OmniDrop';

  static bool get supported =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  static File get _linuxFile => File(
    '${Platform.environment['HOME']}/.config/autostart/omnidrop.desktop',
  );

  static Future<bool> isOn() async {
    try {
      if (Platform.isWindows) {
        final r = await Process.run('reg', ['query', _runKey, '/v', _name]);
        return r.exitCode == 0 &&
            '${r.stdout}'.contains(Platform.resolvedExecutable);
      }
      if (Platform.isMacOS) {
        return await _win.invokeMethod<bool>('loginItem') ?? false;
      }
      if (Platform.isLinux) return _linuxFile.existsSync();
    } on Object {
      // unknown
    }
    return false;
  }

  /// Returns null when done, else why not.
  static Future<String?> set(bool on) async {
    try {
      if (Platform.isWindows) {
        final r = on
            ? await Process.run('reg', [
                'add',
                _runKey,
                '/v',
                _name,
                '/t',
                'REG_SZ',
                '/d',
                '"${Platform.resolvedExecutable}"',
                '/f',
              ])
            : await Process.run('reg', ['delete', _runKey, '/v', _name, '/f']);
        return r.exitCode == 0 || !on ? null : '${r.stderr}'.trim();
      }
      if (Platform.isMacOS) {
        final err = await _win.invokeMethod<String>('setLoginItem', {'on': on});
        return err;
      }
      if (Platform.isLinux) {
        if (on) {
          await _linuxFile.parent.create(recursive: true);
          await _linuxFile.writeAsString(
            '[Desktop Entry]\nType=Application\nName=OmniDrop\n'
            'Exec="${Platform.resolvedExecutable}"\nX-GNOME-Autostart-enabled=true\n',
          );
        } else if (_linuxFile.existsSync()) {
          await _linuxFile.delete();
        }
        return null;
      }
    } on Object catch (e) {
      return '$e';
    }
    return 'Stöds inte här';
  }
}
