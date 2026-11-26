import 'dart:io';

import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;

import '../transfer_engine/file_names.dart';

/// Opens a received file, or shows it in its folder. Programs another device
/// sent (.exe, .apk, .sh, ...) are never launched directly: they are shown in
/// their folder instead, as in v1. Returns true when it revealed instead of
/// opening.
Future<bool> openReceived(String path, {bool reveal = false}) async {
  if (!await FileSystemEntity.isFile(path) && !await FileSystemEntity.isDirectory(path)) {
    throw const FileSystemException('The file is no longer there');
  }
  final risky = isRiskyFile(path);
  final showInstead = reveal || risky;
  if (Platform.isAndroid || Platform.isIOS) {
    if (showInstead && risky) return true; // mobile has no folder view; refuse to launch
    final r = await OpenFilex.open(path);
    if (r.type != ResultType.done) throw FileSystemException(r.message, path);
    return false;
  }
  if (Platform.isWindows) {
    // Never through cmd.exe: file names come from another device and may
    // contain shell metacharacters such as '&'.
    await Process.start('explorer.exe', showInstead ? ['/select,', path] : [path]);
  } else if (Platform.isMacOS) {
    await Process.start('open', showInstead ? ['-R', path] : [path]);
  } else {
    await Process.start('xdg-open', [showInstead ? p.dirname(path) : path]);
  }
  return showInstead && !reveal;
}

Future<void> openFolder(String dir) async {
  await Directory(dir).create(recursive: true);
  if (Platform.isWindows) {
    await Process.start('explorer', [dir]);
  } else if (Platform.isMacOS) {
    await Process.start('open', [dir]);
  } else if (Platform.isLinux) {
    await Process.start('xdg-open', [dir]);
  }
}
