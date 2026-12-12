import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import '../lan.dart';
import 'wire.dart';
import 'mpegts.dart';
import 'playout.dart';
import 'datagram_queue.dart';

class AbordageException implements Exception {
  AbordageException(this.message);
  final String message;
  @override
  String toString() => message;
}

class AbordageTransport {
  final _events = ReceivePort();
  final _workerErrors = ReceivePort();
  final _ready = Completer<int>();
  Isolate? _isolate;
  SendPort? _commands;
  bool _closed = false;
  Future<int> start(
    Map<String, dynamic> credentials, {
    required String host,
    required bool publish,
    int playbackPort = 0,
    LanRoute? lan,
    required void Function(Map<String, dynamic>) onStats,
    required void Function(String) onFailure,
    void Function(List<int>)? onNack,
  }) async {
    _workerErrors.listen((dynamic error) {
      if (_closed) return;
      final message = 'Медиатранспорт остановлен: ${error ?? 'worker exited'}';
      if (!_ready.isCompleted) {
        _ready.completeError(AbordageException(message));
      } else {
        onFailure(message);
      }
    });
    _events.listen((dynamic value) {
      final m = Map<String, dynamic>.from(value as Map);
      switch (m['type']) {
        case 'control':
          _commands = m['port'] as SendPort?;
        case 'ready':
          if (!_ready.isCompleted) _ready.complete(m['port'] as int);
        case 'nack':
          if (!_closed) onNack?.call(List<int>.from(m['blocks'] as List));
        case 'stats':
          if (!_closed) onStats(m);
        case 'error':
          if (!_ready.isCompleted) {
            _ready.completeError(AbordageException(m['message'] as String));
          } else if (!_closed) {
            onFailure(m['message'] as String);
          }
      }
    });
    unawaited(
      Isolate.spawn(
            _worker,
            {
              'events': _events.sendPort,
              'credentials': credentials,
              'host': host,
              'lan': lan,
              'publish': publish,
              'playbackPort': playbackPort,
            },
            onError: _workerErrors.sendPort,
            onExit: _workerErrors.sendPort,
          )
          .then((isolate) {
            _isolate = isolate;
            if (_closed) isolate.kill(priority: Isolate.immediate);
          })
          .catchError((Object error) {
            if (!_ready.isCompleted) _ready.completeError(error);
          }),
    );
    return _ready.future;
  }

  void setViewers(List<String> addresses) {
    if (!_closed) _commands?.send({'viewers': addresses});
  }

  void waitForKeyframe() {
    if (!_closed) _commands?.send('resync');
  }

  void retransmit(List<int> blocks, {String? viewer}) {
    if (!_closed) _commands?.send({'blocks': blocks, 'viewer': viewer});
  }

  Future<void> close() async {
    _closed = true;
    _commands?.send('stop');
    // Worker has no external resources beyond sockets. Kill also covers startup.
    _isolate?.kill(priority: Isolate.immediate);
    _events.close();
    _workerErrors.close();
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('Сессия завершена.'));
    }
  }
}

Future<int> reserveLoopbackPort() async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  socket.close();
  return port;
}

void tuneUdp(RawDatagramSocket socket) {
  try {
    socket.setRawOption(
      RawSocketOption.fromInt(
        Platform.isWindows ? 0xffff : 1,
        Platform.isWindows ? 0x1002 : 8,
        2 * 1024 * 1024,
      ),
    );
    socket.setRawOption(
      RawSocketOption.fromInt(
        Platform.isWindows ? 0xffff : 1,
        Platform.isWindows ? 0x1001 : 7,
        2 * 1024 * 1024,
      ),
    );
  } catch (_) {
    /* OS limits do not change protocol correctness. */
  }
}

Future<void> _worker(Map<String, dynamic> config) async {
  final events = config['events'] as SendPort, commands = ReceivePort();
  events.send({'type': 'control', 'port': commands.sendPort});
  RawDatagramSocket? network, input, output;
  final timers = <Timer>[];
  var alive = true;
  void fail(Object error) {
    if (alive) events.send({'type': 'error', 'message': 'Абордаж: $error'});
  }

  try {
    final c = Map<String, dynamic>.from(config['credentials'] as Map);
    final id = unhex(c['id'] as String), key = unhex(c['key'] as String);
    final cipherKey = unhex(c['cipherKey'] as String),
        prefix = unhex(c['noncePrefix'] as String);
    if (id.length != 8 ||
        key.length != 32 ||
        cipherKey.length != 32 ||
        prefix.length != 20) {
      throw const FormatException('Неверные ключи транспорта.');
    }
    final lan = config['lan'] as LanRoute?;
    final cipher = BlockCipher(cipherKey, prefix),
        replay = ReplayWindow(),
        assembler = BlockAssembler(maxWaitMs: lan == null ? 120 : 55);
    final publishing = config['publish'] as bool;
    final port = lan?.port ?? c['port'] as int;
    final InternetAddress server;
    if (lan != null) {
      server = InternetAddress(lan.host);
      network = await lan.bind(publishing);
    } else {
      final addresses = await InternetAddress.lookup(
        c['host'] as String? ?? config['host'] as String,
        type: InternetAddressType.IPv4,
      );
      if (addresses.isEmpty) {
        throw const SocketException('Не найден IPv4 медиасервера.');
      }
      server = addresses.first;
      network = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    }
    tuneUdp(network);
    final socket = network;
    if (publishing) {
      input = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      tuneUdp(input);
    }
    if (!publishing || (config['playbackPort'] as int) > 0) {
      output = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      tuneUdp(output);
    }
    final clock = Stopwatch()..start(), awaiting = Queue<(Uint8List, int)>();
    socket.writeEventsEnabled = false;
    // Queue only once per destination. Each blocked unicast socket write
    // retains its address, without resending data to the other viewers.
    final targets = <String, DatagramSendQueue>{};
    final repairs = <String, DatagramSendQueue>{};
    DatagramSendQueue writer(InternetAddress address) => DatagramSendQueue(
      send: (packet) => socket.send(packet, address, port),
      writeInterest: (enabled) {
        // Dart disables write events after each notification.
        if (enabled) socket.writeEventsEnabled = true;
      },
      nowMilliseconds: () => clock.elapsedMilliseconds,
    );
    if (lan == null) targets[server.address] = writer(server);
    void updateViewers(List<String> viewers) {
      if (lan == null || !publishing) return;
      final addresses = lan.group == null || viewers.isEmpty
          ? viewers
          : [lan.group!];
      if (lan.group != null) {
        repairs.removeWhere((ip, _) => !viewers.contains(ip));
        for (final address in viewers) {
          repairs.putIfAbsent(address, () => writer(InternetAddress(address)));
        }
      }
      targets.removeWhere((ip, _) => !addresses.contains(ip));
      for (final address in addresses) {
        targets.putIfAbsent(address, () => writer(InternetAddress(address)));
      }
    }

    StreamSubscription<RawSocketEvent>? outputEvents;
    late final DatagramSendQueue? playbackWrites;
    playbackWrites = output == null
        ? null
        : DatagramSendQueue(
            send: (packet) => output!.send(
              packet,
              InternetAddress.loopbackIPv4,
              config['playbackPort'] as int,
            ),
            writeInterest: (enabled) {
              // Only register the outgoing local socket when it actually blocks.
              if (enabled && outputEvents == null) {
                output!.readEventsEnabled = false;
                output.writeEventsEnabled = false;
                outputEvents = output.listen((event) {
                  if (event == RawSocketEvent.write && alive) {
                    playbackWrites!.flush();
                  }
                });
              }
              output!.writeEventsEnabled = enabled;
            },
            nowMilliseconds: () => clock.elapsedMilliseconds,
          );
    void sendNetwork(Uint8List packet) {
      for (final target in targets.values) {
        target.add(packet);
      }
    }

    void sendPlayback(Uint8List packet) {
      if (playbackWrites!.queuedBytes == 0 &&
          output!.send(
                packet,
                InternetAddress.loopbackIPv4,
                config['playbackPort'] as int,
              ) ==
              packet.length) {
        return;
      }
      playbackWrites.add(packet);
    }

    final retransmitCache = <int, (Uint8List, int, int)>{};
    final stopped = Completer<void>();
    var retransmissions = 0, lastNackAt = -100;
    final pendingControls = <int>{};
    var sequence = 0,
        block = 0,
        ready = false,
        sending = false,
        receiving = false;
    var lastAck = 0, bytes = 0, packets = 0, dropped = 0, authFailures = 0;
    final pending = BytesBuilder(copy: false);
    var pendingSince = 0;
    final completed = Queue<ReadyBlock>();
    final joinGate = TsJoinGate();
    final playout = lan != null && !publishing ? LanPlayout() : null;
    var lastMediaBlock = 0, resyncs = 0;
    void resync() {
      resyncs++;
      joinGate.reset();
      playout?.clear();
    }

    void sendControl(int kind) {
      try {
        final number = ++sequence;
        pendingControls.add(number);
        if (pendingControls.length > 16) {
          pendingControls.remove(pendingControls.first);
        }
        sendNetwork(makePacket(id: id, key: key, kind: kind, sequence: number));
      } catch (e) {
        fail(e);
        commands.sendPort.send('stop');
      }
    }

    void transmit(
      Uint8List encrypted,
      int number,
      int timestamp, {
      DatagramSendQueue? repair,
    }) {
      final shards = fragment(encrypted);
      for (var i = 0; i < shards.length; i++) {
        final packet = makePacket(
          id: id,
          key: key,
          kind: 3,
          sequence: ++sequence,
          block: number,
          timestamp: timestamp,
          index: i,
          count: shards.length - 1,
          length: encrypted.length,
          payload: shards[i],
        );
        if (repair == null) {
          sendNetwork(packet);
        } else {
          repair.add(packet);
        }
        packets++;
      }
    }

    commands.listen((dynamic command) {
      if (command == 'resync') {
        resync();
        return;
      }
      if (command == 'stop') {
        if (!stopped.isCompleted) stopped.complete();
        return;
      }
      if (command is Map && command['viewers'] is List) {
        updateViewers(List<String>.from(command['viewers'] as List));
      }
      if (command is Map && command['blocks'] is List) {
        final viewer = command['viewer'] as String?;
        final repair = repairs[viewer] ?? targets[viewer];
        if (viewer != null && repair == null) return;
        for (final id in (command['blocks'] as List).take(4)) {
          final entry = retransmitCache[id];
          if (entry != null && clock.elapsedMilliseconds - entry.$3 < 250) {
            transmit(entry.$1, id as int, entry.$2, repair: repair);
            retransmissions++;
          }
        }
      }
    });
    Future<void> sendBlocks() async {
      if (sending || !alive) return;
      sending = true;
      try {
        while (awaiting.isNotEmpty && alive) {
          final item = awaiting.removeFirst();
          if (clock.elapsedMilliseconds - item.$2 > 120) {
            dropped++;
            continue;
          }
          final number = ++block;
          final encrypted = await cipher.seal(
            item.$1,
            number,
            item.$2 & 0xffffffff,
          );
          retransmitCache[number] = (
            encrypted,
            item.$2 & 0xffffffff,
            clock.elapsedMilliseconds,
          );
          final cutoff = clock.elapsedMilliseconds - 250;
          while (retransmitCache.length > 512 ||
              (retransmitCache.isNotEmpty &&
                  retransmitCache.values.first.$3 < cutoff)) {
            retransmitCache.remove(retransmitCache.keys.first);
          }
          transmit(encrypted, number, item.$2 & 0xffffffff);
          bytes += item.$1.length;
        }
      } catch (e) {
        fail(e);
      } finally {
        sending = false;
      }
    }

    void enqueue(Uint8List ts, int timestamp) {
      // TS packets remain aligned even when congestion forces a whole block out.
      if (awaiting.length >= 128) {
        awaiting.removeFirst();
        dropped++;
      }
      awaiting.add((ts, timestamp));
      unawaited(sendBlocks());
    }

    void collect(Uint8List ts) {
      if (ts.isEmpty || ts.length % 188 != 0 || ts.length > 65536) return;
      if (pending.isEmpty) pendingSince = clock.elapsedMilliseconds;
      if (publishing && output != null) {
        for (final readyTs in joinGate.push(ts)) {
          sendPlayback(readyTs);
        }
      }
      pending.add(ts);
      if (pending.length >= maxPlaintext) {
        final all = pending.takeBytes();
        var offset = 0;
        while (all.length - offset >= maxPlaintext) {
          enqueue(
            Uint8List.sublistView(all, offset, offset + maxPlaintext),
            pendingSince,
          );
          offset += maxPlaintext;
        }
        if (offset < all.length) {
          pending.add(Uint8List.sublistView(all, offset));
          pendingSince = clock.elapsedMilliseconds;
        }
      }
    }

    Future<void> receiveBlocks() async {
      if (receiving || !alive) return;
      receiving = true;
      try {
        while (completed.isNotEmpty && alive) {
          final b = completed.removeFirst();
          final Uint8List plain;
          try {
            plain = await cipher.open(b.encrypted, b.id, b.timestamp);
          } on FormatException {
            authFailures++;
            continue;
          }
          if (playout != null &&
              lastMediaBlock != 0 &&
              b.id != lastMediaBlock + 1) {
            // Never feed the remainder of a damaged GOP to MediaCodec.
            // Already queued complete data is still valid.
            joinGate.reset();
            resyncs++;
          }
          lastMediaBlock = b.id;
          for (final ts in joinGate.push(plain)) {
            if (playout == null) {
              sendPlayback(ts);
            } else if (!playout.add(
              ts,
              b.timestamp,
              clock.elapsedMilliseconds,
            )) {
              dropped++;
              resync();
              break;
            }
          }
          bytes += plain.length;
        }
      } finally {
        receiving = false;
      }
    }

    void drainBlocks() {
      final blocks = assembler.drain(clock.elapsedMilliseconds);
      if (blocks.isEmpty) return;
      for (final b in blocks) {
        if (completed.length >= 128) {
          completed.removeFirst();
          dropped++;
        }
        completed.add(b);
      }
      unawaited(receiveBlocks());
    }

    network.listen((event) {
      if (event == RawSocketEvent.write && alive) {
        for (final target in targets.values) {
          target.flush();
        }
        for (final target in repairs.values) {
          target.flush();
        }
      }
      if (event != RawSocketEvent.read || !alive) return;
      final d = socket.receive();
      if (d == null) return;
      if (d.address.address != server.address ||
          (lan == null ? d.port != port : publishing)) {
        return;
      }
      final p = WirePacket.parse(d.data, id, key);
      if (p == null) {
        authFailures++;
        return;
      }
      if (lan == null &&
          (p.kind == 2 || p.kind == 5) &&
          pendingControls.remove(p.sequence)) {
        lastAck = clock.elapsedMilliseconds;
        if (!ready) {
          ready = true;
          events.send({'type': 'ready', 'port': input?.port ?? 0});
        }
      } else if (!publishing && p.kind == 3 && replay.accept(p.sequence)) {
        if (lan != null) {
          lastAck = clock.elapsedMilliseconds;
          if (!ready) {
            ready = true;
            events.send({'type': 'ready', 'port': 0});
          }
        }
        packets++;
        assembler.add(p, clock.elapsedMilliseconds);
      }

      if (!publishing) drainBlocks();
    });
    input?.listen((event) {
      if (event != RawSocketEvent.read || !alive) return;
      final d = input!.receive();
      if (d != null) collect(d.data);
    });
    timers.add(
      Timer.periodic(const Duration(milliseconds: 3), (_) {
        if (publishing &&
            pending.isNotEmpty &&
            clock.elapsedMilliseconds - pendingSince >= 3) {
          enqueue(pending.takeBytes(), pendingSince);
        }
        if (!publishing) {
          drainBlocks();
          playout?.flush(clock.elapsedMilliseconds, sendPlayback);
          final missing =
              clock.elapsedMilliseconds - lastNackAt >= (lan == null ? 50 : 15)
              ? assembler.missing(clock.elapsedMilliseconds)
              : <int>[];
          if (missing.isNotEmpty) lastNackAt = clock.elapsedMilliseconds;
          if (missing.isNotEmpty) {
            events.send({'type': 'nack', 'blocks': missing});
          }
        }
      }),
    );
    timers.add(
      Timer.periodic(const Duration(seconds: 1), (_) {
        if ((lan == null || !publishing) &&
            clock.elapsedMilliseconds - lastAck > 8000) {
          fail(
            lan == null
                ? 'UDP-порт $port недоступен. Откройте его на сервере.'
                : 'Нет потока ${lan.label}. Проверьте адаптер и UDP $port на стороне зрителя.'
                      '${lan.group == null ? "" : " Если сеть блокирует multicast, выберите Unicast у капитана."}',
          );
          alive = false;
          commands.sendPort.send('stop');
          return;
        }
        if (lan == null) sendControl(ready ? 4 : 1);
        events.send({
          'type': 'stats',
          'bytes': bytes,
          'micros': clock.elapsedMicroseconds,
          'packets': packets,
          'dropped': dropped,
          'recovered': assembler.recovered,
          'lost': assembler.lost,
          'authFailures': authFailures,
          'sendFailures': targets.values.fold<int>(0, (n, q) => n + q.dropped),
          'sendBlocked': targets.values.fold<int>(0, (n, q) => n + q.blocked),
          'sendQueueBytes': targets.values.fold<int>(
            0,
            (n, q) => n + q.queuedBytes,
          ),
          'playbackDrops': playbackWrites?.dropped ?? 0,
          'playbackBlocked': playbackWrites?.blocked ?? 0,
          'playbackQueueBytes': playbackWrites?.queuedBytes ?? 0,
          'waitingKeyframe': !joinGate.ready,
          'resyncs': resyncs,
          'playoutBytes': playout?.queuedBytes ?? 0,
          'retransmissions': retransmissions,
        });
      }),
    );
    if (lan == null) {
      sendControl(1);
    } else if (publishing) {
      events.send({'type': 'ready', 'port': input!.port});
    }
    await stopped.future;
  } catch (e) {
    fail(e);
  } finally {
    alive = false;
    for (final timer in timers) {
      timer.cancel();
    }
    network?.close();
    input?.close();
    output?.close();
    commands.close();
  }
}
