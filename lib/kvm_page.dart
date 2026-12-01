import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import 'app_state.dart';
import 'core/discovery.dart';
import 'core/kvm.dart';
import 'input_backend.dart';

/// "Mus & tangentbord": pair with another computer and arrange its screens.
class KvmPage extends StatefulWidget {
  const KvmPage({super.key, required this.app});
  final AppState app;

  @override
  State<KvmPage> createState() => _KvmPageState();
}

class _KvmPageState extends State<KvmPage> {
  final _subs = <StreamSubscription<void>>[];
  bool _busy = false;
  String? _error;
  Timer? _permTimer;

  KvmService get kvm => widget.app.kvm!;

  @override
  void initState() {
    super.initState();
    _subs
      ..add(kvm.changes.listen((_) => _refresh()))
      ..add(widget.app.discovery.changes.listen((_) => _refresh()));
    // While waiting for macOS permission, keep checking.
    _permTimer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _permTimer?.cancel();
    super.dispose();
  }

  Future<void> _pair(Peer p) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await kvm.pairWith(p.id, p.address, 'right');
    } on Object catch (e) {
      _error = '$e'.replaceFirst('SocketException: ', '');
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pair = kvm.activePair;
    return Scaffold(
      appBar: AppBar(title: const Text('Mus & tangentbord')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (!kvm.nativeReady) _permissionCard(cs),
              if (pair == null) ..._pairList(cs) else ..._linked(cs, pair),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(_error!, style: TextStyle(color: cs.error)),
                ),
              const SizedBox(height: 24),
              Text(
                'Så funkar det: dra musen över kanten mot den andra datorns '
                'skärm så tar den över, med tangentbord och urklipp. '
                'Kortkommandon följer med: ⌘C på Macen blir Ctrl+C på '
                'Windows och tvärtom.\n\n'
                'Tryck Esc tre gånger snabbt för att alltid ta tillbaka musen.',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showUseSettings() {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          Platform.isMacOS
              ? 'Placeringen styrs nu från Systeminställningar → Skärmar.'
              : 'Placeringen styrs nu från Inställningar → System → Bildskärm.',
        ),
      ),
    );
  }

  Widget _permissionCard(ColorScheme cs) => Card(
    color: cs.errorContainer,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'OmniDrop behöver behörighet',
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(color: cs.onErrorContainer),
          ),
          const SizedBox(height: 8),
          Text(
            Platform.isMacOS
                ? 'Slå på OmniDrop under Systeminställningar → Integritet '
                      'och säkerhet → Hjälpmedel. Det krävs för att läsa och '
                      'styra musen och tangentbordet.\n\nHar du nyss '
                      'uppdaterat appen? Ta då bort OmniDrop ur listan med "–" '
                      'och lägg till den igen.'
                : 'Kunde inte starta mus- och tangentbordsdelning.',
            style: TextStyle(color: cs.onErrorContainer),
          ),
          if (Platform.isMacOS) ...[
            const SizedBox(height: 12),
            FilledButton(
              onPressed: () => widget.app.input?.requestPermission(),
              child: const Text('Öppna inställningar'),
            ),
          ],
        ],
      ),
    ),
  );

  List<Widget> _pairList(ColorScheme cs) {
    final computers = widget.app.discovery.peers.values
        .where((p) => p.os == 'macos' || p.os == 'windows')
        .toList();
    return [
      Text(
        'Välj en dator att dela mus och tangentbord med',
        style: Theme.of(context).textTheme.titleMedium,
      ),
      const SizedBox(height: 4),
      Text(
        'Båda datorerna visar en kod. Kontrollera att den är samma och godkänn '
        'på båda. Efter det är de ihopkopplade för gott.',
        style: TextStyle(color: cs.onSurfaceVariant),
      ),
      const SizedBox(height: 12),
      if (computers.isEmpty)
        Text(
          'Letar… Starta OmniDrop på den andra datorn (samma nätverk).',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      for (final p in computers)
        Card(
          child: ListTile(
            leading: Icon(
              p.os == 'macos' ? Icons.laptop_mac : Icons.laptop_windows,
            ),
            title: Text(p.name),
            subtitle: Text(p.address.address),
            trailing: _busy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : FilledButton.tonal(
                    onPressed: () => _pair(p),
                    child: kvm.pairs.containsKey(p.id)
                        ? const Text('Använd')
                        : const Text('Koppla ihop'),
                  ),
          ),
        ),
      if (kvm.pairs.isNotEmpty) ...[
        const SizedBox(height: 12),
        for (final p in kvm.pairs.values)
          if (!computers.any((c) => c.id == p.id))
            ListTile(
              leading: const Icon(Icons.link),
              title: Text(p.name),
              subtitle: const Text('Ihopkopplad, inte i närheten just nu'),
              trailing: TextButton(
                onPressed: () => kvm.setActive(p.id),
                child: const Text('Använd'),
              ),
            ),
      ],
    ];
  }

  List<Widget> _linked(ColorScheme cs, PairInfo pair) {
    final (label, color) = switch ((kvm.connected, kvm.role)) {
      (false, _) => (kvm.status ?? 'Ansluter…', cs.onSurfaceVariant),
      (true, KvmRole.controlling) => ('Du styr ${pair.name}', cs.primary),
      (true, KvmRole.controlled) => (
        '${pair.name} styr den här datorn',
        cs.primary,
      ),
      (true, KvmRole.idle) => ('Ansluten till ${pair.name}', Colors.green),
    };
    return [
      if (kvm.connected && !kvm.peerReady)
        Card(
          color: cs.errorContainer,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              pair.os == 'macos'
                  ? 'Musen kan inte gå över än: ${pair.name} saknar behörighet. '
                        'Öppna OmniDrop på Macen → musikonen → Öppna '
                        'inställningar, och slå på OmniDrop under Hjälpmedel.'
                  : 'Musen kan inte gå över än: OmniDrop på ${pair.name} kan '
                        'inte styra musen. Starta om OmniDrop där.',
              style: TextStyle(color: cs.onErrorContainer),
            ),
          ),
        ),
      Row(
        children: [
          Icon(Icons.circle, size: 12, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(label, style: Theme.of(context).textTheme.titleMedium),
          ),
        ],
      ),
      const SizedBox(height: 16),
      Text(
        'Dra ${pair.name} dit den står på ditt skrivbord:',
        style: TextStyle(color: cs.onSurfaceVariant),
      ),
      const SizedBox(height: 8),
      _Arrangement(
        mine: kvm.myScreens,
        theirs: kvm.peerScreens,
        side: pair.side,
        start: pair.start,
        end: pair.end,
        myLabel: widget.app.name,
        theirLabel: pair.name,
        onLayout: kvm.virtualRect != null
            ? (_, _, _) async => _showUseSettings()
            : kvm.setLayout,
      ),
      const SizedBox(height: 16),
      _VirtualCard(kvm: kvm, input: widget.app.input, peerName: pair.name),
      const SizedBox(height: 16),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: () => kvm.setActive(null),
            icon: const Icon(Icons.pause),
            label: const Text('Stäng av'),
          ),
          TextButton.icon(
            onPressed: () => kvm.forget(pair.id),
            icon: const Icon(Icons.link_off),
            label: const Text('Glöm enheten'),
          ),
        ],
      ),
    ];
  }
}

/// Our desktop plus the other computer's, at true relative size. Drag the
/// other one anywhere along any edge; it snaps to aligned positions.
class _Arrangement extends StatefulWidget {
  const _Arrangement({
    required this.mine,
    required this.theirs,
    required this.side,
    required this.start,
    required this.end,
    required this.myLabel,
    required this.theirLabel,
    required this.onLayout,
  });

  final List<List<double>> mine;
  final List<List<double>> theirs;
  final String side;
  final double start;
  final double end;
  final String myLabel;
  final String theirLabel;
  final Future<void> Function(String side, double start, double end) onLayout;

  @override
  State<_Arrangement> createState() => _ArrangementState();
}

class _ArrangementState extends State<_Arrangement> {
  static const _height = 300.0;

  /// While dragging: the other desktop's rect in OUR desktop units.
  Rect? _drag;

  /// View transform frozen during a drag so nothing jumps around.
  (double, Offset)? _frozen;

  static Rect _bounds(List<List<double>> s) {
    if (s.isEmpty) return const Rect.fromLTWH(0, 0, 1600, 1000);
    var r = Rect.fromLTWH(s[0][0], s[0][1], s[0][2], s[0][3]);
    for (final x in s.skip(1)) {
      r = r.expandToInclude(Rect.fromLTWH(x[0], x[1], x[2], x[3]));
    }
    return r;
  }

  /// The other desktop in our units, from side + span.
  Rect _peerRect(Rect mb, Rect tb, String side, double start, double end) {
    final aspect = tb.width / tb.height;
    switch (side) {
      case 'left' || 'right':
        final h = (end - start) * mb.height;
        final w = h * aspect;
        final y = mb.top + start * mb.height;
        return Rect.fromLTWH(side == 'right' ? mb.right : mb.left - w, y, w, h);
      default:
        final w = (end - start) * mb.width;
        final h = w / aspect;
        final x = mb.left + start * mb.width;
        return Rect.fromLTWH(
          x,
          side == 'bottom' ? mb.bottom : mb.top - h,
          w,
          h,
        );
    }
  }

  /// Nearest side + span for a freely dragged rect, keeping its size.
  (String, double, double) _snap(Rect mb, Rect r) {
    final v = r.center - mb.center;
    final nx = v.dx / ((mb.width + r.width) / 2);
    final ny = v.dy / ((mb.height + r.height) / 2);
    final side = nx.abs() > ny.abs()
        ? (nx > 0 ? 'right' : 'left')
        : (ny > 0 ? 'bottom' : 'top');
    final vertical = side == 'left' || side == 'right';
    final edge = vertical ? mb.height : mb.width;
    final len = (vertical ? r.height : r.width) / edge;
    var start = ((vertical ? r.top - mb.top : r.left - mb.left)) / edge;
    // Magnetic positions: aligned at start, centred, aligned at end.
    for (final t in [0.0, (1 - len) / 2, 1 - len]) {
      if ((start - t).abs() < 0.04) start = t;
    }
    // Always keep at least 10 % of the edges touching.
    start = start.clamp(-len + 0.1, 0.9);
    return (side, start, start + len);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final mb = _bounds(widget.mine), tb = _bounds(widget.theirs);
        final placed = _peerRect(mb, tb, widget.side, widget.start, widget.end);
        final peer = _drag ?? placed;

        // Fit both desktops (plus room to drag) into the view.
        final (scale, origin) =
            _frozen ??
            (() {
              final all = mb
                  .expandToInclude(placed)
                  .inflate(max(placed.width, placed.height) * 0.15);
              final sc = min(w / all.width, _height / all.height);
              final off = Offset(
                (w - all.width * sc) / 2 - all.left * sc,
                (_height - all.height * sc) / 2 - all.top * sc,
              );
              return (sc, off);
            })();
        Rect toView(Rect r) => Rect.fromLTWH(
          r.left * scale + origin.dx,
          r.top * scale + origin.dy,
          r.width * scale,
          r.height * scale,
        );

        Widget screensOf(
          List<List<double>> screens,
          Rect b,
          Rect area,
          bool mineSide,
          String label,
        ) {
          // Peer screens are drawn in their own units, fitted into [area].
          final k = area.width / b.width;
          final list = screens.isEmpty
              ? [
                  [b.left, b.top, b.width, b.height],
                ]
              : screens;
          return Positioned.fromRect(
            rect: area,
            child: Stack(
              children: [
                for (final s in list)
                  Positioned(
                    left: (s[0] - b.left) * k,
                    top: (s[1] - b.top) * k,
                    width: s[2] * k,
                    height: s[3] * k,
                    child: Container(
                      margin: const EdgeInsets.all(1.5),
                      decoration: BoxDecoration(
                        color: mineSide
                            ? cs.primaryContainer
                            : cs.tertiaryContainer,
                        border: Border.all(
                          color: mineSide ? cs.primary : cs.tertiary,
                          width: 2,
                        ),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        '${s[2].round()}×${s[3].round()}',
                        style: TextStyle(
                          fontSize: 10,
                          color: mineSide
                              ? cs.onPrimaryContainer
                              : cs.onTertiaryContainer,
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 4,
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: mineSide
                          ? cs.onPrimaryContainer
                          : cs.onTertiaryContainer,
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        final peerView = toView(peer);
        return Container(
          height: _height,
          clipBehavior: Clip.hardEdge,
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Stack(
            children: [
              screensOf(widget.mine, mb, toView(mb), true, widget.myLabel),
              screensOf(widget.theirs, tb, peerView, false, widget.theirLabel),
              Positioned.fromRect(
                rect: peerView,
                child: MouseRegion(
                  cursor: _drag == null
                      ? SystemMouseCursors.grab
                      : SystemMouseCursors.grabbing,
                  child: GestureDetector(
                    onPanStart: (_) => setState(() {
                      _frozen = (scale, origin);
                      _drag = placed;
                    }),
                    onPanUpdate: (d) => setState(() {
                      _drag = (_drag ?? placed).shift(d.delta / scale);
                    }),
                    onPanEnd: (_) {
                      final r = _drag ?? placed;
                      final (side, s0, e0) = _snap(mb, r);
                      setState(() {
                        _drag = null;
                        _frozen = null;
                      });
                      widget.onLayout(side, s0, e0);
                    },
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Lets the other computer show up as a real display in the OS settings.
class _VirtualCard extends StatefulWidget {
  const _VirtualCard({
    required this.kvm,
    required this.input,
    required this.peerName,
  });
  final KvmService kvm;
  final ChannelInputBackend? input;
  final String peerName;

  @override
  State<_VirtualCard> createState() => _VirtualCardState();
}

class _VirtualCardState extends State<_VirtualCard> {
  List<Map<String, dynamic>> _monitors = [];
  bool _driverInstalled = false;
  String? _installing; // progress text while the driver installs

  @override
  void initState() {
    super.initState();
    if (Platform.isWindows) unawaited(_loadMonitors());
  }

  Future<void> _loadMonitors() async {
    final m = await widget.kvm.backend.monitors();
    final installed = await widget.input?.vddInstalled() ?? false;
    if (mounted) {
      setState(() {
        _monitors = m;
        _driverInstalled = installed;
      });
    }
  }

  /// One click: elevated install of the bundled driver, sized like the
  /// other computer, then switch the feature on.
  Future<void> _installDriver() async {
    final input = widget.input;
    if (input == null) return;
    final peer = widget.kvm.peerScreens;
    var w = 0.0, h = 0.0;
    for (final s in peer) {
      w = max(w, s[0] + s[2]);
      h = max(h, s[1] + s[3]);
    }
    setState(() => _installing = 'Godkänn i Windows-rutorna som dyker upp…');
    try {
      if (!await input.vddInstall(w.round(), h.round())) {
        setState(() => _installing = null);
        return; // UAC declined
      }
      final code = await input.vddWait();
      if (code == 1) {
        var detail = '';
        try {
          final log = File('${Platform.environment['TEMP']}\\omnidrop-vdd.log')
              .readAsLinesSync()
              .where((l) => l.trim().isNotEmpty);
          detail = log.isEmpty ? '' : ': ${log.last}';
        } on Object {
          // no log
        }
        _snack('Installationen misslyckades$detail');
      } else {
        setState(() => _installing = 'Startar den virtuella skärmen…');
        String? mon;
        for (var i = 0; i < 20 && mon == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          await _loadMonitors();
          mon = _suggested;
        }
        if (mon != null) await widget.kvm.setVirtualMode(true, monitor: mon);
        if (code == 2) _snack('Klart! Starta om datorn om skärmen inte syns.');
      }
    } on Object catch (e) {
      _snack('Installationen misslyckades: $e');
    }
    if (mounted) setState(() => _installing = null);
  }

  Future<void> _uninstallDriver() async {
    final input = widget.input;
    if (input == null) return;
    await widget.kvm.setVirtualMode(false);
    if (await input.vddUninstall()) {
      await input.vddWait();
    }
    await _loadMonitors();
  }

  void _snack(String t) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));
  }

  /// A monitor that looks like it comes from a virtual display driver.
  String? get _suggested {
    for (final m in _monitors) {
      final a = '${m['adapter']}'.toLowerCase();
      if (a.contains('virtual') || a.contains('vdd') || a.contains('idd')) {
        return m['device'] as String;
      }
    }
    return null;
  }

  void _open(String url) {
    if (Platform.isMacOS) {
      unawaited(Process.run('open', [url]));
    } else if (Platform.isWindows) {
      unawaited(Process.run('cmd', ['/c', 'start', '', url]));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final kvm = widget.kvm;
    final on = kvm.virtualMode;
    final mac = Platform.isMacOS;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                mac
                    ? 'Visa ${widget.peerName} i Systeminställningar → Skärmar'
                    : 'Använd en virtuell skärm i Windows bildskärmsinställningar',
              ),
              subtitle: Text(
                mac
                    ? 'Skapar en virtuell skärm i samma storlek som '
                          '${widget.peerName}. Dra den på plats som en vanlig skärm.'
                    : 'Windows får en virtuell skärm i samma storlek som '
                          '${widget.peerName} som du placerar under '
                          'Inställningar → System → Bildskärm.',
              ),
              value: on,
              onChanged: (v) async {
                if (!mac && v && kvm.virtualMonitor == null) {
                  await _loadMonitors();
                  final s = _suggested;
                  if (s == null) {
                    await _installDriver();
                    return;
                  }
                  await kvm.setVirtualMode(true, monitor: s);
                } else {
                  await kvm.setVirtualMode(v);
                }
                if (mounted) setState(() {});
              },
            ),
            if (!mac) ...[
              if (_monitors.length > 1)
                DropdownButtonFormField<String>(
                  initialValue:
                      _monitors.any((m) => m['device'] == kvm.virtualMonitor)
                      ? kvm.virtualMonitor
                      : null,
                  decoration: InputDecoration(
                    labelText: 'Vilken skärm är ${widget.peerName}?',
                  ),
                  items: [
                    for (final m in _monitors)
                      DropdownMenuItem(
                        value: m['device'] as String,
                        child: Text(
                          '${m['adapter']} – ${(m['w'] as num).round()}×'
                          '${(m['h'] as num).round()}'
                          '${m['primary'] == true ? ' (huvudskärm)' : ''}',
                        ),
                      ),
                  ],
                  onChanged: (d) => kvm.setVirtualMode(true, monitor: d),
                ),
              if (_installing != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 12),
                      Expanded(child: Text(_installing!)),
                    ],
                  ),
                )
              else if (!_driverInstalled)
                FilledButton.icon(
                  onPressed: _installDriver,
                  icon: const Icon(Icons.add_to_queue),
                  label: const Text('Installera virtuell skärm'),
                )
              else
                TextButton(
                  onPressed: _uninstallDriver,
                  child: const Text('Avinstallera virtuell skärm'),
                ),
            ],
            if (on) ...[
              const SizedBox(height: 4),
              Text(
                mac
                    ? 'Musen stannar aldrig på den virtuella skärmen; den går '
                          'direkt över till ${widget.peerName}. Om en app någon '
                          'gång öppnar ett fönster där: stäng av och på igen.'
                    : 'Placera skärmen dit ${widget.peerName} står. Musen '
                          'stannar aldrig på den; den går direkt över.',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              FilledButton.tonalIcon(
                onPressed: () => _open(
                  mac
                      ? 'x-apple.systempreferences:com.apple.Displays-Settings.extension'
                      : 'ms-settings:display',
                ),
                icon: const Icon(Icons.desktop_windows_outlined),
                label: Text(mac ? 'Öppna Skärmar' : 'Öppna Bildskärm'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
