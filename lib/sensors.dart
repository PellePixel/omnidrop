// The phone's sensors for the computers (Android): scan a document with the
// camera, read an NFC tag, confirm with the fingerprint. Native side:
// android/app/src/main/kotlin/se/omnidrop/omnidrop/Sensors.kt.
import 'dart:convert';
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
        if (r is Map) _describeRecord('${r['type']}', '${r['value']}'),
    ];
    return records.isEmpty ? 'NFC-tagg ${tag['id']}' : records.join('\n');
  }

  /// [value]: text or a link as it is, anything else as hex.
  static String _describeRecord(String type, String value) {
    if (type == 'uri' || type == 'text') return value;
    final bytes = <int>[
      for (var i = 0; i + 1 < value.length; i += 2)
        int.tryParse(value.substring(i, i + 2), radix: 16) ?? 0,
    ];
    if (type.toLowerCase() == 'application/vnd.bluetooth.ep.oob') {
      return _bluetooth(bytes) ?? 'Bluetooth-enhet';
    }
    if (type.toLowerCase().startsWith('text/')) {
      return utf8.decode(bytes, allowMalformed: true);
    }
    return '$type: $value';
  }

  /// The pairing tag on speakers and headphones: length (2 bytes), address
  /// (6 bytes, last first), then parts of [length, type, data].
  static String? _bluetooth(List<int> b) {
    if (b.length < 8) return null;
    final address = [
      for (final v in b.sublist(2, 8).reversed)
        v.toRadixString(16).padLeft(2, '0').toUpperCase(),
    ].join(':');
    String? name;
    for (var i = 8; i + 1 < b.length && b[i] > 0;) {
      final end = i + 1 + b[i];
      if (end > b.length) break;
      // 9: the whole name, 8: shortened.
      if (b[i + 1] == 9 || (b[i + 1] == 8 && name == null)) {
        name = utf8.decode(b.sublist(i + 2, end), allowMalformed: true);
      }
      i = end;
    }
    return 'Bluetooth: ${name ?? 'okänd enhet'} ($address)';
  }
}
