import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/models.dart';
import '../../node/ferry_node.dart';
import '../common/format.dart';
import '../common/widgets.dart';

/// The "crossing" from v1: the other device docks on the left, this one on
/// the right, and files in flight sail across the water between them.
class Channel extends StatelessWidget {
  const Channel({
    super.key,
    required this.peer,
    required this.meName,
    required this.meKind,
    required this.items,
    required this.progress,
  });

  final PeerView? peer;
  final String meName;
  final String meKind;
  final List<FeedItem> items;
  final Map<String, FileProgress> progress;

  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    final narrow = MediaQuery.sizeOf(context).width < 640;
    final p = peer;
    final (state, on) = switch (p) {
      null => ('Not nearby', false),
      _ when p.ready => ('Connected', true),
      _ when !p.trusted => ('Not paired', false),
      _ when p.connecting => ('Connecting…', false),
      _ when p.nearby => ('Nearby', false),
      _ => ('Last seen ${relTime(p.lastSeen)}', false),
    };
    final moving = [
      for (final i in items)
        if (i is FileItem && i.file.status == FileStatus.active) i,
    ];
    final shown = moving.take(2).toList();

    Widget dock({required IconData icon, required String name, required Widget status, required bool me}) {
      final text = Column(
        crossAxisAlignment: me ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
          status,
        ],
      );
      return ConstrainedBox(
        constraints: BoxConstraints(maxWidth: narrow ? 110 : 210),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!me) ...[Icon(icon, size: narrow ? 26 : 30, color: c.ink), const SizedBox(width: 10)],
            if (!(me && narrow)) Flexible(child: text),
            if (me) ...[const SizedBox(width: 10), Icon(icon, size: narrow ? 26 : 30, color: c.ink)],
          ],
        ),
      );
    }

    final caption = switch (p) {
      null => 'Waiting for this device to show up on the network.',
      _ when !p.trusted => 'Pair with ${p.name} to send files and notes.',
      _ when p.ready => narrow ? 'Ready' : 'Drop files anywhere to send them to ${p.name}.',
      _ when p.nearby => 'Connecting to ${p.name}…',
      _ => narrow ? 'Waiting for ${p.name}' : 'Anything you send now goes out when ${p.name} is back.',
    };

    return Padding(
      padding: EdgeInsets.fromLTRB(narrow ? 14 : 28, narrow ? 14 : 22, narrow ? 14 : 28, narrow ? 8 : 14),
      child: Row(
        children: [
          dock(
            icon: deviceIcon(p?.kind ?? 'computer'),
            name: p?.name ?? 'Device',
            me: false,
            status: Row(mainAxisSize: MainAxisSize.min, children: [
              StatusDot(on: on, busy: p?.connecting ?? false),
              const SizedBox(width: 6),
              Flexible(child: Text(state, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: c.ink2))),
            ]),
          ),
          SizedBox(width: narrow ? 10 : 16),
          Expanded(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 250),
              height: shown.length > 1 ? (narrow ? 64 : 70) : (narrow ? 48 : 56),
              decoration: BoxDecoration(color: c.water, borderRadius: BorderRadius.circular(14)),
              clipBehavior: Clip.antiAlias,
              child: Opacity(
                opacity: on || shown.isNotEmpty ? 1 : .55,
                child: CustomPaint(
                  painter: WavePainter(Colors.white.withValues(alpha: .11)),
                  child: LayoutBuilder(builder: (context, box) {
                    if (shown.isEmpty) {
                      return Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 18),
                          child: Text(caption, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: c.waterInk, fontSize: 14, height: 1.3)),
                        ),
                      );
                    }
                    return Stack(children: [
                      for (var i = 0; i < shown.length; i++)
                        _Ferry(
                          key: ValueKey(shown[i].id),
                          item: shown[i],
                          progress: progress[shown[i].id],
                          width: box.maxWidth,
                          top: shown.length > 1 ? (i == 0 ? .3 : .7) : .5,
                          height: box.maxHeight,
                          narrow: narrow,
                        ),
                      if (moving.length > 2)
                        Positioned(
                          right: 10,
                          bottom: 4,
                          child: Text('+${moving.length - 2} more', style: TextStyle(fontSize: 12, color: c.waterInk)),
                        ),
                    ]);
                  }),
                ),
              ),
            ),
          ),
          SizedBox(width: narrow ? 10 : 16),
          dock(
            icon: deviceIcon(meKind),
            name: 'This ${deviceWord(meKind)}',
            me: true,
            status: Text(meName, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: c.ink2)),
          ),
        ],
      ),
    );
  }
}

class _Ferry extends StatelessWidget {
  const _Ferry({
    super.key,
    required this.item,
    required this.progress,
    required this.width,
    required this.height,
    required this.top,
    required this.narrow,
  });

  final FileItem item;
  final FileProgress? progress;
  final double width, height, top;
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    final size = item.file.fileSize;
    final done = progress?.bytes ?? item.file.resumeOffset;
    final frac = size == 0 ? 1.0 : (done / size).clamp(0.0, 1.0);
    // This device docks on the right, so outgoing files sail west.
    final pos = item.mine ? 1 - frac : frac;
    const boatWidth = 150.0;
    final travel = (width - 16 - boatWidth).clamp(0.0, double.infinity);
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 500),
      curve: Curves.linear,
      left: 8 + travel * pos,
      top: height * top - 14,
      child: ClipPath(
        clipper: _Hull(west: item.mine),
        child: Container(
          height: 28,
          width: boatWidth,
          color: c.buoy,
          padding: EdgeInsets.only(left: item.mine ? 17 : 12, right: item.mine ? 12 : 17),
          child: Row(children: [
            Expanded(
              child: Text(item.file.filename, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: c.buoyInk, fontWeight: FontWeight.w600, fontSize: 13)),
            ),
            const SizedBox(width: 6),
            Text('${(frac * 100).floor()}%',
                style: TextStyle(color: c.buoyInk.withValues(alpha: .75), fontSize: 13, fontFeatures: const [FontFeature.tabularFigures()])),
          ]),
        ),
      ),
    );
  }
}

class _Hull extends CustomClipper<Path> {
  _Hull({required this.west});
  final bool west;
  @override
  Path getClip(Size s) {
    const tip = 12.0;
    return west
        ? (Path()
          ..moveTo(tip, 0)
          ..lineTo(s.width, 0)
          ..lineTo(s.width, s.height)
          ..lineTo(tip, s.height)
          ..lineTo(0, s.height / 2)
          ..close())
        : (Path()
          ..moveTo(0, 0)
          ..lineTo(s.width - tip, 0)
          ..lineTo(s.width, s.height / 2)
          ..lineTo(s.width - tip, s.height)
          ..lineTo(0, s.height)
          ..close());
  }

  @override
  bool shouldReclip(_Hull old) => old.west != west;
}
