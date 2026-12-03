import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'offline_network.dart';

/// Send without a router: one device makes its own Wi-Fi, the others join.
class OfflinePage extends StatefulWidget {
  const OfflinePage({super.key});

  @override
  State<OfflinePage> createState() => _OfflinePageState();
}

class _OfflinePageState extends State<OfflinePage> {
  final net = OfflineNetwork.instance;
  bool? _firewall;

  @override
  void initState() {
    super.initState();
    net.addListener(_changed);
    if (Platform.isWindows) {
      OfflineNetwork.firewallOk().then((ok) {
        if (mounted) setState(() => _firewall = ok);
      });
    }
  }

  @override
  void dispose() {
    net.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    if (Platform.isWindows && net.state == OfflineState.on) {
      OfflineNetwork.firewallOk().then((ok) {
        if (mounted) setState(() => _firewall = ok);
      });
    }
  }

  Widget _hostCard(ColorScheme cs) {
    final on = net.state == OfflineState.on;
    final starting = net.state == OfflineState.starting;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.wifi_tethering, color: cs.primary),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Skapa ett eget nätverk här',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (starting)
                  const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  Switch(
                    value: on,
                    onChanged: (v) => v ? net.start() : net.stop(),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              Platform.isAndroid
                  ? 'Telefonen blir ett eget wifi, utan internet och utan att '
                        'använda mobildata. Den vanliga wifi-anslutningen kan '
                        'kopplas ner medan nätverket är på.'
                  : 'Datorn blir ett eget wifi (Wi-Fi Direct). Den kan vara '
                        'ansluten till sitt vanliga wifi samtidigt.',
            ),
            if (net.state == OfflineState.failed && net.error != null) ...[
              const SizedBox(height: 12),
              Text(net.error!, style: TextStyle(color: cs.error)),
            ],
            if (on && net.ssid != null) ..._details(cs),
          ],
        ),
      ),
    );
  }

  List<Widget> _details(ColorScheme cs) {
    Widget row(String label, String value) => Row(
      children: [
        SizedBox(width: 90, child: Text(label)),
        Expanded(
          child: SelectableText(
            value,
            style: const TextStyle(
              fontWeight: FontWeight.w600,
              fontFamily: 'monospace',
            ),
          ),
        ),
        IconButton(
          tooltip: 'Kopiera',
          icon: const Icon(Icons.copy, size: 18),
          onPressed: () => Clipboard.setData(ClipboardData(text: value)),
        ),
      ],
    );
    return [
      const Divider(height: 24),
      row('Nätverk', net.ssid!),
      if (net.password != null) row('Lösenord', net.password!),
      const SizedBox(height: 12),
      if (net.qr != null)
        Center(
          child: Container(
            color: Colors.white,
            padding: const EdgeInsets.all(12),
            child: QrImageView(data: net.qr!, size: 200),
          ),
        ),
      const SizedBox(height: 12),
      const Text(
        'Telefoner: skanna koden med kameran. Datorer: välj nätverket i '
        'wifi-menyn och skriv lösenordet. Starta sedan OmniDrop där, så dyker '
        'enheterna upp på startsidan efter några sekunder.',
      ),
      if (net.wpa3Only) ...[
        const SizedBox(height: 8),
        Text(
          'Nätverket använder WPA3. Äldre datorer kan behöva ansluta på annat '
          'sätt, till exempel genom att en Windows-dator skapar nätverket i stället.',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      ],
    ];
  }

  Widget _joinCard(ColorScheme cs) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.wifi, color: cs.primary),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Anslut till ett eget nätverk',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              OfflineNetwork.canHost
                  ? 'Har en annan enhet skapat nätverket? Skanna koden med '
                        'kameran eller välj nätverket i wifi-inställningarna.'
                  : 'Den här enheten kan inte skapa ett eget nätverk. Slå på '
                        'det på en Android-telefon eller Windows-dator (samma '
                        'sida i OmniDrop) och välj sedan nätverket i wifi-menyn här.',
            ),
          ],
        ),
      ),
    );
  }

  Widget _cableCard(ColorScheme cs) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.cable, color: cs.primary),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Med kabel',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Koppla ihop två datorer direkt med en nätverkskabel, eller en '
              'Thunderbolt-kabel mellan två Macar. Ingen inställning behövs: '
              'efter ungefär en halv minut hittar de varandra. Det är det '
              'snabbaste sättet för riktigt stora filer.',
            ),
          ],
        ),
      ),
    );
  }

  Widget _firewallCard(ColorScheme cs) {
    return Card(
      color: cs.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Windows brandvägg',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            const Text(
              'Windows blockerar andra enheter på nya nätverk (eget wifi eller '
              'kabel). Tillåt OmniDrop på alla nätverk. Windows frågar en gång '
              'om administratörsbehörighet.',
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: () async {
                final ok = await OfflineNetwork.ensureFirewall();
                if (mounted) setState(() => _firewall = ok);
              },
              child: const Text('Tillåt i brandväggen'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Utan router')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: Text(
                  'Skicka direkt mellan enheterna utan router och utan internet. '
                  'En enhet skapar ett eget wifi och de andra ansluter till det. '
                  'Allt går rakt mellan enheterna.',
                ),
              ),
              if (_firewall == false) _firewallCard(cs),
              if (OfflineNetwork.canHost) _hostCard(cs),
              _joinCard(cs),
              if (!Platform.isAndroid && !Platform.isIOS) _cableCard(cs),
            ],
          ),
        ),
      ),
    );
  }
}
