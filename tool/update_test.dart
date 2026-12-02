// Tests the updater against the real GitHub releases: finds the latest
// release, downloads the (small) Linux build, checks the SHA-256, and makes
// sure a tampered file is rejected.
// Usage: dart run tool/update_test.dart
import 'dart:io';

import 'package:omnidrop/core/updater.dart';

/// Pretends GitHub published a different checksum (= tampered download).
class TamperedUpdater extends Updater {
  TamperedUpdater({required super.downloadDir})
    : super(assetName: 'OmniDrop-Linux.tar.gz', currentBuild: 1);

  @override
  Future<ReleaseInfo?> fetchLatest() async {
    final r = await super.fetchLatest();
    return r == null
        ? null
        : ReleaseInfo(r.build, r.tag, r.url, '0' * 64, r.size);
  }
}

var failures = 0;
void check(bool ok, String what) {
  stdout.writeln('${ok ? '✓' : '✗'} $what');
  if (!ok) failures++;
}

Future<void> main() async {
  final tmp = await Directory.systemTemp.createTemp('omnidrop_update_test');

  final latest = await Updater(
    assetName: 'OmniDrop-Linux.tar.gz',
    downloadDir: tmp.path,
    currentBuild: 1,
  ).fetchLatest();
  check(
    latest != null && latest.build > 1,
    'hittar senaste release (${latest?.tag})',
  );

  final dev = Updater(
    assetName: 'OmniDrop-Linux.tar.gz',
    downloadDir: tmp.path,
    currentBuild: 0,
  );
  check(!await dev.check(), 'utvecklarversion uppdaterar aldrig sig själv');

  final newer = Updater(
    assetName: 'OmniDrop-Linux.tar.gz',
    downloadDir: tmp.path,
    currentBuild: 1 << 30,
  );
  check(
    !await newer.check() && newer.state == UpdateState.upToDate,
    'senaste versionen ⇒ inget att göra',
  );

  final old = Updater(
    assetName: 'OmniDrop-Linux.tar.gz',
    downloadDir: tmp.path,
    currentBuild: 1,
  );
  final ok = await old.check();
  check(ok && old.state == UpdateState.ready, 'äldre version ⇒ laddar ner ny');
  check(
    old.file != null && old.file!.lengthSync() == latest!.size,
    'hela filen hämtad (${old.file?.lengthSync()} byte)',
  );

  final bad = TamperedUpdater(downloadDir: '${tmp.path}/bad');
  check(
    !await bad.check() && bad.state == UpdateState.failed,
    'manipulerad fil avvisas: ${bad.error}',
  );
  check(
    !Directory('${tmp.path}/bad').listSync().any((f) => f.path.endsWith('.gz')),
    'manipulerad fil ligger inte kvar',
  );

  await tmp.delete(recursive: true);
  stdout.writeln(failures == 0 ? '\nALLT OK' : '\n$failures FEL');
  exit(failures == 0 ? 0 : 1);
}
