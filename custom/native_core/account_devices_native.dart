part of 'account_devices.dart';

Future<Map<String, Peer>> _fetchNativeAccountDevices(
  String scope,
  String username,
) async {
  final reply = await MdNativeAccountData.request(
    'ownedDevices',
    scope,
    username,
  );
  final value = reply['value'];
  if (value is! List || !MdNativeAccountData.isCurrent(scope)) {
    final status = value is Map ? value['status'] : null;
    throw RequestException(
      status is int ? status : 0,
      'Unable to load account devices',
    );
  }
  final peers = <String, Peer>{};
  final specs = <String, MdDeviceSpecs>{};
  for (final row in value) {
    final peer = Peer.fromJson(row['peer']);
    peers[peer.id] = peer;
    specs[peer.id] = MdDeviceSpecs.fromInfo(row['info'] ?? {});
  }
  mdAccountDeviceSpecs = Map.unmodifiable(specs);
  return peers;
}
