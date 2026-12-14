// Writes OmniDrop's PowerShell scripts to a folder (for a syntax check on
// Windows in GitHub Actions).
import 'dart:io';

import 'package:omnidrop/core/win_scripts.dart';

void main(List<String> args) {
  final dir = Directory(args.isEmpty ? 'ps-scripts' : args[0])
    ..createSync(recursive: true);
  const exe = r"C:\Users\Test O'Brien\Hämtade filer\OmniDrop\omnidrop.exe";
  const rule = 'OmniDrop (all networks)';
  File('${dir.path}/hotspot.ps1').writeAsStringSync(WinScripts.hotspot);
  File('${dir.path}/firewall-check.ps1')
      .writeAsStringSync(WinScripts.firewallCheck(exe, rule));
  File('${dir.path}/firewall-fix.ps1')
      .writeAsStringSync(WinScripts.firewallFix(exe, rule));
  File('${dir.path}/share-disks.ps1')
      .writeAsStringSync(WinScripts.shareDisks("Test O'Brien"));
  File('${dir.path}/unshare-disks.ps1')
      .writeAsStringSync(WinScripts.unshareDisks);
  File('${dir.path}/input-helper-install.ps1').writeAsStringSync(
    WinScripts.inputHelperInstall(
      r"C:\Users\Test O'Brien\OmniDrop\omnidrop_input.exe",
      exe,
      r"PC\Test O'Brien",
    ),
  );
  File('${dir.path}/input-helper-uninstall.ps1')
      .writeAsStringSync(WinScripts.inputHelperUninstall);
  File('${dir.path}/unlock-install.ps1').writeAsStringSync(
    WinScripts.unlockInstall(
      r"C:\Users\Test O'Brien\OmniDrop\omnidrop_unlock.dll",
      '{"pc":"abc","name":"Test O\'Brien PC","phones":["192.168.1.5"]}',
    ),
  );
  File('${dir.path}/unlock-uninstall.ps1')
      .writeAsStringSync(WinScripts.unlockUninstall);
  stdout.writeln('skrev skripten till ${dir.path}');
}
