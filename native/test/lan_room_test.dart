import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pirate_tavern/lan.dart';
import 'package:pirate_tavern/lan_room.dart';
import 'package:pirate_tavern/protocol.dart';
import 'package:pirate_tavern/signaling.dart';

void main() {
  test('LAN settings reject public, reserved and malformed destinations', () {
    for (final host in [
      'example.com',
      '0.0.0.0',
      '::1',
      '8.8.8.8',
      '172.32.0.1',
    ]) {
      expect(() => lanAddress(host), throwsFormatException);
    }
    for (final group in [
      '192.168.0.5',
      '224.0.0.1',
      '239.0.2.256',
      'ff02::1',
    ]) {
      expect(() => lanGroup(group), throwsFormatException);
    }
    for (final port in [0, 80, 65536]) {
      expect(() => lanPort(port), throwsFormatException);
    }
    expect(lanGroup(defaultLanGroup), defaultLanGroup);
  });

  test(
    'LAN captain authenticates via pinned TLS, sends keys only after join and routes chat',
    () async {
      final portProbe = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = portProbe.port;
      await portProbe.close();
      final hostChat = Completer<LanMessage>(), nack = Completer<LanMessage>();
      final audience = <List<String>>[];
      final left = Completer<void>();
      final room = LanRoom(
        route: LanRoute('127.0.0.1', port, group: defaultLanGroup),
        profile: const CaptureProfile(),
        code: 'Secret Code',
        onMessage: (m) async {
          if (m['type'] == 'chat' && !hostChat.isCompleted) {
            hostChat.complete(m);
          }
          if (m['type'] == 'abordage-nack') nack.complete(m);
        },
        onAudience: (addresses) {
          if (addresses.isEmpty && audience.isNotEmpty && !left.isCompleted) {
            left.complete();
          }
          audience.add(addresses);
        },
        onFailure: fail,
      );
      addTearDown(room.close);
      await room.open();
      final invite = LanInvite.parse(room.invite.link);
      expect(invite.link, room.invite.link);
      expect(invite.link, isNot(contains('Secret Code')));
      expect(
        invite.link,
        isNot(contains(room.credentials['cipherKey'] as String)),
      );
      expect(
        () => LanInvite.parse(invite.link.replaceFirst('127.0.0.1', '8.8.8.8')),
        throwsFormatException,
      );
      final viewer = Signaling(), bad = Signaling(), wrongPin = Signaling();
      addTearDown(viewer.close);
      addTearDown(bad.close);
      addTearDown(wrongPin.close);
      await expectLater(
        wrongPin.connect(
          origin: invite.server,
          lanPin: 'wrong',
          firstMessage: invite.join('Secret Code'),
          onMessage: (_) async => fail('bad pin'),
          onFailure: fail,
        ),
        throwsA(isA<HandshakeException>()),
      );
      final denied = Completer<LanMessage>();
      await bad.connect(
        origin: invite.server,
        lanPin: invite.pin,
        firstMessage: invite.join('wrong'),
        onMessage: (msg) async => denied.complete(msg),
        onFailure: (_) {},
      );
      final error = await denied.future.timeout(const Duration(seconds: 3));
      expect(error['type'], 'error');
      expect(error.containsKey('abordage'), isFalse);
      expect(audience.last, isEmpty);
      final joined = Completer<LanMessage>(), reply = Completer<LanMessage>();
      await viewer.connect(
        origin: invite.server,
        lanPin: invite.pin,
        firstMessage: invite.join('Secret Code'),
        onMessage: (msg) async {
          if (msg['type'] == 'joined') joined.complete(msg);
          if (msg['type'] == 'chat' && msg['name'] == 'Капитан') {
            reply.complete(msg);
          }
        },
        onFailure: fail,
      );
      expect(
        (await joined.future.timeout(const Duration(seconds: 3)))['abordage'],
        room.credentials,
      );
      expect(audience.last, ['127.0.0.1']);
      viewer.send({'type': 'chat', 'name': 'Капитан', 'text': 'test'});
      expect((await hostChat.future)['name'], startsWith('Матрос'));
      room.send({'type': 'chat', 'text': 'ok'});
      expect((await reply.future)['text'], 'ok');
      viewer.send({
        'type': 'abordage-nack',
        'blocks': [42],
        'viewer': '192.168.42.2',
      });
      expect((await nack.future)['blocks'], [42]);
      expect((await nack.future)['viewer'], '127.0.0.1');
      await viewer.close();
      await left.future.timeout(const Duration(seconds: 3));
      expect(audience.last, isEmpty);
    },
  );
}
