import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

import 'theme.dart';
import 'i18n/i18n.dart';

const _publicServerOption = 'mydesk-use-public-server';
const _configPath = '/api/mydesk/server-config';

String _withoutTrailingSlash(String value) =>
    value.trim().replaceFirst(RegExp(r'/+$'), '');

Uri? _apiUri(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !const ['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.port < 1 ||
      uri.port > 65535 ||
      RegExp(r'[\s\\]').hasMatch(value)) {
    return null;
  }
  return uri;
}

Uri? _serverUri(String value) {
  if (!RegExp(
    r'^(?:\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9][a-zA-Z0-9.-]*)(?::[0-9]+)?$',
  ).hasMatch(value)) {
    return null;
  }
  final uri = Uri.tryParse('tcp://$value');
  if (uri == null || (uri.hasPort && (uri.port < 1 || uri.port > 65535))) {
    return null;
  }
  return uri;
}

String _normalizeServer(String value, int port) {
  final server = _withoutTrailingSlash(value);
  if (server.contains(':') &&
      InternetAddress.tryParse(server)?.type == InternetAddressType.IPv6) {
    return '[$server]:$port';
  }
  return server.startsWith('[') && server.endsWith(']')
      ? '$server:$port'
      : server;
}

class MdServerConfig {
  MdServerConfig({
    required String idServer,
    required String relayServer,
    required String key,
    required String apiServer,
    this.updatedAt,
  })  : idServer = _normalizeServer(idServer, 21116),
        relayServer = _normalizeServer(relayServer, 21117),
        key = key.trim(),
        apiServer = _withoutTrailingSlash(apiServer);

  factory MdServerConfig.fromJson(Map<String, dynamic> json) {
    final updatedAt = json['updated_at'] as int?;
    return MdServerConfig(
      idServer: json['id_server'] as String? ?? '',
      relayServer: json['relay_server'] as String? ?? '',
      key: json['key'] as String? ?? '',
      apiServer: json['api_server'] as String? ?? '',
      updatedAt: updatedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(updatedAt * 1000),
    );
  }

  final String idServer;
  final String relayServer;
  final String key;
  final String apiServer;
  final DateTime? updatedAt;

  bool get hasCustomServers => idServer.isNotEmpty || relayServer.isNotEmpty;

  Map<String, String> toJson() => {
        'id_server': idServer,
        'relay_server': relayServer,
        'key': key,
        'api_server': apiServer,
      };

  bool matches(MdServerConfig local) =>
      idServer == local.idServer &&
      relayServer == local.relayServer &&
      key == local.key &&
      (apiServer.isEmpty || apiServer == local.apiServer);

  void validate() {
    if (idServer.isNotEmpty && _serverUri(idServer) == null) {
      throw MdServerConfigError(tr('ID 服务器格式无效，请填写主机名或 IP，可附带端口。'));
    }
    if (relayServer.isNotEmpty && _serverUri(relayServer) == null) {
      throw MdServerConfigError(tr('中继服务器格式无效，请填写主机名或 IP，可附带端口。'));
    }
    if (apiServer.isNotEmpty && _apiUri(apiServer) == null) {
      throw MdServerConfigError(tr('账号服务器格式无效，请填写 HTTP 或 HTTPS 地址。'));
    }
  }

  static Future<MdServerConfig> readLocal() async {
    final options = ServerConfig.fromOptions(
      jsonDecode(await bind.mainGetOptions()),
    );
    return MdServerConfig(
      idServer: options.idServer,
      relayServer: options.relayServer,
      key: options.key,
      apiServer: await bind.mainGetApiServer(),
    );
  }

  /// [changeApi] is set only after the user approves a signed-in server change.
  Future<void> apply(MdServerConfig local, {required bool changeApi}) async {
    if (idServer.isNotEmpty || relayServer.isNotEmpty || key.isNotEmpty) {
      if (await bind.mainGetOption(key: _publicServerOption) == 'Y') {
        await bind.mainSetOption(key: _publicServerOption, value: '');
      }
    }
    if (relayServer != local.relayServer) {
      await bind.mainSetOption(key: 'relay-server', value: relayServer);
    }
    if (key != local.key) {
      await bind.mainSetOption(key: 'key', value: key);
    }
    if (idServer != local.idServer) {
      await bind.mainSetOption(
        key: 'custom-rendezvous-server',
        value: idServer,
      );
    }
    if (changeApi && apiServer.isNotEmpty && apiServer != local.apiServer) {
      // Clear the old bearer token before exposing the new endpoint to other
      // account requests in flight.
      if (_accessToken().isNotEmpty) {
        await gFFI.userModel.logOut(apiServer: local.apiServer);
      }
      await bind.mainSetOption(key: 'api-server', value: apiServer);
    }
  }

  Future<String> testConnection() async {
    validate();
    final checks = <Future<String>>[
      if (apiServer.isNotEmpty) _testApi(apiServer),
      if (idServer.isNotEmpty) _testTcp(tr('ID 服务器'), idServer, 21116),
      if (relayServer.isNotEmpty) _testTcp(tr('中继服务器'), relayServer, 21117),
    ];
    if (checks.isEmpty) return tr('请先填写服务器地址。');
    return (await Future.wait(checks)).join(' · ');
  }

  static Future<String> _testApi(String server) async {
    try {
      final response = await http.get(
        Uri.parse('$server$_configPath'),
        headers: {'Accept': 'application/json'},
      );
      return tr('账号服务器 HTTP {0}', [response.statusCode]);
    } catch (_) {
      return tr('账号服务器无法连接');
    }
  }

  static Future<String> _testTcp(String label, String server, int port) async {
    try {
      final uri = _serverUri(server);
      if (uri == null) return tr('{0} 格式无效', [label]);
      final validation = await bind.mainTestIfValidServer(
        server: server,
        testWithProxy: true,
      );
      if (validation.isNotEmpty) return tr('{0} 地址无法解析', [label]);
      final socket = await Socket.connect(
        uri.host,
        uri.hasPort ? uri.port : port,
        timeout: const Duration(seconds: 5),
      );
      socket.destroy();
      return tr('{0} TCP 可达', [label]);
    } catch (_) {
      return tr('{0} TCP 无法连接', [label]);
    }
  }
}

class MdServerConfigError implements Exception {
  const MdServerConfigError(this.message);

  final String message;
}

String _accessToken() => bind.mainGetLocalOption(key: 'access_token');

class _AccountConfigApi {
  _AccountConfigApi(this.server, this.token);

  final String server;
  final String token;

  bool get isCurrent => token == _accessToken();

  Future<bool> isActive() async =>
      _withoutTrailingSlash(await bind.mainGetApiServer()) == server &&
      isCurrent;

  Future<MdServerConfig?> fetch() => _request();

  Future<MdServerConfig> upload(MdServerConfig config) async =>
      (await _request(config))!;

  Future<MdServerConfig?> _request([MdServerConfig? config]) async {
    if (!await isActive()) {
      throw MdServerConfigError(tr('登录状态已变更。'));
    }
    if (_apiUri(server) == null) {
      throw MdServerConfigError(tr('请设置有效的账号服务器地址。'));
    }
    final url = Uri.parse('$server$_configPath');
    final headers = getHttpHeaders()..['Content-Type'] = 'application/json';
    final http.Response response;
    try {
      response = config == null
          ? await http.get(url, headers: headers)
          : await http.put(url, headers: headers, body: jsonEncode(config));
    } catch (_) {
      throw MdServerConfigError(tr('无法连接账号服务器，请稍后重试。'));
    }
    if (!await isActive()) {
      throw MdServerConfigError(tr('登录状态已变更。'));
    }
    switch (response.statusCode) {
      case 200:
        try {
          return MdServerConfig.fromJson(
            jsonDecode(decode_http_response(response)),
          );
        } catch (_) {
          throw MdServerConfigError(tr('账号服务器返回的设置格式无效。'));
        }
      case 404:
        if (config == null) {
          try {
            final body = jsonDecode(decode_http_response(response));
            if (body is Map && body['error'] == 'not_found') return null;
          } catch (_) {
            // A generic 404 can also mean the endpoint isn't deployed.
          }
        }
        throw MdServerConfigError(tr('账号服务器未提供服务器设置同步。'));
      case 401:
        throw MdServerConfigError(tr('登录已过期，请重新登录后同步。'));
      case 429:
        throw MdServerConfigError(tr('同步请求过于频繁，请稍后重试。'));
      case 400:
        String? field;
        try {
          switch (jsonDecode(decode_http_response(response))['field']) {
            case 'id_server':
              field = tr('ID 服务器');
              break;
            case 'relay_server':
              field = tr('中继服务器');
              break;
            case 'api_server':
              field = tr('账号服务器');
              break;
            case 'key':
              field = 'Key';
              break;
          }
        } catch (_) {
          // Report a generic validation failure without displaying the response.
        }
        throw MdServerConfigError(
            tr('账号服务器拒绝了{0}，请检查填写内容。', [field ?? tr('服务器设置')]));
      default:
        throw MdServerConfigError(tr('同步失败（HTTP {0}）。', [response.statusCode]));
    }
  }
}

class MdServerSettings extends ChangeNotifier {
  MdServerSettings._();
  static final instance = MdServerSettings._();

  MdServerConfig? local;
  DateTime? syncedAt;
  bool usePublicServer = false;
  bool busy = false;
  String? message;

  bool _started = false;
  String _seenToken = '';

  bool get loggedIn => _accessToken().isNotEmpty;
  bool get canUseIdServer =>
      local?.idServer.isNotEmpty == true || usePublicServer;

  void start() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _started = true;
      accountChanged();
      if (!busy) unawaited(_run(() async {}));
    });
  }

  // The upstream login paths invoke this after persisting their token.
  void accountChanged() {
    if (!_started) return;
    final token = _accessToken();
    if (token == _seenToken) return;
    if (token.isEmpty) {
      _seenToken = '';
      syncedAt = null;
      message = null;
      if (!busy) notifyListeners();
    } else if (!busy) {
      unawaited(sync());
    }
  }

  Future<void> reload() => _run(() async {}, clearMessage: false);

  Future<void> sync() {
    if (busy) return Future<void>.value();
    final token = _accessToken();
    _seenToken = token;
    return _run(() async {
      syncedAt = null;
      final current = local!;
      final api = _AccountConfigApi(current.apiServer, token);
      if (token.isEmpty) throw MdServerConfigError(tr('请先登录账号。'));
      final config = await api.fetch();
      if (config == null) {
        message = tr('账号中还没有服务器设置。');
        if (current.hasCustomServers && await _offerUpload(api)) {
          syncedAt = (await api.upload(current)).updatedAt;
          message = null;
        }
        return;
      }
      config.validate();
      if (config.matches(current) &&
          !(usePublicServer && config.hasCustomServers)) {
        syncedAt = config.updatedAt;
        return;
      }
      final changeApi = await _approveApiChange(config, current);
      if (!await api.isActive()) return;
      await config.apply(current, changeApi: changeApi);
      await _readLocal();
      if (api.isCurrent) {
        if (config.matches(local!)) {
          syncedAt = config.updatedAt;
        } else {
          message = tr('账号服务器设置与本机设置仍有差异。');
        }
      }
      if (!local!.matches(current) || local!.apiServer != current.apiServer) {
        showToast(tr('已从账号同步服务器设置'));
      }
    });
  }

  Future<void> test(MdServerConfig config) => _run(() async {
        message = await config.testConnection();
      });

  Future<void> save(MdServerConfig config) => _run(() async {
        config.validate();
        final current = local!;
        final api = _AccountConfigApi(current.apiServer, _accessToken());
        final apiChanged = config.apiServer.isNotEmpty &&
            config.apiServer != current.apiServer;
        final changeApi = await _approveApiChange(config, current);
        if ((apiChanged && !changeApi) || !await api.isActive()) return;
        syncedAt = null;
        // Keep the existing token scoped to the account server that issued it.
        // On a server switch, save to that account before signing out.
        String? uploadError;
        if (changeApi && loggedIn) {
          try {
            await api.upload(config);
          } on MdServerConfigError catch (error) {
            uploadError = error.message;
          }
          if (!await api.isActive()) return;
        }
        await config.apply(current, changeApi: changeApi);
        await _readLocal();
        if (!config.matches(local!)) {
          throw MdServerConfigError(tr('本机服务器设置保存失败，请重试。'));
        }
        if (!changeApi && loggedIn && api.isCurrent) {
          try {
            final stored = await api.upload(local!);
            if (stored.matches(local!)) syncedAt = stored.updatedAt;
          } on MdServerConfigError catch (error) {
            message = tr('已保存到本机。{0}', [error.message]);
            return;
          }
        }
        message = changeApi ? tr('已保存，请登录当前账号服务器。') : tr('已保存。');
        if (uploadError != null) message = '$message$uploadError';
      });

  Future<void> setPublicServer(bool enabled) => _run(() async {
        final current = local!;
        if (enabled && current.idServer.isNotEmpty) return;
        if (enabled &&
            (current.relayServer.isNotEmpty || current.key.isNotEmpty)) {
          final confirmed = await _confirm(
            tr('使用公共服务器'),
            tr('使用公共服务器会清除本机的中继服务器和 Key。'),
            tr('使用公共服务器'),
          );
          if (!confirmed) return;
          await bind.mainSetOption(key: 'relay-server', value: '');
          await bind.mainSetOption(key: 'key', value: '');
          syncedAt = null;
        }
        await bind.mainSetOption(
          key: _publicServerOption,
          value: enabled ? 'Y' : '',
        );
      });

  Future<void> _run(
    Future<void> Function() action, {
    bool clearMessage = true,
  }) async {
    if (busy) return;
    busy = true;
    if (clearMessage) message = null;
    notifyListeners();
    try {
      await _readLocal();
      await action();
    } on MdServerConfigError catch (error) {
      message = error.message;
    } catch (_) {
      message = tr('无法读取或保存本机服务器设置，请重试。');
    } finally {
      try {
        await _readLocal();
      } catch (_) {
        message ??= tr('无法读取本机服务器设置，请重试。');
      }
      busy = false;
      notifyListeners();
      accountChanged();
    }
  }

  Future<void> _readLocal() async {
    final current = await MdServerConfig.readLocal();
    if (local != null &&
        (!current.matches(local!) || current.apiServer != local!.apiServer)) {
      syncedAt = null;
    }
    local = current;
    usePublicServer = await bind.mainGetOption(key: _publicServerOption) == 'Y';
  }

  Future<bool> _approveApiChange(
    MdServerConfig config,
    MdServerConfig current,
  ) async {
    if (config.apiServer.isEmpty || config.apiServer == current.apiServer) {
      return false;
    }
    if (!loggedIn) return true;
    return _confirm(
      tr('更换账号服务器'),
      tr('切换到 {0} 会退出当前账号，随后需要重新登录。', [config.apiServer]),
      tr('切换并退出'),
    );
  }

  Future<bool> _offerUpload(_AccountConfigApi api) async {
    final name = gFFI.userModel.userName.value;
    if (!api.isCurrent || name.isEmpty || globalKey.currentContext == null) {
      return false;
    }
    final key = 'mydesk-server-config-offer:${jsonEncode([api.server, name])}';
    if (bind.mainGetLocalOption(key: key) == 'Y') return false;
    await bind.mainSetLocalOption(key: key, value: 'Y');
    if (!api.isCurrent) return false;
    return _confirm(
        tr('是否把本机的服务器设置保存到账号？'), tr('保存后，其他设备登录这个账号时可以同步这些设置。'), tr('保存到账号'));
  }

  Future<bool> _confirm(String title, String detail, String label) async {
    final context = globalKey.currentContext;
    if (context == null) return false;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            backgroundColor: MdColors.contentBg,
            title: Text(title, style: MdText.h2),
            content: Text(detail, style: MdText.body),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(tr('取消')),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(label),
              ),
            ],
          ),
        ) ??
        false;
  }
}
