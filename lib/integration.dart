import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'app_state.dart';
import 'core/discovery.dart';
import 'core/kvm.dart';
import 'core/transfer.dart';
import 'core/updater.dart';
import 'health.dart';

/// Other apps on this Mac using OmniDrop (macOS only):
///
/// * `omnidrop://` links: hello, open, send, clipboard, cancel, reveal.
///   The first link from an app asks the user; the answer is remembered
///   per bundle id (integration.json), and can be taken back in Settings.
/// * Services menu "Skicka med OmniDrop" (the user picks the device).
/// * Distributed notifications, metadata only and only while some app is
///   allowed: se.omnidrop.devices, .transfer, .received, .result, .remote,
///   .offer, .state (a whole snapshot; ask with se.omnidrop.state.request),
///   .launched and .terminating.
/// * Answering an offer waiting for the user: omnidrop://accept?id= and
///   omnidrop://decline?id=.
///
/// The spec for other apps is in README ("För andra Mac-appar").
class Integration {
  Integration({
    required this.app,
    required this.askApproval,
    required this.chooseAndSend,
    required this.entriesFromPaths,
  });

  final AppState app;

  /// Shows "”name” vill använda OmniDrop" and returns the user's answer.
  final Future<bool> Function(String appName, String? bundleId) askApproval;

  /// Lets the user pick a device for [paths] (Services menu, or a link
  /// without `to`).
  final Future<void> Function(List<String> paths) chooseAndSend;
  final Future<List<FileEntry>> Function(List<String> paths) entriesFromPaths;

  static const _ch = MethodChannel('omnidrop/integration');
  static const _clipboard = MethodChannel('omnidrop/clipboard');

  static bool get supported => Platform.isMacOS;

  /// bundle id → allowed (false: the user said no, don't ask again).
  final apps = <String, bool>{};
  final names = <String, String>{};
  File? _file;
  final _subs = <StreamSubscription<void>>[];
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;

  bool get _anyAllowed => apps.values.any((v) => v);

  Future<void> start() async {
    if (!supported) return;
    try {
      final dir = await getApplicationSupportDirectory();
      _file = File('${dir.path}/integration.json');
      if (_file!.existsSync()) {
        final j = jsonDecode(_file!.readAsStringSync()) as Map<String, dynamic>;
        for (final e in (j['apps'] as Map? ?? {}).entries) {
          apps['${e.key}'] = e.value == true;
        }
        for (final e in (j['names'] as Map? ?? {}).entries) {
          names['${e.key}'] = '${e.value}';
        }
      }
    } on Object catch (e, st) {
      Health.instance.error('integration: $e', st);
    }
    _ch.setMethodCallHandler((call) async {
      final a = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
      switch (call.method) {
        case 'event':
          unawaited(_event(a));
        case 'devicesRequest':
          _postDevices(force: true);
        case 'stateRequest':
          _postState(force: true);
      }
      return null;
    });
    _subs
      ..add(app.node.changes.listen((_) => _postTransfers()))
      ..add(app.discovery.changes.listen((_) => _postDevices()))
      ..add(app.offerChanges.listen((_) => _postOffers()))
      ..add(app.node.changes.listen((_) => _stateSoon()))
      ..add(app.discovery.changes.listen((_) => _stateSoon()))
      ..add(app.offerChanges.listen((_) => _stateSoon()))
      ..add(_changes.stream.listen((_) => _syncAllowed()));
    _syncAllowed();
    // Apps showing our state can fill it right away.
    _post('se.omnidrop.launched', {
      'pv': protocolVersion,
      'version': appVersion,
    });
    _postState(force: true);
    final k = app.kvm;
    if (k != null) {
      _subs.add(
        k.changes.listen((_) {
          _postDevices();
          _postRemote();
          _stateSoon();
        }),
      );
    }
    // Links and Services requests that arrived before we listened.
    try {
      final queued = await _ch.invokeListMethod<Object?>('ready') ?? [];
      for (final e in queued) {
        if (e is Map) await _event(e.cast<String, dynamic>());
      }
    } on Object catch (e, st) {
      Health.instance.error('integration: $e', st);
    }
  }

  void dispose() {
    _remoteBeat?.cancel();
    _stateTimer?.cancel();
    for (final s in _subs) {
      unawaited(s.cancel());
    }
  }

  Future<void> _save() async {
    try {
      await _file?.writeAsString(jsonEncode({'apps': apps, 'names': names}));
    } on Object {
      // best effort
    }
  }

  /// Takes back (or gives back) an app's access from Settings.
  Future<void> forget(String bundleId) async {
    apps.remove(bundleId);
    names.remove(bundleId);
    await _save();
    _changes.add(null);
  }

  // ------------------------------------------------------------- incoming

  Future<void> _event(Map<String, dynamic> e) async {
    final service = e['service'];
    if (service is List) {
      await _show();
      await chooseAndSend(service.cast<String>());
      return;
    }
    final raw = e['url'] as String?;
    if (raw == null) return;
    final uri = Uri.tryParse(raw);
    final action = (uri?.host.isNotEmpty ?? false)
        ? uri!.host.toLowerCase()
        : (uri?.path ?? '').replaceAll('/', '').toLowerCase();
    final q = uri?.queryParametersAll ?? const <String, List<String>>{};
    String? one(String k) => q[k]?.isNotEmpty == true ? q[k]!.first : null;
    final rid = one('rid');
    void result({bool ok = true, String? error, String? transfer}) =>
        _post('se.omnidrop.result', {
          'rid': rid,
          'action': action,
          'ok': ok,
          'error': error,
          'transfer': transfer,
        }, always: true);

    final bundle = e['bundleId'] as String?;
    final appName = (e['appName'] as String?) ?? bundle ?? 'En okänd app';
    if (!await _approved(bundle, appName)) {
      // Only to an app the user answered (no broadcast for strangers).
      if (bundle != null && apps[bundle] == false) {
        _post('se.omnidrop.result', {
          'rid': rid,
          'action': action,
          'ok': false,
          'error': 'denied',
        }, always: true);
      }
      return;
    }

    try {
      switch (action) {
        case 'hello':
          result();
          _postDevices(force: true);
        case 'open':
          await _show();
          result();
        case 'send':
          final files = q['file'] ?? [];
          if (files.isEmpty) return result(ok: false, error: 'nofile');
          for (final f in files) {
            if (!f.startsWith('/') ||
                (!File(f).existsSync() && !Directory(f).existsSync())) {
              return result(ok: false, error: 'notfound');
            }
          }
          final to = one('to');
          if (to == null) {
            await _show();
            await chooseAndSend(files);
            return result();
          }
          final p = _device(to);
          if (p == null) return result(ok: false, error: 'nodevice');
          final entries = await entriesFromPaths(files);
          if (entries.isEmpty) return result(ok: false, error: 'empty');
          final t = app.node.send(p.address, p.port, entries, peerName: p.name);
          result(transfer: t.id);
        case 'clipboard':
          var paths = <String>[];
          try {
            paths =
                await _clipboard.invokeListMethod<String>('filePaths') ?? [];
          } on Object {
            paths = [];
          }
          final to = one('to');
          final p = to == null ? null : _device(to);
          if (paths.isNotEmpty) {
            if (to == null) {
              await _show();
              await chooseAndSend(paths);
              return result();
            }
            if (p == null) return result(ok: false, error: 'nodevice');
            final entries = await entriesFromPaths(paths);
            if (entries.isEmpty) return result(ok: false, error: 'empty');
            final t = app.node.send(
              p.address,
              p.port,
              entries,
              peerName: p.name,
            );
            return result(transfer: t.id);
          }
          final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
          if (text == null || text.isEmpty) {
            return result(ok: false, error: 'emptyclipboard');
          }
          if (to == null) return result(ok: false, error: 'noto');
          if (p == null) return result(ok: false, error: 'nodevice');
          if (!(app.kvm?.isPaired(p.id) ?? false)) {
            return result(ok: false, error: 'notpaired');
          }
          final m = await app.messenger.send(
            peer: p.id,
            peerName: p.name,
            address: p.address,
            port: p.port,
            text: text,
          );
          result(ok: !m.failed, error: m.failed ? 'notdelivered' : null);
        case 'accept' || 'decline':
          final id = one('id');
          if (id == null || !app.answerOffer(id, action == 'accept')) {
            return result(ok: false, error: 'nooffer');
          }
          result(transfer: id);
        case 'cancel':
          final t = _transfer(one('id'));
          if (t == null) return result(ok: false, error: 'notransfer');
          t.cancel();
          result(transfer: t.id);
        case 'reveal':
          final t = _transfer(one('id'));
          final path = t?.savedTo;
          if (t == null || t.direction != Direction.receive || path == null) {
            return result(ok: false, error: 'notransfer');
          }
          final ok = await _ch.invokeMethod<bool>('reveal', {'path': path});
          result(ok: ok ?? false, error: ok == true ? null : 'notfound');
        default:
          result(ok: false, error: 'unknown');
      }
    } on Object catch (err, st) {
      Health.instance.error('integration $action: $err', st);
      result(ok: false, error: 'failed');
    }
  }

  /// Asks once per app; an app without a bundle id is asked every time.
  Future<bool> _approved(String? bundle, String appName) async {
    if (bundle != null && apps.containsKey(bundle)) return apps[bundle]!;
    // One question at a time: an app that sends many links can't stack
    // up dialogs (the rest are refused until the user has answered).
    if (_asking) return false;
    _asking = true;
    final bool ok;
    try {
      await _show();
      ok = await askApproval(appName, bundle);
    } finally {
      _asking = false;
    }
    if (bundle != null) {
      apps[bundle] = ok;
      names[bundle] = appName;
      await _save();
      _changes.add(null);
    }
    return ok;
  }

  bool _asking = false;

  Future<void> _show() async {
    try {
      await _ch.invokeMethod<void>('show');
    } on Object {
      // headless
    }
  }

  /// By id, else by name (case-insensitive, exact).
  /// A device another app may send to without the user choosing it: only
  /// one paired with this computer (never a stranger on the network, even
  /// one that calls itself by a known name).
  Peer? _device(String to) {
    final paired = app.kvm?.pairs ?? const {};
    final peers = app.discovery.peers;
    final byId = peers[to];
    if (byId != null) return paired.containsKey(byId.id) ? byId : null;
    final l = to.trim().toLowerCase();
    for (final p in peers.values) {
      if (paired.containsKey(p.id) && p.name.toLowerCase() == l) return p;
    }
    return null;
  }

  Transfer? _transfer(String? id) {
    if (id == null) return null;
    for (final t in app.node.transfers) {
      if (t.id == id) return t;
    }
    return null;
  }

  // ------------------------------------------------------------- outgoing

  void _post(String name, Map<String, Object?> info, {bool always = false}) {
    if (!supported || (!always && !_anyAllowed)) return;
    info.removeWhere((_, v) => v == null);
    unawaited(
      _ch
          .invokeMethod<void>('post', {'name': name, 'info': info})
          .catchError((Object _) {}),
    );
  }

  /// Another computer is controlling this Mac (shared mouse/keyboard):
  /// e.g. a Touch Bar app keeps the bar lit, since macOS only counts real
  /// keyboards. Sent on change and every 20 s while it lasts.
  String? _remoteFrom;
  Timer? _remoteBeat;

  void _postRemote() {
    final k = app.kvm;
    final from = k != null && k.role == KvmRole.controlled
        ? k.controller
        : null;
    if (from == _remoteFrom) return;
    final was = _remoteFrom;
    _remoteFrom = from;
    _remoteBeat?.cancel();
    _remoteBeat = null;
    if (from == null) {
      _post('se.omnidrop.remote', {'active': false, 'device': _nameOf(was)});
      return;
    }
    void beat() =>
        _post('se.omnidrop.remote', {'active': true, 'device': _nameOf(from)});
    beat();
    _remoteBeat = Timer.periodic(const Duration(seconds: 20), (_) => beat());
  }

  String? _nameOf(String? id) => id == null
      ? null
      : app.discovery.peers[id]?.name ?? app.kvm?.pairs[id]?.name ?? id;

  String? _lastDevices;

  void _postDevices({bool force = false}) {
    if (!_anyAllowed) return;
    final list = _deviceList();
    final key = jsonEncode(list);
    if (!force && key == _lastDevices) return;
    _lastDevices = key;
    _post('se.omnidrop.devices', {'devices': list});
  }

  /// Version of these notices and links (Nav Bar+ and others can tell
  /// "update OmniDrop" from it). 2: state, offer, launched, terminating,
  /// accept/decline.
  static const protocolVersion = 2;

  /// Native side: post "terminating" at quit only if some app is allowed.
  void _syncAllowed() {
    unawaited(
      _ch
          .invokeMethod<void>('allowed', {'on': _anyAllowed})
          .catchError((Object _) {}),
    );
  }

  Map<String, Object?> _transferJson(Transfer t) => {
    'id': t.id,
    'title': t.title,
    'direction': t.direction == Direction.send ? 'send' : 'receive',
    'device': t.peerName,
    'bytesDone': t.bytesDone,
    'totalBytes': t.totalBytes,
    'progress': t.progress,
    'status': t.status.name,
    'error': t.error,
    'retrying': t.retrying,
  };

  List<Map<String, Object?>> _deviceList() {
    final k = app.kvm;
    final connected = {
      for (final p in k?.connectedPeers ?? const <PeerState>[]) p.id,
    };
    return [
      for (final p
          in app.discovery.peers.values.toList()
            ..sort((a, b) => a.name.compareTo(b.name)))
        {
          'id': p.id,
          'name': p.name,
          'os': p.os,
          'paired': k?.isPaired(p.id) ?? false,
          'connected': connected.contains(p.id),
        },
    ];
  }

  Timer? _stateTimer;
  String? _lastState;

  /// Everything an app mirroring OmniDrop needs, at most every 150 ms.
  void _stateSoon() {
    if (!_anyAllowed || _stateTimer != null) return;
    _stateTimer = Timer(const Duration(milliseconds: 150), () {
      _stateTimer = null;
      _postState();
    });
  }

  void _postState({bool force = false}) {
    if (!_anyAllowed) return;
    final ts = app.node.transfers;
    final running = [
      for (final t in ts)
        if (t.status == TransferStatus.running ||
            t.status == TransferStatus.waiting)
          t,
    ];
    final recent = [
      for (final t in ts.take(10))
        if (!running.contains(t)) t,
    ];
    final k = app.kvm;
    final state = <String, Object?>{
      'pv': protocolVersion,
      'version': appVersion,
      'name': app.name,
      'devices': _deviceList(),
      'transfers': [
        for (final t in [...running, ...recent]) _transferJson(t),
      ],
      'offers': [for (final p in app.pendingOffers.values) _offerJson(p.$1)],
      'autoAccept': app.autoAccept,
      'remote': k != null && k.role == KvmRole.controlled
          ? _nameOf(k.controller)
          : null,
      'controlling': k != null && k.role == KvmRole.controlling
          ? _nameOf(k.target)
          : null,
    };
    final key = jsonEncode(state);
    if (!force && key == _lastState) return;
    _lastState = key;
    _post('se.omnidrop.state', state);
  }

  Map<String, Object?> _offerJson(IncomingOffer o) {
    final t = o.transfer;
    return {
      'id': t.id,
      'device': t.peerName,
      'verified': o.verified,
      'files': [for (final f in t.files.take(20)) f.relPath],
      'count': t.files.length,
      'totalBytes': t.totalBytes,
      'accept': 'omnidrop://accept?id=${t.id}',
      'decline': 'omnidrop://decline?id=${t.id}',
    };
  }

  final _offersPosted = <String>{};

  /// A new offer waiting for the user: told once (with links to answer).
  void _postOffers() {
    if (!_anyAllowed) return;
    for (final p in app.pendingOffers.values) {
      final id = p.$1.transfer.id;
      if (_offersPosted.add(id)) _post('se.omnidrop.offer', _offerJson(p.$1));
    }
    _offersPosted.retainWhere(app.pendingOffers.containsKey);
  }

  /// Last posted (status, whole percent, time) per transfer.
  final _sent = <String, (TransferStatus, int, DateTime)>{};

  bool _seeded = false;

  void _postTransfers() {
    if (!_anyAllowed) return;
    final now = DateTime.now();
    // What was already there when we started (earlier transfers, shown in
    // the list) is old news: only what happens from now on is told.
    if (!_seeded) {
      _seeded = true;
      for (final t in app.node.transfers.take(20)) {
        _sent[t.id] = (t.status, (t.progress * 100).floor(), now);
      }
      return;
    }
    for (final t in app.node.transfers.take(20)) {
      final pct = (t.progress * 100).floor();
      final last = _sent[t.id];
      final changed =
          last == null ||
          last.$1 != t.status ||
          (pct != last.$2 &&
              now.difference(last.$3) >= const Duration(milliseconds: 250));
      if (!changed) continue;
      _sent[t.id] = (t.status, pct, now);
      _post('se.omnidrop.transfer', {
        'id': t.id,
        'title': t.title,
        'direction': t.direction == Direction.send ? 'send' : 'receive',
        'device': t.peerName,
        'bytesDone': t.bytesDone,
        'totalBytes': t.totalBytes,
        'progress': t.progress,
        'status': t.status.name,
        'error': t.error,
      });
      // Received just now (the old ones were noted at the start).
      if (t.direction == Direction.receive &&
          t.status == TransferStatus.done &&
          last?.$1 != TransferStatus.done) {
        _post('se.omnidrop.received', {
          'id': t.id,
          'device': t.peerName,
          'path': t.savedTo,
          'files': [for (final f in t.files.take(20)) f.relPath],
          'count': t.files.length,
          'totalBytes': t.totalBytes,
        });
      }
    }
    if (_sent.length > 200) {
      final keep = {for (final t in app.node.transfers.take(50)) t.id};
      _sent.removeWhere((k, _) => !keep.contains(k));
    }
  }
}
