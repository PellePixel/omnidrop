// The other computers as disks: Windows' and macOS' own file sharing (SMB),
// reached over Tailscale when there is one (from anywhere, encrypted by
// WireGuard) or the home network. OmniDrop only tells the paired computers
// what is shared and where, and mounts it in Finder / Explorer when asked:
// sign-in and access stay with the operating systems.
import 'dart:convert';
import 'dart:io';

import 'win_scripts.dart';

/// What a computer offers as disks.
class DriveOffer {
  DriveOffer({
    required this.os,
    required this.shares,
    required this.addrs,
    required this.user,
    required this.host,
  });

  factory DriveOffer.fromJson(Map<String, dynamic> m) => DriveOffer(
    os: m['os'] as String? ?? '',
    shares: [for (final s in m['shares'] as List? ?? const []) '$s'],
    addrs: [for (final a in m['addrs'] as List? ?? const []) '$a'],
    user: m['user'] as String? ?? '',
    host: m['host'] as String? ?? '',
  );

  final String os;

  /// Share names (Windows: "OmniDrop C", one per disk; Mac: the folders and
  /// volumes switched on under File Sharing).
  final List<String> shares;

  /// Where to reach it: Tailscale addresses first, then the home network.
  final List<String> addrs;

  /// The account to sign in with (its name only).
  final String user;
  final String host;

  Map<String, dynamic> toJson() => {
    'os': os,
    'shares': shares,
    'addrs': addrs,
    'user': user,
    'host': host,
  };
}

class Drives {
  /// Tailscale (100.64.0.0/10) first: works at home and away. Then the
  /// home network.
  static Future<List<String>> myAddresses() async {
    final ts = <String>[], lan = <String>[];
    try {
      for (final i in await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      )) {
        for (final a in i.addresses) {
          final b = a.rawAddress;
          if (a.isLoopback || b.length != 4) continue;
          if (b[0] == 100 && b[1] >= 64 && b[1] < 128) {
            ts.add(a.address);
          } else if (b[0] == 10 ||
              (b[0] == 172 && b[1] >= 16 && b[1] < 32) ||
              (b[0] == 192 && b[1] == 168)) {
            lan.add(a.address);
          }
        }
      }
    } on Object {
      // no network
    }
    return [...ts, ...lan];
  }

  /// What this computer shares right now (nothing until set up).
  static Future<DriveOffer?> mine() async {
    final shares = <String>[];
    try {
      if (Platform.isWindows) {
        final r = await Process.run('net', ['share']);
        for (final l in '${r.stdout}'.split(RegExp(r'\r?\n'))) {
          final m = RegExp(r'^(OmniDrop [A-Z])\s').firstMatch(l);
          if (m != null) shares.add(m.group(1)!);
        }
      } else if (Platform.isMacOS) {
        // Only what is shared over SMB (the name Windows sees), and only
        // while File Sharing is actually on.
        if (!await _listening(445)) return null;
        final r = await Process.run('/usr/sbin/sharing', ['-l']);
        var inSmb = false;
        String? smbName;
        for (final raw in '${r.stdout}'.split('\n')) {
          final l = raw.trim();
          if (l.startsWith('smb:')) {
            inSmb = true;
            smbName = null;
          } else if (inSmb && l.startsWith('}')) {
            inSmb = false;
          } else if (inSmb && l.startsWith('name:')) {
            smbName = l.substring(5).trim();
          } else if (inSmb && l.startsWith('shared:') && l.endsWith('1')) {
            if (smbName != null && !shares.contains(smbName)) {
              shares.add(smbName);
            }
          }
        }
      }
    } on Object {
      return null;
    }
    if (shares.isEmpty) return null;
    return DriveOffer(
      os: Platform.operatingSystem,
      shares: shares,
      addrs: await myAddresses(),
      user:
          Platform.environment['USERNAME'] ??
          Platform.environment['USER'] ??
          '',
      host: Platform.localHostname,
    );
  }

  static Future<bool> _listening(int port) async {
    try {
      final s = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      s.destroy();
      return true;
    } on Object {
      return false;
    }
  }

  /// Sets this computer up to share its disks (asked from the button only).
  /// Windows: one administrator prompt creates a share per internal disk,
  /// for this account only, and lets in just the home network and
  /// Tailscale. Mac: opens File Sharing in System Settings (needs the
  /// user's password; turn on the disk and "Windows File Sharing" there).
  static Future<bool> setUpSharing() async {
    if (Platform.isWindows) {
      final user = Platform.environment['USERNAME'] ?? '';
      if (user.isEmpty) return false;
      try {
        await Process.run('powershell.exe', [
          '-NoProfile',
          '-Command',
          "Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden "
              "-ArgumentList '-NoProfile','-EncodedCommand',"
              "'${_encode(WinScripts.shareDisks(user))}'",
        ]);
      } on Object {
        return false; // declined
      }
      return (await mine()) != null;
    }
    if (Platform.isMacOS) {
      await Process.run('open', [
        'x-apple.systempreferences:com.apple.Sharing-Settings.extension',
      ]);
      return true;
    }
    return false;
  }

  /// Mounts [share] of [o] here: in Finder (Locations) or as a drive letter
  /// in Explorer. The system asks for the password the first time and
  /// remembers it (Keychain / Credential Manager). Returns null or why not.
  static Future<String?> mount(
    DriveOffer o,
    String share, {
    String? password,
  }) async {
    if (o.addrs.isEmpty) return 'ingen adress';
    final addr = o.addrs.first;
    try {
      if (Platform.isMacOS) {
        final url = Uri(
          scheme: 'smb',
          userInfo: o.user.isEmpty ? null : o.user,
          host: addr,
          path: '/$share',
        ).toString();
        // Finder's own sign-in dialog (with "Remember in Keychain").
        final r = await Process.run('/usr/bin/osascript', [
          '-e',
          'mount volume "${url.replaceAll('"', '')}"',
        ]);
        if (r.exitCode != 0) return '${r.stderr}'.trim();
        await Process.run('open', ['/Volumes/$share']);
        return null;
      }
      if (Platform.isWindows) {
        // Signed in once with the Mac's account (kept by Windows).
        if (password != null && o.user.isNotEmpty) {
          await Process.run('cmdkey', [
            '/add:$addr',
            '/user:${o.user}',
            '/pass:$password',
          ]);
        }
        final unc = '\\\\$addr\\$share';
        final r = await Process.run('net', [
          'use',
          '*',
          unc,
          '/persistent:yes',
        ]);
        if (r.exitCode != 0) {
          return '${r.stderr}${r.stdout}'.trim();
        }
        await Process.run('explorer.exe', [unc]);
        return null;
      }
    } on Object catch (e) {
      return '$e';
    }
    return 'stöds inte här';
  }

  static String _encode(String script) => base64.encode([
    for (final u in script.codeUnits) ...[u & 0xFF, u >> 8],
  ]);
}
