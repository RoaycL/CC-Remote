import 'package:flutter_hbb/models/platform_model.dart';

import '../server_config.dart';

const relayRequired = 'mydesk-relay-required';
const relayUnreachable = 'mydesk-relay-unreachable';

const loginRequired = 'mydesk-login-required';
const accountServiceUnavailable = 'mydesk-account-service-unavailable';

bool isAccountGateFailure(String type, String text) {
  final code = type == 'error' ? text : type;
  return code == loginRequired || code == accountServiceUnavailable;
}

bool isRelayFailure(String type, String text) =>
    type == relayRequired ||
    type == relayUnreachable ||
    (type == 'error' && (text == relayRequired || text == relayUnreachable));

class RelayModel {
  const RelayModel({this.readOption, this.writeOption, this.optionIsFixed});

  static const addressOption = 'relay-server';
  static const keyOption = 'md-relay-key';

  final Future<String> Function(String key)? readOption;
  final Future<void> Function(String key, String value)? writeOption;
  final bool Function(String key)? optionIsFixed;

  Future<String> get address => _read(addressOption);
  Future<String> get key => _read(keyOption);

  bool get isFixed => isAddressFixed || isKeyFixed;
  bool get isAddressFixed => _isFixed(addressOption);
  bool get isKeyFixed => _isFixed(keyOption);

  Future<void> setAddress(String value) => _write(addressOption, value);
  Future<void> setKey(String value) => _write(keyOption, value);

  Future<String> _read(String key) =>
      readOption?.call(key) ?? bind.mainGetOption(key: key);

  bool _isFixed(String key) =>
      optionIsFixed?.call(key) ?? bind.mainIsOptionFixed(key: key);

  Future<void> _write(String key, String value) async {
    if (_isFixed(key)) return;
    final write = writeOption;
    if (write != null) {
      await write(key, value.trim());
    } else if (key == addressOption) {
      await MdServerSettings.instance.setRelay(address: value);
    } else {
      await MdServerSettings.instance.setRelay(key: value);
    }
  }
}
