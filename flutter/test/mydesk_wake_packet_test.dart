import 'package:flutter_hbb/mydesk/wake/magic_packet.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Wake-on-LAN packet has six sync bytes and sixteen copies of the MAC',
      () {
    final packet = buildWakeMagicPacket('01:23:45:67:89:aB');

    expect(packet, [
      ...List<int>.filled(6, 0xff),
      for (var copy = 0; copy < 16; copy++) ...[
        0x01,
        0x23,
        0x45,
        0x67,
        0x89,
        0xab
      ],
    ]);
  });

  test('invalid MAC addresses cannot produce packets', () {
    expect(
        () => buildWakeMagicPacket('01:23:45:67:89:xy'), throwsFormatException);
  });
}
