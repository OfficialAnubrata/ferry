import 'dart:io';

import 'package:ferry/transfer_engine/file_names.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('safeFileName', () {
    test('keeps ordinary, spaced and Unicode names', () {
      expect(safeFileName('Lecture recording.mp4'), 'Lecture recording.mp4');
      expect(safeFileName('Résumé – 2026 ✓.pdf'), 'Résumé – 2026 ✓.pdf');
      expect(safeFileName('照片 01.jpg'), '照片 01.jpg');
    });

    test('drops any directory part (path traversal and absolute paths)', () {
      expect(safeFileName('../../etc/passwd'), 'passwd');
      expect(safeFileName(r'..\..\Windows\System32\evil.dll'), 'evil.dll');
      expect(safeFileName('/home/user/.ssh/id_rsa'), 'id_rsa');
      expect(safeFileName(r'C:\temp\a.txt'), 'a.txt');
      expect(safeFileName('..'), 'file');
      expect(safeFileName('.'), 'file');
      expect(safeFileName(''), 'file');
      expect(safeFileName(null), 'file');
    });

    test('removes characters Windows forbids and control characters', () {
      expect(safeFileName('a<b>c:d"e|f?g*h.txt'), 'a_b_c_d_e_f_g_h.txt');
      expect(safeFileName('bell\x07.txt'), 'bell_.txt');
      expect(safeFileName('trailing dots...'), 'trailing dots');
      expect(safeFileName('trailing space.txt  '), 'trailing space.txt');
    });

    test('defuses Windows reserved device names', () {
      expect(safeFileName('CON'), '_CON');
      expect(safeFileName('nul.txt'), '_nul.txt');
      expect(safeFileName('com1.tar.gz'), '_com1.tar.gz');
      expect(safeFileName('CONSOLE.txt'), 'CONSOLE.txt');
    });

    test('keeps dotfiles and clamps very long names', () {
      expect(safeFileName('.bashrc'), '.bashrc');
      final long = safeFileName('${'a' * 400}.txt');
      expect(long.length, 154);
      expect(long.endsWith('.txt'), isTrue);
    });
  });

  group('folder paths', () {
    test('rejects traversal in relative folders', () {
      expect(() => safeRelativeDir(['photos', '..', '..']), throwsFormatException);
      expect(() => safeRelativeDir(['a/b']), throwsFormatException);
      expect(() => safeRelativeDir([r'a\b']), throwsFormatException);
      expect(() => safeRelativeDir(['C:']), throwsFormatException);
      expect(() => safeRelativeDir(List.filled(40, 'x')), throwsFormatException);
    });

    test('sanitizes ordinary folder names', () {
      expect(safeRelativeDir(['Trip', '.', '', 'Day 1']), ['Trip', 'Day 1']);
      expect(safeRelativeDir(['CON', 'ok']), ['_CON', 'ok']);
    });

    test('resolveInside never leaves the receive folder', () {
      final root = p.join(Directory.systemTemp.path, 'ferry-root');
      expect(resolveInside(root, ['a', 'b'], 'c.txt'), p.join(root, 'a', 'b', 'c.txt'));
      expect(() => resolveInside(root, ['..'], 'x'), throwsFormatException);
      expect(() => resolveInside(root, [], '../x'), throwsFormatException);
    });
  });

  test('uniquePath picks "name (n).ext" without overwriting', () async {
    final dir = await Directory.systemTemp.createTemp('ferry-unique');
    addTearDown(() => dir.delete(recursive: true));
    expect(p.basename(uniquePath(dir.path, 'a.txt')), 'a.txt');
    await File(p.join(dir.path, 'a.txt')).writeAsString('1');
    expect(p.basename(uniquePath(dir.path, 'a.txt')), 'a (1).txt');
    await File(p.join(dir.path, 'a (1).txt')).writeAsString('2');
    expect(p.basename(uniquePath(dir.path, 'a.txt')), 'a (2).txt');
    await File(p.join(dir.path, 'noext')).writeAsString('3');
    expect(p.basename(uniquePath(dir.path, 'noext')), 'noext (1)');
  });

  test('labels and risky files', () {
    expect(cleanLabel('  Pixel\n7 ', 'Phone'), 'Pixel7');
    expect(cleanLabel('   ', 'Phone'), 'Phone');
    expect(cleanLabel('x' * 100, 'P').length, 40);
    expect(isRiskyFile('setup.EXE'), isTrue);
    expect(isRiskyFile('photo.jpg'), isFalse);
  });
}
