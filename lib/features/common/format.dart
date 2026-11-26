import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

String fmtSize(num bytes) {
  if (bytes < 1024) return '${bytes.toInt()} B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var b = bytes.toDouble();
  var i = -1;
  do {
    b /= 1024;
    i++;
  } while (b >= 1024 && i < units.length - 1);
  return '${b < 10 ? b.toStringAsFixed(1) : b.round()} ${units[i]}';
}

String fmtEta(Duration? d) {
  if (d == null || d.inMilliseconds <= 0) return '';
  final s = d.inSeconds;
  if (s < 60) return 'about ${s < 1 ? 1 : s} s left';
  if (s < 3600) return 'about ${(s / 60).round()} min left';
  return 'about ${(s / 3600).toStringAsFixed(1)} h left';
}

String fmtTime(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  return '$h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'AM' : 'PM'}';
}

const _weekdays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const _months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

String dayLabel(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  final today = DateTime.now();
  final a = DateTime(d.year, d.month, d.day);
  final b = DateTime(today.year, today.month, today.day);
  final diff = b.difference(a).inDays;
  if (diff == 0) return 'Today';
  if (diff == 1) return 'Yesterday';
  return '${_weekdays[d.weekday - 1]}, ${d.day} ${_months[d.month - 1]}';
}

String relTime(int? ms) {
  if (ms == null) return 'a while ago';
  final s = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms)).inSeconds;
  if (s < 90) return 'just now';
  if (s < 3600) return '${(s / 60).round()} min ago';
  if (s < 86400) return '${(s / 3600).round()} h ago';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${d.day} ${_months[d.month - 1].substring(0, 3)}';
}

String deviceWord(String kind) => switch (kind) { 'tablet' => 'tablet', 'phone' => 'phone', _ => 'computer' };

IconData deviceIcon(String kind) => switch (kind) {
      'phone' => Icons.smartphone_outlined,
      'tablet' => Icons.tablet_mac_outlined,
      _ => Icons.laptop_outlined,
    };

bool isPreviewableImage(String? mime, String name) {
  final m = (mime ?? '').toLowerCase();
  if (RegExp(r'^image/(png|jpe?g|gif|webp|bmp)$').hasMatch(m)) return true;
  return const {'.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp'}.contains(p.extension(name).toLowerCase());
}

IconData fileIcon(String? mime, String name) {
  final m = (mime ?? '').toLowerCase();
  final ext = p.extension(name).toLowerCase().replaceFirst('.', '');
  if (m.startsWith('image/')) return Icons.image_outlined;
  if (m.startsWith('video/')) return Icons.videocam_outlined;
  if (m.startsWith('audio/')) return Icons.music_note_outlined;
  if (m == 'application/pdf' || ext == 'pdf') return Icons.picture_as_pdf_outlined;
  if (const {'zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz'}.contains(ext)) return Icons.inventory_2_outlined;
  if (const {'apk', 'aab', 'ipa', 'exe', 'msi', 'dmg', 'deb', 'rpm', 'appimage'}.contains(ext)) return Icons.install_mobile_outlined;
  if (const {'xls', 'xlsx', 'csv', 'ods', 'numbers'}.contains(ext)) return Icons.table_chart_outlined;
  if (const {'ppt', 'pptx', 'key', 'odp'}.contains(ext)) return Icons.slideshow_outlined;
  if (const {'doc', 'docx', 'odt', 'rtf', 'txt', 'md', 'pages'}.contains(ext)) return Icons.description_outlined;
  if (const {'js', 'ts', 'py', 'java', 'c', 'cpp', 'h', 'cs', 'go', 'rs', 'rb', 'php', 'html', 'css', 'json', 'xml', 'yml', 'yaml', 'sh', 'sql', 'kt', 'dart', 'swift'}.contains(ext)) {
    return Icons.code;
  }
  return Icons.insert_drive_file_outlined;
}
