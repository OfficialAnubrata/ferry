import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/models.dart';
import '../../node/ferry_node.dart';
import '../../platform/device_profile.dart';
import '../../platform/file_actions.dart';
import '../common/format.dart';
import '../common/widgets.dart';

/// One file or note in a conversation, styled like v1's "slips": mine on
/// the right, theirs on the left.
class Slip extends ConsumerWidget {
  const Slip({super.key, required this.item, required this.peer, required this.progress});

  final FeedItem item;
  final PeerView? peer;
  final FileProgress? progress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.fc;
    final mine = item.mine;
    final maxW = MediaQuery.sizeOf(context).width < 640 ? .92 : .88;
    final child = switch (item) {
      NoteItem(:final note) => _NoteBody(note: note, peer: peer),
      FileItem() => _FileBody(item: item as FileItem, peer: peer, progress: progress),
    };
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: (MediaQuery.sizeOf(context).width * maxW).clamp(0, 560),
          minWidth: item is NoteItem ? 0 : 240,
        ),
        child: Container(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            color: mine ? c.mine : c.deck,
            border: Border.all(color: mine ? c.mineLine : c.line),
            borderRadius: mine
                ? const BorderRadius.only(topLeft: Radius.circular(16), topRight: Radius.circular(4), bottomLeft: Radius.circular(16), bottomRight: Radius.circular(16))
                : const BorderRadius.only(topLeft: Radius.circular(4), topRight: Radius.circular(16), bottomLeft: Radius.circular(16), bottomRight: Radius.circular(16)),
          ),
          child: child,
        ),
      ),
    );
  }
}

class _Meta extends ConsumerWidget {
  const _Meta({required this.parts, required this.onRemove});
  final List<String> parts;
  final VoidCallback? onRemove;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.fc;
    return Row(children: [
      Flexible(
        child: Wrap(spacing: 12, runSpacing: 2, children: [
          for (final p in parts) Text(p, style: TextStyle(fontSize: 13, color: c.ink2, fontFeatures: const [FontFeature.tabularFigures()])),
        ]),
      ),
      if (onRemove != null)
        IconButton(
          onPressed: onRemove,
          icon: const Icon(Icons.close, size: 16),
          tooltip: 'Remove from list',
          visualDensity: VisualDensity.compact,
          color: c.ink3,
        ),
    ]);
  }
}

class _NoteBody extends ConsumerWidget {
  const _NoteBody({required this.note, required this.peer});
  final NoteRow note;
  final PeerView? peer;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mine = note.direction == Direction.send;
    final node = ref.read(nodeProvider);
    final parts = [
      if (!mine) 'From ${peer?.name ?? 'device'}',
      fmtTime(note.createdAt),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      SelectableText(note.body, style: const TextStyle(fontSize: 16, height: 1.5)),
      const SizedBox(height: 6),
      _Meta(parts: parts, onRemove: () => node.deleteNote(note.id)),
      if (mine)
        _Status(
          ok: note.status == 'delivered',
          text: note.status == 'delivered'
              ? 'On ${peer?.name ?? 'the other device'}'
              : 'Waiting for ${peer?.name ?? 'the other device'}',
        ),
      const SizedBox(height: 8),
      OutlinedButton.icon(
        onPressed: () async {
          await Clipboard.setData(ClipboardData(text: note.body));
          if (context.mounted) showToast(context, 'Copied');
        },
        icon: const Icon(Icons.copy_outlined, size: 18),
        label: const Text('Copy'),
      ),
    ]);
  }
}

class _Status extends StatelessWidget {
  const _Status({required this.text, this.ok = false, this.warn = false});
  final String text;
  final bool ok, warn;
  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    final color = ok ? c.kelp : warn ? c.rust : c.ink2;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (ok) Icon(Icons.check, size: 16, color: color),
        if (warn) Icon(Icons.error_outline, size: 16, color: color),
        if (ok || warn) const SizedBox(width: 6),
        Flexible(child: Text(text, style: TextStyle(fontSize: 13, color: color))),
      ]),
    );
  }
}

class _FileBody extends ConsumerWidget {
  const _FileBody({required this.item, required this.peer, required this.progress});
  final FileItem item;
  final PeerView? peer;
  final FileProgress? progress;

  TransferFileRow get f => item.file;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.fc;
    final node = ref.read(nodeProvider);
    final mine = item.mine;
    final peerName = peer?.name ?? 'the other device';
    final finished = FileStatus.finished.contains(f.status);
    final localPath = mine ? f.sourcePath : f.destinationPath;
    final preview = localPath != null &&
        (f.status == FileStatus.done || mine) &&
        isPreviewableImage(f.mimeType, f.filename) &&
        File(localPath).existsSync();

    final meta = [
      fmtSize(f.fileSize),
      if (!mine) 'From $peerName',
      fmtTime(f.createdAt),
    ];

    Future<void> act(Future<void> Function() fn) async {
      try {
        await fn();
      } catch (e) {
        if (context.mounted) showToast(context, '$e'.replaceFirst(RegExp(r'^\w+Exception: '), ''), error: true);
      }
    }

    final actions = <Widget>[];
    if (mine && !finished) {
      if (f.status == FileStatus.paused) {
        actions.add(OutlinedButton.icon(onPressed: () => act(() => node.transfers.resume(f.id)), icon: const Icon(Icons.play_arrow, size: 18), label: const Text('Resume')));
      } else if (f.status == FileStatus.active || f.status == FileStatus.queued || f.status == FileStatus.awaiting) {
        actions.add(OutlinedButton.icon(onPressed: () => act(() => node.transfers.pause(f.id)), icon: const Icon(Icons.pause, size: 18), label: const Text('Pause')));
      }
      actions.add(TextButton.icon(onPressed: () => act(() => node.transfers.cancel(f.id)), icon: const Icon(Icons.close, size: 18), label: const Text('Cancel')));
    } else if (mine && f.status == FileStatus.failed) {
      actions.add(FilledButton.icon(onPressed: () => act(() => node.transfers.resume(f.id)), icon: const Icon(Icons.refresh, size: 18), label: const Text('Try again')));
    } else if (!mine && !finished) {
      actions.add(TextButton.icon(onPressed: () => act(() => node.transfers.cancel(f.id)), icon: const Icon(Icons.close, size: 18), label: const Text('Cancel')));
    } else if (!mine && f.status == FileStatus.done && f.destinationPath != null) {
      actions.add(OutlinedButton.icon(
        onPressed: () => act(() async {
          final revealed = await openReceived(f.destinationPath!);
          if (revealed && context.mounted) {
            showToast(context, DeviceProfile.isMobile
                ? 'Ferry doesn’t open programs from other devices. Find it in your files app.'
                : 'Programs from other devices open in their folder, not directly.');
          }
        }),
        icon: const Icon(Icons.open_in_new, size: 18),
        label: const Text('Open'),
      ));
      if (DeviceProfile.isDesktop) {
        actions.add(TextButton.icon(
          onPressed: () => act(() => openReceived(f.destinationPath!, reveal: true)),
          icon: const Icon(Icons.folder_outlined, size: 18),
          label: const Text('Show in folder'),
        ));
      }
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      if (preview) ...[
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320, minHeight: 80),
            child: Image.file(File(localPath), fit: BoxFit.cover, width: double.infinity, cacheWidth: 900,
                errorBuilder: (_, _, _) => const SizedBox.shrink()),
          ),
        ),
        const SizedBox(height: 10),
      ],
      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (!preview) ...[
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(color: mine ? c.deck : c.tile, borderRadius: BorderRadius.circular(10)),
            child: Icon(fileIcon(f.mimeType, f.filename), size: 22, color: c.ink),
          ),
          const SizedBox(width: 14),
        ],
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
              f.relativeDir == null ? f.filename : '${f.relativeDir}/${f.filename}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w500, fontSize: 15.5, height: 1.35),
            ),
            const SizedBox(height: 3),
            _Meta(parts: meta, onRemove: finished || (!mine) ? () => act(() => node.transfers.remove(f.id)) : null),
            if (f.status == FileStatus.active || (f.status == FileStatus.paused && !finished) || f.status == FileStatus.verifying)
              _Progress(file: f, progress: progress, mine: mine, peerName: peerName)
            else
              _statusLine(mine, peerName),
          ]),
        ),
      ]),
      if (actions.isNotEmpty) ...[
        const SizedBox(height: 10),
        Wrap(spacing: 8, runSpacing: 8, children: actions),
      ],
    ]);
  }

  Widget _statusLine(bool mine, String peerName) {
    final online = peer?.ready ?? false;
    switch (f.status) {
      case FileStatus.done:
        return mine ? _Status(ok: true, text: 'Saved on $peerName') : const _Status(ok: true, text: 'Saved here');
      case FileStatus.failed:
        return _Status(warn: true, text: f.error ?? 'Failed');
      case FileStatus.cancelled:
        return _Status(text: f.error ?? 'Cancelled');
      case FileStatus.rejected:
        return _Status(warn: true, text: f.error ?? 'Declined');
      case FileStatus.awaiting:
        return _Status(text: mine ? 'Waiting for $peerName to accept' : 'Waiting for you to accept');
      default:
        if (mine) return _Status(text: online ? 'Queued' : 'Goes out when $peerName is nearby');
        return _Status(text: online ? 'Waiting for $peerName to continue' : 'Resumes when $peerName is back');
    }
  }
}

class _Progress extends StatelessWidget {
  const _Progress({required this.file, required this.progress, required this.mine, required this.peerName});
  final TransferFileRow file;
  final FileProgress? progress;
  final bool mine;
  final String peerName;

  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    final size = file.fileSize;
    final done = (progress?.bytes ?? file.resumeOffset).clamp(0, size);
    final frac = size == 0 ? 1.0 : done / size;
    final pct = (frac * 100).floor();
    final rate = progress?.rate ?? 0;
    final parts = <String>[];
    if (file.status == FileStatus.paused) {
      parts.add('Paused');
    } else if (file.status == FileStatus.verifying) {
      parts.add('Checking integrity…');
    } else if (rate > 0) {
      parts
        ..add('${fmtSize(rate)}/s')
        ..add(fmtEta(progress!.eta));
    } else {
      parts.add('${fmtSize(done)} of ${fmtSize(size)}');
    }
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(3),
          child: TweenAnimationBuilder<double>(
            tween: Tween(end: frac),
            duration: const Duration(milliseconds: 350),
            builder: (_, v, _) => LinearProgressIndicator(value: v, minHeight: 6, backgroundColor: c.track, color: c.ink),
          ),
        ),
        const SizedBox(height: 6),
        Wrap(spacing: 12, children: [
          Text('$pct%', style: TextStyle(fontSize: 13, color: c.ink, fontWeight: FontWeight.w500, fontFeatures: const [FontFeature.tabularFigures()])),
          for (final p in parts.where((p) => p.isNotEmpty))
            Text(p, style: TextStyle(fontSize: 13, color: c.ink2, fontFeatures: const [FontFeature.tabularFigures()])),
        ]),
      ]),
    );
  }
}
