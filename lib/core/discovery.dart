import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'wire.dart';

class Peer {
  Peer({
    required this.id,
    required this.name,
    required this.os,
    required this.address,
    required this.port,
    this.manual = false,
  }) : lastSeen = DateTime.now();

  final String id;
  String name;
  String os;
  InternetAddress address;
  int port;
  bool manual;
  DateTime lastSeen;
}

/// How good a way to reach a device is: a cable straight between the two
/// (Thunderbolt or Ethernet, no router: 169.254.x.x) first, then the home
/// network, then Tailscale (works from anywhere, a little slower).
int addressRank(InternetAddress a) {
  final b = a.rawAddress;
  if (b.length != 4) return 1;
  if (b[0] == 169 && b[1] == 254) return 3; // cable
  if (b[0] == 100 && b[1] >= 64 && b[1] < 128) return 1; // Tailscale
  return 2;
}

/// Whether [a] is a cable straight to the other device.
bool isCable(InternetAddress a) => addressRank(a) == 3;

/// Serverless LAN discovery.
///
/// Every device both broadcasts a probe and sweeps its /24 subnet with
/// unicast probes. The unicast sweep makes discovery work even where
/// broadcast/multicast is blocked (iOS without special entitlement,
/// Android without multicast lock, guest Wi-Fi with client isolation off).
class Discovery {
  Discovery({
    required this.id,
    required this.name,
    required this.tcpPort,
    this.udpPort = kUdpPort,
  });

  final String id;
  String name;
  final int tcpPort;
  final int udpPort;

  final peers = <String, Peer>{};
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;

  RawDatagramSocket? _sock;
  Timer? _beat;
  Timer? _sweepTimer;
  int _tick = 0;

  Map<String, dynamic> _me(String t) => {
    't': t,
    'app': 'omnidrop',
    'v': kProtocolVersion,
    'id': id,
    'name': name,
    'os': Platform.operatingSystem,
    'port': tcpPort,
  };

  bool _stopped = false;

  Future<void>? _binding;

  /// One bind at a time (the heartbeat and a rebind after an error could
  /// otherwise both open a socket and leave one behind).
  Future<void> _bind() => _binding ??= _doBind().whenComplete(() {
    _binding = null;
  });

  /// The network changed (e.g. Android now routes over another Wi-Fi):
  /// a fresh socket uses the new route.
  Future<void> rebind() async {
    final old = _sock;
    _sock = null;
    old?.close();
    await _bind();
  }

  Future<void> _doBind() async {
    final s = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      udpPort,
      reuseAddress: true,
    );
    s.broadcastEnabled = true;
    s.listen(
      (ev) {
        if (ev != RawSocketEvent.read) return;
        final dg = s.receive();
        if (dg != null) _onDatagram(dg);
      },
      // Send errors (host down, no route…) arrive here during sweeps.
      onError: (Object _) {},
      cancelOnError: false,
      onDone: () {
        // Socket died (network change etc.) – rebind.
        if (_sock == s) _sock = null;
        if (!_stopped) {
          Future<void>.delayed(const Duration(seconds: 1), () async {
            if (!_stopped && _sock == null) {
              try {
                await _bind();
              } on Object {
                // Retry on next heartbeat.
              }
            }
          });
        }
      },
    );
    _sock = s;
  }

  Future<void> start() async {
    // Timers first: if the first bind fails, the heartbeat keeps trying.
    try {
      await _bind();
    } on Object {
      // retried below
    }
    _beat = Timer.periodic(const Duration(seconds: 3), (_) async {
      if (_sock == null && !_stopped) {
        try {
          await _bind();
        } on Object {
          return;
        }
      }
      await _heartbeat();
    });
    _sweepTimer = Timer.periodic(const Duration(seconds: 20), (_) => sweep());
    unawaited(_heartbeat());
    unawaited(sweep());
  }

  void _onDatagram(Datagram dg) {
    final Map<String, dynamic> m;
    try {
      m = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
    } on Object {
      return;
    }
    // Anything on the network can send us anything: check every field.
    final pid = m['id'], name = m['name'], os = m['os'], port = m['port'];
    if (m['app'] != 'omnidrop' || pid is! String || pid.isEmpty || pid == id) {
      return;
    }
    if (pid.length > 64 || (name is String && name.length > 64)) return;
    final p = peers[pid];
    final now = DateTime.now();
    if (p == null) {
      peers[pid] = Peer(
        id: pid,
        name: name is String ? name : 'Okänd',
        os: os is String ? os : '',
        address: dg.address,
        port: port is int ? port : kTcpPort,
      );
    } else {
      // Reachable over two ways (cable and Wi-Fi): a better way (a cable)
      // wins at once; otherwise keep the one in use unless it went quiet,
      // instead of flipping with every packet.
      final same = p.address == dg.address;
      final better = addressRank(dg.address) > addressRank(p.address);
      if (same || better || now.difference(p.lastSeen).inSeconds >= 6) {
        p
          ..address = dg.address
          ..port = port is int ? port : p.port
          ..lastSeen = now;
      }
      p
        ..name = name is String ? name : p.name
        ..os = os is String ? os : p.os;
    }
    if (m['t'] == 'probe') _send(_me('here'), dg.address, dg.port);
    _changes.add(null);
  }

  void _send(Map<String, dynamic> m, InternetAddress a, [int? port]) {
    try {
      _sock?.send(utf8.encode(jsonEncode(m)), a, port ?? kUdpPort);
    } on Object {
      // Unreachable networks etc. are expected while sweeping.
    }
  }

  Future<void> _heartbeat() async {
    _tick++;
    final probe = _me('probe');
    _send(probe, InternetAddress('255.255.255.255'));
    for (final a in await localIPv4()) {
      final o = a.rawAddress;
      _send(probe, InternetAddress('${o[0]}.${o[1]}.${o[2]}.255'));
    }
    // Two computers joined by a cable (no router, no DHCP) give themselves
    // 169.254.x.x addresses: reach them with the link-local broadcast.
    if ((await localIPv4(linkLocal: true)).any((a) => a.isLinkLocal)) {
      _send(probe, InternetAddress('169.254.255.255'));
    }
    // Keep known peers alive with direct unicast (works without broadcast).
    for (final p in peers.values) {
      _send(probe, p.address);
    }
    final cutoff = DateTime.now().subtract(const Duration(seconds: 15));
    final before = peers.length;
    peers.removeWhere((_, p) => !p.manual && p.lastSeen.isBefore(cutoff));
    if (peers.length != before || _tick == 1) _changes.add(null);
  }

  /// Unicast probe to every host on each local /24.
  Future<void> sweep() async {
    final probe = _me('probe');
    for (final a in await localIPv4()) {
      final o = a.rawAddress;
      for (var i = 1; i < 255; i++) {
        if (i == o[3]) continue;
        _send(probe, InternetAddress('${o[0]}.${o[1]}.${o[2]}.$i'));
        if (i % 32 == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }
    }
  }

  /// Probe a specific address (manual add).
  void probe(InternetAddress a) => _send(_me('probe'), a);

  void stop() {
    _stopped = true;
    _beat?.cancel();
    _sweepTimer?.cancel();
    _sock?.close();
    _sock = null;
  }
}

/// Interfaces never swept: mobile data, VPN tunnels and virtual bridges
/// (probing 254 addresses there looks like a port scan and costs data).
final _skipInterface = RegExp(
  r'^(rmnet|ccmni|pdp|tun|utun|ppp|wg|ipsec|vEthernet|docker|br-|veth|virbr|vmnet|vboxnet|llw|awdl|anpi)',
  caseSensitive: false,
);

Future<List<InternetAddress>> localIPv4({bool linkLocal = false}) async {
  try {
    final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return [
      for (final i in ifs)
        if (!_skipInterface.hasMatch(i.name))
          for (final a in i.addresses)
            if (!a.isLoopback && (linkLocal || !a.isLinkLocal)) a,
    ];
  } on Object {
    return [];
  }
}

Future<List<String>> localAddresses() async {
  try {
    final ifs = await NetworkInterface.list();
    return [
      for (final i in ifs)
        for (final a in i.addresses)
          // IPv4 169.254.x.x is kept: that's the address over a direct cable.
          if (!a.isLoopback &&
              (!a.isLinkLocal || a.type == InternetAddressType.IPv4))
            a.address,
    ];
  } on Object {
    return [];
  }
}
