import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';

/// Build number baked in by CI (`--dart-define=APP_BUILD=<run number>`).
/// Local builds are 0 and never update themselves.
const int kAppBuild = int.fromEnvironment('APP_BUILD');

String get appVersion => kAppBuild == 0 ? 'utvecklarversion' : '1.0.$kAppBuild';

enum UpdateState { idle, checking, upToDate, downloading, ready, failed }

class ReleaseInfo {
  ReleaseInfo(this.build, this.tag, this.url, this.sha256, this.size);
  final int build;
  final String tag;
  final String url;
  final String sha256; // hex
  final int size;
}

/// Finds, downloads and verifies new releases from GitHub. Applying them is
/// platform specific and done by the app (see update_service.dart).
class Updater {
  Updater({
    required this.assetName,
    required this.downloadDir,
    this.repo = 'PellePixel/omnidrop',
    this.currentBuild = kAppBuild,
  });

  /// e.g. "OmniDrop-Windows.zip".
  final String assetName;
  final String downloadDir;
  final String repo;
  final int currentBuild;

  UpdateState state = UpdateState.idle;
  ReleaseInfo? latest;
  double progress = 0;
  String? error;
  File? file; // verified download, ready to apply

  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void _set(UpdateState s) {
    state = s;
    _changes.add(null);
  }

  /// Latest release that has our asset, or null.
  Future<ReleaseInfo?> fetchLatest() async {
    final c = HttpClient()..userAgent = 'OmniDrop-updater';
    try {
      final req = await c.getUrl(
        Uri.parse('https://api.github.com/repos/$repo/releases/latest'),
      );
      req.headers.set('Accept', 'application/vnd.github+json');
      final res = await req.close().timeout(const Duration(seconds: 20));
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode != 200) {
        throw HttpException('GitHub svarade ${res.statusCode}');
      }
      final j = jsonDecode(body) as Map<String, dynamic>;
      final tag = j['tag_name'] as String? ?? '';
      final build = int.tryParse(tag.split('.').last) ?? 0;
      for (final a
          in (j['assets'] as List? ?? []).cast<Map<String, dynamic>>()) {
        if (a['name'] != assetName) continue;
        final digest = a['digest'] as String? ?? '';
        if (!digest.startsWith('sha256:')) return null; // can't verify
        return ReleaseInfo(
          build,
          tag,
          a['browser_download_url'] as String,
          digest.substring(7).toLowerCase(),
          a['size'] as int? ?? 0,
        );
      }
      return null;
    } finally {
      c.close(force: true);
    }
  }

  /// Checks for a newer release and downloads + verifies it. Returns true if
  /// an update is ready to apply.
  Future<bool> check() async {
    if (currentBuild == 0 ||
        state == UpdateState.downloading ||
        state == UpdateState.checking) {
      return state == UpdateState.ready;
    }
    if (state == UpdateState.ready && file != null) return true;
    error = null;
    _set(UpdateState.checking);
    try {
      final r = await fetchLatest();
      latest = r;
      if (r == null || r.build <= currentBuild) {
        _set(UpdateState.upToDate);
        return false;
      }
      _set(UpdateState.downloading);
      file = await _download(r);
      _set(UpdateState.ready);
      return true;
    } on Object catch (e) {
      error = '$e';
      _set(UpdateState.failed);
      return false;
    }
  }

  Future<File> _download(ReleaseInfo r) async {
    await Directory(downloadDir).create(recursive: true);
    final out = File('$downloadDir/${r.tag}-$assetName');
    final part = File('${out.path}.part');
    final c = HttpClient()..userAgent = 'OmniDrop-updater';
    try {
      final req = await c.getUrl(Uri.parse(r.url)); // follows redirects
      final res = await req.close();
      if (res.statusCode != 200) {
        throw HttpException('Nedladdning misslyckades (${res.statusCode})');
      }
      final total = res.contentLength > 0 ? res.contentLength : r.size;
      final sink = part.openWrite();
      final hash = Sha256().newHashSink();
      var got = 0;
      await for (final chunk in res) {
        sink.add(chunk);
        hash.add(chunk);
        got += chunk.length;
        if (total > 0) {
          progress = got / total;
          _changes.add(null);
        }
      }
      await sink.close();
      hash.close();
      final hex = (await hash.hash()).bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      if (hex != r.sha256) {
        await part.delete();
        throw const FileSystemException(
          'Filen stämmer inte med GitHubs checksumma – kastad',
        );
      }
      if (await out.exists()) await out.delete();
      return await part.rename(out.path);
    } finally {
      c.close(force: true);
    }
  }
}
