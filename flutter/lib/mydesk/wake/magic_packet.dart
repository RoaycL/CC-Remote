import 'dart:typed_data';

final _macPattern = RegExp(r'^(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$');

Uint8List buildWakeMagicPacket(String mac) {
  if (!_macPattern.hasMatch(mac)) {
    throw const FormatException('Invalid MAC address');
  }
  final bytes =
      mac.split(':').map((part) => int.parse(part, radix: 16)).toList();
  final packet = Uint8List(102)..fillRange(0, 6, 0xff);
  for (var offset = 6; offset < packet.length; offset += bytes.length) {
    packet.setRange(offset, offset + bytes.length, bytes);
  }
  return packet;
}
