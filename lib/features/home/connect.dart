import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/constants.dart';
import '../../networking/discovery/network_info.dart';
import '../../node/ferry_node.dart';
import '../common/format.dart';
import '../common/widgets.dart';

/// Connects to a paired device right away, on top of the automatic
/// connection. If it can't be reached, offers to type its address,
/// prefilled with where it was last reached. True once connected.
Future<bool> connectToPeer(BuildContext context, FerryNode node, PeerView peer) async {
  // The widget that asked usually goes away on success (the button hides
  // once the device is connected), so hold on to what the answer needs.
  final messenger = ScaffoldMessenger.maybeOf(context);
  final navigator = Navigator.maybeOf(context);
  final ok = await node.connectNow(peer.deviceId);
  if (messenger == null) return ok;
  if (ok) {
    showToastOn(messenger, 'Connected to ${peer.name}');
    return true;
  }
  final last = node.lastAddressOf(peer.deviceId);
  showToastOn(
    messenger,
    'Couldn’t reach ${peer.name}. Check that Ferry is open on it, or enter its address.',
    error: true,
    action: navigator == null
        ? null
        : SnackBarAction(
            label: 'Enter address',
            onPressed: () {
              if (!navigator.mounted) return;
              showDialog<void>(
                context: navigator.context,
                builder: (_) => ManualConnectDialog(initialAddress: last),
              );
            },
          ),
  );
  return false;
}

/// "Connect" for a paired device that is not connected right now. The
/// devices still connect by themselves; this is for not waiting.
class ConnectButton extends ConsumerStatefulWidget {
  const ConnectButton({super.key, required this.peer});
  final PeerView peer;

  @override
  ConsumerState<ConnectButton> createState() => _ConnectButtonState();
}

class _ConnectButtonState extends ConsumerState<ConnectButton> {
  bool _busy = false;

  Future<void> _connect() async {
    setState(() => _busy = true);
    try {
      await connectToPeer(context, ref.read(nodeProvider), widget.peer);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _busy || widget.peer.connecting;
    return Tooltip(
      message: 'Connect to ${widget.peer.name} now',
      child: OutlinedButton(
        onPressed: busy ? null : _connect,
        style: OutlinedButton.styleFrom(minimumSize: const Size(0, 34), padding: const EdgeInsets.symmetric(horizontal: 14)),
        // Same width either way, so the row doesn't jump.
        child: Stack(alignment: Alignment.center, children: [
          Opacity(opacity: busy ? 0 : 1, child: const Text('Connect')),
          if (busy) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
        ]),
      ),
    );
  }
}

/// Fallback when discovery cannot work: type the other device's address.
class ManualConnectDialog extends ConsumerStatefulWidget {
  const ManualConnectDialog({super.key, this.initialAddress});

  /// Prefills the field, e.g. where a paired device was last reached.
  final String? initialAddress;

  @override
  ConsumerState<ManualConnectDialog> createState() => _ManualConnectDialogState();
}

class _ManualConnectDialogState extends ConsumerState<ManualConnectDialog> {
  late final _addr = TextEditingController(text: widget.initialAddress);
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _addr.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final node = ref.read(nodeProvider);
    final text = _addr.text.trim();
    final m = RegExp(r'^\[?([^\]]+?)\]?(?::(\d{1,5}))?$').firstMatch(text);
    if (m == null) {
      setState(() => _error = 'Enter an address like 192.168.43.1:$preferredTcpPort');
      return;
    }
    final port = int.tryParse(m.group(2) ?? '') ?? preferredTcpPort;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final peer = await node.connectManual(m.group(1)!, port);
      if (!mounted) return;
      Navigator.pop(context);
      context.go('/device/${peer.deviceId}');
      if (!peer.trusted) node.pair(peer.deviceId);
    } catch (e) {
      setState(() => _error = 'Couldn’t connect. Check the address and that Ferry is open there.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.fc;
    final node = ref.read(nodeProvider);
    return AlertDialog(
      title: const Text('Connect by address'),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('On the other device, open Settings in Ferry to see its address.', style: TextStyle(color: c.ink2)),
        const SizedBox(height: 14),
        TextField(
          controller: _addr,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: InputDecoration(hintText: '192.168.43.1:$preferredTcpPort', errorText: _error),
          onSubmitted: (_) => _connect(),
        ),
        const SizedBox(height: 12),
        FutureBuilder(
          future: localNetworks(),
          builder: (_, snap) => Text(
            'This ${deviceWord(node.kind)}: ${(snap.data ?? const []).map((n) => '${n.address.address}:${node.port}').join(', ')}',
            style: TextStyle(fontSize: 13, color: c.ink2),
          ),
        ),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: _busy ? null : _connect, child: Text(_busy ? 'Connecting…' : 'Connect')),
      ],
    );
  }
}
