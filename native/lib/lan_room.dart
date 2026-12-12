import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:basic_utils/basic_utils.dart';

import 'lan.dart';
import 'protocol.dart';

String _secret(int bytes) {
  final random = Random.secure();
  return List.generate(
    bytes,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

(String, String) _identity() {
  final pair = CryptoUtils.generateEcKeyPair();
  final key = pair.privateKey as ECPrivateKey;
  final csr = X509Utils.generateEccCsrPem(
    {'CN': 'Pirate Tavern LAN'},
    key,
    pair.publicKey as ECPublicKey,
  );
  return (
    X509Utils.generateSelfSignedCertificate(key, csr, 7),
    CryptoUtils.encodeEcPrivateKeyToPem(key),
  );
}

typedef LanMessage = Map<String, dynamic>;

class _Member {
  _Member(this.name, [this.socket, this.address]);
  final String name;
  final WebSocket? socket;
  final String? address;
  bool voice = false;
  final clock = Stopwatch()..start();
  int messages = 0;
  bool allow() {
    if (clock.elapsedMilliseconds >= 1000) {
      clock.reset();
      messages = 0;
    }
    return ++messages <= 80;
  }
}

/// The captain owns one temporary WSS room. Media never passes through WSS.
class LanRoom {
  LanRoom({
    required this.route,
    required CaptureProfile profile,
    required String code,
    required this.onMessage,
    required this.onAudience,
    required this.onFailure,
  }) : _code = validateRoomCode(code),
       credentials = {
         'id': _secret(8),
         'key': _secret(32),
         'cipherKey': _secret(32),
         'noncePrefix': _secret(20),
         'port': route.port,
         'group': route.group,
         'profile': {
           'height': profile.height,
           'fps': profile.fps,
           'mbps': profile.mbps,
         },
       };

  final LanRoute route;
  final String _code;
  final LanMessage credentials;
  final Future<void> Function(LanMessage) onMessage;
  final void Function(List<String>) onAudience;
  final void Function(String) onFailure;
  final _members = {'host': _Member('Капитан')};
  final _sockets = <WebSocket>{};
  late final LanInvite invite;
  HttpServer? _server;
  bool _closed = false;
  int _next = 0;
  final _failedJoins = <DateTime>[];
  Future<void> _pending = Future.value();

  Future<void> open() async {
    final (certificate, key) = await Isolate.run(_identity);
    if (_closed) return;
    final pem = utf8.encode(certificate);
    final context = SecurityContext()
      ..useCertificateChainBytes(pem)
      ..usePrivateKeyBytes(utf8.encode(key));
    invite = LanInvite(
      Uri(scheme: 'https', host: route.host, port: route.port),
      _secret(12),
      _secret(24),
      certificateFingerprint(pem),
    );
    final server = await HttpServer.bindSecure(
      InternetAddress(route.host),
      route.port,
      context,
    );
    if (_closed) {
      await server.close(force: true);
      return;
    }
    _server = server;
    server.idleTimeout = const Duration(seconds: 8);
    server.listen(
      _accept,
      onError: (Object _) {
        // A rejected TLS handshake must not interrupt the broadcast.
      },
      onDone: () {
        if (!_closed) onFailure('Локальная комната закрылась.');
      },
    );
    _roster();
  }

  Future<void> _accept(HttpRequest request) async {
    final remote = request.connectionInfo?.remoteAddress;
    if (_closed ||
        remote == null ||
        !isLanAddress(remote) ||
        request.uri.path != '/ws' ||
        request.headers['origin']?.join() != invite.server.origin ||
        !WebSocketTransformer.isUpgradeRequest(request) ||
        _sockets.length >= 16) {
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
      return;
    }
    WebSocket socket;
    try {
      socket = await WebSocketTransformer.upgrade(
        request,
        compression: CompressionOptions.compressionOff,
      );
    } catch (_) {
      return;
    }
    if (_closed) {
      await socket.close();
      return;
    }
    _sockets.add(socket);
    socket.pingInterval = const Duration(seconds: 10);
    final id = 'viewer-${++_next}';
    final deadline = Timer(const Duration(seconds: 8), () => socket.close());
    void leave() {
      deadline.cancel();
      _sockets.remove(socket);
      if (_members.remove(id) != null && !_closed) _roster();
    }

    var rejected = false;
    socket.listen(
      (raw) {
        if (_closed || rejected) return;
        try {
          if (raw is! String || raw.length > 65536) {
            throw const FormatException();
          }
          final message = jsonDecode(raw) as LanMessage;
          final member = _members[id];
          if (member != null) {
            if (member.allow()) _route(id, message);
            return;
          }
          deadline.cancel();
          final now = DateTime.now();
          _failedJoins.removeWhere((t) => now.difference(t).inMinutes >= 1);
          final limited = _failedJoins.length >= 12;
          final validLink =
              message['type'] == 'join' &&
              message['room'] == invite.room &&
              message['token'] == invite.token;
          if (limited ||
              !validLink ||
              message['roomCode'] != _code ||
              _members.length >= 7) {
            if (!limited && validLink && message['roomCode'] != _code) {
              _failedJoins.add(now);
            }
            rejected = true;
            socket.add(
              jsonEncode({
                'type': 'error',
                'message': limited
                    ? 'Слишком много попыток. Повторите через минуту.'
                    : _members.length >= 7
                    ? 'В комнате уже шесть зрителей.'
                    : 'Проверьте ссылку и код комнаты.',
              }),
            );
            unawaited(socket.close());
            return;
          }
          _members[id] = _Member(
            'Матрос ${id.substring(7)}',
            socket,
            remote.address,
          );
          _deliver(id, {
            'type': 'joined',
            'id': id,
            'iceServers': <dynamic>[],
            'abordage': credentials,
          });
          _roster();
        } catch (_) {
          rejected = true;
          unawaited(socket.close(WebSocketStatus.invalidFramePayloadData));
        }
      },
      onError: (Object _) => leave(),
      onDone: leave,
      cancelOnError: true,
    );
  }

  void _deliver(String to, LanMessage message) {
    if (_closed) return;
    if (to == 'host') {
      _pending = _pending
          .then((_) async {
            if (!_closed) await onMessage(message);
          })
          .catchError((Object _) {
            if (!_closed) onFailure('Не удалось обработать сообщение LAN.');
          });
    } else {
      _members[to]?.socket?.add(jsonEncode(message));
    }
  }

  void _broadcast(LanMessage message) {
    for (final id in _members.keys) {
      _deliver(id, message);
    }
  }

  void _roster() {
    onAudience(
      _members.values
          .map((m) => m.address)
          .whereType<String>()
          .toSet()
          .toList(),
    );
    _broadcast({
      'type': 'members',
      'members': [
        for (final m in _members.entries)
          {'id': m.key, 'name': m.value.name, 'voice': m.value.voice},
      ],
    });
  }

  void send(LanMessage message) => _route('host', message);

  void _route(String from, LanMessage msg) {
    if (_closed) return;
    final member = _members[from]!;
    switch (msg['type']) {
      case 'chat':
        final text = (msg['text'] as String).trim();
        if (text.isNotEmpty && text.length <= 2000) {
          _broadcast({'type': 'chat', 'name': member.name, 'text': text});
        }
      case 'voice-state':
        member.voice = msg['enabled'] == true;
        _roster();
      case 'voice-signal':
        final to = msg['to'] as String;
        if (member.voice &&
            _members[to]?.voice == true &&
            to != from &&
            msg['data'] is Map) {
          _deliver(to, {
            'type': 'voice-signal',
            'from': from,
            'data': msg['data'],
          });
        }
      case 'abordage-nack':
        final blocks = msg['blocks'] as List;
        if (blocks.length <= 4 &&
            blocks.every((b) => b is int && b > 0 && b <= 0xffffffff)) {
          // A repair goes directly to the requesting WSS peer. Never use
          // an address supplied by the viewer in its message.
          _deliver('host', {
            'type': 'abordage-nack',
            'blocks': blocks,
            'viewer': member.address,
          });
        }
    }
  }

  Future<void> close() async {
    _closed = true;
    for (final socket in _sockets.toList()) {
      unawaited(socket.close(WebSocketStatus.goingAway));
    }
    await _server?.close(force: true);
    _members.clear();
  }
}
