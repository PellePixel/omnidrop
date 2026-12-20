import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse, PlatformDispatcher;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'app_state.dart';
import 'autostart.dart';
import 'chat_page.dart';
import 'health.dart';
import 'integration.dart';
import 'core/discovery.dart';
import 'core/secure_link.dart';
import 'core/transfer.dart';
import 'core/updater.dart';
import 'update_service.dart';
import 'kvm_page.dart';
import 'offline_page.dart';
import 'input_backend.dart';
import 'input_helper.dart';
import 'sensors.dart';
import 'unlock.dart';
import 'screen_view_page.dart';

final app = AppState();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await Health.instance.init();
  } on Object {
    // diagnostics only
  }
  // A normal close is recorded, so the next start can tell it from a crash.
  AppLifecycleListener(
    onExitRequested: () async {
      Health.instance.exiting('stängd');
      return AppExitResponse.exit;
    },
  );
  // Ended by the system or another program (logout, kill): not a crash.
  if (Platform.isMacOS || Platform.isLinux) {
    ProcessSignal.sigterm.watch().listen((_) {
      Health.instance.exiting('avslutad av systemet');
      exit(0);
    });
  }
  FlutterError.onError = (d) {
    Health.instance.error(d.exception, d.stack);
    FlutterError.presentError(d);
  };
  PlatformDispatcher.instance.onError = (e, st) {
    Health.instance.error(e, st);
    return true; // logged; keep running
  };
  try {
    await app.init();
  } on Object catch (e, st) {
    // Never a running app without a window: show it, even if part of the
    // start failed (that part is in the diagnostics).
    Health.instance.error('start: $e', st);
  }
  runApp(const OmniDropApp());
}

class OmniDropApp extends StatelessWidget {
  const OmniDropApp({super.key});

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF2F7DF6);
    return MaterialApp(
      title: 'OmniDrop',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: seed, useMaterial3: true),
      darkTheme: ThemeData(
        colorSchemeSeed: seed,
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

bool get isDesktop =>
    Platform.isMacOS || Platform.isWindows || Platform.isLinux;

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _subs = <StreamSubscription<void>>[];

  @override
  void initState() {
    super.initState();
    _subs
      ..add(app.node.changes.listen((_) => _refresh()))
      ..add(app.discovery.changes.listen((_) => _refresh()));
    final kvm = app.kvm;
    if (kvm != null) {
      _subs
        ..add(kvm.changes.listen((_) => _refresh()))
        // A computer wants this device as its extra screen: offer it, never
        // open it unasked (the user taps every time).
        ..add(kvm.extendRequests.listen(_offerExtend));
    }
    _subs
      ..add(app.messenger.changes.listen((_) => _refresh()))
      // A message from someone whose conversation isn't open: show it.
      ..add(
        app.messenger.received.listen((msg) {
          if (!mounted || app.messenger.isOpen(msg.peer)) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '${msg.peerName}: ${msg.text}',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              duration: const Duration(seconds: 6),
              action: SnackBarAction(
                label: 'Svara',
                onPressed: () => _openChat(msg.peer, msg.peerName),
              ),
            ),
          );
        }),
      );
    app.askUser = _askAccept;
    app.askPairing = _askPairing;
    if (Integration.supported) {
      final i = Integration(
        app: app,
        askApproval: _askIntegration,
        chooseAndSend: _sendPaths,
        entriesFromPaths: entriesFromPaths,
      );
      _integration = i;
      _subs.add(i.changes.listen((_) => _refresh()));
      unawaited(i.start());
    }
  }

  Integration? _integration;

  /// Another app on this Mac wants to use OmniDrop (asked once per app).
  Future<bool> _askIntegration(String appName, String? bundleId) async {
    if (!mounted) return false;
    final res = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text('”$appName” vill använda OmniDrop'),
        content: Text(
          'Appen vill kunna skicka filer och urklipp till dina enheter, '
          'se vilka enheter som finns och följa överföringar.'
          '${bundleId == null ? '\n\nAppen gick inte att identifiera, så du '
                    'tillfrågas varje gång.' : '\n\n($bundleId) Du kan ta '
                    'tillbaka det under Inställningar.'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Neka'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Tillåt'),
          ),
        ],
      ),
    );
    return res ?? false;
  }

  String? _extendOpen;
  final _extendOffered = <String, DateTime>{};

  void _offerExtend(String peerId) {
    if (_extendOpen != null || !mounted || ScreenViewPage.isOpen(peerId)) {
      return;
    }
    // Asked on every reconnect: once in a while is enough.
    final last = _extendOffered[peerId];
    final now = DateTime.now();
    if (last != null && now.difference(last).inMinutes < 10) return;
    _extendOffered[peerId] = now;
    final name = app.kvm?.pairs[peerId]?.name ?? 'Datorn';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('$name kan använda den här telefonen som extra skärm.'),
        duration: const Duration(seconds: 8),
        action: SnackBarAction(
          label: 'Visa',
          onPressed: () => _openExtend(peerId),
        ),
      ),
    );
  }

  Future<void> _openExtend(String peerId) async {
    // Already some computer's screen: one at a time.
    if (_extendOpen != null || !mounted || ScreenViewPage.isOpen(peerId)) {
      return;
    }
    _extendOpen = peerId;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => ScreenViewPage(app: app, peerId: peerId, extend: true),
      ),
    );
    _extendOpen = null;
  }

  /// One question at a time (two pairings or offers at once would stack
  /// dialogs), and it closes by itself after [limit] (the other side gave up
  /// or vanished).
  Future<void> _dialogs = Future.value();

  Future<bool?> _ask(
    Duration limit,
    WidgetBuilder builder, {
    Future<Object?>? closeWhen,
  }) {
    final done = Completer<bool?>();
    _dialogs = _dialogs.then((_) async {
      if (!mounted) return done.complete(null);
      var open = true;
      BuildContext? dialog;
      final t = Timer(limit, () {
        // Close this very dialog (not whatever page is on top by then).
        final c = dialog;
        if (open && c != null && c.mounted) Navigator.of(c).pop();
      });
      // Answered elsewhere (another app): this one goes away.
      unawaited(
        closeWhen?.then((_) {
          final c = dialog;
          if (open && c != null && c.mounted) Navigator.of(c).pop();
        }),
      );
      final r = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (c) {
          dialog = c;
          return builder(c);
        },
      );
      open = false;
      t.cancel();
      done.complete(r);
    });
    return done.future;
  }

  Future<bool> _askPairing(PairingOffer o) async {
    // Started by the other device: type its code (read from its screen).
    // A stranger on the network can't get past a click on "OK" here.
    if (o.incoming) return _askPairingCode(o);
    final res = await _ask(
      const Duration(minutes: 3),
      (c) => AlertDialog(
        scrollable: true,
        icon: const Icon(Icons.mouse_outlined),
        title: Text('Dela mus och tangentbord med ${o.peerName}?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (o.address.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  'Från ${o.address}',
                  style: TextStyle(color: Theme.of(c).colorScheme.outline),
                ),
              ),
            const Text('Kontrollera att samma kod visas på båda datorerna:'),
            const SizedBox(height: 16),
            Text(
              '${o.code.substring(0, 3)} ${o.code.substring(3)}',
              style: Theme.of(c).textTheme.displaySmall
                  ?.copyWith(fontWeight: FontWeight.bold, letterSpacing: 4),
            ),
            const SizedBox(height: 16),
            const Text(
              'Godkänn bara om koden stämmer. Den andra datorn kommer då kunna '
              'styra den här.',
              textAlign: TextAlign.center,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Avbryt'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Koden stämmer'),
          ),
        ],
      ),
    );
    return res ?? false;
  }

  Future<bool> _askPairingCode(PairingOffer o) async {
    final typed = TextEditingController();
    final res = await _ask(
      const Duration(minutes: 3),
      (c) => StatefulBuilder(
        builder: (c, set) {
          final digits = typed.text.replaceAll(RegExp(r'\D'), '');
          final ok = digits == o.code;
          return AlertDialog(
            scrollable: true,
            icon: const Icon(Icons.lock_outline),
            title: Text('${o.peerName} vill parkoppla'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (o.address.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'Från ${o.address}',
                      style: TextStyle(color: Theme.of(c).colorScheme.outline),
                    ),
                  ),
                const Text(
                  'Skriv koden som visas på den andra enheten. Den kan sedan '
                  'styra den här datorn och skicka filer hit.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: typed,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  textAlign: TextAlign.center,
                  maxLength: 7,
                  style: Theme.of(c).textTheme.headlineMedium
                      ?.copyWith(letterSpacing: 4),
                  decoration: const InputDecoration(hintText: '000 000'),
                  onChanged: (_) => set(() {}),
                  onSubmitted: (_) {
                    if (ok) Navigator.pop(c, true);
                  },
                ),
                if (digits.length == 6 && !ok)
                  Text(
                    'Koden stämmer inte. Har du inte själv startat det här: '
                    'avbryt.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Theme.of(c).colorScheme.error),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Avbryt'),
              ),
              FilledButton(
                onPressed: ok ? () => Navigator.pop(c, true) : null,
                child: const Text('Parkoppla'),
              ),
            ],
          );
        },
      ),
    );
    typed.dispose();
    return res ?? false;
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _integration?.dispose();
    super.dispose();
  }

  Future<bool> _askAccept(IncomingOffer o, Future<bool> decided) async {
    final t = o.transfer;
    final res = await _ask(
      closeWhen: decided,
      const Duration(minutes: 2),
      (c) => AlertDialog(
        scrollable: true,
        title: Text('${t.peerName} vill skicka'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!o.verified)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  'Ej verifierad: namnet kan vara påhittat '
                  '(${o.remote.address}). Ta bara emot om du väntar dig det.',
                  style: TextStyle(color: Theme.of(c).colorScheme.error),
                ),
              ),
            Text(
              '${t.title} · ${fmtBytes(t.totalBytes)}',
              style: Theme.of(c).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            for (final f in t.files.take(6))
              Text(
                '• ${f.relPath}  (${fmtBytes(f.size)})',
                overflow: TextOverflow.ellipsis,
              ),
            if (t.files.length > 6) Text('… och ${t.files.length - 6} till'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Neka'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Ta emot'),
          ),
        ],
      ),
    );
    return res ?? false;
  }

  // ------------------------------------------------------------------ send

  Future<void> _sendTo(
    InternetAddress addr,
    int port,
    String name, {
    bool folder = false,
  }) async {
    final entries = <FileEntry>[];
    if (folder) {
      final dir = await FilePicker.getDirectoryPath();
      if (dir == null) return;
      entries.addAll(await entriesFromPaths([dir]));
    } else {
      final picked = await FilePicker.pickFiles(
        darwinOptions: const DarwinOptions(copyMedia: false),
      );
      for (final p in picked) {
        var path = p.path;
        if (path == null) {
          // Content URI (Android) – stream it to a temp file without
          // loading it into memory.
          final tmp = await getTemporaryDirectory();
          final f = File(
            '${tmp.path}/${DateTime.now().microsecondsSinceEpoch}_${p.name}',
          );
          final sink = f.openWrite();
          await sink.addStream(p.readAsByteStream());
          await sink.close();
          path = f.path;
        }
        entries.add(
          FileEntry(
            relPath: p.name,
            size: await File(path).length(),
            localPath: path,
          ),
        );
      }
    }
    if (entries.isEmpty) return;
    app.node.send(addr, port, entries, peerName: name);
  }

  Future<void> _sendMenu(InternetAddress addr, int port, String name) async {
    if (Sensors.supported) return _phoneMenu(addr, port, name);
    if (!isDesktop) return _sendGuarded(addr, port, name);
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: const Text('Skicka filer'),
              onTap: () => Navigator.pop(c, 'files'),
            ),
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: const Text('Skicka en mapp'),
              onTap: () => Navigator.pop(c, 'folder'),
            ),
          ],
        ),
      ),
    );
    if (choice != null) {
      await _sendGuarded(addr, port, name, folder: choice == 'folder');
    }
  }

  /// Phone: files, or what its camera and NFC read, to [name].
  Future<void> _phoneMenu(InternetAddress addr, int port, String name) async {
    final has = await Sensors.has();
    if (!mounted) return;
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: const Text('Skicka filer'),
              onTap: () => Navigator.pop(c, 'files'),
            ),
            ListTile(
              leading: const Icon(Icons.document_scanner_outlined),
              title: const Text('Skanna dokument'),
              subtitle: Text('Med kameran, som PDF till $name'),
              onTap: () => Navigator.pop(c, 'scan'),
            ),
            if (has['nfcHardware'] == true)
              ListTile(
                leading: const Icon(Icons.nfc),
                title: const Text('Läs NFC-tagg'),
                subtitle: Text(
                  has['nfc'] == true
                      ? 'Innehållet skickas till $name'
                      : 'NFC är avstängt i telefonens inställningar',
                ),
                enabled: has['nfc'] == true,
                onTap: () => Navigator.pop(c, 'nfc'),
              ),
          ],
        ),
      ),
    );
    switch (choice) {
      case 'files':
        await _sendGuarded(addr, port, name);
      case 'scan':
        try {
          final paths = await Sensors.scanDocument();
          if (paths == null || paths.isEmpty) return;
          final entries = await entriesFromPaths(paths);
          if (entries.isNotEmpty) {
            app.node.send(addr, port, entries, peerName: name);
          }
        } on Object catch (e) {
          _snack('Kunde inte skanna: $e');
        }
      case 'nfc':
        await _readNfcTo(addr, port, name);
    }
  }

  Future<void> _readNfcTo(InternetAddress addr, int port, String name) async {
    final done = Sensors.readNfc();
    final cancelled = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) {
        void close(Object? _) {
          if (c.mounted) Navigator.of(c).pop(false);
        }

        done.then(close, onError: close);
        return AlertDialog(
          icon: const Icon(Icons.nfc, size: 40),
          title: const Text('Håll taggen mot telefonens baksida'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Avbryt'),
            ),
          ],
        );
      },
    );
    if (cancelled == true) {
      await Sensors.cancelNfc();
      return;
    }
    Map<String, Object?>? tag;
    try {
      tag = await done;
    } on Object catch (e) {
      _snack('NFC: $e');
      return;
    }
    if (tag == null) return;
    final text = Sensors.describeTag(tag);
    _snack('Läst. Ta bort telefonen från taggen. Skickar till $name …');
    String? id;
    for (final p in app.discovery.peers.values) {
      if (p.address == addr) id = p.id;
    }
    if (id == null) return _snack('Hittar inte $name');
    final m = await app.messenger.send(
      peer: id,
      peerName: name,
      address: addr,
      port: port,
      text: text,
    );
    _snack(
      m.failed
          ? 'Taggen lästes ($text) men kom inte fram till $name. ${m.why ?? ''}'
          : 'Skickat till $name: $text',
    );
  }

  Future<void> _sendGuarded(
    InternetAddress addr,
    int port,
    String name, {
    bool folder = false,
  }) async {
    try {
      await _sendTo(addr, port, name, folder: folder);
    } on Object catch (e) {
      _snack('Kunde inte välja filer: $e');
    }
  }

  // ----------------------------------------------------------------- paste

  static const _clipboard = MethodChannel('omnidrop/clipboard');

  static String get _copyHint {
    if (Platform.isMacOS) return 'Markera filer i Finder och tryck ⌘C först.';
    if (Platform.isWindows) {
      return 'Markera filer i Utforskaren och tryck Ctrl+C först.';
    }
    if (Platform.isLinux) {
      return 'Markera filer i filhanteraren och tryck Ctrl+C först.';
    }
    if (Platform.isIOS) {
      return 'Håll inne en fil i Filer eller en bild i Bilder och välj Kopiera.';
    }
    return 'Kopiera en fil eller bild i en annan app först.';
  }

  /// ⌘V / "Klistra in": sends files copied in Finder.
  Future<void> _paste() async {
    List<String> paths;
    try {
      paths = await _clipboard.invokeListMethod<String>('filePaths') ?? [];
    } on MissingPluginException {
      _snack('Klistra in stöds inte på den här enheten.');
      return;
    } on PlatformException catch (e) {
      _snack('Kunde inte läsa urklipp: ${e.message}');
      return;
    }
    if (paths.isEmpty) {
      _snack('Inga filer i urklipp. $_copyHint');
      return;
    }
    await _sendPaths(paths);
  }

  /// Asks which device gets [paths] (⌘V, the Services menu, other apps).
  Future<void> _sendPaths(List<String> paths) async {
    final List<FileEntry> entries;
    try {
      entries = await entriesFromPaths(paths);
    } on Object catch (e) {
      _snack('Kunde inte läsa filerna: $e');
      return;
    }
    if (entries.isEmpty) {
      _snack('Mapparna är tomma.');
      return;
    }
    if (!mounted) return;
    final total = entries.fold<int>(0, (a, f) => a + f.size);
    final what = paths.length == 1
        ? paths.first.split(RegExp(r'[/\\]')).last
        : '${paths.length} objekt';
    final peers = app.discovery.peers.values.toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    final choice = await showModalBottomSheet<Object>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                'Skicka $what (${fmtBytes(total)}) till:',
                style: Theme.of(c).textTheme.titleMedium,
              ),
            ),
            for (final p in peers)
              ListTile(
                leading: Icon(_osIcon(p.os)),
                title: Text(p.name),
                subtitle: Text(p.address.address),
                onTap: () => Navigator.pop(c, p),
              ),
            ListTile(
              leading: const Icon(Icons.lan_outlined),
              title: const Text('Annan enhet via IP…'),
              onTap: () => Navigator.pop(c, 'ip'),
            ),
          ],
        ),
      ),
    );
    if (choice is Peer) {
      app.node.send(
        choice.address,
        choice.port,
        entries,
        peerName: choice.name,
      );
    } else if (choice == 'ip') {
      final t = await _askIp();
      if (t != null) app.node.send(t.$1, t.$2, entries, peerName: t.$3);
    }
  }

  Future<void> _connectByIp() async {
    final t = await _askIp();
    if (t != null) await _sendMenu(t.$1, t.$2, t.$3);
  }

  Future<(InternetAddress, int, String)?> _askIp() async {
    final ctrl = TextEditingController();
    final input = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Skicka till IP-adress'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            hintText: '192.168.1.42  eller  85.12.3.4:47821',
            helperText:
                'Över internet: mottagaren måste öppna port 47821\n'
                '(port forwarding) eller ha IPv6.',
            helperMaxLines: 3,
          ),
          onSubmitted: (v) => Navigator.pop(c, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Avbryt'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, ctrl.text),
            child: const Text('Fortsätt'),
          ),
        ],
      ),
    );
    if (input == null || input.trim().isEmpty) return null;
    try {
      final (addr, port) = await app.resolve(input);
      app.discovery.probe(addr);
      return (addr, port, input.trim());
    } on Object catch (e) {
      _snack('Ogiltig adress: $e');
      return null;
    }
  }

  void _snack(String s) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  // -------------------------------------------------------------- settings

  Future<void> _editName() async {
    final ctrl = TextEditingController(text: app.name);
    final n = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Enhetens namn'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          onSubmitted: (v) => Navigator.pop(c, v),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(c, ctrl.text),
            child: const Text('Spara'),
          ),
        ],
      ),
    );
    if (n != null) {
      await app.rename(n);
      _refresh();
    }
  }

  Future<void> _pickDownloadDir() async {
    try {
      final d = await FilePicker.getDirectoryPath();
      if (d != null) {
        await app.setDownloadDir(d);
        _refresh();
      }
    } on Object catch (e) {
      _snack('Kunde inte välja mapp: $e');
    }
  }

  // -------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final peers = app.discovery.peers.values.toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyV, meta: true): _paste,
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): _paste,
      },
      child: Focus(autofocus: true, child: _scaffold(context, cs, peers)),
    );
  }

  Widget _scaffold(BuildContext context, ColorScheme cs, List<Peer> peers) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('OmniDrop'),
        actions: [
          IconButton(
            tooltip: Platform.isMacOS
                ? 'Klistra in filer (⌘V)'
                : isDesktop
                ? 'Klistra in filer (Ctrl+V)'
                : 'Klistra in filer',
            icon: const Icon(Icons.content_paste),
            onPressed: _paste,
          ),
          if (app.kvm != null)
            IconButton(
              tooltip: ChannelInputBackend.supported
                  ? 'Mus, tangentbord & skärm'
                  : 'Datorer – se och styra skärmar',
              icon: Icon(
                app.kvm!.connected ? Icons.mouse : Icons.mouse_outlined,
              ),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(builder: (_) => KvmPage(app: app)),
              ),
            ),
          IconButton(
            tooltip: 'Meddelanden',
            icon: Badge(
              isLabelVisible: app.messenger.totalUnread > 0,
              label: Text('${app.messenger.totalUnread}'),
              child: const Icon(Icons.forum_outlined),
            ),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => ConversationsPage(app: app),
              ),
            ),
          ),
          IconButton(
            tooltip: 'Utan router',
            icon: const Icon(Icons.wifi_tethering),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: (_) => const OfflinePage()),
            ),
          ),
          IconButton(
            tooltip: 'Sök igen',
            icon: const Icon(Icons.refresh),
            onPressed: () => app.discovery.sweep(),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _connectByIp,
        icon: const Icon(Icons.lan_outlined),
        label: const Text('Via IP'),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
            children: [
              if (app.kvm?.watchers.isNotEmpty ?? false) _sharingBanner(cs),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            _osIcon(Platform.operatingSystem),
                            color: cs.primary,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              app.name,
                              style: Theme.of(context).textTheme.titleLarge,
                            ),
                          ),
                          IconButton(
                            tooltip: 'Byt namn',
                            onPressed: _editName,
                            icon: const Icon(Icons.edit_outlined),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        app.addresses.isEmpty
                            ? 'Inget nätverk'
                            : 'Min adress: ${app.addresses.join('  ·  ')}'
                                  '   (port ${app.node.port})',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Sparar i: ${app.downloadDir}',
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                          ),
                          if (isDesktop)
                            TextButton(
                              onPressed: _pickDownloadDir,
                              child: const Text('Ändra'),
                            ),
                        ],
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Ta emot automatiskt'),
                        subtitle: const Text('Utan att fråga först'),
                        value: app.autoAccept,
                        onChanged: (v) async {
                          app.autoAccept = v;
                          await app.save();
                          _refresh();
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Låt program styra andra datorer'),
                        subtitle: const Text(
                          'Program på den här datorn (t.ex. Claude Code via '
                          'omnidrop-mcp) får se och använda skärmen på dina '
                          'parkopplade datorer. Bara härifrån, med en nyckel '
                          'som bara ditt konto kan läsa.',
                        ),
                        value: app.automation,
                        onChanged: (v) async {
                          await app.setAutomation(v);
                          _refresh();
                        },
                      ),
                      if (InputHelper.supported) const _InputHelperRow(),
                      if (ComputerUnlock.supported) _UnlockRow(app: app),
                      if (Autostart.supported) const _AutostartRow(),
                      const _UpdateRow(),
                      for (final e
                          in _integration?.apps.entries ??
                              const <MapEntry<String, bool>>[])
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(e.value ? Icons.link : Icons.link_off),
                          title: Text(_integration!.names[e.key] ?? e.key),
                          subtitle: Text(
                            e.value
                                ? 'Får använda OmniDrop'
                                : 'Nekad – frågar inte igen',
                          ),
                          trailing: TextButton(
                            onPressed: () => _integration!.forget(e.key),
                            child: Text(e.value ? 'Ta bort' : 'Glöm'),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const _Header('Enheter i närheten'),
              if (peers.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Row(
                    children: [
                      // Not a spinner: it would spin for hours when nobody
                      // is around, costing ~15 % CPU (and battery).
                      Icon(
                        Icons.wifi_find,
                        size: 20,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'Letar… Öppna OmniDrop på en annan enhet i samma '
                          'nätverk, eller tryck "Via IP".',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                      ),
                    ],
                  ),
                ),
              for (final p in peers) _peerTile(p),
              const SizedBox(height: 16),
              if (app.node.transfers.isNotEmpty) const _Header('Överföringar'),
              for (final t in app.node.transfers) _TransferCard(t),
            ],
          ),
        ),
      ),
    );
  }

  /// Always visible while another device sees this screen.
  Widget _sharingBanner(ColorScheme cs) {
    final kvm = app.kvm!;
    final who = kvm.watchers.map((id) => kvm.pairs[id]?.name ?? id).join(', ');
    return Card(
      color: cs.tertiaryContainer,
      child: ListTile(
        leading: Icon(Icons.screen_share, color: cs.onTertiaryContainer),
        title: Text(
          '$who ser och kan styra din skärm',
          style: TextStyle(color: cs.onTertiaryContainer),
        ),
        trailing: FilledButton(
          onPressed: kvm.stopSharing,
          child: const Text('Stoppa'),
        ),
      ),
    );
  }

  Widget _chatButton(String id, String name) {
    final n = app.messenger.unread[id] ?? 0;
    return IconButton(
      tooltip: 'Meddelanden',
      icon: Badge(
        isLabelVisible: n > 0,
        label: Text('$n'),
        child: const Icon(Icons.chat_bubble_outline),
      ),
      onPressed: () => _openChat(id, name),
    );
  }

  Future<void> _openChat(String id, String name) => Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => ChatPage(app: app, peerId: id, name: name),
    ),
  );

  Widget _peerTile(Peer p) {
    final paired = app.kvm?.pairs.containsKey(p.id) ?? false;
    final canShow = paired && (p.os == 'macos' || p.os == 'windows');
    return Card(
      child: ListTile(
        leading: CircleAvatar(child: Icon(_osIcon(p.os))),
        title: Text(p.name),
        subtitle: Text('${p.address.address} · ${_osName(p.os)}'),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (canShow)
              IconButton(
                tooltip: 'Visa och styra skärmen',
                icon: const Icon(Icons.screen_share_outlined),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => ScreenViewPage(app: app, peerId: p.id),
                  ),
                ),
              ),
            _chatButton(p.id, p.name),
            const Icon(Icons.send),
          ],
        ),
        onTap: () => _sendMenu(p.address, p.port, p.name),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );
}

class _TransferCard extends StatelessWidget {
  const _TransferCard(this.t);
  final Transfer t;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final running =
        t.status == TransferStatus.running ||
        t.status == TransferStatus.waiting;
    final arrow = t.direction == Direction.send
        ? Icons.north_east
        : Icons.south_west;
    String sub;
    switch (t.status) {
      case TransferStatus.waiting:
        sub = t.direction == Direction.send
            ? 'Väntar på att ${t.peerName} accepterar…'
            : 'Väntar på ditt svar…';
      case TransferStatus.running when t.retrying != null:
        sub =
            '${fmtBytes(t.bytesDone)} av ${fmtBytes(t.totalBytes)} · '
            'anslutningen bröts, fortsätter strax (${t.retrying})';
      case TransferStatus.running:
        final sp = t.speed;
        final eta = sp > 0 ? (t.totalBytes - t.bytesDone) / sp : 0;
        sub =
            '${fmtBytes(t.bytesDone)} av ${fmtBytes(t.totalBytes)} · '
            '${fmtBytes(sp)}/s · ${_fmtDur(eta.round())} kvar';
      case TransferStatus.done:
        final s = t.elapsed.inMilliseconds / 1000;
        sub =
            'Klar · ${fmtBytes(t.totalBytes)} på ${s.toStringAsFixed(1)} s'
            '${s > 0 ? ' (${fmtBytes(t.totalBytes / s)}/s)' : ''}';
      case TransferStatus.failed:
        sub =
            'Misslyckades: ${t.error ?? ''}  – skicka igen för att '
            'fortsätta där den slutade';
      case TransferStatus.declined:
        sub = 'Nekad';
      case TransferStatus.cancelled:
        sub = 'Avbruten';
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(arrow, size: 18, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${t.title}  ${t.direction == Direction.send ? '→' : '←'} '
                    '${t.peerName}',
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                // An incoming offer is answered in its dialog, not here.
                if (running &&
                    !(t.direction == Direction.receive &&
                        t.status == TransferStatus.waiting))
                  IconButton(
                    tooltip: 'Avbryt',
                    onPressed: t.cancel,
                    icon: const Icon(Icons.close),
                  ),
                if (t.status == TransferStatus.done &&
                    t.savedTo != null &&
                    isDesktop)
                  IconButton(
                    tooltip: 'Visa i mapp',
                    onPressed: () => _reveal(t.savedTo!),
                    icon: const Icon(Icons.folder_open_outlined),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: LinearProgressIndicator(
                value: t.status == TransferStatus.waiting ? null : t.progress,
                color: t.status == TransferStatus.failed ? cs.error : null,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              sub,
              style: TextStyle(
                color: t.status == TransferStatus.failed
                    ? cs.error
                    : cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void _reveal(String path) {
  if (Platform.isMacOS) {
    unawaited(Process.run('open', ['-R', path]));
  } else if (Platform.isWindows) {
    unawaited(
      Process.run('explorer', ['/select,', path.replaceAll('/', '\\')]),
    );
  } else if (Platform.isLinux) {
    unawaited(Process.run('xdg-open', [File(path).parent.path]));
  }
}

String _fmtDur(int s) {
  if (s < 60) return '$s s';
  if (s < 3600) return '${s ~/ 60} min ${s % 60} s';
  return '${s ~/ 3600} h ${(s % 3600) ~/ 60} min';
}

IconData _osIcon(String os) => switch (os) {
  'android' => Icons.phone_android,
  'ios' => Icons.phone_iphone,
  'macos' => Icons.laptop_mac,
  'windows' => Icons.laptop_windows,
  'linux' => Icons.computer,
  _ => Icons.devices,
};

String _osName(String os) => switch (os) {
  'android' => 'Android',
  'ios' => 'iOS',
  'macos' => 'macOS',
  'windows' => 'Windows',
  'linux' => 'Linux',
  _ => os,
};

/// Turns file and folder paths into transfer entries. Folders keep their
/// structure under their own name.
Future<List<FileEntry>> entriesFromPaths(List<String> paths) async {
  final out = <FileEntry>[];
  for (final raw in paths) {
    final path = raw.endsWith(Platform.pathSeparator) && raw.length > 1
        ? raw.substring(0, raw.length - 1)
        : raw;
    final name = path.split(Platform.pathSeparator).last;
    final type = await FileSystemEntity.type(path, followLinks: true);
    if (type == FileSystemEntityType.directory) {
      await for (final e in Directory(
        path,
      ).list(recursive: true, followLinks: false)) {
        if (e is File) {
          final rel = e.path.substring(path.length).replaceAll('\\', '/');
          out.add(
            FileEntry(
              relPath: '$name$rel',
              size: await e.length(),
              localPath: e.path,
            ),
          );
        }
      }
    } else if (type == FileSystemEntityType.file) {
      out.add(
        FileEntry(
          relPath: name,
          size: await File(path).length(),
          localPath: path,
        ),
      );
    }
  }
  return out;
}

/// "Version 1.0.N · Senaste versionen" plus update progress and actions.
class _UpdateRow extends StatelessWidget {
  const _UpdateRow();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final updates = app.updates;
    return StreamBuilder<void>(
      stream: updates.changes,
      builder: (context, _) {
        final u = updates.updater;
        final latest = u?.latest;
        final String status;
        Widget? action;
        if (!UpdateService.supported) {
          status = Platform.isMacOS
              ? 'Mac-appen uppdateras när den byggs om'
              : 'Uppdateras via App Store-vägen';
        } else if (u == null) {
          status = 'Automatiska uppdateringar finns i versioner från GitHub';
        } else {
          switch (u.state) {
            case UpdateState.idle:
              status = 'Söker efter uppdateringar automatiskt';
            case UpdateState.checking:
              status = 'Söker efter uppdatering…';
            case UpdateState.upToDate:
              status = 'Senaste versionen';
            case UpdateState.downloading:
              status =
                  'Hämtar ${latest?.tag ?? 'uppdatering'}… '
                  '${(u.progress * 100).round()} %';
            case UpdateState.ready:
              status = Platform.isAndroid
                  ? '${latest?.tag} är hämtad'
                  : '${latest?.tag} installeras när du inte använder '
                        'musdelning eller skickar filer';
              action = FilledButton.tonal(
                onPressed: () async {
                  final err = await updates.applyNow();
                  if (err != null && context.mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text(err)));
                    unawaited(updates.checkNow());
                  }
                },
                child: Text(Platform.isAndroid ? 'Installera' : 'Uppdatera nu'),
              );
            case UpdateState.failed:
              status = 'Kunde inte uppdatera: ${u.error}';
          }
          action ??= TextButton(
            onPressed:
                u.state == UpdateState.checking ||
                    u.state == UpdateState.downloading
                ? null
                : updates.checkNow,
            child: const Text('Sök nu'),
          );
        }
        return Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(
            children: [
              Icon(
                Icons.system_update_alt,
                size: 18,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Version $appVersion · $status',
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
              ?action,
            ],
          ),
        );
      },
    );
  }
}

/// "Starta när jag loggar in" (off until the user turns it on).
class _AutostartRow extends StatefulWidget {
  const _AutostartRow();

  @override
  State<_AutostartRow> createState() => _AutostartRowState();
}

class _AutostartRowState extends State<_AutostartRow> {
  bool? _on;

  @override
  void initState() {
    super.initState();
    Autostart.isOn().then((v) {
      if (mounted) setState(() => _on = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Starta när jag loggar in'),
      subtitle: const Text('Så att OmniDrop alltid är igång'),
      value: _on ?? false,
      onChanged: _on == null
          ? null
          : (v) async {
              final err = await Autostart.set(v);
              if (!mounted) return;
              if (err != null) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text('Gick inte: $err')));
              }
              final now = await Autostart.isOn();
              if (mounted) setState(() => _on = now);
            },
    );
  }
}

/// Windows: let the other computer also use windows running as
/// administrator (an elevated helper, set up once with the user's consent).
class _InputHelperRow extends StatefulWidget {
  const _InputHelperRow();

  @override
  State<_InputHelperRow> createState() => _InputHelperRowState();
}

class _InputHelperRowState extends State<_InputHelperRow> {
  bool _on = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(
      InputHelper.running().then((v) {
        if (mounted) setState(() => _on = v);
      }),
    );
  }

  @override
  Widget build(BuildContext context) => SwitchListTile(
    contentPadding: EdgeInsets.zero,
    title: const Text('Styr även administratörsfönster'),
    subtitle: const Text(
      'Låter de andra datorerna (och program som styr den här) använda '
      'fönster som körs som administratör, t.ex. installationsprogram. '
      'En liten hjälpare med administratörsrätt skickar då musen och '
      'tangenterna. Windows frågar en gång.',
    ),
    value: _on,
    onChanged: _busy
        ? null
        : (v) async {
            setState(() => _busy = true);
            if (v) {
              await InputHelper.install();
            } else {
              await InputHelper.uninstall();
            }
            final now = await InputHelper.running();
            if (mounted) {
              setState(() {
                _busy = false;
                _on = now;
              });
            }
          },
  );
}

/// Windows: sign in with the phone's fingerprint (a tile on the sign-in
/// screen; the password stays encrypted with a key only the phone has).
class _UnlockRow extends StatefulWidget {
  const _UnlockRow({required this.app});
  final AppState app;

  @override
  State<_UnlockRow> createState() => _UnlockRowState();
}

class _UnlockRowState extends State<_UnlockRow> {
  static String _os() => Platform.isMacOS ? 'Macen' : 'Windows';

  String? _with = ComputerUnlock.configuredWith();
  bool _busy = false;
  String? _msg;

  Future<void> _setUp() async {
    final kvm = widget.app.kvm;
    if (kvm == null) return;
    final phones = [
      for (final id in kvm.enabledIds)
        if (kvm.peer(id).connected &&
            (kvm.pairs[id]?.os == 'android' || kvm.pairs[id]?.os == 'ios'))
          id,
    ];
    if (phones.isEmpty) {
      setState(
        () => _msg = 'Ingen telefon ansluten. Öppna OmniDrop på telefonen.',
      );
      return;
    }
    var phone = phones.first;
    final pw = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => AlertDialog(
          title: Text('Lås upp ${_os()} med telefonen'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (phones.length > 1)
                DropdownButton<String>(
                  value: phone,
                  items: [
                    for (final id in phones)
                      DropdownMenuItem(
                        value: id,
                        child: Text(kvm.pairs[id]?.name ?? id),
                      ),
                  ],
                  onChanged: (v) => set(() => phone = v ?? phone),
                ),
              Text(
                '${Platform.isMacOS ? 'Skriv lösenordet du loggar in på Macen med.' : 'Skriv lösenordet till ditt Microsoft-konto (eller Windows-kontot om du inte har något), inte PIN-koden.'} Det sparas '
                'bara krypterat, med en nyckel som bara telefonen har och '
                'bara lämnar ut när du bekräftar med fingret. Bekräfta sedan '
                'på telefonen.',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: pw,
                obscureText: true,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: Platform.isMacOS
                      ? 'Macens lösenord'
                      : 'Lösenord (inte PIN-kod)',
                ),
                onSubmitted: (_) => Navigator.pop(c, true),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Avbryt'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Fortsätt'),
            ),
          ],
        ),
      ),
    );
    final password = pw.text;
    pw.dispose();
    if (ok != true || password.isEmpty) return;
    setState(() {
      _busy = true;
      _msg = 'Bekräfta med fingret på telefonen…';
    });
    final err = await ComputerUnlock.setUp(kvm, phone, password);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _with = ComputerUnlock.configuredWith();
      _msg =
          err ??
          'Klart. Lås datorn (${Platform.isMacOS ? '⌃⌘Q' : 'Windows+L'}) så '
              'frågar den telefonen.';
    });
  }

  Future<void> _remove() async {
    setState(() => _busy = true);
    await ComputerUnlock.remove();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _with = ComputerUnlock.configuredWith();
      _msg = null;
    });
  }

  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.fingerprint),
    title: Text('Lås upp ${_os()} med telefonen'),
    subtitle: Text(
      _msg ??
          (_with == null
              ? 'När skärmen är låst kommer frågan upp på telefonen: bekräfta '
                    'med fingret i stället för att skriva lösenordet.'
              : 'På, med $_with. Frågan kommer upp när skärmen låses.'),
    ),
    trailing: _busy
        ? const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : _with == null
        ? FilledButton.tonal(onPressed: _setUp, child: const Text('Sätt upp'))
        : TextButton(onPressed: _remove, child: const Text('Ta bort')),
  );
}
