// "This computer is being controlled" banner (sidebar compact card + full-window
// expanded view).
//
// Main IPC syncs incoming remote sessions from the server. Older servers
// provide only video_conn_count.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:window_manager/window_manager.dart';

import '../devices.dart';
import '../theme.dart';

class _IncomingSession {
  const _IncomingSession(this.id, this.peerId, this.name, this.type);

  final int id;
  final String peerId;
  final String name;
  final String type;

  bool sameContent(_IncomingSession other) =>
      id == other.id &&
      peerId == other.peerId &&
      name == other.name &&
      type == other.type;

  static _IncomingSession? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final peerId = json['peer_id'];
    final name = json['name'];
    final type = json['connection_type'];
    if (id is! int || peerId is! String || name is! String || type is! String) {
      return null;
    }
    return _IncomingSession(id, peerId, name, type);
  }
}

class MdIncomingState extends ChangeNotifier {
  static final MdIncomingState instance = MdIncomingState._();
  MdIncomingState._();

  bool _started = false;
  bool _polling = false;
  Timer? _pollTimer;
  Timer? _tickTimer;
  int _count = 0;
  bool _expanded = false;
  DateTime? _controlledSince;
  final _elapsed = ValueNotifier(Duration.zero);
  String? _serverInstance;
  List<_IncomingSession>? _sessions;
  final Map<(String, int), DateTime> _sessionFirstSeen = {};
  ({Set<int> ids, DateTime deadline})? _disconnecting;
  ({String message, Set<int> ids})? _disconnectError;

  int get count => _count;
  bool get expanded => _expanded;

  static String _formatDuration(Duration elapsed) {
    final total = elapsed.isNegative ? 0 : elapsed.inSeconds;
    final h = (total ~/ 3600).toString().padLeft(2, '0');
    final m = ((total % 3600) ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  Duration _sessionElapsed(String instance, int id, Duration totalElapsed) {
    final firstSeen = _sessionFirstSeen[(instance, id)];
    final started = _controlledSince;
    if (firstSeen == null || started == null) return Duration.zero;
    final value = totalElapsed - firstSeen.difference(started);
    return value.isNegative ? Duration.zero : value;
  }

  void start() {
    if (_started) return;
    _started = true;
    _poll();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
  }

  void expand() {
    if (_count == 0 || _expanded) return;
    _expanded = true;
    notifyListeners();
  }

  void collapse() {
    if (!_expanded) return;
    _expanded = false;
    notifyListeners();
  }

  Future<void> _poll() async {
    if (_polling) return;
    _polling = true;
    try {
      await _updateStatus();
    } finally {
      _polling = false;
    }
  }

  static bool _sameSessions(
      List<_IncomingSession>? previous, List<_IncomingSession>? next) {
    if (previous == null || next == null) return previous == next;
    if (previous.length != next.length) return false;
    for (var i = 0; i < previous.length; i++) {
      if (!previous[i].sameContent(next[i])) return false;
    }
    return true;
  }

  Future<void> _updateStatus() async {
    int n = 0;
    String? instance;
    List<_IncomingSession>? sessions;
    try {
      final raw = await bind.mainGetConnectStatus();
      final status = jsonDecode(raw);
      if (status is Map && status['status_num'] != -1) {
        final v = status['video_conn_count'];
        if (v is int) n = v;
        final snapshot = status['mydesk_incoming'];
        if (snapshot is Map &&
            snapshot['instance'] is String &&
            snapshot['sessions'] is List) {
          final rows = (snapshot['sessions'] as List)
              .map(_IncomingSession.fromJson)
              .toList();
          if (rows.every((row) => row != null)) {
            instance = snapshot['instance'] as String;
            sessions = rows.cast<_IncomingSession>();
            n = sessions.length;
          }
        }
      }
    } catch (error) {
      debugPrint('Could not read incoming session status: $error');
    }
    final now = DateTime.now();
    final instanceChanged = _serverInstance != instance;
    final sessionsChanged = !_sameSessions(_sessions, sessions);
    final countChanged = _count != n;
    final newSession = _count == 0 && n > 0;
    final pending = _disconnecting;
    final error = _disconnectError;
    _serverInstance = instance;
    _sessions = sessions;
    _count = n;

    if (instance != null && sessions != null && sessions.isNotEmpty) {
      final activeKeys = <(String, int)>{};
      for (final session in sessions) {
        final key = (instance, session.id);
        activeKeys.add(key);
        _sessionFirstSeen.putIfAbsent(key, () => now);
      }
      _sessionFirstSeen.removeWhere((key, _) => !activeKeys.contains(key));
    } else {
      _sessionFirstSeen.clear();
    }

    bool targetsGone(Set<int> ids) =>
        sessions?.every((session) => !ids.contains(session.id)) ?? false;

    if (instanceChanged ||
        newSession ||
        n == 0 ||
        (error != null && targetsGone(error.ids))) {
      _disconnectError = null;
    }
    if (pending != null) {
      if (instanceChanged || targetsGone(pending.ids)) {
        _disconnecting = null;
      } else if (!now.isBefore(pending.deadline)) {
        _disconnecting = null;
        if (n > 0) {
          _disconnectError = (
            message: '未能确认远控已断开，请重试或使用连接管理窗口',
            ids: pending.ids,
          );
        }
      }
    }

    if (newSession) {
      _controlledSince = now;
      _elapsed.value = Duration.zero;
      _tickTimer?.cancel();
      _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        final started = _controlledSince;
        if (started == null) return;
        final diff = DateTime.now().difference(started);
        _elapsed.value = diff.isNegative ? Duration.zero : diff;
      });
    } else if (countChanged && n == 0) {
      _tickTimer?.cancel();
      _tickTimer = null;
      _controlledSince = null;
      _sessionFirstSeen.clear();
      _elapsed.value = Duration.zero;
      _expanded = false;
    }
    if (instanceChanged ||
        sessionsChanged ||
        countChanged ||
        pending != _disconnecting ||
        error != _disconnectError) {
      notifyListeners();
    }
  }

  Future<void> _disconnect([int? id]) async {
    final instance = _serverInstance;
    final sessions = _sessions;
    if (instance == null || sessions == null || _disconnecting != null) return;
    final ids = sessions
        .where((session) => id == null || session.id == id)
        .map((session) => session.id)
        .toSet();
    if (ids.isEmpty) return;
    final pending = (
      ids: ids,
      deadline: DateTime.now().add(const Duration(seconds: 6)),
    );
    _disconnecting = pending;
    _disconnectError = null;
    notifyListeners();
    try {
      await bind.mainSetCommon(
        key: 'mydesk-disconnect-incoming',
        value: jsonEncode([instance, id]),
      );
    } catch (error) {
      debugPrint('Could not send incoming disconnect request: $error');
      if (_disconnecting != pending) return;
      _disconnecting = null;
      _disconnectError = (
        message: '无法发送断开请求，请重试或使用连接管理窗口',
        ids: pending.ids,
      );
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _tickTimer?.cancel();
    _sessionFirstSeen.clear();
    _elapsed.dispose();
    super.dispose();
  }
}

Peer? _lookupAccountPeer(String peerId) {
  final id = peerId.replaceAll(' ', '');
  if (id.isEmpty) return null;
  try {
    final peer = MdDevices.instance.byId(id);
    if (peer != null) return peer;
    if (id == MdDevices.instance.selfId) return MdDevices.instance.selfPeer();
    return null;
  } catch (_) {
    return null;
  }
}

IconData _sessionPlatformIcon(Peer? peer) {
  if (peer == null) return Icons.devices_rounded;
  final s = peer.platform.toLowerCase();
  if (s.contains('win') ||
      s.contains('mac') ||
      s.contains('ios') ||
      s.contains('android') ||
      s.contains('linux')) {
    return mdPlatformIcon(peer);
  }
  return Icons.devices_rounded;
}

String _connectionTypeLabel(String type) {
  switch (type) {
    case 'remote':
      return '远程控制';
    case 'file':
      return '文件传输';
    case 'port_forward':
      return '端口映射';
    case 'terminal':
      return '终端';
    case 'view':
      return '观看模式';
    default:
      return type.isEmpty ? '远程控制' : type;
  }
}

class IncomingBanner extends StatefulWidget {
  const IncomingBanner({Key? key}) : super(key: key);

  @override
  State<IncomingBanner> createState() => _IncomingBannerState();
}

class _IncomingBannerState extends State<IncomingBanner> {
  bool _hover = false;

  @override
  void initState() {
    super.initState();
    MdIncomingState.instance.start();
  }

  @override
  Widget build(BuildContext context) {
    final incoming = MdIncomingState.instance;
    return AnimatedBuilder(
      animation: incoming,
      builder: (_, __) {
        if (incoming.count == 0) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              onTap: incoming.expand,
              child: Container(
                width: double.infinity,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [MdColors.bannerStart, MdColors.bannerEnd],
                  ),
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: _hover
                      ? [
                          BoxShadow(
                            color: MdColors.accent.withValues(alpha: 0.26),
                            blurRadius: 10,
                            offset: const Offset(0, 3),
                          )
                        ]
                      : null,
                ),
                child: Stack(
                  children: [
                    Positioned(
                      right: 4,
                      bottom: -6,
                      child: IgnorePointer(
                        child: _ControlWatermark(
                          size: const Size(76, 60),
                          color: Colors.white.withValues(alpha: 0.13),
                          strokeWidth: 4.5,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 18, 14, 18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '本机被控中',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              height: 1.25,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '当前有 ${incoming.count} 台设备正在控制此电脑',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.92),
                              fontSize: 11.5,
                              height: 1.3,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Positioned(
                      top: 7,
                      right: 7,
                      child: Tooltip(
                        message: '展开详情',
                        waitDuration: const Duration(milliseconds: 500),
                        child: Container(
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            color: _hover
                                ? Colors.white.withValues(alpha: 0.18)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Icon(
                            Icons.open_in_full_rounded,
                            size: 14,
                            color: Colors.white.withValues(alpha: 0.92),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Full-window view shown when the user expands the "being controlled" banner.
class BeingControlledView extends StatefulWidget {
  const BeingControlledView({Key? key}) : super(key: key);

  @override
  State<BeingControlledView> createState() => _BeingControlledViewState();
}

class _BeingControlledViewState extends State<BeingControlledView> {
  final Listenable _listenable =
      Listenable.merge([MdIncomingState.instance, MdDevices.instance]);
  bool _collapseHover = false;

  Widget _groupSection({
    required String title,
    required List<({_IncomingSession session, Peer? peer})> entries,
    required String instance,
    required MdIncomingState incoming,
    required bool disconnecting,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: MdColors.textPrimary,
          ),
        ),
        const SizedBox(height: 12),
        for (final entry in entries)
          _SessionCard(
            session: entry.session,
            peer: entry.peer,
            instance: instance,
            incoming: incoming,
            onDisconnect: disconnecting
                ? null
                : () => incoming._disconnect(entry.session.id),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final incoming = MdIncomingState.instance;
    return AnimatedBuilder(
      animation: _listenable,
      builder: (_, __) {
        final instance = incoming._serverInstance;
        final sessions = incoming._sessions;
        final disconnecting = incoming._disconnecting != null;
        final error = incoming._disconnectError?.message;

        final accountEntries = <({_IncomingSession session, Peer? peer})>[];
        final otherEntries = <({_IncomingSession session, Peer? peer})>[];
        if (sessions != null) {
          for (final session in sessions) {
            final peer = _lookupAccountPeer(session.peerId);
            if (peer != null) {
              accountEntries.add((session: session, peer: peer));
            } else {
              otherEntries.add((session: session, peer: null));
            }
          }
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const DragToMoveArea(child: SizedBox(height: 40)),
            Container(
              height: 140,
              clipBehavior: Clip.antiAlias,
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [MdColors.bannerStart, MdColors.bannerEnd],
                ),
              ),
              child: Stack(
                children: [
                  Positioned(
                    right: 48,
                    bottom: -10,
                    child: IgnorePointer(
                      child: _ControlWatermark(
                        size: const Size(154, 122),
                        color: Colors.white.withValues(alpha: 0.11),
                        strokeWidth: 8.5,
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 44),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.baseline,
                                  textBaseline: TextBaseline.alphabetic,
                                  children: [
                                    const Text(
                                      '本机被控中',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 26,
                                        fontWeight: FontWeight.w700,
                                        height: 1.2,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    ValueListenableBuilder<Duration>(
                                      valueListenable: incoming._elapsed,
                                      builder: (_, elapsed, __) => Text(
                                        MdIncomingState._formatDuration(
                                            elapsed),
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 26,
                                          fontWeight: FontWeight.w700,
                                          height: 1.2,
                                          fontFeatures: [
                                            FontFeature.tabularFigures()
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  '当前有 ${incoming.count} 台设备正在控制此电脑',
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.92),
                                    fontSize: 13.5,
                                    height: 1.3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (sessions != null && sessions.isNotEmpty) ...[
                            const SizedBox(width: 16),
                            _PillButton.white(
                              label: '断开所有远控',
                              onPressed: disconnecting
                                  ? null
                                  : () => incoming._disconnect(),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  Positioned(
                    top: 10,
                    right: 12,
                    child: Tooltip(
                      message: '收起',
                      waitDuration: const Duration(milliseconds: 400),
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        onEnter: (_) => setState(() => _collapseHover = true),
                        onExit: (_) => setState(() => _collapseHover = false),
                        child: GestureDetector(
                          onTap: incoming.collapse,
                          child: Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              color: _collapseHover
                                  ? Colors.white.withValues(alpha: 0.18)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Icon(
                              Icons.close_fullscreen_rounded,
                              size: 16,
                              color: Colors.white.withValues(alpha: 0.92),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(44, 24, 44, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 14),
                        child: Text(
                          error,
                          style: MdText.caption.copyWith(
                            color: const Color(0xFFB42318),
                          ),
                        ),
                      )
                    else if (disconnecting)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 14),
                        child: Text('正在断开远控…', style: MdText.caption),
                      ),
                    if (sessions != null && instance != null) ...[
                      if (accountEntries.isNotEmpty)
                        _groupSection(
                          title: '本账号设备',
                          entries: accountEntries,
                          instance: instance,
                          incoming: incoming,
                          disconnecting: disconnecting,
                        ),
                      if (accountEntries.isNotEmpty && otherEntries.isNotEmpty)
                        const SizedBox(height: 14),
                      if (otherEntries.isNotEmpty)
                        _groupSection(
                          title: '其他设备',
                          entries: otherEntries,
                          instance: instance,
                          incoming: incoming,
                          disconnecting: disconnecting,
                        ),
                    ] else ...[
                      const Text(
                        '当前远控连接',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: MdColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 20, vertical: 18),
                        decoration: mdCard(),
                        child: Row(
                          children: [
                            Container(
                              width: 42,
                              height: 42,
                              decoration: BoxDecoration(
                                color: MdColors.accent,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: const Icon(
                                Icons.devices_rounded,
                                size: 22,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${incoming.count} 台远程设备正在控制此电脑',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 14.5,
                                      fontWeight: FontWeight.w500,
                                      color: MdColors.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 5),
                                  Row(
                                    children: [
                                      const Text('远程控制', style: MdText.caption),
                                      Container(
                                        width: 1,
                                        height: 11,
                                        margin: const EdgeInsets.symmetric(
                                            horizontal: 8),
                                        color: MdColors.cardBorder,
                                      ),
                                      Flexible(
                                        child: ValueListenableBuilder<Duration>(
                                          valueListenable: incoming._elapsed,
                                          builder: (_, elapsed, __) => Text(
                                            '连接时长 ${MdIncomingState._formatDuration(elapsed)}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: MdText.caption.copyWith(
                                              fontFeatures: const [
                                                FontFeature.tabularFigures()
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 16),
                            const Text(
                              '请在连接管理窗口中管理连接',
                              style: TextStyle(
                                fontSize: 12,
                                color: MdColors.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SessionCard extends StatelessWidget {
  const _SessionCard({
    required this.session,
    required this.peer,
    required this.instance,
    required this.incoming,
    required this.onDisconnect,
  });

  final _IncomingSession session;
  final Peer? peer;
  final String instance;
  final MdIncomingState incoming;
  final VoidCallback? onDisconnect;

  @override
  Widget build(BuildContext context) {
    final trimmedName = session.name.trim();
    final title = trimmedName.isNotEmpty
        ? trimmedName
        : (peer != null ? mdDisplayName(peer!) : session.peerId);
    final typeLabel = _connectionTypeLabel(session.type);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
      decoration: mdCard(),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: MdColors.accent,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              _sessionPlatformIcon(peer),
              size: 22,
              color: Colors.white,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: MdColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 5),
                Row(
                  children: [
                    Text(typeLabel, style: MdText.caption),
                    Container(
                      width: 1,
                      height: 11,
                      margin: const EdgeInsets.symmetric(horizontal: 8),
                      color: MdColors.cardBorder,
                    ),
                    Flexible(
                      child: ValueListenableBuilder<Duration>(
                        valueListenable: incoming._elapsed,
                        builder: (_, totalElapsed, __) {
                          final duration = incoming._sessionElapsed(
                              instance, session.id, totalElapsed);
                          return Text(
                            '连接时长 ${MdIncomingState._formatDuration(duration)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: MdText.caption.copyWith(
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          _PillButton.grey(
            label: '断开远控',
            onPressed: onDisconnect,
          ),
        ],
      ),
    );
  }
}

class _PillButton extends StatefulWidget {
  const _PillButton({
    required this.label,
    required this.onPressed,
    required this.height,
    required this.backgroundColor,
    required this.hoverColor,
    required this.disabledBackgroundColor,
    required this.textColor,
    required this.disabledTextColor,
  });

  factory _PillButton.white({
    required String label,
    required VoidCallback? onPressed,
  }) =>
      _PillButton(
        label: label,
        onPressed: onPressed,
        height: 28,
        backgroundColor: Colors.white,
        hoverColor: const Color(0xFFF2F4F7),
        disabledBackgroundColor: Colors.white.withValues(alpha: 0.65),
        textColor: MdColors.textPrimary,
        disabledTextColor: MdColors.textTertiary,
      );

  factory _PillButton.grey({
    required String label,
    required VoidCallback? onPressed,
  }) =>
      _PillButton(
        label: label,
        onPressed: onPressed,
        height: 30,
        backgroundColor: MdColors.pillGrey,
        hoverColor: MdColors.sidebarSelected,
        disabledBackgroundColor: MdColors.sidebarBg,
        textColor: MdColors.textPrimary,
        disabledTextColor: MdColors.actionDisabled,
      );

  final String label;
  final VoidCallback? onPressed;
  final double height;
  final Color backgroundColor;
  final Color hoverColor;
  final Color disabledBackgroundColor;
  final Color textColor;
  final Color disabledTextColor;

  @override
  State<_PillButton> createState() => _PillButtonState();
}

class _PillButtonState extends State<_PillButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final bg = !enabled
        ? widget.disabledBackgroundColor
        : (_hover ? widget.hoverColor : widget.backgroundColor);
    final fg = enabled ? widget.textColor : widget.disabledTextColor;

    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onPressed,
          child: Container(
            height: widget.height,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              widget.label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: fg,
                height: 1.1,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ControlWatermark extends StatelessWidget {
  const _ControlWatermark({
    required this.size,
    required this.color,
    required this.strokeWidth,
  });

  final Size size;
  final Color color;
  final double strokeWidth;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: size,
      painter: _ControlWatermarkPainter(color: color, strokeWidth: strokeWidth),
    );
  }
}

class _ControlWatermarkPainter extends CustomPainter {
  const _ControlWatermarkPainter({
    required this.color,
    required this.strokeWidth,
  });

  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final screenRect = Rect.fromLTWH(
      size.width * 0.14,
      size.height * 0.14,
      size.width * 0.74,
      size.height * 0.60,
    );
    final screenRRect = RRect.fromRectAndRadius(
      screenRect,
      Radius.circular(size.height * 0.10),
    );
    canvas.drawRRect(screenRRect, paint);

    final baseY = size.height * 0.88;
    canvas.drawLine(
      Offset(size.width * 0.24, baseY),
      Offset(size.width * 0.78, baseY),
      paint,
    );

    canvas.save();
    canvas.clipRRect(screenRRect);
    final origin = Offset(screenRect.left + size.width * 0.04,
        screenRect.top + size.height * 0.04);
    for (final factor in const [0.22, 0.42]) {
      final r = size.height * factor;
      canvas.drawArc(
        Rect.fromCircle(center: origin, radius: r),
        0,
        math.pi / 2,
        false,
        paint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ControlWatermarkPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.strokeWidth != strokeWidth;
}
