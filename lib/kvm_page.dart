import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import 'app_state.dart';
import 'core/discovery.dart';
import 'core/kvm.dart';
import 'health.dart';
import 'input_backend.dart';
import 'screen_view_page.dart';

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
      await kvm.pairWith(p.id, p.address);
    } on StateError catch (e) {
      _error = e.message;
    } on Object catch (e) {
      _error = '$e'.replaceFirst('SocketException: ', '');
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final on = kvm.enabledIds;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          ChannelInputBackend.supported
              ? 'Mus, tangentbord & skärm'
              : 'Datorer',
        ),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (ChannelInputBackend.supported && !kvm.nativeReady)
                _permissionCard(cs),
              if (ChannelInputBackend.supported && on.isNotEmpty)
                ..._linked(cs, on),
              ..._computers(cs),
              if (_error != null || kvm.status != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    _error ?? kvm.status!,
                    style: TextStyle(color: cs.error),
                  ),
                ),
              const SizedBox(height: 24),
              if (ChannelInputBackend.supported)
                Text(
                  'Så funkar det: dra musen över kanten mot en annan dators '
                  'skärm så tar den över, med tangentbord och urklipp. Upp till '
                  '${kMaxPeers + 1} datorer kan sitta ihop, och musen går vidare '
                  'från dator till dator. Kortkommandon följer med: ⌘C på Macen '
                  'blir Ctrl+C på Windows och tvärtom.\n\n'
                  'Tryck Esc tre gånger snabbt för att alltid ta tillbaka musen.',
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
            ],
          ),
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
                      'styra musen och tangentbordet.\n\nRedan påslagen? '
                      'Tryck Starta om. Hjälper inte det: ta bort OmniDrop ur '
                      'listan med "–" och lägg till den igen.'
                : 'Kunde inte starta mus- och tangentbordsdelning.',
            style: TextStyle(color: cs.onErrorContainer),
          ),
          if (Platform.isMacOS) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: () => widget.app.input?.requestPermission(),
                  child: const Text('Öppna inställningar'),
                ),
                // macOS often only notices the permission in a new process.
                OutlinedButton(
                  onPressed: _relaunch,
                  child: const Text('Starta om'),
                ),
              ],
            ),
          ],
        ],
      ),
    ),
  );

  Future<void> _relaunch() async {
    final exe = Platform.resolvedExecutable; // …/OmniDrop.app/Contents/MacOS/x
    final app = File(exe).parent.parent.parent.path;
    await Process.start('/bin/sh', [
      '-c',
      'sleep 1; open "\$1"',
      'sh',
      app,
    ], mode: ProcessStartMode.detached);
    Health.instance.exiting('startar om för Hjälpmedel');
    exit(0);
  }

  /// Every computer we could share with: paired ones (switch on/off) and
  /// new ones nearby (pair).
  List<Widget> _computers(ColorScheme cs) {
    final nearby = {
      for (final p in widget.app.discovery.peers.values)
        // Phones too: linked to a Mac/PC they become extra screens.
        if (ChannelInputBackend.supported || KvmService.isComputer(p.os))
          p.id: p,
    };
    final paired = kvm.pairs.values.toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    final fresh = nearby.values.where((p) => !kvm.pairs.containsKey(p.id));
    final full = kvm.enabled.length >= kMaxPeers;
    String sub(PairInfo p) {
      final st = kvm.peer(p.id);
      if (!kvm.enabled.contains(p.id)) {
        return nearby.containsKey(p.id)
            ? 'Avstängd'
            : 'Avstängd, inte i närheten';
      }
      if (kvm.target == p.id) return 'Du styr den';
      if (kvm.controller == p.id) return 'Styr den här datorn';
      if (st.connected && !KvmService.isComputer(p.os)) {
        return kvm.extendedBy.contains(p.id)
            ? Platform.isWindows
                  ? 'Extra skärm – heter "VDD by MTT" i Windows '
                        'skärminställningar'
                  : 'Extra skärm – heter "OmniDrop – ${p.name}" i '
                        'skärminställningarna'
            : 'Ansluten';
      }
      if (st.connected) {
        return st.ready ? 'Ansluten' : 'Ansluten, saknar behörighet';
      }
      return st.status ?? 'Ansluter…';
    }

    return [
      const SizedBox(height: 16),
      Text('Datorer', style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 4),
      Text(
        ChannelInputBackend.supported
            ? 'Slå på de enheter som ska höra ihop (högst ${kMaxPeers + 1} '
                  'inklusive den här). Datorer delar mus och tangentbord. '
                  'Telefoner blir extra skärmar till den här datorn, så du kan '
                  'dra fönster dit. Nya enheter kopplas ihop en gång: båda visar '
                  'en kod – kontrollera att den är samma och godkänn på båda.'
            : 'Koppla ihop med en Mac eller PC, så blir telefonen en extra skärm '
                  'till den medan appen är öppen. Skärmikonen visar och styr '
                  'datorns vanliga skärm. Båda visar en kod första gången – '
                  'kontrollera att den är samma och godkänn på båda.',
        style: TextStyle(color: cs.onSurfaceVariant),
      ),
      const SizedBox(height: 8),
      for (final p in paired)
        Card(
          child: ListTile(
            leading: Icon(switch (p.os) {
              'macos' => Icons.laptop_mac,
              'windows' => Icons.laptop_windows,
              'android' || 'ios' => Icons.smartphone,
              _ => Icons.computer,
            }, color: kvm.peer(p.id).connected ? Colors.green : null),
            title: Text(p.name),
            subtitle: Text(sub(p)),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Switch(
                  value: kvm.enabled.contains(p.id),
                  onChanged: !kvm.enabled.contains(p.id) && full
                      ? null
                      : (v) => kvm.setEnabled(p.id, v),
                ),
                if (p.os == 'macos' || p.os == 'windows') ...[
                  IconButton(
                    tooltip: 'Visa och styr skärmen',
                    icon: const Icon(Icons.screen_share_outlined),
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            ScreenViewPage(app: widget.app, peerId: p.id),
                      ),
                    ),
                  ),
                ],
                PopupMenuButton<String>(
                  onSelected: (_) async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (c) => AlertDialog(
                        title: Text('Glömma ${p.name}?'),
                        content: const Text(
                          'Ihopkopplingen tas bort. För att använda den igen '
                          'kopplar ni ihop och jämför koden en gång till.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(c, false),
                            child: const Text('Avbryt'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(c, true),
                            child: const Text('Glöm'),
                          ),
                        ],
                      ),
                    );
                    if (ok == true) kvm.forget(p.id);
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'forget', child: Text('Glöm datorn')),
                  ],
                ),
              ],
            ),
          ),
        ),
      for (final p in fresh)
        Card(
          child: ListTile(
            leading: Icon(switch (p.os) {
              'macos' => Icons.laptop_mac,
              'windows' => Icons.laptop_windows,
              'android' || 'ios' => Icons.smartphone,
              _ => Icons.computer,
            }),
            title: Text(p.name),
            subtitle: Text(p.address.address),
            trailing: _busy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : FilledButton.tonal(
                    onPressed: full ? null : () => _pair(p),
                    child: const Text('Koppla ihop'),
                  ),
          ),
        ),
      if (paired.isEmpty && fresh.isEmpty)
        Text(
          'Letar… Starta OmniDrop på den andra datorn (samma nätverk).',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      if (full)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            'Max antal datorer är påslagna. Stäng av en för att lägga till en annan.',
            style: TextStyle(color: cs.onSurfaceVariant),
          ),
        ),
    ];
  }

  List<Widget> _linked(ColorScheme cs, List<String> on) {
    String name(String? id) => kvm.pairs[id]?.name ?? '?';
    final connected = on.where((id) => kvm.peer(id).connected).toList();
    final (label, color) = switch (kvm.role) {
      KvmRole.controlling => ('Du styr ${name(kvm.target)}', cs.primary),
      KvmRole.controlled => (
        '${name(kvm.controller)} styr den här datorn',
        cs.primary,
      ),
      KvmRole.idle when connected.isEmpty => ('Ansluter…', cs.onSurfaceVariant),
      KvmRole.idle => (
        'Ansluten till ${connected.map((id) => kvm.viaCable(id) ? '${name(id)} (kabel)' : name(id)).join(', ')}',
        Colors.green,
      ),
    };
    // Phones and Linux never take the mouse: they only view and control.
    bool computer(String id) =>
        const {'macos', 'windows'}.contains(kvm.pairs[id]?.os);
    final notReady = [
      for (final id in on)
        if (computer(id) && kvm.peer(id).connected && !kvm.peer(id).ready)
          kvm.pairs[id]!,
    ];
    final views = [
      for (final id in on)
        if (kvm.pairs[id]?.rect != null && kvm.peer(id).screens.isNotEmpty)
          _PeerView(
            id: id,
            label: name(id),
            screens: kvm.peer(id).screens,
            rect: kvm.pairs[id]!.rect!,
          ),
    ];
    // Phones that are extra screens: real displays of this computer.
    final phones = [
      for (final id in on)
        if (kvm.extendedBy.contains(id) && kvm.peer(id).extRect != null)
          _PeerView(
            id: id,
            label: name(id),
            screens: [kvm.peer(id).extRect!],
            rect: kvm.peer(id).extRect!,
            extra: true,
          ),
    ];
    return [
      for (final p in notReady)
        Card(
          color: cs.errorContainer,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              p.os == 'macos'
                  ? 'Musen kan inte gå över till ${p.name} än: den saknar '
                        'behörighet. Öppna OmniDrop på Macen → musikonen → '
                        'Öppna inställningar, och slå på OmniDrop under Hjälpmedel.'
                  : 'Musen kan inte gå över till ${p.name} än: OmniDrop där '
                        'kan inte styra musen. Starta om OmniDrop där.',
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
      if (!on.any(computer))
        Text(
          'Bara telefoner (eller Linux) är påslagna. De kan se och styra en '
          'dators skärm och vara extra skärm, men musen går inte över till dem.',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      if (on.any(computer) || phones.isNotEmpty) ...[
        Text(
          'Dra enheterna dit de står. Musen går över där skärmarna möts'
          '${kvm.virtualMode && !Platform.isMacOS ? ' – samma placering syns i systemets skärminställningar' : ''}:',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        _Arrangement(
          mine: kvm.myScreens,
          peers: [...views, ...phones],
          myLabel: widget.app.name,
          onRect: (id, r) => phones.any((p) => p.id == id)
              ? kvm.placeExtended(id, r[0], r[1])
              : kvm.setRect(id, r),
        ),
        const SizedBox(height: 16),
        if (Platform.isWindows && phones.isNotEmpty)
          _PhoneScreensCard(kvm: kvm, input: widget.app.input),
      ],
      if (on.any(computer)) ...[
        _VirtualCard(kvm: kvm, input: widget.app.input),
        const SizedBox(height: 16),
        _DisksCard(kvm: kvm, on: on.where(computer).toList()),
      ],
      const SizedBox(height: 16),
      OutlinedButton.icon(
        onPressed: kvm.disableAll,
        icon: const Icon(Icons.pause),
        label: const Text('Stäng av alla'),
      ),
    ];
  }
}

class _PeerView {
  const _PeerView({
    required this.id,
    required this.label,
    required this.screens,
    required this.rect,
    this.extra = false,
  });
  final bool extra; // a phone, shown as a screen of this computer
  final String id;
  final String label;
  final List<List<double>> screens; // in its own coordinates
  final List<double> rect; // its desktop placed on ours
}

/// Our screens plus every other computer's, exactly where the cursor will
/// travel between them – like the OS display arrangement. Drag a computer;
/// it snaps to the nearest edge of one of our screens.
class _Arrangement extends StatefulWidget {
  const _Arrangement({
    required this.mine,
    required this.peers,
    required this.myLabel,
    required this.onRect,
  });

  final List<List<double>> mine;
  final List<_PeerView> peers;
  final String myLabel;
  final Future<void> Function(String id, List<double> rect) onRect;

  @override
  State<_Arrangement> createState() => _ArrangementState();
}

class _ArrangementState extends State<_Arrangement> {
  static const _height = 320.0;
  String? _dragId;
  Rect? _drag; // the dragged desktop, in our units
  (double, Offset)? _frozen; // view transform frozen during a drag

  static Rect _r(List<double> v) => Rect.fromLTWH(v[0], v[1], v[2], v[3]);

  List<Rect> get _mine => [for (final s in widget.mine) _r(s)];

  /// [v]'s screens if its desktop were at [at] (our units).
  static List<Rect> _screensAt(_PeerView v, Rect at) {
    final tu = _r(unionOf(v.screens)!);
    final k = at.width / tu.width;
    return [
      for (final s in v.screens)
        Rect.fromLTWH(
          at.left + (s[0] - tu.left) * k,
          at.top + (s[1] - tu.top) * k,
          s[2] * k,
          s[3] * k,
        ),
    ];
  }

  /// Nearest spot where [v] at [p] touches one of our screens without
  /// covering ours or another computer's.
  Rect _snap(_PeerView v, Rect p, double tol) {
    final screens = _mine;
    final others = [
      for (final o in widget.peers)
        if (o.id != v.id) ..._screensAt(o, _r(o.rect)),
    ];
    bool overlaps(Rect c) => _screensAt(v, c).any(
      (a) => [
        ...screens,
        ...others,
      ].any((m) => a.deflate(0.5).overlaps(m.deflate(0.5))),
    );
    Rect? best;
    var bestD = double.infinity;
    for (final m in screens) {
      final minX = min(p.width, m.width) * 0.1;
      final minY = min(p.height, m.height) * 0.1;
      double y() {
        var val = p.top.clamp(m.top - p.height + minY, m.bottom - minY);
        for (final t in [
          m.top,
          m.bottom - p.height,
          m.center.dy - p.height / 2,
        ]) {
          if ((val - t).abs() < tol) val = t; // align edges / centres
        }
        return val;
      }

      double x() {
        var val = p.left.clamp(m.left - p.width + minX, m.right - minX);
        for (final t in [
          m.left,
          m.right - p.width,
          m.center.dx - p.width / 2,
        ]) {
          if ((val - t).abs() < tol) val = t;
        }
        return val;
      }

      for (final c in [
        Rect.fromLTWH(m.right, y(), p.width, p.height),
        Rect.fromLTWH(m.left - p.width, y(), p.width, p.height),
        Rect.fromLTWH(x(), m.bottom, p.width, p.height),
        Rect.fromLTWH(x(), m.top - p.height, p.width, p.height),
      ]) {
        if (overlaps(c)) continue;
        final d = (c.topLeft - p.topLeft).distance;
        if (d < bestD) {
          bestD = d;
          best = c;
        }
      }
    }
    return best ?? _r(v.rect);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mineU = unionOf(widget.mine);
    if (mineU == null || widget.peers.isEmpty) {
      return Container(
        height: 120,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          'Väntar på skärmarna från de andra datorerna…',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      );
    }
    final mu = _r(mineU);
    Rect placedOf(_PeerView v) =>
        v.id == _dragId && _drag != null ? _drag! : _r(v.rect);
    // A different colour per computer, so they're easy to tell apart.
    final palette = [
      (cs.tertiaryContainer, cs.tertiary, cs.onTertiaryContainer),
      (cs.secondaryContainer, cs.secondary, cs.onSecondaryContainer),
      (cs.errorContainer, cs.error, cs.onErrorContainer),
      (cs.surfaceContainerHigh, cs.outline, cs.onSurface),
    ];

    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final (scale, origin) =
            _frozen ??
            (() {
              var all = mu;
              for (final v in widget.peers) {
                all = all.expandToInclude(_r(v.rect));
              }
              all = all.inflate(all.longestSide * 0.08);
              final sc = min(w / all.width, _height / all.height);
              return (
                sc,
                Offset(
                  (w - all.width * sc) / 2 - all.left * sc,
                  (_height - all.height * sc) / 2 - all.top * sc,
                ),
              );
            })();
        Rect toView(Rect r) => Rect.fromLTWH(
          r.left * scale + origin.dx,
          r.top * scale + origin.dy,
          r.width * scale,
          r.height * scale,
        );

        Widget screen(
          Rect r,
          Color fill,
          Color border,
          Color text,
          String size,
        ) => Positioned.fromRect(
          rect: toView(r),
          child: Container(
            margin: const EdgeInsets.all(1),
            decoration: BoxDecoration(
              color: fill,
              border: Border.all(color: border, width: 2),
              borderRadius: BorderRadius.circular(5),
            ),
            alignment: Alignment.center,
            child: Text(size, style: TextStyle(fontSize: 10, color: text)),
          ),
        );

        Widget label(Rect r, String t, Color color) => Positioned(
          left: toView(r).left,
          width: toView(r).width,
          top: toView(r).bottom - 22,
          child: Text(
            t,
            textAlign: TextAlign.center,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontWeight: FontWeight.w600, color: color),
          ),
        );

        return Container(
          height: _height,
          clipBehavior: Clip.hardEdge,
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Stack(
            children: [
              for (final s in widget.mine)
                screen(
                  _r(s),
                  cs.primaryContainer,
                  cs.primary,
                  cs.onPrimaryContainer,
                  '${s[2].round()}×${s[3].round()}',
                ),
              label(mu, widget.myLabel, cs.onPrimaryContainer),
              for (var i = 0; i < widget.peers.length; i++)
                ...() {
                  final v = widget.peers[i];
                  // A phone is a screen of this computer: same colour.
                  final (fill, border, text) = v.extra
                      ? (cs.primaryContainer, cs.primary, cs.onPrimaryContainer)
                      : palette[i % palette.length];
                  final at = placedOf(v);
                  final rs = _screensAt(v, at);
                  return [
                    for (var j = 0; j < rs.length; j++)
                      screen(
                        rs[j],
                        fill,
                        border,
                        text,
                        '${v.screens[j][2].round()}×${v.screens[j][3].round()}',
                      ),
                    label(at, v.label, text),
                    Positioned.fromRect(
                      rect: toView(at),
                      key: ValueKey(v.id),
                      child: MouseRegion(
                        cursor: _dragId == v.id
                            ? SystemMouseCursors.grabbing
                            : SystemMouseCursors.grab,
                        child: GestureDetector(
                          onPanStart: (_) => setState(() {
                            _frozen = (scale, origin);
                            _dragId = v.id;
                            _drag = _r(v.rect);
                          }),
                          onPanUpdate: (d) => setState(() {
                            _drag = (_drag ?? _r(v.rect)).shift(
                              d.delta / scale,
                            );
                          }),
                          // A cancelled drag (pointer lost, computer gone)
                          // must not leave the view frozen.
                          onPanCancel: () => setState(() {
                            _drag = null;
                            _dragId = null;
                            _frozen = null;
                          }),
                          onPanEnd: (_) {
                            if (_dragId != v.id) return;
                            final snapped = _snap(
                              v,
                              _drag ?? _r(v.rect),
                              10 / scale,
                            );
                            setState(() {
                              _drag = null;
                              _dragId = null;
                              _frozen = null;
                            });
                            widget.onRect(v.id, [
                              snapped.left,
                              snapped.top,
                              snapped.width,
                              snapped.height,
                            ]);
                          },
                        ),
                      ),
                    ),
                  ];
                }(),
            ],
          ),
        );
      },
    );
  }
}

/// Lets the other computer show up as a real display in the OS settings.
/// What the Windows display driver must offer for the linked devices: one
/// monitor for a computer plus one per phone, in the phones' own shape.
({int count, List<String> sizes}) _vddWants(KvmService kvm) {
  final sizes = <String>{'1560x720', '1600x720'};
  for (final id in kvm.extendedBy) {
    final e = kvm.peer(id).extendsUs;
    final w = (e?['w'] as num?)?.toDouble() ?? 0;
    final h = (e?['h'] as num?)?.toDouble() ?? 0;
    final k = ((e?['dpr'] as num?)?.toDouble() ?? 1).clamp(1.0, 1.5);
    if (w < 200 || h < 200) continue;
    sizes.add('${(w / k).round() & ~1}x${(h / k).round() & ~1}');
  }
  final phones = kvm.pairs.values
      .where((p) => !KvmService.isComputer(p.os))
      .length;
  return (count: (1 + phones).clamp(2, kMaxPeers + 1), sizes: sizes.toList());
}

/// Windows: the phones' screens can't have the right shape (or share a
/// single monitor with the mouse sharing) until the driver is set up for it.
class _PhoneScreensCard extends StatefulWidget {
  const _PhoneScreensCard({required this.kvm, required this.input});
  final KvmService kvm;
  final ChannelInputBackend? input;

  @override
  State<_PhoneScreensCard> createState() => _PhoneScreensCardState();
}

class _PhoneScreensCardState extends State<_PhoneScreensCard> {
  bool _needed = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_check());
  }

  Future<void> _check() async {
    final w = _vddWants(widget.kvm);
    final n = await widget.input?.vddOutdated(w.count, w.sizes) ?? false;
    if (mounted) setState(() => _needed = n);
  }

  Future<void> _setUp() async {
    final input = widget.input;
    if (input == null) return;
    final w = _vddWants(widget.kvm);
    final screens = widget.kvm.peer(widget.kvm.virtualPeer ?? '').screens;
    final u = unionOf(screens);
    setState(() => _busy = true);
    var code = -1;
    if (await input.vddInstall(
      u?[2].round() ?? 0,
      u?[3].round() ?? 0,
      count: w.count,
      sizes: w.sizes,
    )) {
      code = await input.vddWait();
      await Future<void>.delayed(const Duration(seconds: 2));
      if (widget.kvm.virtualMode) {
        await widget.kvm.setVirtualMode(
          true,
          monitor: widget.kvm.virtualMonitor,
        );
      }
      await widget.kvm.remakeExtended();
    }
    await _check();
    if (!mounted) return;
    setState(() => _busy = false);
    if (code == 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Det gick inte att ställa in skärmarna.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_needed) return const SizedBox.shrink();
    return Card(
      child: ListTile(
        leading: const Icon(Icons.smartphone),
        title: const Text('Ge telefonen en egen skärm i rätt form'),
        subtitle: const Text(
          'Windows behöver ställa in sin virtuella skärm en gång. Skärmarna '
          'blinkar till.',
        ),
        trailing: _busy
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : FilledButton(onPressed: _setUp, child: const Text('Ställ in')),
      ),
    );
  }
}

class _VirtualCard extends StatefulWidget {
  const _VirtualCard({required this.kvm, required this.input});
  final KvmService kvm;
  final ChannelInputBackend? input;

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
    final vp = widget.kvm.virtualPeer;
    final peer = vp == null ? <List<double>>[] : widget.kvm.peer(vp).screens;
    var w = 0.0, h = 0.0;
    for (final s in peer) {
      w = max(w, s[0] + s[2]);
      h = max(h, s[1] + s[3]);
    }
    setState(() => _installing = 'Godkänn i Windows-rutorna som dyker upp…');
    try {
      final wants = _vddWants(widget.kvm);
      if (!await input.vddInstall(
        w.round(),
        h.round(),
        count: wants.count,
        sizes: wants.sizes,
      )) {
        if (mounted) setState(() => _installing = null);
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
        if (mounted) {
          setState(() => _installing = 'Startar den virtuella skärmen…');
        }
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
    String nameOf(String? id) => kvm.pairs[id]?.name ?? 'den andra datorn';
    final enabled = kvm.enabledIds;
    // macOS: one virtual display per screen of every computer. Windows has
    // one virtual monitor, standing in for one of them.
    final peerName = mac
        ? (enabled.length == 1 ? nameOf(enabled.first) : 'de andra datorerna')
        : nameOf(kvm.virtualPeer);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                mac ? 'Dra fönster från Macen till $peerName' : 'Använd en virtuell skärm i Windows bildskärmsinställningar',
              ),
              subtitle: Text(
                mac
                    ? 'Dra ett fönster mot kanten och håll kvar ett ögonblick: '
                          'det fortsätter på $peerName.'
                    : 'Windows får en virtuell skärm i samma storlek som '
                          '$peerName som du placerar under '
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
              if (enabled.length > 1)
                DropdownButtonFormField<String>(
                  // Rebuilt when the value changes elsewhere (else stale).
                  key: ValueKey('peer:${kvm.virtualPeer}'),
                  initialValue: kvm.virtualPeer,
                  decoration: const InputDecoration(
                    labelText: 'Vilken dator ska den virtuella skärmen vara?',
                  ),
                  items: [
                    for (final id in enabled)
                      DropdownMenuItem(value: id, child: Text(nameOf(id))),
                  ],
                  onChanged: kvm.setVirtualPeer,
                ),
              if (_monitors.length > 1)
                DropdownButtonFormField<String>(
                  key: ValueKey('mon:${kvm.virtualMonitor}'),
                  initialValue:
                      _monitors.any((m) => m['device'] == kvm.virtualMonitor)
                      ? kvm.virtualMonitor
                      : null,
                  decoration: InputDecoration(
                    labelText: 'Vilken skärm är $peerName?',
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
            if (on && !mac) ...[
              const SizedBox(height: 4),
              Text(
                'Placera skärmen dit $peerName står. Musen '
                'stannar aldrig på den; den går direkt över.',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              FilledButton.tonalIcon(
                onPressed: () => _open('ms-settings:display'),
                icon: const Icon(Icons.desktop_windows_outlined),
                label: const Text('Öppna Bildskärm'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The other computers as disks in Finder / Explorer (their own file
/// sharing, over Tailscale or the home network), and sharing this one.
class _DisksCard extends StatefulWidget {
  const _DisksCard({required this.kvm, required this.on});
  final KvmService kvm;
  final List<String> on;

  @override
  State<_DisksCard> createState() => _DisksCardState();
}

class _DisksCardState extends State<_DisksCard> {
  String? _busy;
  String? _msg;

  Future<void> _open(String id, String share) async {
    final kvm = widget.kvm;
    String? password;
    // Windows can't show its own sign-in for a Mac's share: ask here once
    // (Windows keeps it in Credential Manager).
    if (Platform.isWindows) {
      password = await _askPassword(kvm.peer(id).drives!.user);
      if (password == null) return;
    }
    setState(() => _busy = '$id|$share');
    final err = await kvm.openDisk(id, share, password: password);
    if (!mounted) return;
    setState(() {
      _busy = null;
      _msg = err == null ? null : 'Gick inte att öppna "$share": $err';
    });
  }

  Future<String?> _askPassword(String user) async {
    final c = TextEditingController();
    final r = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('Logga in på Macen'),
        content: TextField(
          controller: c,
          obscureText: true,
          autofocus: true,
          decoration: InputDecoration(labelText: 'Lösenord för $user'),
          onSubmitted: (v) => Navigator.pop(d, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d),
            child: const Text('Avbryt'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(d, c.text),
            child: const Text('Logga in'),
          ),
        ],
      ),
    );
    c.dispose();
    return r;
  }

  Future<void> _share() async {
    setState(() => _busy = 'share');
    final ok = await widget.kvm.shareDisks();
    if (!mounted) return;
    setState(() {
      _busy = null;
      _msg = Platform.isMacOS
          ? 'Slå på Fildelning, lägg till Macintosh HD under Delade mappar och '
                'slå på "Windows-fildelning" för ditt konto under Alternativ.'
          : ok
          ? null
          : 'Delningen sattes inte upp (avbröts?).';
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final kvm = widget.kvm;
    final offers = [
      for (final id in widget.on)
        if (kvm.peer(id).drives != null) (id, kvm.peer(id).drives!),
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Diskar', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              Platform.isMacOS
                  ? 'Den andra datorns diskar i Finder, var du än är (via '
                        'Tailscale eller hemnätet).'
                  : 'Den andra datorns diskar i Utforskaren, var du än är '
                        '(via Tailscale eller hemnätet).',
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            for (final (id, d) in offers)
              for (final share in d.shares)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.storage_outlined),
                  title: Text('${kvm.pairs[id]?.name ?? d.host}: $share'),
                  subtitle: Text(d.addrs.isEmpty ? '' : d.addrs.first),
                  trailing: _busy == '$id|$share'
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : FilledButton.tonal(
                          onPressed: () => _open(id, share),
                          child: const Text('Öppna'),
                        ),
                ),
            if (offers.isEmpty)
              Text(
                'Ingen av de andra datorerna delar sina diskar än.',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _busy == null ? _share : null,
              icon: const Icon(Icons.share_outlined),
              label: const Text('Dela den här datorns diskar'),
            ),
            if (_msg != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _msg!,
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
