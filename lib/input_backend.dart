import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'core/kvm.dart';

/// Talks to the native input controller (macOS: MainFlutterWindow.swift,
/// Windows: windows/runner/input_controller.cpp).
class ChannelInputBackend implements InputBackend {
  ChannelInputBackend() {
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'event' && call.arguments is Map) {
        _ev.add(Map<String, dynamic>.from(call.arguments as Map));
      }
    });
  }

  static const _ch = MethodChannel('omnidrop/input');
  final _ev = StreamController<Map<String, dynamic>>.broadcast();

  static bool get supported => Platform.isMacOS || Platform.isWindows;

  @override
  Stream<Map<String, dynamic>> get events => _ev.stream;

  Future<bool> hasPermission() async {
    try {
      return await _ch.invokeMethod<bool>('hasPermission') ?? false;
    } on Object {
      return false;
    }
  }

  Future<void> requestPermission() async {
    try {
      await _ch.invokeMethod<void>('requestPermission');
    } on Object {
      // ignore
    }
  }

  @override
  Future<bool> start() async {
    if (!supported) return false;
    try {
      return await _ch.invokeMethod<bool>('start') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<List<List<double>>> screens() async {
    final r = await _ch.invokeListMethod<Object?>('screens') ?? [];
    return [
      for (final s in r) [for (final v in s! as List) (v! as num).toDouble()],
    ];
  }

  @override
  Future<void> arm(Set<String> sides) =>
      _ch.invokeMethod('arm', {'sides': sides.toList()});

  @override
  Future<void> stopRemote(String side, double pos) =>
      _ch.invokeMethod('stopRemote', {'side': side, 'pos': pos});

  @override
  Future<void> warpEdge(String side, double pos) =>
      _ch.invokeMethod('warpEdge', {'side': side, 'pos': pos});

  @override
  Future<void> move(double dx, double dy) =>
      _ch.invokeMethod('move', {'dx': dx, 'dy': dy});

  @override
  Future<void> button(int b, bool down) =>
      _ch.invokeMethod('button', {'b': b, 'd': down});

  @override
  Future<void> wheel(double dx, double dy) =>
      _ch.invokeMethod('wheel', {'dx': dx, 'dy': dy});

  @override
  Future<void> key(int code, bool down) =>
      _ch.invokeMethod('key', {'code': code, 'd': down});
}
