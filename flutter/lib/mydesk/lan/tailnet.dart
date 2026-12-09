// 内置 Tailscale: a tailnet node inside CC远程 for machines without the
// official app (custom/tailnet_embedded.rs, custom/tailnet-go). The node runs
// in the server process; this is only its settings: on/off, login, status.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:url_launcher/url_launcher.dart';

import '../i18n/i18n.dart';
import '../security/vault.dart';
import '../widgets/md_dialog.dart';

class MdTailnet extends ChangeNotifier {
  MdTailnet._();
  static final instance = MdTailnet._();

  static const optionEnabled = 'md-tailnet-embedded';
  static const vaultItem = 'tailscale-auth-key';

  /// unknown, unavailable (not in this build), off, no_service, starting,
  /// needs_login, running, error.
  String state = 'unknown';
  String authUrl = '', tailnet = '', name = '', error = '';
  List<String> ips = const [];
  int peersOnline = 0;
  bool busy = false;
  Timer? _poll;

  bool get enabled => state != 'off' && state != 'unavailable' && state != 'unknown';
  bool get canUseVaultKey =>
      MdVault.instance.state == MdVaultState.unlocked &&
      MdVault.instance.items.contains(vaultItem);

  static Future<Map> _call(String method, [Map<String, Object?>? args]) async {
    final raw = await bind.mainMdTailnet(
        method: method, args: args == null ? '' : jsonEncode(args));
    final reply = jsonDecode(raw);
    if (reply is Map && reply['ok'] is Map) return reply['ok'] as Map;
    throw (reply is Map ? reply['error'] : null)?.toString() ?? 'error';
  }

  void _apply(Map status) {
    final next = '${status['state'] ?? 'error'}';
    state = next == 'logged_out' ? 'needs_login' : next;
    authUrl = '${status['auth_url'] ?? ''}';
    tailnet = '${status['tailnet'] ?? ''}';
    name = '${status['name'] ?? ''}';
    error = '${status['error'] ?? ''}';
    ips = [
      if (status['ips'] is List)
        for (final ip in status['ips'] as List)
          if ('$ip'.contains('.')) '$ip',
    ];
    peersOnline = status['peers'] is List
        ? (status['peers'] as List)
            .where((p) => p is Map && p['online'] == true)
            .length
        : 0;
    notifyListeners();
    _schedule();
  }

  /// Polls while the node is getting somewhere and someone is looking.
  void _schedule() {
    final settling = {'starting', 'needs_login', 'no_service'}.contains(state);
    if (settling && hasListeners) {
      _poll ??= Timer.periodic(const Duration(seconds: 3), (_) => refresh());
    } else {
      _poll?.cancel();
      _poll = null;
    }
  }

  Future<void> refresh() async {
    try {
      _apply(await _call('status'));
    } catch (e) {
      debugPrint('tailnet status: $e');
    }
  }

  Future<void> setEnabled(bool on) async {
    await bind.mainSetOption(key: optionEnabled, value: on ? 'Y' : 'N');
    state = on ? 'starting' : 'off';
    notifyListeners();
    _schedule();
    // The server picks the option up within a few seconds.
    Timer(const Duration(seconds: 2), refresh);
  }

  Future<T?> _busy<T>(BuildContext context, Future<T> Function() run) async {
    if (busy) return null;
    busy = true;
    notifyListeners();
    try {
      return await run();
    } catch (e) {
      if (context.mounted) await _explain(context, '$e');
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  static Future<void> _explain(BuildContext context, String error) {
    final text = switch (error) {
      'bad_key' => tr('授权密钥格式不正确。'),
      'vault_not_found' => tr('保险箱里没有 Tailscale 授权密钥。'),
      'vault_locked' => tr('请先在「安全」里解锁保险箱。'),
      'vault_signed_out' => tr('请先登录账号。'),
      'vault_network' => tr('无法连接服务器，请检查网络后重试。'),
      'no_login_link' => tr('暂时拿不到登录链接，请稍后重试。'),
      _ => tr('操作失败（{0}）', [error]),
    };
    return showMdConfirm(context, title: tr('内置 Tailscale'), message: text);
  }

  /// Opens Tailscale's login page for this node.
  Future<void> loginWeb(BuildContext context) async {
    await _busy(context, () async {
      var url = authUrl;
      if (url.isEmpty) {
        _apply(await _call('login', {'key': ''}));
        for (var i = 0; i < 10 && authUrl.isEmpty && state != 'running'; i++) {
          await Future.delayed(const Duration(seconds: 1));
          _apply(await _call('status'));
        }
        url = authUrl;
      }
      final uri = Uri.tryParse(url);
      if (uri == null || uri.scheme != 'https') {
        if (state != 'running') throw 'no_login_link';
        return;
      }
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    });
  }

  /// Logs in with an auth key; offers to keep it in the vault for the
  /// account's other devices.
  Future<void> loginKey(BuildContext context) async {
    final key = await mdPassphrase(context,
        title: tr('使用授权密钥'),
        message: tr('在 Tailscale 管理后台的「Settings › Keys」生成授权密钥（tskey-auth-…），粘贴到这里。'),
        placeholder: 'tskey-auth-…',
        confirm: tr('登录'));
    if (key == null || key.trim().isEmpty || !context.mounted) return;
    var save = false;
    if (MdVault.instance.state == MdVaultState.unlocked) {
      save = await showMdConfirm(context,
          title: tr('保存到保险箱？'),
          message: tr('密钥会加密保存在你的端对端加密保险箱里，你的其他设备开启内置 Tailscale 后可以直接使用，不必再次输入。'),
          confirmLabel: tr('保存'));
      if (!context.mounted) return;
    }
    final status =
        await _busy(context, () => _call('login', {'key': key.trim(), 'save': save}));
    if (status != null) _apply(status);
    if (save) unawaited(MdVault.instance.refresh());
  }

  Future<void> loginVault(BuildContext context) async {
    final status = await _busy(context, () => _call('login_vault'));
    if (status != null) _apply(status);
  }

  Future<void> logout(BuildContext context) async {
    final ok = await showMdConfirm(context,
        title: tr('退出 Tailscale？'),
        message: tr('本机将离开这个 tailnet，需要重新登录才能再次使用。'),
        confirmLabel: tr('退出'),
        destructive: true);
    if (!ok || !context.mounted) return;
    final status = await _busy(context, () => _call('logout'));
    if (status != null) await refresh();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    _schedule();
  }
}
