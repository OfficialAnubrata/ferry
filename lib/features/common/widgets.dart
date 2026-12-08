import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';

/// The app icon (the ship from assets/ferry.png on its rounded tile).
class AppIcon extends StatelessWidget {
  const AppIcon({super.key, this.size = 40});
  final double size;

  static const asset = 'assets/branding/app_icon.png';

  @override
  Widget build(BuildContext context) {
    final px = (size * MediaQuery.devicePixelRatioOf(context)).ceil();
    return Image.asset(asset, width: size, height: size, cacheWidth: px, filterQuality: FilterQuality.medium);
  }
}

/// The Ferry wordmark: the app icon and the name in Anton.
class Wordmark extends StatelessWidget {
  const Wordmark({super.key, this.size = 40, this.color});
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AppIcon(size: size * 1.15),
        SizedBox(width: size * .25),
        Text(
          'Ferry',
          style: TextStyle(fontFamily: displayFont, fontSize: size, height: 1, color: color ?? c.ink, letterSpacing: .4),
        ),
      ],
    );
  }
}

/// Small online/offline dot.
class StatusDot extends StatelessWidget {
  const StatusDot({super.key, required this.on, this.busy = false});
  final bool on;
  final bool busy;
  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    return Container(
      width: 7,
      height: 7,
      decoration: BoxDecoration(shape: BoxShape.circle, color: on ? c.kelp : (busy ? c.buoy : c.ink3)),
    );
  }
}

/// The dark "water" with gentle waves used behind the transfer lane.
class WavePainter extends CustomPainter {
  WavePainter(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4;
    for (double y = 7; y < size.height; y += 14) {
      final path = Path()..moveTo(0, y);
      for (double x = 0; x <= size.width; x += 4) {
        path.lineTo(x, y + sin(x / 48 * 2 * pi) * 2.5);
      }
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(WavePainter old) => old.color != color;
}

/// A clearly grouped settings/help section heading.
class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(text, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600, height: 1.3)),
      );
}

/// The 6-digit pairing code, large and spaced like v1.
class CodeDigits extends StatelessWidget {
  const CodeDigits(this.code, {super.key, this.size = 46});
  final String code;
  final double size;
  @override
  Widget build(BuildContext context) => Text(
        '${code.substring(0, 3)} ${code.substring(3)}',
        semanticsLabel: code.split('').join(' '),
        style: TextStyle(
          fontFamily: displayFont,
          fontSize: size,
          height: 1,
          letterSpacing: 3,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );
}

void showToast(BuildContext context, String message, {bool error = false, SnackBarAction? action}) {
  final m = ScaffoldMessenger.maybeOf(context);
  if (m != null) showToastOn(m, message, error: error, action: action);
}

/// [showToast] for callers that captured the messenger before an `await`,
/// when the widget that asked may be gone by the time the answer comes.
void showToastOn(ScaffoldMessengerState m, String message, {bool error = false, SnackBarAction? action}) {
  if (!m.mounted) return;
  m.hideCurrentSnackBar();
  m.showSnackBar(SnackBar(
    content: Text(message),
    backgroundColor: error ? const Color(0xFF7E2418) : null,
    duration: Duration(milliseconds: error ? 6000 : 2600),
    action: action,
  ));
}
