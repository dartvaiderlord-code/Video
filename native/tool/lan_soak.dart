import 'dart:async';
import 'dart:io';
import 'package:pirate_tavern/lan.dart';
import 'package:pirate_tavern/lan_room.dart';
import 'package:pirate_tavern/abordage/transport.dart';
import 'package:pirate_tavern/protocol.dart';
import 'package:pirate_tavern/signaling.dart';

Future<void> main(List<String> args) async {
  if (args.length != 3 ||
      !['multicast', 'unicast'].contains(args.first) ||
      !File(args[1]).existsSync() ||
      (int.tryParse(args[2]) ?? 0) <= 0) {
    throw ArgumentError(
      'Expected: (unicast|multicast) source.ts duration-in-seconds',
    );
  }
  final mcast = args.first == 'multicast';
  final loop = InternetAddress.loopbackIPv4;
  final destPort = await reserveLoopbackPort();
  final errors = <String>[];
  void fail(String message) {
    stderr.writeln(message);
    errors.add(message);
  }

  final route = LanRoute(
    loop.address,
    destPort,
    group: mcast ? defaultLanGroup : null,
  );
  final sender = AbordageTransport();
  final room = LanRoom(
    route: route,
    profile: const CaptureProfile(height: 1080, fps: 120, mbps: 35),
    code: 'LAN TEST',
    onAudience: sender.setViewers,
    onFailure: fail,
    onMessage: (m) async {
      if (m['type'] == 'abordage-nack') {
        sender.retransmit(
          List<int>.from(m['blocks'] as List),
          viewer: m['viewer'] as String?,
        );
      }
    },
  );
  final clients = <Signaling>[];
  final players = <AbordageTransport>[];
  final files = <IOSink>[];
  final sockets = <RawDatagramSocket>[];
  final starts = <Future<int>>[];
  final stats = <String, Map>{};
  try {
    await room.open();
    final input = await sender.start(
      room.credentials,
      host: route.host,
      lan: route,
      publish: true,
      onStats: (s) => stats['captain'] = s,
      onFailure: fail,
    );
    final invite = LanInvite.parse(room.invite.link);
    for (int i = 0; i < (mcast ? 2 : 1); i++) {
      final n = i;
      final control = Signaling();
      final viewer = AbordageTransport();
      final sink = await RawDatagramSocket.bind(loop, 0);
      tuneUdp(sink);
      final file = File('soak-${args.first}-$n.ts').openWrite();
      sockets.add(sink);
      files.add(file);
      clients.add(control);
      players.add(viewer);
      sink.listen((e) {
        if (e == RawSocketEvent.read) file.add(sink.receive()!.data);
      });
      final joined = Completer<Map<String, dynamic>>();
      await control.connect(
        origin: invite.server,
        lanPin: invite.pin,
        firstMessage: invite.join('LAN TEST'),
        onMessage: (m) async {
          if (m['type'] == 'joined') joined.complete(m['abordage']);
        },
        onFailure: fail,
      );
      final credentials = await joined.future.timeout(
        const Duration(seconds: 4),
      );
      final lan = LanRoute(
        invite.server.host,
        invite.server.port,
        group: credentials['group'],
        receiveOn: loop.address,
      );
      starts.add(
        viewer.start(
          credentials,
          host: lan.host,
          lan: lan,
          publish: false,
          playbackPort: sink.port,
          onStats: (s) => stats['viewer-$n'] = s,
          onFailure: fail,
          onNack: (blocks) =>
              control.send({'type': 'abordage-nack', 'blocks': blocks}),
        ),
      );
    }
    await Future<void>.delayed(Duration(milliseconds: 350));
    var report = 0;
    final timer = Timer.periodic(const Duration(seconds: 10), (_) {
      report += 10;
      stdout.writeln(
        '${report}s RSS ${ProcessInfo.currentRss ~/ 1048576} MB ${stats["viewer-0"]}',
      );
    });
    final encoder = await Process.start('ffmpeg', [
      '-nostdin',
      '-hide_banner',
      '-loglevel',
      'error',
      '-re',
      '-readrate_initial_burst',
      '0.001',
      '-stream_loop',
      '-1',
      '-i',
      args[1],
      '-t',
      args[2],
      '-map',
      '0:v:0',
      '-map',
      '0:a:0',
      '-c',
      'copy',
      '-muxpreload',
      '0',
      '-muxdelay',
      '0',
      '-mpegts_flags',
      '+resend_headers+pat_pmt_at_frames',
      '-mpegts_start_pid',
      '256',
      '-flush_packets',
      '1',
      '-f',
      'mpegts',
      'udp://127.0.0.1:$input?pkt_size=1128&buffer_size=2097152&bitrate=44750000&burst_bits=18048',
    ]);
    encoder.stderr.listen(stderr.add);
    await Future.wait(starts);
    if (await encoder.exitCode != 0) throw Exception('FFmpeg encoder failed');
    await Future<void>.delayed(Duration(milliseconds: 500));
    timer.cancel();
    for (final entry in stats.entries) {
      stdout.writeln('${entry.key} ${entry.value}');
    }
    if (stats.length != players.length + 1) {
      throw StateError('No receiver stats');
    }
    for (final s in stats.values) {
      if (s["authFailures"] != 0 ||
          s["bytes"] == 0 ||
          s["sendFailures"] != 0 ||
          s["lost"] != 0 ||
          s["playbackDrops"] != 0 ||
          s["dropped"] != 0) {
        errors.add(s.toString());
      }
    }
    if (errors.isNotEmpty) throw Exception('LAN errors $errors');
  } finally {
    for (final viewer in players) {
      await viewer.close();
    }
    for (final client in clients) {
      await client.close();
    }
    await sender.close();
    await room.close();
    for (final sink in sockets) {
      sink.close();
    }
    for (final file in files) {
      await file.close();
    }
  }
}
