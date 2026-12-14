// The phone's sensors for the computers (Android): scan a document with the
// camera, read an NFC tag, confirm with the fingerprint. Native side:
// android/app/src/main/kotlin/se/omnidrop/omnidrop/Sensors.kt.
import 'dart:io';

import 'package:flutter/services.dart';

class Sensors {
  static const _ch = MethodChannel('omnidrop/sensors');

  static bool get supported => Platform.isAndroid;

  /// {scan, nfc, nfcHardware, biometric}: what this phone has.
  static Future<Map<String, bool>> has() async {
    if (!supported) return const {};
    try {
      final m = await _ch.invokeMapMethod<String, Object?>('has') ?? {};
      return {for (final e in m.entries) e.key: e.value == true};
    } on Object {
      return const {};
    }
  }

  /// Paths of the scanned document (PDF), or null when cancelled.
  static Future<List<String>?> scanDocument() =>
      _ch.invokeListMethod<String>('scanDocument');

  /// A tag held to the phone: {id, techs, records: [{type, value}]}, or
  /// null when cancelled / none within [timeout] seconds.
  static Future<Map<String, Object?>?> readNfc({int timeout = 30}) =>
      _ch.invokeMapMethod<String, Object?>('readNfc', {'timeout': timeout});

  static Future<void> cancelNfc() => _ch.invokeMethod('cancelNfc');

  /// The owner confirms with fingerprint (or the phone's PIN).
  static Future<bool> confirm(String title, [String subtitle = '']) async {
    try {
      return await _ch.invokeMethod<bool>('confirm', {
            'title': title,
            'subtitle': subtitle,
          }) ??
          false;
    } on Object {
      return false;
    }
  }

  /// What a tag says, as text to send on.
  static String describeTag(Map<String, Object?> tag) {
    final records = [
      for (final r in tag['records'] as List? ?? const [])
        if (r is Map) '${r['value']}',
    ];
    return records.isEmpty ? 'NFC-tagg ${tag['id']}' : records.join('\n');
  }
}
