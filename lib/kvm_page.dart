import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import 'app_state.dart';
import 'core/discovery.dart';
import 'core/kvm.dart';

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
        myLabel: widget.app.name,
        theirLabel: pair.name,
        onSide: (s) => kvm.setSide(s),
      ),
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

/// Two desktops side by side; drag the other one to any side of yours.
class _Arrangement extends StatefulWidget {
  const _Arrangement({
    required this.mine,
    required this.theirs,
    required this.side,
    required this.myLabel,
    required this.theirLabel,
    required this.onSide,
  });

  final List<List<double>> mine;
  final List<List<double>> theirs;
  final String side;
  final String myLabel;
  final String theirLabel;
  final ValueChanged<String> onSide;

  @override
  State<_Arrangement> createState() => _ArrangementState();
}

class _ArrangementState extends State<_Arrangement> {
  Offset? _drag; // live position of the other desktop while dragging

  static Rect _bounds(List<List<double>> s) {
    if (s.isEmpty) return const Rect.fromLTWH(0, 0, 16, 10);
    var r = Rect.fromLTWH(s[0][0], s[0][1], s[0][2], s[0][3]);
    for (final x in s.skip(1)) {
      r = r.expandToInclude(Rect.fromLTWH(x[0], x[1], x[2], x[3]));
    }
    return r;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, c) {
        const height = 260.0;
        final w = c.maxWidth;
        final mb = _bounds(widget.mine), tb = _bounds(widget.theirs);
        // Each desktop drawn at the same visual height scale.
        final maxH = max(mb.height, tb.height);
        final horizontal = widget.side == 'left' || widget.side == 'right';
        final scale = min(
          (horizontal
                  ? w / (mb.width + tb.width)
                  : w / max(mb.width, tb.width)) *
              0.8,
          (horizontal ? height / maxH : height / (mb.height + tb.height)) * 0.8,
        );
        final mSize = Size(mb.width * scale, mb.height * scale);
        final tSize = Size(tb.width * scale, tb.height * scale);
        final center = Offset(w / 2, height / 2);
        final mineTopLeft = switch (widget.side) {
          'right' =>
            center - Offset((mSize.width + tSize.width) / 2, mSize.height / 2),
          'left' =>
            center -
                Offset(
                  (mSize.width + tSize.width) / 2 - tSize.width,
                  mSize.height / 2,
                ),
          'top' =>
            center -
                Offset(
                  mSize.width / 2,
                  (mSize.height + tSize.height) / 2 - tSize.height,
                ),
          _ =>
            center - Offset(mSize.width / 2, (mSize.height + tSize.height) / 2),
        };
        final mineRect = mineTopLeft & mSize;
        final snapped = switch (widget.side) {
          'right' => Offset(
            mineRect.right + 6,
            mineRect.center.dy - tSize.height / 2,
          ),
          'left' => Offset(
            mineRect.left - 6 - tSize.width,
            mineRect.center.dy - tSize.height / 2,
          ),
          'top' => Offset(
            mineRect.center.dx - tSize.width / 2,
            mineRect.top - 6 - tSize.height,
          ),
          _ => Offset(
            mineRect.center.dx - tSize.width / 2,
            mineRect.bottom + 6,
          ),
        };
        final theirTopLeft = _drag ?? snapped;

        Widget desktop(
          List<List<double>> screens,
          Rect b,
          Size size,
          String label,
          bool mineSide,
        ) {
          return SizedBox.fromSize(
            size: size,
            child: Stack(
              children: [
                for (final s
                    in screens.isEmpty
                        ? [
                            [b.left, b.top, b.width, b.height],
                          ]
                        : screens)
                  Positioned(
                    left: (s[0] - b.left) * scale,
                    top: (s[1] - b.top) * scale,
                    width: s[2] * scale,
                    height: s[3] * scale,
                    child: Container(
                      margin: const EdgeInsets.all(1),
                      decoration: BoxDecoration(
                        color: mineSide
                            ? cs.primaryContainer
                            : cs.tertiaryContainer,
                        border: Border.all(
                          color: mineSide ? cs.primary : cs.tertiary,
                          width: 2,
                        ),
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                  ),
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.ellipsis,
                      maxLines: 2,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: mineSide
                            ? cs.onPrimaryContainer
                            : cs.onTertiaryContainer,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        return Container(
          height: height,
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Stack(
            children: [
              Positioned(
                left: mineRect.left,
                top: mineRect.top,
                child: desktop(widget.mine, mb, mSize, widget.myLabel, true),
              ),
              Positioned(
                left: theirTopLeft.dx,
                top: theirTopLeft.dy,
                child: MouseRegion(
                  cursor: SystemMouseCursors.grab,
                  child: GestureDetector(
                    onPanStart: (_) => setState(() => _drag = snapped),
                    onPanUpdate: (d) =>
                        setState(() => _drag = (_drag ?? snapped) + d.delta),
                    onPanEnd: (_) {
                      final p =
                          (_drag ?? snapped) +
                          Offset(tSize.width / 2, tSize.height / 2);
                      final v = p - mineRect.center;
                      // Normalise by the combined sizes so the closest side wins.
                      final nx = v.dx / ((mSize.width + tSize.width) / 2);
                      final ny = v.dy / ((mSize.height + tSize.height) / 2);
                      final side = nx.abs() > ny.abs()
                          ? (nx > 0 ? 'right' : 'left')
                          : (ny > 0 ? 'bottom' : 'top');
                      setState(() => _drag = null);
                      if (side != widget.side) widget.onSide(side);
                    },
                    child: desktop(
                      widget.theirs,
                      tb,
                      tSize,
                      widget.theirLabel,
                      false,
                    ),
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
