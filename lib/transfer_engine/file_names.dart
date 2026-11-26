import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/constants.dart';

const _winReserved = {
  'CON', 'PRN', 'AUX', 'NUL',
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
};

final _unsafeChars = RegExp(r'[\x00-\x1f\x7f<>:"|?*\\/]');
final _controlChars = RegExp(r'[\x00-\x1f\x7f]');

/// Turns an untrusted name into one that is safe on Windows, macOS, Linux,
/// Android and iOS. Never returns an empty string, a path separator, `.` or
/// `..`, or a Windows-reserved device name.
String safeFileName(String? raw) {
  var name = (raw ?? '').replaceAll('\\', '/');
  // Only the last path component counts: a peer can never choose a directory.
  name = name.split('/').last;
  name = name.replaceAll(_unsafeChars, '_').trim();
  // Windows silently drops trailing dots and spaces.
  name = name.replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty || name == '.' || name == '..') name = 'file';
  var stem = p.extension(name).isEmpty ? name : p.basenameWithoutExtension(name);
  var ext = p.extension(name);
  if (stem.isEmpty) {
    // Names like ".bashrc"
    stem = ext;
    ext = '';
  }
  final bareStem = stem.split('.').first.toUpperCase();
  if (_winReserved.contains(bareStem)) stem = '_$stem';
  if (ext.length > 20) {
    stem = '$stem$ext';
    ext = '';
  }
  if (stem.length > 150) stem = stem.substring(0, 150);
  return '$stem$ext';
}

/// Sanitizes a peer-supplied relative directory (for folder transfers).
/// Returns the safe components, or throws if the path tries to escape.
List<String> safeRelativeDir(List<String> components) {
  if (components.length > maxPathDepth) {
    throw const FormatException('Folder is nested too deeply');
  }
  final out = <String>[];
  for (final c in components) {
    if (c == '..' || c.contains('/') || c.contains('\\') || c.contains(':') || c.contains('\x00')) {
      throw FormatException('Unsafe folder name "$c"');
    }
    if (c.isEmpty || c == '.') continue;
    out.add(safeFileName(c));
  }
  return out;
}

/// Resolves a destination strictly inside [root]. Throws if the result would
/// land outside it (defence in depth after sanitizing).
String resolveInside(String root, List<String> dirs, String fileName) {
  final base = p.normalize(p.absolute(root));
  final target = p.normalize(p.joinAll([base, ...dirs, fileName]));
  if (!p.isWithin(base, target)) {
    throw FormatException('Path escapes the receive folder: $target');
  }
  return target;
}

/// `name.ext`, `name (1).ext`, `name (2).ext` ... whichever does not exist yet.
String uniquePath(String directory, String name) {
  var candidate = p.join(directory, name);
  final ext = p.extension(name);
  final stem = ext.isEmpty ? name : name.substring(0, name.length - ext.length);
  var n = 1;
  while (FileSystemEntity.typeSync(candidate, followLinks: false) != FileSystemEntityType.notFound) {
    candidate = p.join(directory, '$stem ($n)$ext');
    n++;
  }
  return candidate;
}

/// Device names and other labels: strip control characters, trim, clamp.
String cleanLabel(String? text, String fallback, {int limit = maxDeviceNameChars}) {
  final t = (text ?? '').replaceAll(_controlChars, '').trim();
  if (t.isEmpty) return fallback;
  return t.length > limit ? t.substring(0, limit) : t;
}

bool isRiskyFile(String path) => riskyExtensions.contains(p.extension(path).toLowerCase());
