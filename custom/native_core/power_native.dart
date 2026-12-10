Future<MdPowerResult> _requestNativePower(
  String deviceId,
  MdPowerAction action,
) async {
  if (bind.mainGetLocalOption(key: 'access_token').isEmpty) {
    return const MdPowerResult(MdPowerStatus.notLoggedIn);
  }
  final scope = MdNativeDeviceServices.scope;
  if (scope.isEmpty) return const MdPowerResult(MdPowerStatus.network);
  final reply = await MdNativeDeviceServices.request(
    'md-native-power-wake',
    scope,
    {'op': 'power', 'id': deviceId, 'action': action.name},
    timeout: const Duration(seconds: 12),
  );
  if (scope != MdNativeDeviceServices.scope) {
    return const MdPowerResult(MdPowerStatus.notLoggedIn);
  }
  if (reply is! Map<String, dynamic>) {
    return const MdPowerResult(MdPowerStatus.network);
  }
  return MdPowerResult(_status(reply), commandId: reply['command_id'] as String?);
}

