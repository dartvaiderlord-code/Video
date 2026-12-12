import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'package:flutter/services.dart' show MethodChannel;
import 'protocol.dart';
import 'lan.dart';
import 'lan_room.dart';
import 'video_quality.dart';
import 'room_chat.dart';
import 'certificate_trust.dart';
import 'signaling.dart';
import 'abordage/transport.dart';
import 'abordage/encoder.dart';
import 'abordage/playback.dart';
import 'package:media_kit_video/media_kit_video.dart';

class _Peer {
  _Peer(this.pc);
  final RTCPeerConnection pc;
  final candidates = <RTCIceCandidate>[];
  bool remoteReady = false;
}

class TavernSession extends ChangeNotifier {
  final renderer = RTCVideoRenderer();
  AbordageTransport? _aboTransport;
  AbordageEncoder? _aboEncoder;
  AbordagePlayback? _aboPlayback;
  VideoController? get abordageController => _aboPlayback?.controller;
  bool _abordageRoom = false, _previewAbordage = false;
  String _sourceAbordage = '';
  String? _audioAbordage;
  Map<String, dynamic> _transportStats = {};
  int _lastMediaBytes = 0, _lastMediaMicros = 0;
  double _mediaMbps = 0;
  LanRoom? _lanRoom;
  LanRoute? _lan;
  static const _wifi = MethodChannel('pirate_tavern/multicast');
  bool _wifiLocked = false;
  late final chat = RoomChat((message) {
    _lanRoom?.send(message);
    _signaling?.send(message);
  });
  final _peers = <String, _Peer>{};
  final _previousBytes = <String, (int, DateTime)>{};
  MediaStream? _capture;
  MediaStream? _remote;
  Signaling? _signaling;
  Timer? _stats;
  Future<void>? _initializing;
  List<dynamic> _iceServers = [];
  CaptureProfile _profile = const CaptureProfile();
  Uri? _origin;
  int _epoch = 0;
  bool _disposed = false;
  bool _stopping = false;
  bool busy = false;
  bool hosting = false;
  bool connected = false;
  bool hasVideo = false;
  bool playbackMuted = false;
  String status = 'Добро пожаловать на борт.';
  String invitation = '';
  String metrics = '';
  String warning = '';
  int get viewers =>
      _abordageRoom ? (chat.members.length - 1).clamp(0, 800) : _peers.length;
  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> initialize() => _initializing ??= () async {
    await WebRTC.initialize(
      options: {
        'forceSWCodec': false,
        'zeroPlayoutDelay': true,
        if (Platform.isAndroid)
          'androidAudioConfiguration': AndroidAudioConfiguration.media.toMap(),
      },
    );
    await renderer.initialize();
  }();

  Future<List<DesktopCapturerSource>> sources() async {
    if (!Platform.isWindows) return [];
    await initialize();
    return desktopCapturer.getSources(
      types: [SourceType.Screen, SourceType.Window],
      thumbnailSize: ThumbnailSize(300, 180),
    );
  }

  Future<void> host(
    Uri origin,
    String code,
    DesktopCapturerSource source,
    CaptureProfile profile,
    Uint8List? trustedCa, {
    String? certificatePin,
    LanRoute? lan,
    String? audioSourceId = '0',
    bool preview = false,
    CertificateApprover? confirmCertificate,
    CertificateRememberer? onCertificateRemembered,
  }) async {
    if (!Platform.isWindows) {
      throw const FormatException('Трансляция доступна в Windows-клиенте.');
    }
    validateRoomCode(code);
    if (profile.fps > 120 && !source.id.startsWith('dxgi:')) {
      throw const FormatException(
        'Для высокой частоты выберите монитор с пометкой Абордаж. Захват отдельного окна доступен до 120 FPS.',
      );
    }
    await stop();
    final epoch = _epoch;
    busy = true;
    hosting = true;
    _profile = profile;
    _origin = origin;
    status = 'Захватываем экран и системный звук…';
    _changed();
    try {
      _abordageRoom = true;
      _sourceAbordage = source.id;
      _audioAbordage = audioSourceId;
      _previewAbordage = preview;
      if (lan != null) {
        _lan = lan;
        chat.selfId = 'host';
        chat.iceServers = [];
        status = 'Открываем комнату ${lan.label}…';
        _changed();
        final room = LanRoom(
          route: lan,
          code: code,
          profile: profile,
          onMessage: (message) async {
            if (epoch == _epoch) await _handle(message, epoch);
          },
          onAudience: (addresses) {
            if (epoch == _epoch) _aboTransport?.setViewers(addresses);
          },
          onFailure: (message) {
            if (epoch == _epoch) unawaited(stop(message));
          },
        );
        _lanRoom = room;
        await room.open();
        if (epoch != _epoch) return;
        await _startAbordage(room.credentials, epoch);
        if (epoch != _epoch || !connected) return;
        invitation = room.invite.link;
        _changed();
        return;
      }
      await _connect(
        origin,
        trustedCa,
        {
          'type': 'create',
          'roomCode': validateRoomCode(code),
          'media': {
            'protocol': 'abordage-1',
            'width': profile.width,
            'height': profile.height,
            'fps': profile.fps,
            'mbps': profile.mbps,
          },
        },
        epoch,
        certificatePin: certificatePin,
        confirmCertificate: confirmCertificate,
        onCertificateRemembered: onCertificateRemembered,
      );
    } catch (e) {
      if (epoch == _epoch) await stop(_failure(e));
    }
  }

  Future<void> watch(
    RoomInvite invite,
    String code,
    Uint8List? trustedCa, {
    String? receiveOn,
    String? certificatePin,
    CertificateApprover? confirmCertificate,
    CertificateRememberer? onCertificateRemembered,
  }) async {
    validateRoomCode(code);
    await stop();
    final epoch = _epoch;
    busy = true;
    hosting = false;
    _origin = invite.server;
    status = 'Подключаемся к капитану…';
    _changed();
    try {
      if (invite is LanInvite) {
        _lan = LanRoute(
          invite.server.host,
          invite.server.port,
          receiveOn: receiveOn,
        );
      }
      await _connect(
        invite.server,
        trustedCa,
        {
          ...invite.join(code),
          'supports': ['abordage-1', 'webrtc'],
        },
        epoch,
        lanPin: invite is LanInvite ? invite.pin : null,
        certificatePin: certificatePin,
        confirmCertificate: confirmCertificate,
        onCertificateRemembered: onCertificateRemembered,
      );
    } catch (e) {
      if (epoch == _epoch) await stop(_failure(e));
    }
  }

  String _failure(Object e) {
    if (_lan != null) {
      if (e is HandshakeException) {
        return 'Сертификат капитана не совпал. Запросите новое приглашение LAN.';
      }
      if (e is SocketException || e is TimeoutException) {
        return 'Ошибка LAN. Проверьте адаптер, TCP/UDP ${_lan!.port} и брандмауэр. $e';
      }
    }
    if (e is CertificateDeclinedException) return e.toString();
    if (e is HandshakeException) {
      return 'Проверка TLS не пройдена. Проверьте адрес и срок сертификата; для своего CA импортируйте root.crt и сверьте отпечаток.';
    }
    if (e is SocketException || e is TimeoutException) {
      return 'Сервер недоступен. Проверьте адрес, порт и сеть.';
    }
    return 'Не удалось запустить сессию: $e';
  }

  Future<void> _connect(
    Uri origin,
    Uint8List? ca,
    Map<String, dynamic> first,
    int epoch, {
    String? lanPin,
    String? certificatePin,
    CertificateApprover? confirmCertificate,
    CertificateRememberer? onCertificateRemembered,
  }) async {
    final signaling = Signaling();
    _signaling = signaling;
    await signaling.connect(
      origin: origin,
      trustedCa: ca,
      lanPin: lanPin,
      certificatePin: certificatePin,
      confirmCertificate: confirmCertificate == null
          ? null
          : (certificate) async {
              if (epoch != _epoch) return CertificateAcceptance.reject;
              final result = await confirmCertificate(certificate);
              return epoch == _epoch ? result : CertificateAcceptance.reject;
            },
      onCertificateRemembered: onCertificateRemembered == null
          ? null
          : (certificate) async {
              if (epoch == _epoch) await onCertificateRemembered(certificate);
            },
      firstMessage: first,
      onMessage: (message) async {
        if (epoch == _epoch) await _handle(message, epoch);
      },
      onFailure: (message) {
        if (epoch == _epoch) unawaited(stop(message));
      },
    );
  }

  Future<_Peer> _newPeer(String id, int epoch) async {
    final pc = await createPeerConnection({
      'iceServers': _iceServers,
      'sdpSemantics': 'unified-plan',
    });
    if (epoch != _epoch) {
      await pc.close();
      await pc.dispose();
      throw StateError('Сессия завершена.');
    }
    final peer = _Peer(pc);
    _peers[id] = peer;
    pc.onIceCandidate = (candidate) {
      if (epoch == _epoch && candidate.candidate != null) {
        _signaling?.send({
          'type': 'signal',
          'to': id,
          'data': {'candidate': candidate.toMap()},
        });
      }
    };
    pc.onConnectionState = (state) {
      if (epoch != _epoch) return;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        connected = true;
        busy = false;
        status = hosting
            ? 'Команда на связи · зрителей: $viewers'
            : 'Вы на борту. Прямая трансляция.';
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        status =
            'Медиасоединение не удалось. Проверьте TURN и исходящий канал.';
        busy = false;
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        status = 'Связь прервалась, ожидаем восстановления…';
      }
      _changed();
    };
    if (!hosting) {
      pc.onTrack = (event) {
        if (epoch != _epoch) return;
        if (event.streams.isNotEmpty) {
          _remote = event.streams.first;
          renderer.srcObject = _remote;
          hasVideo = true;
          _changed();
        }
      };
    }
    return peer;
  }

  Future<void> _handle(Map<String, dynamic> msg, int epoch) async {
    if (['members', 'chat', 'voice-signal'].contains(msg['type'])) {
      try {
        await chat.handle(msg);
      } catch (e) {
        chat.error = 'Ошибка голосового чата: $e';
        _changed();
      }
      return;
    }
    switch (msg['type']) {
      case 'error':
        var message = msg['message'] as String? ?? 'Ошибка комнаты.';
        if (hosting &&
            _abordageRoom &&
            _profile.fps > 480 &&
            _profile.fps <= 1000 &&
            message == 'Неверный профиль Абордажа.') {
          message =
              'Сервер отклонил повышенную частоту. Для FPS выше 480 обновите Docker-контейнер до сервера 2.1.0 или выберите до 480 FPS.';
        }
        await stop(message);
      case 'ended':
        await stop('Капитан завершил трансляцию. Нужна новая ссылка.');
      case 'created':
        _iceServers = msg['iceServers'] as List<dynamic>;
        chat.iceServers = _iceServers;
        chat.selfId = msg['id'] as String? ?? '';
        if (msg['abordage'] is Map) {
          await _startAbordage(
            Map<String, dynamic>.from(msg['abordage'] as Map),
            epoch,
          );
        } else {
          await stop(
            'Сервер не поддерживает Абордаж. Обновите Docker-контейнер.',
          );
          return;
        }
        if (epoch != _epoch || !connected) return;
        invitation = RoomInvite(
          _origin!,
          msg['room'] as String,
          msg['token'] as String,
        ).link;
        _changed();
      case 'joined':
        _iceServers = msg['iceServers'] as List<dynamic>;
        chat.iceServers = _iceServers;
        chat.selfId = msg['id'] as String? ?? '';
        if (msg['abordage'] is Map) {
          _abordageRoom = true;
          await _startAbordage(
            Map<String, dynamic>.from(msg['abordage'] as Map),
            epoch,
          );
        } else {
          await initialize();
          await _newPeer('host', epoch);
          _startStats(epoch);
        }
      case 'abordage-nack':
        if (hosting && _abordageRoom) {
          _aboTransport?.retransmit(
            List<int>.from(msg['blocks'] as List),
            viewer: _lanRoom == null ? null : msg['viewer'] as String?,
          );
        }
      case 'viewer-joined':
        if (_abordageRoom) {
          _changed();
          return;
        }
        final id = msg['id'] as String;
        try {
          final peer = await _newPeer(id, epoch);
          for (final track in _capture!.getTracks()) {
            await peer.pc.addTrack(track, _capture!);
          }
          await _preferCodec(peer.pc);
          final offer = await peer.pc.createOffer();
          await peer.pc.setLocalDescription(
            RTCSessionDescription(
              videoQualitySdp(offer.sdp!, _profile),
              offer.type,
            ),
          );
          _signaling?.send({
            'type': 'signal',
            'to': id,
            'data': {
              'description': (await peer.pc.getLocalDescription())!.toMap(),
            },
          });
        } catch (_) {
          final peer = _peers.remove(id);
          await peer?.pc.close();
          await peer?.pc.dispose();
          warning = 'Не удалось подключить одного из зрителей.';
        }
        _changed();
      case 'viewer-left':
        if (_abordageRoom) {
          _changed();
          return;
        }
        final peer = _peers.remove(msg['id']);
        await peer?.pc.close();
        await peer?.pc.dispose();
        _changed();
      case 'signal':
        final peer = _peers[hosting ? msg['from'] : 'host'];
        if (peer == null) return;
        final data = Map<String, dynamic>.from(msg['data'] as Map);
        if (data['description'] != null) {
          final desc = Map<String, dynamic>.from(data['description'] as Map);
          final remoteSdp = desc['sdp'] as String;
          if (!hosting) _profile = videoBudget(remoteSdp) ?? _profile;
          await peer.pc.setRemoteDescription(
            RTCSessionDescription(
              videoQualitySdp(remoteSdp, _profile),
              desc['type'] as String?,
            ),
          );
          peer.remoteReady = true;
          for (final candidate in peer.candidates) {
            await peer.pc.addCandidate(candidate);
          }
          peer.candidates.clear();
          if (!hosting && desc['type'] == 'offer') {
            final answer = await peer.pc.createAnswer();
            await peer.pc.setLocalDescription(
              RTCSessionDescription(
                videoQualitySdp(answer.sdp!, _profile),
                answer.type,
              ),
            );
            _signaling?.send({
              'type': 'signal',
              'data': {
                'description': (await peer.pc.getLocalDescription())!.toMap(),
              },
            });
          }
          if (hosting) await _setSenderQuality(peer.pc);
        }
        if (data['candidate'] != null) {
          final c = Map<String, dynamic>.from(data['candidate'] as Map);
          final candidate = RTCIceCandidate(
            c['candidate'] as String?,
            c['sdpMid'] as String?,
            c['sdpMLineIndex'] as int?,
          );
          if (peer.remoteReady) {
            await peer.pc.addCandidate(candidate);
          } else {
            peer.candidates.add(candidate);
          }
        }
    }
  }

  Future<void> _startAbordage(
    Map<String, dynamic> credentials,
    int epoch,
  ) async {
    try {
      await _runAbordage(credentials, epoch);
    } catch (e) {
      if (epoch == _epoch) await stop(_failure(e));
    }
  }

  Future<void> _runAbordage(Map<String, dynamic> credentials, int epoch) async {
    void fail(String message) {
      if (epoch == _epoch) {
        final s = _transportStats;
        final diagnostic = s.isEmpty
            ? ''
            : '\nМедиа: ${s['bytes'] ?? 0} байт · ${s['packets'] ?? 0} пакетов · '
                  'ошибок проверки ${s['authFailures'] ?? 0} · '
                  'потерь ${s['lost'] ?? 0} · '
                  'потерь отправки ${s['sendFailures'] ?? 0} · '
                  'потерь плеера ${s['playbackDrops'] ?? 0} · '
                  'ожидание ключевого кадра ${s['waitingKeyframe'] ?? true}';
        unawaited(stop('$message$diagnostic'));
      }
    }

    final profile = Map<String, dynamic>.from(credentials['profile'] as Map);
    if (!hosting) {
      _profile = CaptureProfile(
        height: profile['height'] as int,
        fps: profile['fps'] as int,
        mbps: profile['mbps'] as int,
        codec: 'H264',
      );
    }
    final route = _lan;
    if (!hosting && route != null) {
      _lan = LanRoute(
        route.host,
        route.port,
        group: credentials['group'] as String?,
        receiveOn: route.receiveOn,
      );
      if (Platform.isAndroid) {
        _wifiLocked = true;
        await _wifi.invokeMethod<void>('acquire', _lan!.group != null);
        if (epoch != _epoch) return;
      }
    }
    var playbackPort = 0;
    if (!hosting || _previewAbordage) {
      playbackPort = await reserveLoopbackPort();
      if (epoch != _epoch) return;
      final playback = AbordagePlayback();
      _aboPlayback = playback;
      hasVideo = true;
      _changed();
      unawaited(
        playback
            .open(playbackPort, fail)
            .then((_) async {
              if (hosting) await playback.player.setVolume(0);
            })
            .catchError((Object e) {
              fail('$e');
            }),
      );
    }
    final transport = AbordageTransport();
    _aboTransport = transport;
    status = '${_lan?.label ?? 'Абордаж'} · устанавливаем UDP-связь…';
    _changed();
    final inputPort = await transport.start(
      credentials,
      host: _origin!.host,
      lan: _lan,
      publish: hosting,
      playbackPort: playbackPort,
      onStats: (stats) {
        if (epoch == _epoch) _transportStats = stats;
      },
      onFailure: fail,
      onNack: (blocks) =>
          _signaling?.send({'type': 'abordage-nack', 'blocks': blocks}),
    );
    if (epoch != _epoch) return;
    if (hosting) {
      status = 'Абордаж · запускаем кодировщик…';
      _changed();
      final encoder = AbordageEncoder();
      _aboEncoder = encoder;
      await encoder.start(
        profile: _profile,
        source: _sourceAbordage,
        port: inputPort,
        audioSource: _audioAbordage,
        onFailure: fail,
      );
    }
    if (epoch != _epoch) return;
    busy = false;
    connected = true;
    final mode = _lan?.label ?? 'Абордаж';
    status = hosting ? '$mode · комната открыта.' : '$mode · вы на борту.';
    _lastMediaMicros = (_transportStats['micros'] as int?) ?? 0;
    _lastMediaBytes = (_transportStats['bytes'] as int?) ?? 0;
    _stats = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_abordageStats(epoch));
    });
    _changed();
  }

  bool _readingMediaStats = false;
  bool inBackground = false;
  Future<void> _abordageStats(int epoch) async {
    if (_readingMediaStats) return;
    _readingMediaStats = true;
    try {
      final bytes = (_transportStats['bytes'] as int?) ?? 0,
          micros = (_transportStats['micros'] as int?) ?? 0;
      if (micros > _lastMediaMicros) {
        _mediaMbps =
            (bytes - _lastMediaBytes) * 8 / (micros - _lastMediaMicros);
        _lastMediaBytes = bytes;
        _lastMediaMicros = micros;
      }
      final mbps = _mediaMbps, encodedFps = _aboEncoder?.encodingFps ?? 0;
      final playback = _aboPlayback;
      final decode = await playback?.stats();
      if (epoch != _epoch) return;
      if (_lan != null &&
          !hosting &&
          !inBackground &&
          playback != null &&
          decode != null) {
        try {
          final restarted = await playback
              .recoverIfStalled(
                decode,
                bytes,
                muted: playbackMuted,
                resync: () => _aboTransport?.waitForKeyframe(),
              )
              .timeout(const Duration(seconds: 8));
          if (epoch != _epoch) return;
          if (restarted) {
            status = '${_lan!.label} · перезапуск видео №${playback.restarts}';
          } else if (playback.restarts > 0 &&
              decode['vo-configured'] == 'yes') {
            status = '${_lan!.label} · вы на борту.';
          }
        } catch (error) {
          if (epoch == _epoch) {
            await stop('Восстановление видео не удалось. $error');
          }
          return;
        }
      }
      metrics =
          '${_lan?.label ?? 'Абордаж/1'} · UDP + FEC · $viewers зрителей\n'
          'Цель: ${_profile.width}×${_profile.height} · ${_profile.fps} FPS · ${_profile.mbps} Мбит/с\n'
          '${hosting ? 'Отправка' : 'Приём'}: ${mbps.toStringAsFixed(1)} Мбит/с'
          '${hosting ? ' · кодирование ${encodedFps.toStringAsFixed(1)} FPS · ${_aboEncoder?.selected ?? '—'} · ${_aboEncoder?.processingPath ?? ''}' : ''}\n'
          '${decode == null ? '' : 'Декодер: ${decode['size']} · ${decode['decoder']} · оценка FPS потока ${decode['stream-fps']}\nПропуски: декодер ${decode['decoder-frame-drop-count']} · вывод ${decode['frame-drop-count']} (за секунду ${decode['output-drops-per-second']})\n'}'
          '${!hosting && _lan != null ? "Восстановлений видео ${playback?.restarts ?? 0} · повторная синхронизация ${_transportStats['resyncs'] ?? 0}\n" : ""}'
          'FEC восстановлено ${_transportStats['recovered'] ?? 0} · потерь ${_transportStats['lost'] ?? 0} · очередь ${_transportStats['dropped'] ?? 0} · send ${_transportStats['sendFailures'] ?? 0}\n'
          'UDP повторов ${_transportStats['sendBlocked'] ?? 0} · '
          'очередь ${_transportStats['sendQueueBytes'] ?? 0} Б · '
          'потерь плеера ${_transportStats['playbackDrops'] ?? 0} · '
          'проверка ${_transportStats['authFailures'] ?? 0}'
          '${hosting ? '' : ' · ключевой кадр ${_transportStats['waitingKeyframe'] == false ? 'получен' : 'ожидается'}'}';
      _changed();
    } finally {
      _readingMediaStats = false;
    }
  }

  Future<void> _preferCodec(RTCPeerConnection pc) async {
    try {
      final capabilities = await getRtpSenderCapabilities('video');
      final codecs = capabilities.codecs ?? [];
      final requestedCodec = _profile.fps > 60 && _profile.codec == 'H264'
          ? 'VP8'
          : _profile.codec;
      if (requestedCodec != _profile.codec) {
        warning = 'Для 120+ FPS выбран VP8: OpenH264 ограничен 60 FPS.';
      }
      final preferred = codecs
          .where(
            (c) =>
                c.mimeType.toLowerCase() ==
                'video/${requestedCodec.toLowerCase()}',
          )
          .toList();
      if (preferred.isEmpty) {
        warning =
            '${_profile.codec} недоступен, используем согласованный кодек.';
        return;
      }
      final ordered = [
        ...preferred,
        ...codecs.where((c) => !preferred.contains(c)),
      ];
      for (final t in await pc.getTransceivers()) {
        if (t.sender.track?.kind == 'video') {
          await t.setCodecPreferences(ordered);
        }
      }
    } catch (_) {
      warning =
          'Выбор кодека не поддержан, используется автоматическое согласование.';
    }
  }

  Future<void> _setSenderQuality(RTCPeerConnection pc) async {
    for (final sender in await pc.getSenders()) {
      if (sender.track?.kind != 'video') continue;
      final p = sender.parameters;
      p.encodings ??= [RTCRtpEncoding()];
      if (p.encodings!.isEmpty) p.encodings!.add(RTCRtpEncoding());
      for (final e in p.encodings!) {
        e.maxBitrate = _profile.mbps * 1000000;
        e.minBitrate = _profile.fullQuality ? (_profile.mbps * 600000) : 0;
        e.scaleResolutionDownBy = 1.0;
        e.maxFramerate = _profile.fps;
      }
      p.degradationPreference = _profile.fullQuality
          ? RTCDegradationPreference.MAINTAIN_FRAMERATE_AND_RESOLUTION
          : _profile.keepResolution
          ? RTCDegradationPreference.MAINTAIN_RESOLUTION
          : RTCDegradationPreference.MAINTAIN_FRAMERATE;
      try {
        if (!await sender.setParameters(p)) {
          warning = 'Кодек не принял ограничения качества.';
        }
      } catch (_) {
        warning =
            'Параметры качества отклонены кодеком; проверьте фактическую статистику.';
      }
    }
    // getSenders refreshes parameters from native WebRTC; sender.parameters is a snapshot.
    for (final sender in await pc.getSenders()) {
      if (sender.track?.kind != 'video') continue;
      if ((_profile.fullQuality &&
              sender.parameters.degradationPreference !=
                  RTCDegradationPreference.MAINTAIN_FRAMERATE_AND_RESOLUTION) ||
          sender.parameters.encodings?.any(
                (e) =>
                    e.maxBitrate == _profile.mbps * 1000000 &&
                    e.maxFramerate == _profile.fps &&
                    e.scaleResolutionDownBy == 1.0,
              ) !=
              true) {
        warning =
            'WebRTC не подтвердил битрейт/FPS. Проверьте фактическую статистику.';
      }
    }
    _changed();
  }

  void _startStats(int epoch) {
    bool running = false;
    _stats = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (epoch != _epoch || running) return;
      running = true;
      try {
        final lines = <String>[];
        final captureBackend = _capture
            ?.getVideoTracks()
            .firstOrNull
            ?.getSettings()['captureBackend'];
        if (hosting && captureBackend != null) {
          lines.add('Захват: $captureBackend');
        }
        int index = 0;
        for (final entry in _peers.entries.toList()) {
          final reports = await entry.value.pc.getStats();
          final byId = {for (final r in reports) r.id: r};
          for (final r in reports) {
            final v = r.values;
            if ((r.type == 'outbound-rtp' && hosting ||
                    r.type == 'inbound-rtp' && !hosting) &&
                (v['kind'] == 'video' || v['mediaType'] == 'video')) {
              final bytes =
                  (v[hosting ? 'bytesSent' : 'bytesReceived'] as num?)
                      ?.toInt() ??
                  0;
              final key = '${entry.key}:${r.id}', now = DateTime.now();
              final prev = _previousBytes[key];
              _previousBytes[key] = (bytes, now);
              final rate = prev == null
                  ? 0.0
                  : (bytes - prev.$1) *
                        8 /
                        now.difference(prev.$2).inMicroseconds;
              final codec = byId[v['codecId']]?.values['mimeType'] ?? 'кодек —';
              final impl =
                  v[hosting
                      ? 'encoderImplementation'
                      : 'decoderImplementation'];
              lines.add(
                '${hosting ? 'Зритель ${++index}' : 'Видео'}: ${v['frameWidth'] ?? '—'}×${v['frameHeight'] ?? '—'} · ${v['framesPerSecond'] ?? '—'} FPS · ${rate.toStringAsFixed(1)} Мбит/с · $codec${impl == null ? '' : ' · $impl'}${v['qualityLimitationReason'] == null ? '' : ' · ограничение: ${v['qualityLimitationReason']}'}',
              );
            }
            if (r.type == 'candidate-pair' &&
                v['state'] == 'succeeded' &&
                (v['nominated'] == true || v['selected'] == true)) {
              final local = byId[v['localCandidateId']]?.values,
                  remote = byId[v['remoteCandidateId']]?.values;
              final relay =
                  local?['candidateType'] == 'relay' ||
                  remote?['candidateType'] == 'relay';
              final rtt = (v['currentRoundTripTime'] as num?);
              final bandwidth = v['availableOutgoingBitrate'] as num?;
              lines.add(
                '${relay ? 'TURN' : 'Прямое соединение'}${rtt == null ? '' : ' · RTT ${(rtt * 1000).round()} мс'}${bandwidth == null ? '' : ' · оценка канала ${(bandwidth / 1000000).toStringAsFixed(1)} Мбит/с'}',
              );
            }
          }
        }
        if (epoch == _epoch) {
          metrics =
              '${hosting ? 'Цель на зрителя' : 'Согласовано'}: ${_profile.mbps} Мбит/с · ${_profile.fps} FPS\n${lines.join('\n')}';
          _changed();
        }
      } catch (_) {
        /* Some native builds expose a smaller stats set. */
      } finally {
        running = false;
      }
    });
  }

  Future<void> toggleAudio() async {
    if (_aboPlayback != null) {
      playbackMuted = !playbackMuted;
      await _aboPlayback!.player.setVolume(playbackMuted ? 0 : 100);
      _changed();
      return;
    }
    final tracks = _remote?.getAudioTracks() ?? <MediaStreamTrack>[];
    if (tracks.isEmpty) return;
    final nextMuted = !playbackMuted;
    for (final track in tracks) {
      await Helper.setVolume(nextMuted ? 0.0 : 1.0, track);
    }
    playbackMuted = nextMuted;
    _changed();
  }

  Future<void> stop([String? message]) async {
    if (_stopping) return;
    _stopping = true;
    _epoch++;
    _stats?.cancel();
    final signaling = _signaling;
    _signaling = null;
    final room = _lanRoom;
    _lanRoom = null;
    _lan = null;
    final peers = _peers.values.toList();
    _peers.clear();
    final aboTransport = _aboTransport,
        aboEncoder = _aboEncoder,
        aboPlayback = _aboPlayback;
    _aboTransport = null;
    _aboEncoder = null;
    _aboPlayback = null;
    final capture = _capture, remote = _remote;
    _capture = null;
    _remote = null;
    if (renderer.textureId != null) renderer.srcObject = null;
    try {
      await releaseMedia(() => room?.close() ?? Future.value());
      if (_wifiLocked) {
        _wifiLocked = false;
        await releaseMedia(() async => _wifi.invokeMethod<void>('release'));
      }
      await releaseMedia(() => aboEncoder?.stop() ?? Future.value());
      await releaseMedia(() => aboTransport?.close() ?? Future.value());
      await releaseMedia(() => aboPlayback?.stop() ?? Future.value());
      await releaseMedia(() => chat.reset());
      await releaseMedia(() async {
        await signaling?.close();
      });
      for (final p in peers) {
        await releaseMedia(() => p.pc.close());
        await releaseMedia(() => p.pc.dispose());
      }
      for (final t in capture?.getTracks() ?? <MediaStreamTrack>[]) {
        await releaseMedia(() => t.stop());
      }
      await releaseMedia(() async {
        await capture?.dispose();
      });
      await releaseMedia(() async {
        await remote?.dispose();
      });
    } finally {
      busy = false;
      connected = false;
      hosting = false;
      hasVideo = false;
      playbackMuted = false;
      invitation = '';
      metrics = '';
      warning = '';
      _previousBytes.clear();
      _abordageRoom = false;
      _transportStats = {};
      _lastMediaBytes = 0;
      _lastMediaMicros = 0;
      _mediaMbps = 0;
      if (message != null) status = message;
      _stopping = false;
      _changed();
    }
  }

  Future<void> shutdown() async {
    _disposed = true;
    await stop();
    if (_initializing != null) {
      try {
        await _initializing;
        await renderer.dispose();
      } catch (_) {}
    }
    super.dispose();
  }
}
