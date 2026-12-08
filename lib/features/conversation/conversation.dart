import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../domain/models.dart';
import '../../node/ferry_node.dart';
import '../../platform/device_profile.dart';
import '../../platform/storage.dart';
import '../common/format.dart';
import '../common/widgets.dart';
import '../home/connect.dart';
import 'lane.dart';
import 'slip.dart';

/// Files and notes exchanged with one device.
class ConversationPane extends ConsumerStatefulWidget {
  const ConversationPane({super.key, required this.deviceId, this.standalone = false});
  final String deviceId;
  final bool standalone; // full screen on phones: show a header with back

  @override
  ConsumerState<ConversationPane> createState() => _ConversationPaneState();
}

class _ConversationPaneState extends ConsumerState<ConversationPane> {
  final _scroll = ScrollController();
  final _note = TextEditingController();
  final _noteFocus = FocusNode();
  bool _dragging = false;
  bool _sending = false;
  int _lastCount = -1;

  @override
  void initState() {
    super.initState();
    _note.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _scroll.dispose();
    _note.dispose();
    _noteFocus.dispose();
    super.dispose();
  }

  FerryNode get node => ref.read(nodeProvider);

  void _toBottom({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      final target = _scroll.position.maxScrollExtent;
      if (animate && !MediaQuery.of(context).disableAnimations) {
        _scroll.animateTo(target, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      } else {
        _scroll.jumpTo(target);
      }
    });
  }

  Future<void> _send(Future<List<SendSource>> Function() pick) async {
    final peer = ref.read(peerProvider(widget.deviceId));
    if (peer == null || !peer.trusted) {
      showToast(context, 'Pair with this device first.', error: true);
      return;
    }
    setState(() => _sending = true);
    try {
      final sources = await pick();
      if (sources.isEmpty) return;
      await node.sendFiles(widget.deviceId, sources);
      _toBottom();
    } catch (e) {
      if (mounted) showToast(context, 'Couldn’t send: $e', error: true);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _pickFiles({FileType type = FileType.any}) =>
      _send(() async => sourcesFromPicked(await FilePicker.pickFiles(type: type)));

  Future<void> _pickFolder() => _send(() async {
        // ignore: deprecated_member_use
        final dir = await FilePicker.getDirectoryPath(dialogTitle: 'Send a folder');
        if (dir == null) return const [];
        return sourcesFromPaths([dir]);
      });

  Future<void> _sendNote() async {
    final text = _note.text;
    if (text.trim().isEmpty) return;
    try {
      await node.sendNote(widget.deviceId, text);
      _note.clear();
      _toBottom();
    } catch (e) {
      if (!mounted) return;
      showToast(context, 'Couldn’t send the note. ${e.toString().replaceFirst(RegExp(r'^\w+(Error|Exception): '), '')}', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    final peer = ref.watch(peerProvider(widget.deviceId));
    final feed = ref.watch(feedProvider(widget.deviceId));
    final progress = ref.watch(progressProvider).value ?? const {};
    final items = feed.value ?? const <FeedItem>[];
    final narrow = MediaQuery.sizeOf(context).width < 640;

    if (items.length != _lastCount) {
      final first = _lastCount < 0;
      _lastCount = items.length;
      _toBottom(animate: !first);
    }

    final pane = Column(children: [
      if (widget.standalone) _header(peer),
      Container(
        color: c.hull,
        child: Channel(
          peer: peer,
          meName: node.settings.deviceName,
          meKind: node.kind,
          items: items,
          progress: progress,
        ),
      ),
      Expanded(
        child: items.isEmpty
            ? _empty(peer)
            : ListView.builder(
                controller: _scroll,
                padding: EdgeInsets.fromLTRB(narrow ? 12 : 28, 4, narrow ? 12 : 28, 28),
                itemCount: items.length,
                itemBuilder: (context, i) {
                  final item = items[i];
                  final day = dayLabel(item.createdAt);
                  final showDay = i == 0 || dayLabel(items[i - 1].createdAt) != day;
                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 780),
                      child: Column(children: [
                        if (showDay)
                          Padding(
                            padding: const EdgeInsets.only(top: 14, bottom: 6),
                            child: Text(day, style: TextStyle(fontSize: 13, color: c.ink2)),
                          ),
                        Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: Slip(key: ValueKey(item.id), item: item, peer: peer, progress: progress[item.id]),
                        ),
                      ]),
                    ),
                  );
                },
              ),
      ),
      _composer(peer),
    ]);

    final body = Stack(children: [
      pane,
      if (_dragging) _dropOverlay(peer),
    ]);

    if (!DeviceProfile.isDesktop) return body;
    return DropTarget(
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (d) {
        setState(() => _dragging = false);
        _send(() => sourcesFromDrop(d.files));
      },
      child: body,
    );
  }

  Widget _header(PeerView? peer) {
    final c = context.fc;
    return Material(
      color: c.deck,
      child: SafeArea(
        bottom: false,
        child: Container(
          height: 56,
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: c.line))),
          child: Row(children: [
            IconButton(onPressed: () => context.go('/'), icon: const Icon(Icons.arrow_back), tooltip: 'Back'),
            Expanded(
              child: Text(peer?.name ?? 'Device', maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
            ),
            if (peer != null) _DeviceMenu(peer: peer),
          ]),
        ),
      ),
    );
  }

  Widget _empty(PeerView? peer) {
    final c = context.fc;
    final name = peer?.name ?? 'this device';
    final text = peer?.trusted == true
        ? (DeviceProfile.isDesktop
            ? 'Drop files here, press Send files, or write a note. Everything you send shows up on both devices.'
            : 'Tap Send files to move photos and documents to $name. Anything $name sends shows up here.')
        : 'Pair with $name once. After that, the two devices connect by themselves whenever they’re on the same network.';
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(peer?.trusted == true ? 'Nothing sent yet' : 'Not paired yet',
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(text, textAlign: TextAlign.center, style: TextStyle(color: c.ink2)),
            if (peer != null && !peer.trusted) ...[
              const SizedBox(height: 18),
              FilledButton.icon(
                onPressed: peer.nearby ? () => node.pair(peer.deviceId) : null,
                icon: const Icon(Icons.link),
                label: Text(peer.nearby ? 'Pair with ${peer.name}' : 'Not nearby'),
              ),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _composer(PeerView? peer) {
    final c = context.fc;
    final enabled = peer?.trusted ?? false;
    final narrow = MediaQuery.sizeOf(context).width < 640;
    final compact = narrow && _noteFocus.hasFocus;
    final sendButton = DeviceProfile.isMobile
        ? PopupMenuButton<String>(
            enabled: enabled && !_sending,
            tooltip: 'Send files',
            onSelected: (v) => v == 'media' ? _pickFiles(type: FileType.media) : _pickFiles(),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'media', child: ListTile(leading: Icon(Icons.photo_library_outlined), title: Text('Photos and videos'))),
              PopupMenuItem(value: 'files', child: ListTile(leading: Icon(Icons.folder_open_outlined), title: Text('Files'))),
            ],
            child: _SendFilesFace(compact: compact, busy: _sending, enabled: enabled),
          )
        : PopupMenuButton<String>(
            enabled: enabled && !_sending,
            tooltip: 'Send files',
            onSelected: (v) => v == 'folder' ? _pickFolder() : _pickFiles(),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'files', child: ListTile(leading: Icon(Icons.insert_drive_file_outlined), title: Text('Files…'))),
              PopupMenuItem(value: 'folder', child: ListTile(leading: Icon(Icons.folder_outlined), title: Text('A folder…'))),
            ],
            child: _SendFilesFace(compact: compact, busy: _sending, enabled: enabled),
          );

    return Material(
      color: c.deck,
      child: Container(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: c.line))),
        padding: EdgeInsets.fromLTRB(narrow ? 12 : 28, 12, narrow ? 12 : 28, 12),
        child: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 780),
              child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                sendButton,
                const SizedBox(width: 10),
                Expanded(
                  child: CallbackShortcuts(
                    bindings: {
                      if (!DeviceProfile.isMobile) const SingleActivator(LogicalKeyboardKey.enter): _sendNote,
                    },
                    child: TextField(
                      controller: _note,
                      focusNode: _noteFocus,
                      enabled: enabled,
                      minLines: 1,
                      maxLines: 5,
                      maxLength: 40000,
                      buildCounter: (_, {required currentLength, required isFocused, maxLength}) => null,
                      textInputAction: DeviceProfile.isMobile ? TextInputAction.send : TextInputAction.newline,
                      onSubmitted: (_) => _sendNote(),
                      decoration: InputDecoration(hintText: enabled ? 'Write a note' : 'Pair to send notes', isDense: true),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: 44,
                  height: 44,
                  child: OutlinedButton(
                    onPressed: enabled && _note.text.trim().isNotEmpty ? _sendNote : null,
                    style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                    child: const Icon(Icons.arrow_forward, size: 20, semanticLabel: 'Send note'),
                  ),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Widget _dropOverlay(PeerView? peer) {
    final c = context.fc;
    return Positioned.fill(
      child: Container(
        color: const Color(0xE60D262F),
        alignment: Alignment.center,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 72, vertical: 56),
          decoration: BoxDecoration(
            border: Border.all(color: c.buoy, width: 2),
            borderRadius: BorderRadius.circular(28),
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('Drop to send', style: TextStyle(fontFamily: displayFont, fontSize: 48, color: c.buoy, height: 1.1)),
            const SizedBox(height: 10),
            Text(
              peer?.ready == true ? 'It goes to ${peer!.name}' : 'It goes out when ${peer?.name ?? 'the device'} is nearby',
              style: const TextStyle(color: Color(0xFFE2EDF0), fontSize: 16),
            ),
          ]),
        ),
      ),
    );
  }
}

class _SendFilesFace extends StatelessWidget {
  const _SendFilesFace({required this.compact, required this.busy, required this.enabled});
  final bool compact, busy, enabled;
  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    return Opacity(
      opacity: enabled ? 1 : .45,
      child: Container(
        height: 44,
        padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 14),
        decoration: BoxDecoration(color: c.buoy, borderRadius: BorderRadius.circular(10)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          busy
              ? SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: c.buoyInk))
              : Icon(Icons.add, size: 20, color: c.buoyInk),
          if (!compact) ...[
            const SizedBox(width: 8),
            Text('Send files', style: TextStyle(color: c.buoyInk, fontWeight: FontWeight.w600, fontSize: 14.5)),
          ],
        ]),
      ),
    );
  }
}

/// Per-device actions: connect now, pair again, forget.
class _DeviceMenu extends ConsumerWidget {
  const _DeviceMenu({required this.peer});
  final PeerView peer;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final node = ref.read(nodeProvider);
    return PopupMenuButton<String>(
      tooltip: 'Device options',
      onSelected: (v) async {
        if (v == 'connect') connectToPeer(context, node, peer).ignore();
        if (v == 'pair') node.pair(peer.deviceId);
        if (v == 'forget') {
          final ok = await confirmForget(context, peer.name);
          if (ok) {
            await node.forget(peer.deviceId);
            if (context.mounted) showToast(context, 'Removed ${peer.name}');
          }
        }
      },
      itemBuilder: (_) => [
        if (!peer.trusted) const PopupMenuItem(value: 'pair', child: Text('Pair')),
        if (peer.trusted && !peer.connected)
          PopupMenuItem(value: 'connect', enabled: !peer.connecting, child: const Text('Connect now')),
        if (peer.trusted) const PopupMenuItem(value: 'forget', child: Text('Forget this device')),
      ],
    );
  }
}

Future<bool> confirmForget(BuildContext context, String name) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Forget $name?'),
        content: Text('$name will need to pair again before it can send or receive. History stays.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Forget')),
        ],
      ),
    ) ??
    false;
