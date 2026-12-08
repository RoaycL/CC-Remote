import 'dart:convert';

import 'package:back_button_interceptor/back_button_interceptor.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show BuildContext;
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart' show renameDialog;
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../account_devices.dart' show mdAccountDeviceSpecs;
import '../devices.dart';
import 'device_groups.dart';
import 'device_info_sync.dart';
import 'device_names.dart';
import '../widgets/incoming_banner.dart' show MdIncomingState;
import '../i18n/i18n.dart';
import '../power/power_model.dart';
import '../wake/wake_model.dart';

export '../power/power_model.dart'
    show MdPowerAction, MdPowerResult, MdPowerStatus, mdAllowRemotePowerKey;

enum MdTool {
  fileTransfer,
  viewOnly,
  terminal,
  portForward,
  viewCamera,
  terminalAdmin,
  rdp,
  requestApproval,
  wakeOnLan,
  createShortcut,
  restart,
  shutdown,
}

/// Online state shown for [p]. This device uses its own live registration
/// state; the account device list only catches up after a refresh.
bool mdPeerOnline(Peer p) =>
    isThisDevice(p) ? MdIncomingState.instance.selfOnline : p.online;

String _platform(Peer p) => p.platform.trim().toLowerCase();

bool _isMac(String platform) => const {
      'mac',
      'macos',
      'mac os',
      'mac os x',
      'darwin',
      'osx'
    }.contains(platform);

bool _isIOS(String platform) =>
    platform == 'ios' ||
    platform.startsWith('ios ') ||
    platform.startsWith('ios/') ||
    platform.contains('iphone') ||
    platform.contains('ipad');

bool _isAndroid(String platform) => platform.startsWith('android');

bool _powerSupported(Peer p) {
  final platform = _platform(p);
  return platform == 'windows' || platform == 'linux' || _isMac(platform);
}

bool _wakeSupported(Peer p) {
  final platform = _platform(p);
  return !_isMac(platform) && !_isIOS(platform) && !_isAndroid(platform);
}

bool mdWakeAvailable(Peer p) {
  final actions = MdDeviceActions.instance;
  return actions.isSupported(p, MdTool.wakeOnLan) &&
      !mdPeerOnline(p) &&
      (MdWake.instance.hasWakeAgent(p.id) || actions.canWake(p));
}

Future<MdPowerResult> mdPowerAction(Peer p, MdPowerAction action) async {
  if (p.id.trim().isEmpty) {
    return const MdPowerResult(MdPowerStatus.invalidRequest);
  }
  if (!_powerSupported(p)) {
    return const MdPowerResult(MdPowerStatus.unsupportedPlatform);
  }
  if (!mdPeerOnline(p)) {
    return const MdPowerResult(MdPowerStatus.deviceOffline);
  }
  return mdRequestPower(p.id, action);
}

class MdToolInfo {
  final MdTool tool;
  final String id;
  final String label;
  final bool needsOnline;

  const MdToolInfo({
    required this.tool,
    required this.id,
    required this.label,
    required this.needsOnline,
  });
}

class MdPeerInfo {
  final String id;
  final String? alias;
  final String? hostname;
  final String? username;
  final String? platform;
  final String? version;
  final String? osVersion;
  final String? cpu;
  final String? memory;
  final String? gpu;
  final String? nic;
  final String? board;
  final String? model;
  final String? note;
  final String? loginName;
  final String? deviceGroupName;
  final List<String> tags;
  final bool online;
  final bool isSelf;
  final bool isFavorite;
  final bool canWake;
  final bool forceAlwaysRelay;
  final String? rdpPort;
  final String? rdpUsername;

  const MdPeerInfo({
    required this.id,
    this.alias,
    this.hostname,
    this.username,
    this.platform,
    this.version,
    this.osVersion,
    this.cpu,
    this.memory,
    this.gpu,
    this.nic,
    this.board,
    this.model,
    this.note,
    this.loginName,
    this.deviceGroupName,
    this.tags = const [],
    required this.online,
    this.isSelf = false,
    this.isFavorite = false,
    this.canWake = false,
    this.forceAlwaysRelay = false,
    this.rdpPort,
    this.rdpUsername,
  });
}

@visibleForTesting
class MdHostPlatform {
  final bool isDesktop;
  final bool isWindows;
  final bool isIOS;
  final bool isWeb;

  const MdHostPlatform({
    required this.isDesktop,
    required this.isWindows,
    required this.isIOS,
    required this.isWeb,
  });

  static MdHostPlatform current() => _currentHostPlatform();
}

MdHostPlatform _currentHostPlatform() => MdHostPlatform(
      isDesktop: isDesktop,
      isWindows: isWindows,
      isIOS: isIOS,
      isWeb: isWeb,
    );

class MdDeviceActions extends ChangeNotifier {
  MdDeviceActions._();

  static final MdDeviceActions instance = MdDeviceActions._();

  static const pinnedToolsKey = 'mydesk-device-pinned-tools';
  static const myDeviceTools = <MdTool>[
    MdTool.fileTransfer,
    MdTool.viewOnly,
    MdTool.terminal,
    MdTool.wakeOnLan,
    MdTool.restart,
    MdTool.shutdown,
  ];

  static const maxPinnedTools = 4;
  static const defaultPinned = <MdTool>[
    MdTool.fileTransfer,
    MdTool.viewOnly,
    MdTool.terminal,
    MdTool.portForward,
  ];

  static List<MdToolInfo> get _allTools => [
        MdToolInfo(
          tool: MdTool.fileTransfer,
          id: 'file_transfer',
          label: tr('文件传输'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.viewOnly,
          id: 'view_only',
          label: tr('观看模式'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.terminal,
          id: 'terminal',
          label: tr('终端'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.portForward,
          id: 'port_forward',
          label: tr('端口映射'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.viewCamera,
          id: 'view_camera',
          label: tr('查看摄像头'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.terminalAdmin,
          id: 'terminal_admin',
          label: tr('管理员终端'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.rdp,
          id: 'rdp',
          label: 'RDP',
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.requestApproval,
          id: 'request_approval',
          label: tr('请求授权连接'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.wakeOnLan,
          id: 'wake_on_lan',
          label: tr('远程开机'),
          needsOnline: false,
        ),
        MdToolInfo(
          tool: MdTool.restart,
          id: 'restart',
          label: tr('重启'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.shutdown,
          id: 'shutdown',
          label: tr('关机'),
          needsOnline: true,
        ),
        MdToolInfo(
          tool: MdTool.createShortcut,
          id: 'create_shortcut',
          label: tr('创建桌面快捷方式'),
          needsOnline: false,
        ),
      ];

  static Map<MdTool, MdToolInfo> get _toolByEnum => {
        for (final info in _allTools) info.tool: info,
      };

  static final Map<String, MdTool> _toolById = {
    for (final info in _allTools) info.id: info.tool,
  };

  @visibleForTesting
  MdHostPlatform? hostPlatformOverride;

  bool _pinnedLoaded = false;
  List<MdTool> _pinned = List.unmodifiable(defaultPinned);
  bool _dialogOpen = false;

  MdHostPlatform get _host => hostPlatformOverride ?? MdHostPlatform.current();

  List<MdToolInfo> get allTools => _allTools;

  MdToolInfo infoOf(MdTool tool) => _toolByEnum[tool]!;

  bool _isIncomingOnly() {
    try {
      return bind.isIncomingOnly();
    } catch (_) {
      return false;
    }
  }

  bool _isLanPeer(String id) {
    if (id.isEmpty) return false;
    return gFFI.lanPeersModel.peers.any((peer) => peer.id == id);
  }

  bool isSupported(Peer p, MdTool t) {
    if (p.id.trim().isEmpty) return false;
    final host = _host;
    final incomingOnly = _isIncomingOnly();
    final platform = _platform(p);
    final isPeerWindows = platform == 'windows';
    final isPeerAndroid = _isAndroid(platform);
    final isPeerIOS = _isIOS(platform);

    switch (t) {
      case MdTool.fileTransfer:
      case MdTool.viewOnly:
      case MdTool.terminal:
        return !incomingOnly;
      case MdTool.viewCamera:
      case MdTool.requestApproval:
        return !incomingOnly && !isPeerIOS;
      case MdTool.terminalAdmin:
        return !incomingOnly && isPeerWindows;
      case MdTool.portForward:
        return !incomingOnly && host.isDesktop && !isPeerAndroid && !isPeerIOS;
      case MdTool.rdp:
        return !incomingOnly && host.isWindows && isPeerWindows;
      case MdTool.wakeOnLan:
        return host.isDesktop &&
            !host.isWeb &&
            !host.isIOS &&
            _wakeSupported(p);
      case MdTool.restart:
      case MdTool.shutdown:
        return _powerSupported(p);
      case MdTool.createShortcut:
        return !incomingOnly && host.isWindows;
    }
  }

  bool isEnabled(Peer p, MdTool t) {
    if (t == MdTool.wakeOnLan) return mdWakeAvailable(p);
    if (!isSupported(p, t)) return false;
    final online = myDeviceTools.contains(t) ? mdPeerOnline(p) : p.online;
    return online || !infoOf(t).needsOnline;
  }

  Future<void> run(BuildContext ctx, Peer p, MdTool t) async {
    if (!isEnabled(p, t)) return;
    switch (t) {
      case MdTool.fileTransfer:
        await _connectPeer(ctx, p, isFileTransfer: true);
        break;
      case MdTool.viewOnly:
        await _connectPeer(ctx, p, viewOnly: true);
        break;
      case MdTool.terminal:
        await _connectPeer(ctx, p, isTerminal: true);
        break;
      case MdTool.terminalAdmin:
        setEnvTerminalAdmin();
        await _connectPeer(ctx, p, isTerminal: true);
        break;
      case MdTool.portForward:
        await _connectPeer(ctx, p, isTcpTunneling: true);
        break;
      case MdTool.viewCamera:
        await _connectPeer(ctx, p, isViewCamera: true);
        break;
      case MdTool.rdp:
        await _connectPeer(ctx, p, isRDP: true);
        break;
      case MdTool.requestApproval:
        await _connectPeer(ctx, p, loginMethod: 'request-approval');
        break;
      case MdTool.wakeOnLan:
        await wake(p);
        break;
      case MdTool.restart:
        await mdPowerAction(p, MdPowerAction.restart);
        break;
      case MdTool.shutdown:
        await mdPowerAction(p, MdPowerAction.shutdown);
        break;
      case MdTool.createShortcut:
        await bind.mainCreateShortcut(id: p.id);
        break;
    }
  }

  Future<void> _connectPeer(
    BuildContext ctx,
    Peer p, {
    bool viewOnly = false,
    bool isFileTransfer = false,
    bool isViewCamera = false,
    bool isTerminal = false,
    bool isTcpTunneling = false,
    bool isRDP = false,
    String loginMethod = '',
  }) async {
    final id = p.id.replaceAll(' ', '');
    if (id.isEmpty || !ctx.mounted) return;

    var password = '';
    var isSharedPassword = false;
    if (loginMethod != 'request-approval' &&
        gFFI.userModel.isLogin &&
        gFFI.abModel.idContainByCurrent(id)) {
      final abAlias = gFFI.abModel.find(id)?.alias ?? '';
      if (abAlias.isNotEmpty &&
          (await bind.mainGetPeerOption(id: id, key: 'alias')).isEmpty) {
        await bind.mainSetPeerAlias(id: id, alias: abAlias);
      }
      if (!gFFI.abModel.current.isPersonal()) {
        if (p.password.isNotEmpty) {
          password = p.password;
          isSharedPassword = true;
        }
        if (password.isEmpty) {
          final abPassword = gFFI.abModel.getdefaultSharedPassword();
          if (abPassword != null) {
            password = abPassword;
            isSharedPassword = true;
          }
        }
      }
    }

    if (!isFileTransfer &&
        !isViewCamera &&
        !isTerminal &&
        !isTcpTunneling &&
        !isRDP) {
      final relayId = await bind.mainHandleRelayId(id: id);
      final parts = relayId.split('@');
      var peerId = relayId;
      if (parts.length > 1) {
        final rawId = await bind.mainHandleRelayId(id: parts.first);
        final server = parts[1].split('?').first;
        peerId = '$rawId@$server';
      }
      if (peerId.isEmpty || !ctx.mounted) return;
      bind.mainSetPeerOptionSync(
        id: peerId,
        key: kOptionViewOnly,
        value: viewOnly ? 'Y' : '',
      );
    }

    if (!ctx.mounted) return;
    await connect(
      ctx,
      id,
      loginMethod: loginMethod,
      password: password.isEmpty ? null : password,
      isSharedPassword: isSharedPassword ? true : null,
      isFileTransfer: isFileTransfer,
      isViewCamera: isViewCamera,
      isTerminal: isTerminal,
      isTcpTunneling: isTcpTunneling,
      isRDP: isRDP,
    );
  }

  List<MdTool> get pinned {
    if (!_pinnedLoaded) {
      _readPinnedFromStorage();
    }
    return _pinned;
  }

  void _readPinnedFromStorage() {
    _pinnedLoaded = true;
    final raw = bind.mainGetLocalOption(key: pinnedToolsKey).trim();
    if (raw.isEmpty) {
      _pinned = List.unmodifiable(defaultPinned);
      return;
    }
    final parsed = _parsePinned(raw);
    _pinned = List.unmodifiable(parsed ?? defaultPinned);
  }

  static List<MdTool>? _parsePinned(String raw) {
    final ids = <String>[];
    if (raw.startsWith('[')) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! List) return null;
        for (final item in decoded) {
          if (item is String) ids.add(item.trim());
        }
      } catch (_) {
        return null;
      }
    } else {
      for (final part in raw.split(',')) {
        final trimmed = part.trim();
        if (trimmed.isNotEmpty) ids.add(trimmed);
      }
    }

    final out = <MdTool>[];
    final seen = <MdTool>{};
    for (final id in ids) {
      final tool = _toolById[id];
      if (tool != null && seen.add(tool)) {
        out.add(tool);
        if (out.length >= maxPinnedTools) break;
      }
    }
    return out;
  }

  void reloadPinned() {
    _readPinnedFromStorage();
    notifyListeners();
  }

  Future<void> setPinned(List<MdTool> tools) async {
    final normalized = <MdTool>[];
    final seen = <MdTool>{};
    for (final tool in tools) {
      if (seen.add(tool)) {
        normalized.add(tool);
        if (normalized.length >= maxPinnedTools) break;
      }
    }
    final encoded = jsonEncode(normalized.map((t) => infoOf(t).id).toList());
    await bind.mainSetLocalOption(key: pinnedToolsKey, value: encoded);
    final changed = !_pinnedLoaded || !listEquals(_pinned, normalized);
    _pinnedLoaded = true;
    _pinned = List.unmodifiable(normalized);
    if (changed) notifyListeners();
  }

  bool canWake(Peer p) {
    if (!isSupported(p, MdTool.wakeOnLan) || !_isLanPeer(p.id)) return false;
    return bind.mainGetCommonSync(key: 'md-wake:has-mac:${p.id}') == 'true';
  }

  Future<void> wake(Peer p) async {
    if (!mdWakeAvailable(p)) return;
    await MdWake.instance.wake(p.id);
  }

  Future<void> refresh(Peer p) async {
    final id = p.id.replaceAll(' ', '');
    if (id.isEmpty) return;
    await bind.queryOnlines(ids: [id]);
  }

  Future<void> rename(BuildContext ctx, Peer p) async {
    final id = p.id.trim();
    if (id.isEmpty || !ctx.mounted) return;
    final oldName = await currentAlias(p);
    if (!ctx.mounted) return;

    Future<void>? saveTask;
    await _runDialog(ctx, () {
      renameDialog(
        oldName: oldName,
        onSubmit: (String newName) {
          if (newName == oldName) return;
          saveTask = setAliasById(id, newName);
        },
      );
    });
    if (saveTask != null) {
      await saveTask;
    }
  }

  bool _inWritableAb(String id) =>
      gFFI.userModel.isLogin &&
      gFFI.abModel.idContainByCurrent(id) &&
      gFFI.abModel.current.canWrite();

  /// Current alias as [rename] would pre-fill it.
  Future<String> currentAlias(Peer p) async {
    final id = p.id.trim();
    final synced = MdDeviceNames.instance.nameOf(id);
    if (synced != null) return synced;
    var name = _inWritableAb(id) ? (gFFI.abModel.find(id)?.alias ?? '') : '';
    if (name.isEmpty) name = await bind.mainGetPeerOption(id: id, key: 'alias');
    if (name.isEmpty) name = p.alias;
    return name;
  }

  /// Saves [alias] the same way [rename] does, without upstream's dialog.
  Future<void> setAlias(Peer p, String alias) => setAliasById(p.id, alias);

  Future<void> setAliasById(String id, String alias) =>
      _applyRename(id.trim(), alias.trim());

  Future<void> _applyRename(String id, String newName) async {
    if (id.isEmpty) return;
    final username = gFFI.userModel.userName.value;
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (_inWritableAb(id)) {
      await gFFI.abModel.changeAlias(id: id, alias: newName);
    }
    await bind.mainSetPeerAlias(id: id, alias: newName);
    final push = username.isNotEmpty &&
            token.isNotEmpty &&
            username == gFFI.userModel.userName.value &&
            token == bind.mainGetLocalOption(key: 'access_token')
        ? MdDeviceNames.instance.push(id, newName)
        : null;
    MdDevices.instance.refresh();
    await push;
  }

  Future<bool> delete(Peer p) async {
    final id = p.id.trim();
    if (id.isEmpty || isThisDevice(p)) return false;

    var removed = false;
    if (gFFI.userModel.isLogin &&
        gFFI.abModel.idContainByCurrent(id) &&
        gFFI.abModel.current.canWrite()) {
      if (await gFFI.abModel.deletePeers([id])) {
        removed = true;
      }
    }

    final favs = (await bind.mainGetFav()).toList();
    if (favs.remove(id)) {
      await bind.mainStoreFav(favs: favs);
      removed = true;
    }

    final inRecent = gFFI.recentPeersModel.peers.any((e) => e.id == id) ||
        await bind.mainPeerExists(id: id);
    if (inRecent) {
      await bind.mainRemovePeer(id: id);
      removed = true;
    }

    final inLan = _isLanPeer(id);
    if (inLan) {
      await bind.mainRemoveDiscovered(id: id);
      if (!_host.isWeb) {
        await bind.mainLoadLanPeers();
      }
      removed = true;
    }

    if (removed) {
      MdDevices.instance.refresh();
    }
    return removed;
  }

  MdPeerInfo info(Peer p) {
    final stored = _readLocalPeerConfig(p.id);
    final storedInfo = stored?['info'];
    final storedOptions = stored?['options'];
    final infoMap = storedInfo is Map<String, dynamic>
        ? storedInfo
        : const <String, dynamic>{};
    final optionsMap = storedOptions is Map<String, dynamic>
        ? storedOptions
        : const <String, dynamic>{};

    final self = isThisDevice(p);
    // Every device shows the account server's record first, so a device
    // reads the same on itself and everywhere else.
    final account = MdDevices.instance.accountPeer(p.id);
    final specs = mdAccountDeviceSpecs[p.id];
    final hardware = MdDeviceInfo.instance.of(p.id);
    final alias = _nonEmpty(p.alias) ?? _nonEmpty(optionsMap['alias']);
    final hostname = _nonEmpty(account?.hostname) ??
        _nonEmpty(p.hostname) ??
        _nonEmpty(infoMap['hostname']);
    final username = _nonEmpty(account?.username) ??
        _nonEmpty(p.username) ??
        _nonEmpty(infoMap['username']);
    final platform = _nonEmpty(p.platform) ??
        _nonEmpty(account?.platform) ??
        _nonEmpty(infoMap['platform']);
    final rdpPort = _nonEmpty(p.rdpPort) ?? _nonEmpty(optionsMap['rdp_port']);
    final rdpUsername =
        _nonEmpty(p.rdpUsername) ?? _nonEmpty(optionsMap['rdp_username']);
    final forceRelay = p.forceAlwaysRelay ||
        option2bool(
          kOptionForceAlwaysRelay,
          optionsMap[kOptionForceAlwaysRelay]?.toString() ?? '',
        );

    return MdPeerInfo(
      id: p.id,
      alias: alias,
      hostname: hostname,
      username: username,
      platform: platform,
      version: self ? _nonEmpty(version) : specs?.version,
      osVersion: specs?.osVersion,
      cpu: specs?.cpu,
      memory: specs?.memory,
      gpu: hardware['gpu'],
      nic: hardware['nic'],
      board: hardware['board'],
      model: hardware['model'],
      note: _nonEmpty(p.note),
      loginName: _nonEmpty(p.loginName) ?? _nonEmpty(account?.loginName),
      deviceGroupName: _nonEmpty(p.device_group_name),
      tags: List.unmodifiable(
        p.tags.map((e) => e.toString()).where((e) => e.isNotEmpty),
      ),
      online: mdPeerOnline(p),
      isSelf: self,
      isFavorite: MdDevices.instance.isFavorite(p.id),
      canWake: mdWakeAvailable(p),
      forceAlwaysRelay: forceRelay,
      rdpPort: rdpPort,
      rdpUsername: rdpUsername,
    );
  }

  Map<String, dynamic>? _readLocalPeerConfig(String id) {
    if (_host.isWeb || id.trim().isEmpty) return null;
    try {
      final raw = bind.mainGetPeerSync(id: id);
      if (raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }

  static String? _nonEmpty(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static final _dialogTag =
      RegExp(r'^BackButtonInterceptor: (\d+),', multiLine: true);

  Set<String> _openDialogTags() => _dialogTag
      .allMatches(BackButtonInterceptor.describe())
      .map((match) => match[1]!)
      .where(gFFI.dialogManager.existing)
      .toSet();

  Future<void> _runDialog(BuildContext context, void Function() open) async {
    if (!context.mounted || _dialogOpen) return;
    _dialogOpen = true;
    try {
      final before = _openDialogTags();
      await Function.apply(open, const []);
      final diff = _openDialogTags().difference(before);
      final tag = diff.isEmpty ? null : diff.first;
      if (tag == null) return;
      while (context.mounted && gFFI.dialogManager.existing(tag)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (!context.mounted && gFFI.dialogManager.existing(tag)) {
        gFFI.dialogManager.dismissByTag(tag);
      }
    } finally {
      _dialogOpen = false;
    }
  }
}
