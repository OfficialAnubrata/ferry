import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';

import '../../core/constants.dart';
import '../../security/device_identity.dart';
import '../../security/pairing.dart';
import '../../transfer_engine/file_names.dart';
import '../protocol/byte_reader.dart';
import '../protocol/frame.dart';
import '../protocol/frame_writer.dart';
import '../protocol/messages.dart';
import '../tls/tls_context.dart';

final _log = Logger('session');

/// What this device tells peers about itself.
class LocalProfile {
  const LocalProfile({required this.name, required this.kind, required this.platform, required this.port, this.lanes = 0});
  final String name;
  final String kind; // phone | tablet | computer
  final String platform; // android | ios | windows | macos | linux
  final int port; // our TLS listening port, so peers can dial back
  final int lanes; // parallel data lanes we can run (0: file data stays on the session)
}

/// A peer as it described itself in the authenticated handshake.
class PeerIdentity {
  const PeerIdentity({
    required this.deviceId,
    required this.publicKey,
    required this.name,
    required this.kind,
    required this.platform,
    required this.appVersion,
    this.port,
    this.lanes = 0,
  });
  final String deviceId;
  final Uint8List publicKey;
  final String name;
  final String kind;
  final String platform;
  final String appVersion;
  final int? port;

  /// Parallel data lanes the peer can run; 0 for peers without lane support.
  final int lanes;
  String get fingerprint => fingerprintOf(publicKey);

  PeerIdentity copyWith({String? name, String? kind}) => PeerIdentity(
        deviceId: deviceId,
        publicKey: publicKey,
        name: name ?? this.name,
        kind: kind ?? this.kind,
        platform: platform,
        appVersion: appVersion,
        port: port,
        lanes: lanes,
      );
}

/// Answers "do we trust this device with this key?".
typedef TrustCheck = Future<bool> Function(String deviceId, Uint8List publicKey);

class HandshakeException implements Exception {
  const HandshakeException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => 'HandshakeException($code): $message';
}

const _kinds = {'phone', 'tablet', 'computer'};
const _platforms = {'android', 'ios', 'windows', 'macos', 'linux', 'other'};

/// One authenticated, encrypted connection to a peer.
///
/// Created only by [PeerSession.connect] or [PeerSession.accept], which run
/// TLS 1.3 and then mutual identity authentication:
///
///   C -> S  hello      {key, nonce, profile}
///   S -> C  hello_ack  {key, nonce, profile, sig_S(transcript "server")}
///   C -> S  auth       {sig_C(transcript "client"), trusted}
///   S -> C  auth_ok    {trusted}
///
/// The transcript contains the hash of the server's TLS certificate, both
/// identity keys and both nonces, so a signature cannot be replayed on
/// another connection and the TLS channel is bound to the identity keys.
class PeerSession {
  PeerSession._({
    required this.socket,
    required this.reader,
    required this.writer,
    required this.isServer,
    required this.peer,
    required this.channelBinding,
    required this.weTrust,
    required this.theyTrust,
    required this.remoteAddress,
    this.remotePort,
  });

  final SecureSocket socket;
  final ByteReader reader;
  final FrameWriter writer;
  final bool isServer;
  PeerIdentity peer;
  final Uint8List channelBinding;
  bool weTrust;
  bool theyTrust;
  final InternetAddress remoteAddress;

  /// The peer's listening port, when we dialed it (null for inbound sessions).
  final int? remotePort;

  /// When the handshake completed. Used to tell a dead session that was
  /// never closed from a duplicate created by both sides dialing at once.
  final DateTime established = DateTime.now();

  bool get trusted => weTrust && theyTrust;
  bool get isClosed => _closed;
  final _closedCompleter = Completer<void>();
  Future<void> get done => _closedCompleter.future;

  bool _closed = false;
  bool _handling = false;
  Timer? _keepalive;
  DateTime _lastHeard = DateTime.now();

  /// Dials a peer. [expectedDeviceId] (from discovery or a pinned record)
  /// aborts the connection if someone else answers.
  static Future<PeerSession> connect({
    required InternetAddress address,
    required int port,
    required DeviceIdentity me,
    required LocalProfile profile,
    required TrustCheck isTrusted,
    String? expectedDeviceId,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final socket = await SecureSocket.connect(
      address,
      port,
      context: clientContext(),
      onBadCertificate: (_) => true, // verified below via the signed transcript
      timeout: timeout,
    );
    socket.setOption(SocketOption.tcpNoDelay, true);
    final reader = ByteReader(socket);
    final writer = FrameWriter(socket);
    try {
      final cert = socket.peerCertificate;
      if (cert == null) throw const HandshakeException('no_cert', 'Peer sent no certificate');
      final certHash = sha256Bytes(cert.der);
      final myNonce = randomNonce();
      await writer.sendControl({
        'type': Msg.hello,
        'versions': supportedProtocolVersions,
        'deviceId': me.deviceId,
        'key': b64(me.publicKey),
        'nonce': b64(myNonce),
        ..._profileFields(profile),
      });
      final ack = await _expect(reader, Msg.helloAck);
      final version = ack.integer('version', min: 1, max: 1000);
      if (!supportedProtocolVersions.contains(version)) {
        throw HandshakeException('version', 'Peer chose unsupported protocol $version');
      }
      final peer = _readIdentity(ack);
      if (peer.deviceId == me.deviceId) throw const HandshakeException('self', 'Connected to myself');
      if (expectedDeviceId != null && expectedDeviceId != peer.deviceId) {
        throw const HandshakeException('unexpected_device', 'A different device answered at that address');
      }
      final peerNonce = ack.bytes('nonce', length: 32);
      final serverSig = ack.bytes('sig', length: 64);
      final serverTranscript = handshakeTranscript(
        label: 'server',
        serverCertHash: certHash,
        clientKey: me.publicKey,
        serverKey: peer.publicKey,
        clientNonce: myNonce,
        serverNonce: peerNonce,
      );
      if (!await DeviceIdentity.verify(peer.publicKey, serverTranscript, serverSig)) {
        throw const HandshakeException('bad_signature', 'Peer failed to prove its identity');
      }
      final weTrust = await isTrusted(peer.deviceId, peer.publicKey);
      final clientTranscript = handshakeTranscript(
        label: 'client',
        serverCertHash: certHash,
        clientKey: me.publicKey,
        serverKey: peer.publicKey,
        clientNonce: myNonce,
        serverNonce: peerNonce,
      );
      await writer.sendControl({
        'type': Msg.auth,
        'sig': b64(await me.sign(clientTranscript)),
        'trusted': weTrust,
      });
      final ok = await _expect(reader, Msg.authOk);
      final session = PeerSession._(
        socket: socket,
        reader: reader,
        writer: writer,
        isServer: false,
        peer: peer,
        channelBinding: certHash,
        weTrust: weTrust,
        theyTrust: ok.boolean('trusted'),
        remoteAddress: address,
        remotePort: port,
      );
      return session;
    } catch (e) {
      writer.close();
      socket.destroy();
      rethrow;
    }
  }

  /// Completes the handshake for a socket accepted by the TLS listener.
  static Future<PeerSession> accept({
    required SecureSocket socket,
    required DeviceIdentity me,
    required LocalProfile profile,
    required TrustCheck isTrusted,
  }) async {
    socket.setOption(SocketOption.tcpNoDelay, true);
    final reader = ByteReader(socket);
    final writer = FrameWriter(socket);
    try {
      final hello = await _expect(reader, Msg.hello);
      final versions = <int>[];
      final raw = hello.body['versions'];
      if (raw is List && raw.length <= 16) {
        for (final v in raw) {
          if (v is int) versions.add(v);
        }
      }
      final common = supportedProtocolVersions.where(versions.contains).toList();
      if (common.isEmpty) {
        await writer.sendControl({'type': Msg.error, 'code': 'version', 'message': 'No common protocol version'});
        throw const HandshakeException('version', 'No common protocol version');
      }
      final peer = _readIdentity(hello);
      if (peer.deviceId == me.deviceId) throw const HandshakeException('self', 'Connected to myself');
      final peerNonce = hello.bytes('nonce', length: 32);
      final myNonce = randomNonce();
      final certHash = me.certificateHash;
      final serverTranscript = handshakeTranscript(
        label: 'server',
        serverCertHash: certHash,
        clientKey: peer.publicKey,
        serverKey: me.publicKey,
        clientNonce: peerNonce,
        serverNonce: myNonce,
      );
      await writer.sendControl({
        'type': Msg.helloAck,
        'version': common.last,
        'deviceId': me.deviceId,
        'key': b64(me.publicKey),
        'nonce': b64(myNonce),
        'sig': b64(await me.sign(serverTranscript)),
        ..._profileFields(profile),
      });
      final auth = await _expect(reader, Msg.auth);
      final clientTranscript = handshakeTranscript(
        label: 'client',
        serverCertHash: certHash,
        clientKey: peer.publicKey,
        serverKey: me.publicKey,
        clientNonce: peerNonce,
        serverNonce: myNonce,
      );
      if (!await DeviceIdentity.verify(peer.publicKey, clientTranscript, auth.bytes('sig', length: 64))) {
        throw const HandshakeException('bad_signature', 'Peer failed to prove its identity');
      }
      final weTrust = await isTrusted(peer.deviceId, peer.publicKey);
      await writer.sendControl({'type': Msg.authOk, 'trusted': weTrust});
      return PeerSession._(
        socket: socket,
        reader: reader,
        writer: writer,
        isServer: true,
        peer: peer,
        channelBinding: certHash,
        weTrust: weTrust,
        theyTrust: auth.boolean('trusted'),
        remoteAddress: socket.remoteAddress,
      );
    } catch (e) {
      writer.close();
      socket.destroy();
      rethrow;
    }
  }

  static Map<String, Object?> _profileFields(LocalProfile p) => {
        'name': p.name,
        'kind': p.kind,
        'platform': p.platform,
        'app': appVersion,
        'port': p.port,
        if (p.lanes > 0) 'lanes': p.lanes,
      };

  static PeerIdentity _readIdentity(Message m) {
    final key = m.bytes('key', length: 32);
    final id = m.id('deviceId');
    if (id != deviceIdOf(key)) {
      throw const HandshakeException('bad_id', 'Device id does not match its key');
    }
    final kind = m.str('kind', max: 20);
    final platform = m.str('platform', max: 20);
    return PeerIdentity(
      deviceId: id,
      publicKey: key,
      name: cleanLabel(m.str('name', max: 200), 'Device'),
      kind: _kinds.contains(kind) ? kind : 'computer',
      platform: _platforms.contains(platform) ? platform : 'other',
      appVersion: m.str('app', max: 40),
      port: m.optInt('port', min: 1, max: 65535),
      lanes: m.optInt('lanes', max: 64)?.clamp(0, maxLanes) ?? 0,
    );
  }

  static Future<Message> _expect(ByteReader reader, String type) async {
    final frame = await reader.readFrame(maxPayload: 0).timeout(handshakeTimeout);
    if (frame is! ControlFrame) throw const HandshakeException('unexpected', 'Expected a control message');
    final msg = Message(frame.body);
    if (msg.type == Msg.error) {
      throw HandshakeException(msg.optStr('code') ?? 'error', msg.optStr('message', max: 500) ?? 'Peer error');
    }
    if (msg.type != type) throw HandshakeException('unexpected', 'Expected $type, got ${msg.type}');
    return msg;
  }

  /// Runs the read loop until the connection ends. [onFrame] is awaited for
  /// every frame, which is what gives the sender backpressure: the next frame
  /// is not read until the previous one has been handled (e.g. written to
  /// disk). Control handlers must therefore return quickly.
  Future<void> run(Future<void> Function(PeerSession, Frame) onFrame) async {
    _keepalive = Timer.periodic(pingInterval, (_) {
      // Time spent handling a frame (for example writing it to a slow disk)
      // is not silence from the peer: its pings are waiting in our buffer.
      if (!_handling && DateTime.now().difference(_lastHeard) > idleTimeout) {
        _log.info('Peer ${peer.name} went quiet; closing');
        close();
      } else {
        send({'type': Msg.ping}).ignore();
      }
    });
    try {
      while (!_closed) {
        final frame = await reader.readFrame();
        _lastHeard = DateTime.now();
        if (frame is ControlFrame) {
          final msg = Message(frame.body);
          if (msg.type == Msg.ping) {
            send({'type': Msg.pong}).ignore();
            continue;
          }
          if (msg.type == Msg.pong) continue;
          if (msg.type == Msg.bye) break;
          if (!trusted && !Msg.untrusted.contains(msg.type)) {
            throw ProtocolException('not_trusted', '${msg.type} needs a paired device');
          }
        } else if (!trusted) {
          throw const ProtocolException('not_trusted', 'File data needs a paired device');
        }
        _handling = true;
        try {
          await onFrame(this, frame);
        } finally {
          _handling = false;
          _lastHeard = DateTime.now();
        }
      }
    } on EndOfStream {
      // peer closed
    } on ProtocolException catch (e) {
      _log.warning('Protocol error from ${peer.name}: $e');
      await send({'type': Msg.error, 'code': e.code, 'message': e.message}).catchError((_) {});
    } on SocketException catch (e) {
      _log.fine('Socket closed (${peer.name}): ${e.message}');
    } on TlsException catch (e) {
      _log.fine('TLS closed (${peer.name}): ${e.message}');
    } catch (e, st) {
      _log.warning('Session with ${peer.name} failed', e, st);
    } finally {
      close();
    }
  }

  Future<void> send(Map<String, Object?> body) {
    if (_closed) return Future.error(const SocketException.closed());
    return writer.sendControl(body);
  }

  Future<void> sendData(String fileId, int chunkIndex, int offset, Uint8List payload) {
    if (_closed) return Future.error(const SocketException.closed());
    return writer.sendData(fileId: fileId, chunkIndex: chunkIndex, offset: offset, payload: payload);
  }

  void close({String? reason}) {
    if (_closed) return;
    _closed = true;
    _keepalive?.cancel();
    Future<void> finish() async {
      if (reason != null) {
        try {
          await writer.sendControl({'type': Msg.bye, 'reason': reason}).timeout(const Duration(seconds: 1));
        } catch (_) {}
      }
      writer.close();
      socket.destroy();
      await reader.cancel().catchError((_) {});
    }

    finish().ignore();
    if (!_closedCompleter.isCompleted) _closedCompleter.complete();
  }
}
