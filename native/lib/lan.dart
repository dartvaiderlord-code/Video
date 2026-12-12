import 'dart:io';
import 'dart:typed_data';

import 'protocol.dart';

const defaultLanPort = 3480;
const defaultLanGroup = '239.255.42.99';

bool isLanAddress(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final ip = address.rawAddress;
  return address.isLoopback ||
      address.isLinkLocal ||
      ip[0] == 10 ||
      (ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31) ||
      (ip[0] == 192 && ip[1] == 168);
}

InternetAddress lanAddress(String value) {
  final ip = InternetAddress.tryParse(value);
  if (ip == null || !isLanAddress(ip) || ip.address != value) {
    throw const FormatException('Выберите локальный IPv4-адрес.');
  }
  return ip;
}

Future<Map<String, String>> lanInterfaces() async {
  final networks = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLinkLocal: true,
  );
  return {
    for (final network in networks)
      for (final address in network.addresses)
        if (isLanAddress(address))
          address.address: '${address.address} · ${network.name}',
  };
}

int lanPort(int? value) {
  if (value == null || value < 1024 || value > 65535) {
    throw const FormatException('Допустимый порт LAN от 1024 до 65535.');
  }
  return value;
}

String lanGroup(String value) {
  final group = InternetAddress.tryParse(value);
  if (group == null ||
      group.type != InternetAddressType.IPv4 ||
      group.rawAddress.first != 239 ||
      group.address != value) {
    throw const FormatException(
      'Укажите multicast-группу из диапазона 239.x.x.x.',
    );
  }
  return value;
}

/// The pin authenticates the captain before we send a token or room code.
class LanInvite extends RoomInvite {
  LanInvite(super.server, super.room, super.token, this.pin);
  final String pin;

  @override
  String get link =>
      'lan://${server.authority}/#room=$room&token=$token&pin=${pin.replaceAll(':', '')}';

  factory LanInvite.parse(String text) {
    final match = RegExp(
      r'^lan://([0-9.]+):([0-9]{1,5})/#room=([a-f0-9]{24})&token=([a-f0-9]{48})&pin=([A-Fa-f0-9]{64})$',
    ).firstMatch(text.trim());
    if (match == null) {
      throw const FormatException(
        'Вставьте полное приглашение lan:// от капитана.',
      );
    }
    final host = lanAddress(match[1]!).address;
    final port = lanPort(int.parse(match[2]!));
    final pin = match[5]!.toUpperCase().replaceAllMapped(
      RegExp(r'.{2}(?!$)'),
      (m) => '${m[0]}:',
    );
    return LanInvite(
      Uri(scheme: 'https', host: host, port: port),
      match[3]!,
      match[4]!,
      pin,
    );
  }
}

/// Only supplied by the local session, never inferred from relay credentials.
class LanRoute {
  LanRoute(String host, int port, {String? group, String? receiveOn})
    : host = lanAddress(host).address,
      port = lanPort(port),
      group = group == null ? null : lanGroup(group),
      receiveOn = receiveOn == null ? null : lanAddress(receiveOn).address;

  final String host;
  final int port;
  final String? group;
  final String? receiveOn;
  String get label =>
      group == null ? 'LAN · Unicast' : 'LAN · Multicast $group';

  Future<RawDatagramSocket> bind(bool publish) async {
    final source = InternetAddress(host);
    final socket = await RawDatagramSocket.bind(
      publish ? source : InternetAddress.anyIPv4,
      publish ? 0 : port,
      reuseAddress: !publish && group != null,
    );
    try {
      if (group != null) {
        // Dart 3.10 has no multicastInterface setter implementation. Use
        // IPv4 in_addr / ip_mreq to select the exact address on multi-NIC PCs.
        final windows = Platform.isWindows;
        if (publish) {
          socket.multicastHops = 1;
          socket.setRawOption(
            RawSocketOption(
              RawSocketOption.levelIPv4,
              windows ? 9 : 32,
              source.rawAddress,
            ),
          ); // IP_MULTICAST_IF
        } else if (receiveOn != null) {
          socket.setRawOption(
            RawSocketOption(
              RawSocketOption.levelIPv4,
              windows ? 12 : 35,
              Uint8List.fromList([
                ...InternetAddress(group!).rawAddress,
                ...InternetAddress(receiveOn!).rawAddress,
              ]),
            ),
          ); // IP_ADD_MEMBERSHIP, released when the socket closes
        } else {
          socket.joinMulticast(InternetAddress(group!));
        }
      }
      return socket;
    } catch (_) {
      socket.close();
      rethrow;
    }
  }
}
