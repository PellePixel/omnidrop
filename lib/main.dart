import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'app_state.dart';
import 'core/discovery.dart';
import 'core/transfer.dart';

final app = AppState();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await app.init();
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
          useMaterial3: true),
      home: const HomePage(),
    );
  }
}

bool get isDesktop => Platform.isMacOS || Platform.isWindows || Platform.isLinux;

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
    app.askUser = _askAccept;
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    super.dispose();
  }

  Future<bool> _askAccept(IncomingOffer o) async {
    final t = o.transfer;
    final res = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text('${t.peerName} vill skicka'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${t.title} · ${fmtBytes(t.totalBytes)}',
                style: Theme.of(c).textTheme.titleMedium),
            const SizedBox(height: 8),
            for (final f in t.files.take(6))
              Text('• ${f.relPath}  (${fmtBytes(f.size)})',
                  overflow: TextOverflow.ellipsis),
            if (t.files.length > 6) Text('… och ${t.files.length - 6} till'),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Neka')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Ta emot')),
        ],
      ),
    );
    return res ?? false;
  }

  // ------------------------------------------------------------------ send

  Future<void> _sendTo(InternetAddress addr, int port, String name,
      {bool folder = false}) async {
    final entries = <FileEntry>[];
    if (folder) {
      final dir = await FilePicker.getDirectoryPath();
      if (dir == null) return;
      final root = Directory(dir);
      final top = root.uri.pathSegments.where((s) => s.isNotEmpty).last;
      await for (final e in root.list(recursive: true, followLinks: false)) {
        if (e is File) {
          final rel = e.path.substring(dir.length).replaceAll('\\', '/');
          entries.add(FileEntry(
              relPath: '$top$rel', size: await e.length(), localPath: e.path));
        }
      }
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
              '${tmp.path}/${DateTime.now().microsecondsSinceEpoch}_${p.name}');
          final sink = f.openWrite();
          await sink.addStream(p.readAsByteStream());
          await sink.close();
          path = f.path;
        }
        entries.add(FileEntry(
            relPath: p.name, size: await File(path).length(), localPath: path));
      }
    }
    if (entries.isEmpty) return;
    app.node.send(addr, port, entries, peerName: name);
  }

  Future<void> _sendMenu(InternetAddress addr, int port, String name) async {
    if (!isDesktop) return _sendGuarded(addr, port, name);
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: const Text('Skicka filer'),
              onTap: () => Navigator.pop(c, 'files')),
          ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: const Text('Skicka en mapp'),
              onTap: () => Navigator.pop(c, 'folder')),
        ]),
      ),
    );
    if (choice != null) {
      await _sendGuarded(addr, port, name, folder: choice == 'folder');
    }
  }

  Future<void> _sendGuarded(InternetAddress addr, int port, String name,
      {bool folder = false}) async {
    try {
      await _sendTo(addr, port, name, folder: folder);
    } on Object catch (e) {
      _snack('Kunde inte välja filer: $e');
    }
  }

  Future<void> _connectByIp() async {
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
            helperText: 'Över internet: mottagaren måste öppna port 47821\n'
                '(port forwarding) eller ha IPv6.',
            helperMaxLines: 3,
          ),
          onSubmitted: (v) => Navigator.pop(c, v),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('Avbryt')),
          FilledButton(
              onPressed: () => Navigator.pop(c, ctrl.text),
              child: const Text('Välj filer')),
        ],
      ),
    );
    if (input == null || input.trim().isEmpty) return;
    try {
      final (addr, port) = await app.resolve(input);
      app.discovery.probe(addr);
      await _sendMenu(addr, port, input.trim());
    } on Object catch (e) {
      _snack('Ogiltig adress: $e');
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
            onSubmitted: (v) => Navigator.pop(c, v)),
        actions: [
          FilledButton(
              onPressed: () => Navigator.pop(c, ctrl.text),
              child: const Text('Spara')),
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
    return Scaffold(
      appBar: AppBar(
        title: const Text('OmniDrop'),
        actions: [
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
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        Icon(_osIcon(Platform.operatingSystem),
                            color: cs.primary),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(app.name,
                              style: Theme.of(context).textTheme.titleLarge),
                        ),
                        IconButton(
                            tooltip: 'Byt namn',
                            onPressed: _editName,
                            icon: const Icon(Icons.edit_outlined)),
                      ]),
                      const SizedBox(height: 4),
                      SelectableText(
                        app.addresses.isEmpty
                            ? 'Inget nätverk'
                            : 'Min adress: ${app.addresses.join('  ·  ')}'
                                '   (port ${app.node.port})',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 4),
                      Row(children: [
                        Expanded(
                          child: Text('Sparar i: ${app.downloadDir}',
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: cs.onSurfaceVariant)),
                        ),
                        if (isDesktop)
                          TextButton(
                              onPressed: _pickDownloadDir,
                              child: const Text('Ändra')),
                      ]),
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
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const _Header('Enheter i närheten'),
              if (peers.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Row(children: [
                    const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        'Letar… Öppna OmniDrop på en annan enhet i samma '
                        'nätverk, eller tryck "Via IP".',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ]),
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

  Widget _peerTile(Peer p) => Card(
        child: ListTile(
          leading: CircleAvatar(child: Icon(_osIcon(p.os))),
          title: Text(p.name),
          subtitle: Text('${p.address.address} · ${_osName(p.os)}'),
          trailing: const Icon(Icons.send),
          onTap: () => _sendMenu(p.address, p.port, p.name),
        ),
      );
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
    final running = t.status == TransferStatus.running ||
        t.status == TransferStatus.waiting;
    final arrow =
        t.direction == Direction.send ? Icons.north_east : Icons.south_west;
    String sub;
    switch (t.status) {
      case TransferStatus.waiting:
        sub = t.direction == Direction.send
            ? 'Väntar på att ${t.peerName} accepterar…'
            : 'Väntar på ditt svar…';
      case TransferStatus.running:
        final sp = t.speed;
        final eta = sp > 0 ? (t.totalBytes - t.bytesDone) / sp : 0;
        sub = '${fmtBytes(t.bytesDone)} av ${fmtBytes(t.totalBytes)} · '
            '${fmtBytes(sp)}/s · ${_fmtDur(eta.round())} kvar';
      case TransferStatus.done:
        final s = t.elapsed.inMilliseconds / 1000;
        sub = 'Klar · ${fmtBytes(t.totalBytes)} på ${s.toStringAsFixed(1)} s'
            '${s > 0 ? ' (${fmtBytes(t.totalBytes / s)}/s)' : ''}';
      case TransferStatus.failed:
        sub = 'Misslyckades: ${t.error ?? ''}  – skicka igen för att '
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
            Row(children: [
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
              if (running)
                IconButton(
                    tooltip: 'Avbryt',
                    onPressed: t.cancel,
                    icon: const Icon(Icons.close)),
              if (t.status == TransferStatus.done &&
                  t.savedTo != null &&
                  isDesktop)
                IconButton(
                  tooltip: 'Visa i mapp',
                  onPressed: () => _reveal(t.savedTo!),
                  icon: const Icon(Icons.folder_open_outlined),
                ),
            ]),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: LinearProgressIndicator(
                value: t.status == TransferStatus.waiting ? null : t.progress,
                color: t.status == TransferStatus.failed ? cs.error : null,
              ),
            ),
            const SizedBox(height: 6),
            Text(sub,
                style: TextStyle(
                    color: t.status == TransferStatus.failed
                        ? cs.error
                        : cs.onSurfaceVariant)),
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
        Process.run('explorer', ['/select,', path.replaceAll('/', '\\')]));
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
