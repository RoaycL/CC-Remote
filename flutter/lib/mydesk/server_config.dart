import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

import 'relay/relay_sync.dart';
import 'sync/account_events.dart';
import 'i18n/i18n.dart';
import 'widgets/md_dialog.dart';

const _publicServerOption = 'mydesk-use-public-server';
const _configPath = '/api/mydesk/server-config';

String _withoutTrailingSlash(String value) =>
    value.trim().replaceFirst(RegExp(r'/+$'), '');

/// The account server this build uses when none is set ('' if unknown).
String mdBuiltInApiServer() {
  try {
    final reply = jsonDecode(bind.mainGetCommonSync(
        key: 'resolve-api-server:${jsonEncode(['', ''])}'));
    return _withoutTrailingSlash('${reply['url'] ?? ''}');
  } catch (_) {
    return '';
  }
}

/// 账号服务器 field text: empty while the built-in server is in use.
String mdApiServerFieldText(String api) {
  final value = _withoutTrailingSlash(api);
  return value.isEmpty || value == mdBuiltInApiServer() ? '' : value;
}

/// The server an empty 账号服务器 field stands for: the built-in one.
String mdApiServerFromField(String text) {
  final value = text.trim();
  return value.isEmpty ? mdBuiltInApiServer() : value;
}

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
    this.relayKey,
    this.updatedAt,
  })  : idServer = _normalizeServer(idServer, 21116),
        relayServer = _normalizeServer(relayServer, 21117),
        key = key.trim(),
        apiServer = _withoutTrailingSlash(apiServer);

  factory MdServerConfig.fromJson(Map<String, dynamic> json) {
    final updatedAt = json['updated_at'] as int?;
    return MdServerConfig(
      idServer: json['id_server'] as String? ?? '',
      relayServer: json[relayAddressField] as String? ?? '',
      relayKey: json[relayKeyField] as String? ?? '',
      key: json['key'] as String? ?? '',
      apiServer: json['api_server'] as String? ?? '',
      updatedAt: updatedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(updatedAt * 1000),
    );
  }

  final String idServer;
  final String relayServer;
  final String? relayKey;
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
      relayServer == local.relayServer &&
      (relayKey == null || relayKey == local.relayKey) &&
      matchesNonRelay(local);

  bool matchesNonRelay(MdServerConfig local) =>
      idServer == local.idServer &&
      key == local.key &&
      (apiServer.isEmpty || apiServer == local.apiServer);

  void validate() {
    if (idServer.isNotEmpty && _serverUri(idServer) == null) {
      throw MdServerConfigError(tr('ID 服务器格式无效，请填写主机名或 IP，可附带端口。'));
    }
    validateRelay();
    if (apiServer.isNotEmpty && _apiUri(apiServer) == null) {
      throw MdServerConfigError(tr('账号服务器格式无效，请填写 HTTP 或 HTTPS 地址。'));
    }
  }

  void validateRelay() {
    if (relayServer.isNotEmpty && _serverUri(relayServer) == null) {
      throw MdServerConfigError(tr('中继服务器格式无效，请填写主机名或 IP，可附带端口。'));
    }
    if (relayKey != null && !isValidRelayKey(relayKey!)) {
      throw const MdServerConfigError('Invalid relay key.');
    }
  }

  static Future<MdServerConfig> readLocal() async {
    final raw = jsonDecode(await bind.mainGetOptions()) as Map<String, dynamic>;
    final options = ServerConfig.fromOptions(raw);
    return MdServerConfig(
      idServer: options.idServer,
      relayServer: options.relayServer,
      relayKey: raw['md-relay-key'] as String? ?? '',
      key: options.key,
      apiServer: await bind.mainGetApiServer(),
    );
  }

  /// [changeApi] is set only after the user approves a signed-in server change.
  Future<void> apply(MdServerConfig local, {required bool changeApi}) async {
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

  Future<AccountConfigSnapshot> fetch([AccountConfigSnapshot? known]) =>
      _request((client) => client.fetch(known));

  Future<AccountConfigSnapshot> merge(Map<String, String> fields,
          [AccountConfigSnapshot? known]) =>
      _request(
          (client) => client.merge(fields, known: known, isActive: isActive));

  Future<AccountConfigSnapshot> _request(
    Future<AccountConfigSnapshot> Function(AccountConfigHttp client) send,
  ) async {
    if (!await isActive()) {
      throw MdServerConfigError(tr('登录状态已变更。'));
    }
    final uri = _apiUri(server);
    if (uri == null || uri.scheme != 'https') {
      throw const MdServerConfigError('Server settings sync requires HTTPS.');
    }
    final client = AccountConfigHttp(Uri.parse('$server$_configPath'), token);
    try {
      final result = await send(client);
      if (!await isActive()) throw const AccountConfigHttpError(401);
      return result;
    } on AccountConfigHttpError catch (error) {
      switch (error.status) {
        case 401:
          throw MdServerConfigError(tr('登录已过期，请重新登录后同步。'));
        case 404:
          throw MdServerConfigError(tr('账号服务器未提供服务器设置同步。'));
        case 429:
          throw MdServerConfigError(tr('同步请求过于频繁，请稍后重试。'));
        default:
          throw MdServerConfigError(tr('同步失败（HTTP {0}）。', [error.status]));
      }
    } on FormatException {
      throw MdServerConfigError(tr('账号服务器返回的设置格式无效。'));
    } catch (_) {
      throw MdServerConfigError(tr('无法连接账号服务器，请稍后重试。'));
    } finally {
      client.close();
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
  Future<void> _relayWork = Future.value();
  Future<void>? _relayPoll;
  String? _relayScope;
  AccountConfigSnapshot? _relaySnapshot;
  String? relaySyncError;

  bool accountGateRequired = false;
  bool accountGateLoggedIn = false;
  String accountGateError = '';

  void _readGate([Map<String, dynamic>? event]) {
    final state = event ??
        jsonDecode(bind.mainGetCommonSync(key: 'md-account-gate'))
            as Map<String, dynamic>;
    accountGateRequired = state['required'] == true;
    accountGateLoggedIn = state['logged_in'] == true;
    if (event != null) accountGateError = event['error'] as String? ?? '';
    if (!accountGateRequired || !loggedIn) accountGateError = '';
  }

  Future<void> _queueRelay(Future<void> Function() action) {
    final job = _relayWork.then((_) => action());
    _relayWork = job.then((_) {}, onError: (Object _) {});
    return job;
  }

  static const _pendingOption = 'mydesk-relay-sync-pending';
  static const _relayOwnerOption = 'mydesk-relay-sync-owner';
  static const _relayFields = [relayAddressField, relayKeyField];

  String _scope(_AccountConfigApi api) =>
      jsonEncode([api.server, gFFI.userModel.userName.value]);

  Set<String> _pending(String scope) {
    final raw = bind.mainGetLocalOption(key: _pendingOption);
    if (raw.isEmpty) return {};
    try {
      final data = jsonDecode(raw);
      if (data is List &&
          data.length == 2 &&
          data[1] is List &&
          (data[0] == scope || data[0] == '')) {
        return (data[1] as List)
            .whereType<String>()
            .where(_relayFields.contains)
            .toSet();
      }
    } on FormatException {
      return {};
    }
    return {};
  }

  Future<void> _storePending(String scope, Set<String> fields) =>
      bind.mainSetLocalOption(
        key: _pendingOption,
        value: fields.isEmpty ? '' : jsonEncode([scope, fields.toList()]),
      );

  bool _fixed(String field) => bind.mainIsOptionFixed(
      key: field == relayAddressField ? 'relay-server' : 'md-relay-key');

  Future<void> _applyRelay(Map<String, String> fields) async {
    final options =
        (jsonDecode(await bind.mainGetOptions()) as Map<String, dynamic>)
            .cast<String, String>();
    var changed = false;
    for (final entry in fields.entries) {
      final option =
          entry.key == relayAddressField ? 'relay-server' : 'md-relay-key';
      if (_fixed(entry.key) || (options[option] ?? '') == entry.value) continue;
      changed = true;
      options[option] = entry.value;
    }
    if (changed) await bind.mainSetOptions(json: jsonEncode(options));
  }

  Future<void> _refreshRelay(_AccountConfigApi api) async {
    if (api.token.isEmpty ||
        gFFI.userModel.userName.value.isEmpty ||
        !await api.isActive()) {
      return;
    }
    final scope = _scope(api);
    final cacheScope = jsonEncode([scope, api.token]);
    if (_relayScope != cacheScope) {
      _relayScope = cacheScope;
      _relaySnapshot = null;
    }
    final pending = _pending(scope)..removeWhere(_fixed);
    final owner = bind.mainGetLocalOption(key: _relayOwnerOption);
    // Bind signed-out edits to the first account that starts syncing them.
    await _storePending(scope, pending);
    if (pending.isNotEmpty && owner != scope) {
      await bind.mainSetLocalOption(key: _relayOwnerOption, value: scope);
    }
    var fresh = await api.fetch(_relaySnapshot);
    if (fresh.fields == null && owner.isEmpty && pending.isEmpty) {
      // Import a relay configured before account sync was available.
      final current = await MdServerConfig.readLocal();
      if (current.relayServer.isNotEmpty && !_fixed(relayAddressField)) {
        pending.add(relayAddressField);
      }
      if (pending.isNotEmpty &&
          (current.relayKey?.isNotEmpty ?? false) &&
          !_fixed(relayKeyField)) {
        pending.add(relayKeyField);
      }
      if (pending.isNotEmpty) await _storePending(scope, pending);
    }
    if (pending.isNotEmpty) {
      final current = await MdServerConfig.readLocal();
      if (!await api.isActive()) return;
      fresh = await api.merge({
        if (pending.contains(relayAddressField))
          relayAddressField: current.relayServer,
        if (pending.contains(relayKeyField))
          relayKeyField: current.relayKey ?? '',
      }, fresh);
    }
    if (!await api.isActive()) return;
    final previous = _relaySnapshot?.updatedAt;
    final updated = fresh.updatedAt;
    if (previous != null && updated != null && updated < previous) return;
    if (identical(fresh, _relaySnapshot)) return;
    if (fresh.fields != null || owner.isNotEmpty) {
      final config = MdServerConfig.fromJson(fresh.fields ?? {});
      config.validateRelay();
      await _applyRelay({
        relayAddressField: config.relayServer,
        relayKeyField: config.relayKey ?? '',
      });
      await bind.mainSetLocalOption(key: _relayOwnerOption, value: scope);
    }
    if (pending.isNotEmpty) await _storePending(scope, {});
    _relaySnapshot = fresh;
  }

  Future<void> _pollRelay() => _relayPoll ??= _queueRelay(() async {
        try {
          final api = _AccountConfigApi(
              _withoutTrailingSlash(await bind.mainGetApiServer()),
              _accessToken());
          await _refreshRelay(api);
          if (!busy) await _readLocal();
          relaySyncError = null;
        } on MdServerConfigError catch (error) {
          relaySyncError = error.message;
        } catch (_) {
          relaySyncError = tr('无法读取或保存本机服务器设置，请重试。');
        }
        if (!busy) notifyListeners();
      }).whenComplete(() {
        _relayPoll = null;
      });

  Future<void> setRelay({String? address, String? key}) =>
      _queueRelay(() async {
        final current = await MdServerConfig.readLocal();
        final target = MdServerConfig(
          idServer: '',
          relayServer: address ?? current.relayServer,
          key: '',
          apiServer: '',
          relayKey: key?.trim() ?? current.relayKey,
        );
        target.validateRelay();
        final fields = {
          if (address != null &&
              !_fixed(relayAddressField) &&
              target.relayServer != current.relayServer)
            relayAddressField: target.relayServer,
          if (key != null &&
              !_fixed(relayKeyField) &&
              target.relayKey != current.relayKey)
            relayKeyField: target.relayKey ?? '',
        };
        if (fields.isEmpty) return;
        final api = _AccountConfigApi(current.apiServer, _accessToken());
        final scope = api.token.isEmpty || gFFI.userModel.userName.value.isEmpty
            ? ''
            : _scope(api);
        await _applyRelay(fields);
        await _storePending(scope, _pending(scope)..addAll(fields.keys));
        if (scope.isNotEmpty) {
          await bind.mainSetLocalOption(key: _relayOwnerOption, value: scope);
        }
        try {
          await _refreshRelay(api);
          relaySyncError = null;
        } on MdServerConfigError catch (error) {
          relaySyncError = error.message;
        }
        await _readLocal();
        notifyListeners();
      });

  bool get loggedIn => _accessToken().isNotEmpty;
  bool get canUseIdServer =>
      local?.idServer.isNotEmpty == true || usePublicServer;

  void start() {
    // runApp queues root attachment first, so startup sync can use the
    // navigator for confirmations without waiting for a rendered frame.
    Timer.run(() {
      if (_started) return;
      _started = true;
      _readGate();
      platformFFI.registerEventHandler(
          'md-account-gate', 'mydesk-server-settings', (event) async {
        _readGate(event);
        notifyListeners();
      });
      // The account change feed pushes changes; poll every 5 min while it is up.
      var ticks = 0;
      Timer.periodic(const Duration(seconds: 20), (_) {
        if (MdAccountEvents.instance.healthy && ++ticks % 15 != 0) return;
        unawaited(_pollRelay());
      });
      accountChanged();
      if (!loggedIn) unawaited(_pollRelay());
      if (!busy) unawaited(_run(() async {}));
    });
  }

  // The upstream login paths invoke this after persisting their token.
  void accountChanged() {
    if (!_started) return;
    final token = _accessToken();
    if (token == _seenToken) return;
    _readGate();
    if (token.isEmpty) {
      _seenToken = '';
      syncedAt = null;
      relaySyncError = null;
      message = null;
      if (!busy) notifyListeners();
    } else if (!busy) {
      unawaited(sync());
    }
  }

  Future<void> reload() => _run(() async {}, clearMessage: false);

  /// [quiet]: triggered by another device's change (account change feed):
  /// apply what needs no confirmation, never prompt.
  Future<void> sync({bool quiet = false}) {
    if (busy) return Future<void>.value();
    final token = _accessToken();
    _seenToken = token;
    return _run(() async {
      syncedAt = null;
      final current = local!;
      final api = _AccountConfigApi(current.apiServer, token);
      if (token.isEmpty) throw MdServerConfigError(tr('请先登录账号。'));
      await _pollRelay();
      final snapshot = await api.fetch(_relaySnapshot);
      final fields = snapshot.fields;
      final config = fields == null ? null : MdServerConfig.fromJson(fields);
      if (config == null ||
          (config.idServer.isEmpty &&
              config.key.isEmpty &&
              config.apiServer.isEmpty)) {
        if (quiet) return;
        message = tr('账号中还没有服务器设置。');
        if ((current.idServer.isNotEmpty || current.key.isNotEmpty) &&
            await _offerUpload(api)) {
          syncedAt =
              _updatedAt(await api.merge(_nonRelayFields(current), snapshot));
          message = null;
        }
        return;
      }
      config.validate();
      if (config.matchesNonRelay(current)) {
        syncedAt = config.updatedAt;
        return;
      }
      if (quiet &&
          config.apiServer.isNotEmpty &&
          config.apiServer != current.apiServer) {
        return;
      }
      final changeApi = await _approveApiChange(config, current);
      if (!await api.isActive()) return;
      await config.apply(current, changeApi: changeApi);
      await _readLocal();
      if (api.isCurrent) {
        if (config.matchesNonRelay(local!)) {
          syncedAt = config.updatedAt;
        } else {
          message = tr('账号服务器设置与本机设置仍有差异。');
        }
      }
      if (!local!.matchesNonRelay(current) ||
          local!.apiServer != current.apiServer) {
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
        await setRelay(address: config.relayServer, key: config.relayKey);
        if (!await api.isActive()) return;
        final otherChanged = !config.matchesNonRelay(current);
        // Keep the existing token scoped to the account server that issued it.
        // On a server switch, save to that account before signing out.
        String? uploadError;
        if (changeApi && loggedIn && otherChanged) {
          try {
            await api.merge(_nonRelayFields(config));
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
        if (!changeApi && loggedIn && api.isCurrent && otherChanged) {
          try {
            final stored = await api.merge(_nonRelayFields(local!));
            syncedAt = _updatedAt(stored);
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
        await bind.mainSetOption(
          key: _publicServerOption,
          value: enabled ? 'Y' : 'N',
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
    final gate = await bind.mainGetOption(key: _publicServerOption);
    usePublicServer = current.idServer.isEmpty &&
        (gate == 'Y' ||
            (gate != 'N' &&
                bind.mainGetCommonSync(key: 'md-public-server-default') ==
                    'Y'));
    _readGate();
  }

  Map<String, String> _nonRelayFields(MdServerConfig config) =>
      config.toJson()..remove(relayAddressField);

  DateTime? _updatedAt(AccountConfigSnapshot snapshot) {
    final value = snapshot.updatedAt;
    return value == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(value * 1000);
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
    // macOS: a native alert sheet; elsewhere the shared MyDesk dialog.
    return showMdConfirm(context,
        title: title, message: detail, confirmLabel: label);
  }

}
