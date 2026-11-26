import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../common/format.dart';

enum _Filter { all, sent, received, problems }

/// Every file sent or received, across devices.
class HistoryScreen extends ConsumerStatefulWidget {
  const HistoryScreen({super.key});
  @override
  ConsumerState<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends ConsumerState<HistoryScreen> {
  _Filter _filter = _Filter.all;

  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    final rows = (ref.watch(historyProvider).value ?? const <FileWithTransfer>[]).reversed.toList();
    final devices = ref.watch(devicesByIdProvider).value ?? const {};
    final shown = rows.where((r) => switch (_filter) {
          _Filter.all => true,
          _Filter.sent => r.transfer.direction == Direction.send,
          _Filter.received => r.transfer.direction == Direction.receive,
          _Filter.problems => const {FileStatus.failed, FileStatus.cancelled, FileStatus.rejected}.contains(r.file.status),
        }).toList();

    return Scaffold(
      appBar: AppBar(title: const Text('History')),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Wrap(spacing: 8, children: [
            for (final f in _Filter.values)
              ChoiceChip(
                label: Text(switch (f) {
                  _Filter.all => 'All',
                  _Filter.sent => 'Sent',
                  _Filter.received => 'Received',
                  _Filter.problems => 'Failed or cancelled',
                }),
                selected: _filter == f,
                onSelected: (_) => setState(() => _filter = f),
              ),
          ]),
        ),
        Expanded(
          child: shown.isEmpty
              ? Center(child: Text('Nothing here yet.', style: TextStyle(color: c.ink2)))
              : ListView.separated(
                  itemCount: shown.length,
                  separatorBuilder: (_, _) => const Divider(),
                  itemBuilder: (context, i) {
                    final r = shown[i];
                    final sent = r.transfer.direction == Direction.send;
                    final device = devices[r.transfer.deviceId]?.name ?? 'a device';
                    final status = switch (r.file.status) {
                      FileStatus.done => sent ? 'Delivered' : 'Received',
                      FileStatus.failed => 'Failed',
                      FileStatus.cancelled => 'Cancelled',
                      FileStatus.rejected => 'Declined',
                      FileStatus.paused => 'Paused',
                      FileStatus.active => 'In progress',
                      _ => 'Waiting',
                    };
                    final bad = const {FileStatus.failed, FileStatus.rejected}.contains(r.file.status);
                    return ListTile(
                      leading: Icon(fileIcon(r.file.mimeType, r.file.filename), color: c.ink2),
                      title: Text(r.file.filename, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text('${sent ? 'To' : 'From'} $device · ${fmtSize(r.file.fileSize)} · ${dayLabel(r.file.createdAt)} ${fmtTime(r.file.createdAt)}'),
                      trailing: Text(status, style: TextStyle(color: bad ? c.rust : (r.file.status == FileStatus.done ? c.kelp : c.ink2))),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}
