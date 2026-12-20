import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'dart:math';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'health.dart';
import 'core/discovery.dart';
import 'core/kvm.dart';
import 'core/messages.dart';
import 'core/secure_link.dart';
import 'core/automation.dart';
import 'core/transfer.dart';
import 'core/wire.dart';
import 'input_backend.dart';
import 'sensors.dart';
import 'unlock.dart';
import 'offline_network.dart';
import 'update_service.dart';

/// Wires settings, discovery and the transfer node together for the UI.
class AppState {
  late final Messenger messenger;

  /// Seconds without mouse/keyboard input, -1 where unknown.
  double _idleSeconds = -1;
  late String id;
  late String name;
  late String downloadDir;
  bool autoAccept = false;

  /// Programs on this computer (Claude Code via omnidrop-mcp) may see and
  /// use the paired computers' screens. Off by default.
  bool automation = false;

  /// Phone: answers computers' sign-in screens (Lås upp med telefonen).
  Automation? _automation;

  Future<void> setAutomation(bool on) async {
    automation = on;
    await save();
    await _applyAutomation();
  }

  Future<void> _applyAutomation() async {
    final k = kvm;
    if (automation && k != null) {
      _automation ??= Automation(
        k,
        File('${_kvmFile.parent.path}/automation.json'),
      );
      await _automation!.start();
    } else {
      await _automation?.stop();
    }
  }

  List<String> addresses = [];

  late Node node;
  late Discovery discovery;
  late File _settingsFile;

  /// Set by the UI to show an accept dialog.
  /// Shows the offer; [decided] completes when it was answered elsewhere
  /// (another app, e.g. a Touch Bar) so the dialog can close.
  Future<bool> Function(IncomingOffer o, Future<bool> decided)? askUser;

  /// Offers waiting for the user, by transfer id: answered here or from an
  /// allowed app (omnidrop://accept / decline).
  final pendingOffers = <String, (IncomingOffer, Completer<bool>)>{};
  final _offerChanges = StreamController<void>.broadcast();
  Stream<void> get offerChanges => _offerChanges.stream;

  /// Answers a waiting offer (false: there is none with that id).
  bool answerOffer(String id, bool accept) {
    final p = pendingOffers[id];
    if (p == null || p.$2.isCompleted) return false;
    p.$2.complete(accept);
    return true;
  }

  /// Shared mouse/keyboard (macOS and Windows only).
  KvmService? kvm;
  KvmService? _kvm; // set before start so early saves aren't lost

  Future<void> _writes = Future.value();

  /// Saves one at a time, via a temp file + rename, so two quick saves can
  /// never interleave into a corrupt file.
  Future<void> _writeAtomic(File f, String content) {
    final next = _writes.then((_) async {
      final tmp = File('${f.path}.tmp');
      // Pairing keys live in here: only this user may read it (Linux in
      // particular leaves new files readable by everyone).
      if (!Platform.isWindows && !Platform.isIOS && !Platform.isAndroid) {
        await tmp.writeAsString('');
        try {
          await Process.run('chmod', ['600', tmp.path]);
        } on Object {
          // best effort
        }
      }
      await tmp.writeAsString(content, flush: true);
      // Windows: antivirus, OneDrive or the search indexer may hold the
      // file for a moment ("used by another process"). Try again, and as
      // a last resort write it in place: a failed save must never stop
      // the app from starting.
      for (var i = 0; ; i++) {
        try {
          await tmp.rename(f.path);
          return;
        } on FileSystemException {
          if (i >= 20) break;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      await f.writeAsString(content, flush: true);
      try {
        await tmp.delete();
      } on Object {
        // left behind: overwritten next time
      }
    });
    _writes = next.catchError((Object _) {});
    return next;
  }

  ChannelInputBackend? input;
  late File _kvmFile;

  /// Set by the UI to show the pairing code dialog.
  Future<bool> Function(PairingOffer)? askPairing;

  Future<void> init() async {
    final support = await getApplicationSupportDirectory();
    await support.create(recursive: true);
    _settingsFile = File('${support.path}/settings.json');
    Map<String, dynamic> s = {};
    if (await _settingsFile.exists()) {
      try {
        s = jsonDecode(
          await _settingsFile.readAsString(),
        ) as Map<String, dynamic>;
      } on Object {
        s = {};
      }
    }
    final rnd = Random.secure();
    id =
        s['id'] as String? ??
        List.generate(16, (_) => rnd.nextInt(16).toRadixString(16)).join();
    name = s['name'] as String? ?? _defaultName(id);
    autoAccept = s['autoAccept'] as bool? ?? false;
    automation = s['automation'] as bool? ?? false;
    downloadDir = s['downloadDir'] as String? ?? await _defaultDownloadDir();
    try {
      await Directory(downloadDir).create(recursive: true);
    } on Object {
      // The saved folder is gone (USB stick, network share…): use the default.
      downloadDir = await _defaultDownloadDir();
      await Directory(downloadDir).create(recursive: true);
    }
    try {
      await save();
    } on Object catch (e, st) {
      Health.instance.error('inställningar sparades inte: $e', st);
    }

    node = Node(
      id: id,
      name: name,
      downloadDir: downloadDir,
      onOffer: (o) async {
        // Only a paired device that proved who it is gets in by itself.
        if (autoAccept && o.verified) return true;
        final id = o.transfer.id;
        final c = Completer<bool>();
        pendingOffers[id] = (o, c);
        _offerChanges.add(null);
        final ask = askUser;
        if (ask == null) {
          c.complete(false);
        } else {
          unawaited(
            ask(o, c.future).then(
              (r) => c.isCompleted ? null : c.complete(r),
              onError: (Object _) => c.isCompleted ? null : c.complete(false),
            ),
          );
        }
        try {
          return await c.future;
        } finally {
          pendingOffers.remove(id);
          _offerChanges.add(null);
        }
      },
    );
    node.pairKey = (id) => _kvm?.pairs[id]?.key;
    node.idOf = (a) {
      for (final p in discovery.peers.values) {
        if (p.address == a) return p.id;
      }
      return null;
    };
    try {
      await node.start();
    } on SocketException {
      // Port taken (e.g. second instance): use any free port.
      node.port = 0;
      await node.start();
    }
    messenger = Messenger(
      myId: id,
      myName: () => name,
      file: File('${support.path}/messages.json'),
    );
    await messenger.load();
    node.onMessage = messenger.receive;
    discovery = Discovery(id: id, name: name, tcpPort: node.port);
    OfflineNetwork.instance.onNetworkChanged = () => discovery.rebind();
    try {
      await discovery.start();
    } on Object catch (e, st) {
      Health.instance.error('upptäckt: $e', st); // retries on its own
    }
    addresses = await localAddresses();
    Timer.periodic(const Duration(seconds: 10), (_) async {
      addresses = await localAddresses();
    });

    // Every device pairs and can watch/control other screens; only macOS
    // and Windows can also share their own mouse, keyboard and screen.
    _kvmFile = File('${support.path}/kvm.json');
    await _startKvm();
    final k = kvm;
    if (k != null) {
      k.onMessage = messenger.receive;
      messenger
        ..secureSend = k.sendSecure
        ..isPaired = k.isPaired;
    }

    // Never restart for an update in the middle of something.
    updates = UpdateService(
      isBusy: () =>
          node.transfers.any(
            (t) =>
                t.status == TransferStatus.running ||
                t.status == TransferStatus.waiting,
          ) ||
          (kvm != null &&
              (kvm!.role != KvmRole.idle ||
                  kvm!.watchers.isNotEmpty ||
                  kvm!.shared.isNotEmpty ||
                  kvm!.peersShowingWindows)) ||
          // Never restart while someone is using the computer (in any app):
          // only after 5 minutes without mouse or keyboard. Where that
          // can't be measured, only while our window is in the background.
          (_idleSeconds >= 0
              ? _idleSeconds < 300
              : WidgetsBinding.instance.lifecycleState ==
                    AppLifecycleState.resumed),
    );
    await updates.start();
    k?.onUpdateRequest = () => unawaited(updates.checkNow());
    // How long since anyone used this computer (for updates).
    Timer.periodic(const Duration(seconds: 30), (_) async {
      _idleSeconds = await input?.idleSeconds() ?? -1;
    });
  }

  late final UpdateService updates;

  Future<void> _startKvm() async {
    input = ChannelInputBackend.supported ? ChannelInputBackend() : null;
    final k = KvmService(
      myId: id,
      myName: name,
      myOs: Platform.operatingSystem,
      backend: input ?? NullInputBackend(),
      addressOf: (peer) => discovery.peers[peer]?.address,
      confirmPairing: (o) async => await askPairing?.call(o) ?? false,
      persist: _saveKvm,
      getClipboard: () async =>
          (await Clipboard.getData(Clipboard.kTextPlain))?.text,
      setClipboard: (t) => Clipboard.setData(ClipboardData(text: t)),
    );
    try {
      final j =
          jsonDecode(await _kvmFile.readAsString()) as Map<String, dynamic>;
      for (final p in (j['pairs'] as List? ?? [])) {
        final info = PairInfo.fromJson(p as Map<String, dynamic>);
        k.pairs[info.id] = info;
      }
      // 'active' is the single computer of older versions.
      final on =
          (j['enabled'] as List?)?.cast<String>() ??
          [if (j['active'] is String) j['active'] as String];
      k.enabled.addAll(on.where(k.pairs.containsKey).take(kMaxPeers));
      k.virtualMode = j['virtual'] as bool? ?? false;
      k.virtualMonitor = j['virtualMonitor'] as String?;
      k.virtualPeerChoice = j['virtualPeer'] as String?;
    } on Object {
      // first run
    }
    // On a Mac a stand-in display can be made in a moment, so it is only
    // there while a window goes over.
    k.standInsOnDemand = Platform.isMacOS;
    _kvm = k;
    k.appInfo = () => Health.instance.info;
    try {
      // A phone confirms what a computer asks with the fingerprint.
      if (PhoneUnlock.supported) {
        k.storeUnlockKey = PhoneUnlock.store;
        unawaited(
          PhoneUnlock.listenOnIphone(
            addressesOf: (pc) => {
              ?k.peer(pc).link?.remoteAddress,
              ?discovery.peers[pc]?.address,
            }.toList(),
            lockAll: k.lockComputers,
          ),
        );
      }
      if (Sensors.supported) {
        k.confirmWithOwner = (from, title, detail) => Sensors.confirm(
          title,
          '${k.pairs[from]?.name ?? 'En dator'}${detail.isEmpty ? '' : ': $detail'}',
        );
      }
      await k.start();
      ComputerUnlock.keepPhonesCurrent(k);
      if (Platform.isIOS) _keepLockTargets(k);
      kvm = k;
      try {
        await _applyAutomation();
      } on Object catch (e, st) {
        // Never worth losing the links over.
        Health.instance.error('automation: $e', st);
      }
      // Diagnostics for troubleshooting: kvm-status.json next to settings.
      final status = File('${_kvmFile.parent.path}/kvm-status.json');
      Timer.periodic(const Duration(seconds: 2), (_) async {
        try {
          final d = await k.diagnostics();
          // Whole file at once: readers never see it half written.
          final tmp = File('${status.path}.tmp');
          await tmp.writeAsString(
            const JsonEncoder.withIndent('  ').convert(d),
          );
          await tmp.rename(status.path);
        } on Object {
          // ignore
        }
      });
    } on Object {
      kvm = null; // port taken (second instance)
      _kvm = null;
    }
  }

  /// iPhone: where each computer was last seen, for "Lås dator" when it
  /// runs in the background without the app (ios/Runner/AppDelegate.swift
  /// BackgroundLock reads this, and the keys from kvm.json).
  void _keepLockTargets(KvmService k) {
    final file = File('${_kvmFile.parent.path}/lock-targets.json');
    final known = <String, List<String>>{};
    try {
      final j = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      for (final t in (j['targets'] as List? ?? [])) {
        final m = t as Map<String, dynamic>;
        known[m['id'] as String] = (m['addrs'] as List).cast<String>();
      }
    } on Object {
      // first time
    }
    var last = '';
    void look() {
      final targets = <Map<String, Object>>[];
      for (final p in k.pairs.values) {
        if (!const {'macos', 'windows', 'linux'}.contains(p.os)) continue;
        final now = <String>{
          ?k.peer(p.id).link?.remoteAddress.address,
          ?discovery.peers[p.id]?.address.address,
        };
        // Newest first, a few kept (home network, Tailscale, cable).
        final addrs = [...now, ...?known[p.id]]
            .where((a) => !a.contains(':'))
            .toSet()
            .take(4)
            .toList();
        known[p.id] = addrs;
        if (addrs.isNotEmpty) {
          targets.add({'id': p.id, 'name': p.name, 'addrs': addrs});
        }
      }
      final text = jsonEncode({'me': id, 'targets': targets});
      if (text == last) return;
      last = text;
      unawaited(_writeAtomic(file, text));
      unawaited(() async {
        // For iOS Tweaks: the derived lock key only (it can lock, not
        // connect or control). Empty when nothing is paired any more.
        final share = <Map<String, Object>>[];
        for (final t in targets) {
          final key = k.pairs[t['id']]?.key;
          if (key == null) continue;
          share.add({...t, 'lk': base64Encode(await KvmService.lockKey(key))});
        }
        try {
          final r = await const MethodChannel('omnidrop/unlock').invokeMethod(
            'lockShare',
            {'json': jsonEncode({'me': id, 'targets': share})},
          );
          if (r != true) Health.instance.error('lock-share.json: $r', StackTrace.current);
        } on Object catch (e) {
          Health.instance.error('lock-share.json: $e', StackTrace.current);
        }
      }());
    }

    look();
    Timer.periodic(const Duration(seconds: 15), (_) => look());
  }

  void _saveKvm() {
    final k = _kvm;
    if (k == null) return;
    unawaited(
      _writeAtomic(
        _kvmFile,
        jsonEncode({
          'enabled': k.enabledIds,
          'virtual': k.virtualMode,
          'virtualMonitor': k.virtualMonitor,
          'virtualPeer': k.virtualPeerChoice,
          'pairs': [for (final p in k.pairs.values) p.toJson()],
        }),
      ),
    );
  }

  Future<void> save() async {
    await _writeAtomic(
      _settingsFile,
      jsonEncode({
        'id': id,
        'name': name,
        'autoAccept': autoAccept,
        'automation': automation,
        'downloadDir': downloadDir,
      }),
    );
  }

  Future<void> rename(String n) async {
    name = n.trim().isEmpty ? name : n.trim();
    node.name = name;
    discovery.name = name;
    kvm?.myName = name;
    await save();
  }

  Future<void> setDownloadDir(String d) async {
    downloadDir = d;
    node.downloadDir = d;
    await Directory(d).create(recursive: true);
    await save();
  }

  /// Parses "1.2.3.4", "1.2.3.4:5000", "[::1]:5000" or a hostname.
  Future<(InternetAddress, int)> resolve(String input) async {
    var host = input.trim();
    var port = kTcpPort;
    final v6 = RegExp(r'^\[(.+)\]:(\d+)$').firstMatch(host);
    if (v6 != null) {
      host = v6.group(1)!;
      port = int.parse(v6.group(2)!);
    } else if (':'.allMatches(host).length == 1) {
      final i = host.lastIndexOf(':');
      port = int.parse(host.substring(i + 1));
      host = host.substring(0, i);
    }
    final addr =
        InternetAddress.tryParse(host) ??
        (await InternetAddress.lookup(host)).first;
    return (addr, port);
  }

  static String _defaultName(String id) {
    final tag = id.substring(0, 4).toUpperCase();
    if (Platform.isAndroid) return 'Android $tag';
    if (Platform.isIOS) return 'iPhone/iPad $tag';
    final h = Platform.localHostname.replaceAll(RegExp(r'\.local$'), '');
    return h.isEmpty || h == 'localhost'
        ? '${Platform.operatingSystem} $tag'
        : h;
  }

  static Future<String> _defaultDownloadDir() async {
    if (Platform.isAndroid) {
      return '/storage/emulated/0/Download/OmniDrop';
    }
    if (Platform.isIOS) {
      // Visible in the Files app thanks to UIFileSharingEnabled.
      return (await getApplicationDocumentsDirectory()).path;
    }
    final dl = await getDownloadsDirectory();
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '.';
    return '${dl?.path ?? '$home/Downloads'}${Platform.pathSeparator}OmniDrop';
  }
}

String fmtBytes(num b) {
  const u = ['B', 'KB', 'MB', 'GB', 'TB'];
  var i = 0;
  var v = b.toDouble();
  while (v >= 1024 && i < u.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(v < 10 && i > 0 ? 1 : 0)} ${u[i]}';
}
