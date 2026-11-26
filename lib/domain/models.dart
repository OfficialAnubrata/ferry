import 'dart:async';

/// A local file the user chose to send.
class SendSource {
  const SendSource({
    required this.path,
    required this.name,
    required this.size,
    required this.modifiedMs,
    this.relativeDir = const [],
    this.mime,
  });
  final String path;
  final String name;
  final int size;
  final int modifiedMs;
  final List<String> relativeDir; // for folder transfers
  final String? mime;
}

/// Live, in-memory transfer progress (never written to the database at this
/// rate).
class FileProgress {
  const FileProgress({required this.bytes, required this.rate, required this.size});
  final int bytes;
  final double rate; // bytes per second, 0 when stalled
  final int size;

  Duration? get eta {
    if (rate <= 0) return null;
    return Duration(milliseconds: ((size - bytes) / rate * 1000).round());
  }
}

class OfferedFile {
  const OfferedFile({required this.name, required this.size, this.relativeDir = ''});
  final String name;
  final int size;
  final String relativeDir;
}

/// Something the UI should react to (dialogs, toasts).
sealed class NodeEvent {
  const NodeEvent();
}

/// A device asked to pair; the user must compare [code] and decide.
class PairingPromptEvent extends NodeEvent {
  PairingPromptEvent({required this.deviceId, required this.deviceName, required this.kind, required this.code});
  final String deviceId;
  final String deviceName;
  final String kind;
  final String code;
}

enum PairingStage { connecting, showCode, accepted, declined, failed }

/// Progress of a pairing this device started.
class PairingProgressEvent extends NodeEvent {
  const PairingProgressEvent({required this.deviceId, required this.deviceName, required this.stage, this.code, this.message});
  final String deviceId;
  final String deviceName;
  final PairingStage stage;
  final String? code;
  final String? message;
}

/// The responder side closed or the prompt expired.
class PairingPromptClosedEvent extends NodeEvent {
  const PairingPromptClosedEvent(this.deviceId);
  final String deviceId;
}

/// Incoming files that need the user's approval.
class IncomingOfferEvent extends NodeEvent {
  IncomingOfferEvent({
    required this.transferId,
    required this.deviceId,
    required this.deviceName,
    required this.files,
    required this.totalBytes,
  });
  final String transferId;
  final String deviceId;
  final String deviceName;
  final List<OfferedFile> files;
  final int totalBytes;
  final decision = Completer<bool>();
}

class ToastEvent extends NodeEvent {
  const ToastEvent(this.message, {this.isError = false});
  final String message;
  final bool isError;
}
