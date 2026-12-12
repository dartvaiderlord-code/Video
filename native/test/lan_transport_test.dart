import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pirate_tavern/abordage/transport.dart';
import 'package:pirate_tavern/lan.dart';

void main() {
  for (final multicast in [true, false]) {
    test(
      'encrypted UDP ${multicast ? "multicast to two viewers" : "unicast"} without relay',
      () async {
        final loopback = InternetAddress.loopbackIPv4;
        final port = await reserveLoopbackPort();
        final route = LanRoute(
          loopback.address,
          port,
          group: multicast ? defaultLanGroup : null,
          receiveOn: loopback.address,
        );
        final credentials = {
          'id': 'ab' * 8,
          'key': 'cd' * 32,
          'cipherKey': 'ef' * 32,
          'noncePrefix': 'aa' * 20,
        };
        final host = AbordageTransport();
        addTearDown(host.close);
        final input = await host.start(
          credentials,
          host: route.host,
          lan: route,
          publish: true,
          onStats: (_) {},
          onFailure: fail,
        );
        host.setViewers([loopback.address]);
        final starts = <Future<int>>[];
        final received = <Future<Uint8List>>[];
        for (var i = 0; i < (multicast ? 2 : 1); i++) {
          final viewer = AbordageTransport();
          addTearDown(viewer.close);
          final playback = await RawDatagramSocket.bind(loopback, 0);
          addTearDown(playback.close);
          received.add(
            playback
                .where((e) => e == RawSocketEvent.read)
                .map((_) => playback.receive()!.data)
                .first,
          );
          starts.add(
            viewer.start(
              credentials,
              host: route.host,
              lan: route,
              publish: false,
              playbackPort: playback.port,
              onStats: (_) {},
              onFailure: fail,
            ),
          );
        }
        final source = await RawDatagramSocket.bind(loopback, 0);
        addTearDown(source.close);
        final data = Uint8List(188 * 7)
          ..setAll(0, [0x47, 0x41, 0, 0x30, 1, 0x40]);
        final timer = Timer.periodic(const Duration(milliseconds: 40), (_) {
          source.send(data, loopback, input);
        });
        addTearDown(timer.cancel);
        await Future.wait(starts).timeout(const Duration(seconds: 10));
        for (final packet in received) {
          expect(await packet.timeout(const Duration(seconds: 3)), data);
        }
      },
      skip: Platform.environment['ABORDAGE_CRYPTO_LIBRARY'] == null,
    );
  }
}
