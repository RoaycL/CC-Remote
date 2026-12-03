// "This computer is being controlled" banner (sidebar compact card + full-window
// expanded view).
//
// Main IPC syncs incoming remote sessions from the server. Older servers
// provide only video_conn_count.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:window_manager/window_manager.dart';

import '../theme.dart';
import '../i18n/i18n.dart';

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
  final _elapsed = ValueNotifier(Duration.zero);
  String? _serverInstance;
  List<_IncomingSession>? _sessions;
  ({Set<int> ids, DateTime deadline})? _disconnecting;
  ({String message, Set<int> ids})? _disconnectError;

  int get count => _count;
  bool get expanded => _expanded;

  static String _formatDuration(Duration elapsed) {
    final total = elapsed.inSeconds;
    final h = (total ~/ 3600).toString().padLeft(2, '0');
    final m = ((total % 3600) ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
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
    final instanceChanged = _serverInstance != instance;
    final sessionsChanged = !_sameSessions(_sessions, sessions);
    final countChanged = _count != n;
    final newSession = _count == 0 && n > 0;
    final pending = _disconnecting;
    final error = _disconnectError;
    _serverInstance = instance;
    _sessions = sessions;
    _count = n;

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
      } else if (!DateTime.now().isBefore(pending.deadline)) {
        _disconnecting = null;
        if (n > 0) {
          _disconnectError = (
            message: tr('未能确认远控已断开，请重试或使用连接管理窗口'),
            ids: pending.ids,
          );
        }
      }
    }

    if (newSession) {
      final since = DateTime.now();
      _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        _elapsed.value = DateTime.now().difference(since);
      });
    } else if (countChanged && n == 0) {
      _tickTimer?.cancel();
      _tickTimer = null;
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
        message: tr('无法发送断开请求，请重试或使用连接管理窗口'),
        ids: pending.ids,
      );
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _tickTimer?.cancel();
    _elapsed.dispose();
    super.dispose();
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
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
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
                  borderRadius: BorderRadius.circular(MdSizes.radius),
                  boxShadow: _hover
                      ? [
                          BoxShadow(
                            color: MdColors.accent.mdAlpha(0.28),
                            blurRadius: 10,
                            offset: const Offset(0, 3),
                          )
                        ]
                      : null,
                ),
                child: Stack(
                  children: [
                    Positioned(
                      right: -4,
                      bottom: -8,
                      child: Icon(
                        Icons.cast_connected_rounded,
                        size: 62,
                        color: Colors.white.mdAlpha(0.13),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 16, 14, 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('本机被控中'),
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            tr('当前有 {0} 台设备正在控制此电脑', [incoming.count]),
                            style: TextStyle(
                              color: Colors.white.mdAlpha(0.92),
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Positioned(
                      top: 8,
                      right: 8,
                      child: Tooltip(
                        message: tr('展开详情'),
                        waitDuration: const Duration(milliseconds: 500),
                        child: Container(
                          width: 24,
                          height: 24,
                          decoration: BoxDecoration(
                            color: _hover
                                ? Colors.white.mdAlpha(0.18)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Icon(
                            Icons.open_in_full_rounded,
                            size: 14,
                            color: Colors.white,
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
  bool _collapseHover = false;

  Widget _disconnectButton(String label, VoidCallback? onPressed) {
    const red = Color(0xFFB42318);
    return OutlinedButton(
      style: OutlinedButton.styleFrom(
        foregroundColor: red,
        side: BorderSide(color: onPressed == null ? MdColors.cardBorder : red),
      ),
      onPressed: onPressed,
      child: Text(label),
    );
  }

  @override
  Widget build(BuildContext context) {
    final incoming = MdIncomingState.instance;
    return AnimatedBuilder(
      animation: incoming,
      builder: (_, __) {
        final sessions = incoming._sessions;
        final disconnecting = incoming._disconnecting != null;
        final error = incoming._disconnectError?.message;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const DragToMoveArea(child: SizedBox(height: 36)),
            Container(
              height: 152,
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
                    right: 36,
                    bottom: -14,
                    child: Icon(
                      Icons.cast_connected_rounded,
                      size: 128,
                      color: Colors.white.mdAlpha(0.12),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 38),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.baseline,
                          textBaseline: TextBaseline.alphabetic,
                          children: [
                            Text(
                              tr('本机被控中'),
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 24,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(width: 12),
                            ValueListenableBuilder<Duration>(
                              valueListenable: incoming._elapsed,
                              builder: (_, elapsed, __) => Text(
                                MdIncomingState._formatDuration(elapsed),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 24,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          tr('当前有 {0} 台设备正在控制此电脑', [incoming.count]),
                          style: TextStyle(
                            color: Colors.white.mdAlpha(0.92),
                            fontSize: 13.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    top: 12,
                    right: 14,
                    child: Tooltip(
                      message: tr('收起'),
                      waitDuration: const Duration(milliseconds: 400),
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        onEnter: (_) => setState(() => _collapseHover = true),
                        onExit: (_) => setState(() => _collapseHover = false),
                        child: GestureDetector(
                          onTap: incoming.collapse,
                          child: Container(
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                              color: _collapseHover
                                  ? Colors.white.mdAlpha(0.18)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Icon(
                              Icons.close_fullscreen_rounded,
                              size: 17,
                              color: Colors.white,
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
                padding: const EdgeInsets.fromLTRB(38, 24, 38, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          tr('当前远控连接'),
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: MdColors.textPrimary,
                          ),
                        ),
                        if (sessions != null && sessions.isNotEmpty)
                          _disconnectButton(
                            tr('断开所有远控'),
                            disconnecting ? null : () => incoming._disconnect(),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(error, style: MdText.caption),
                      )
                    else if (disconnecting)
                      Padding(
                        padding: EdgeInsets.only(bottom: 12),
                        child: Text(tr('正在断开远控…'), style: MdText.caption),
                      ),
                    if (sessions != null)
                      for (final session in sessions)
                        Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          decoration: mdCard(),
                          child: ListTile(
                            leading: const Icon(Icons.cast_connected_rounded,
                                color: MdColors.accent),
                            title: Text(
                              session.name.trim().isEmpty
                                  ? session.peerId
                                  : session.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: MdText.title,
                            ),
                            subtitle: Text(
                              tr('{0}  ·  {1}', [
                                session.peerId,
                                session.type == 'remote'
                                    ? tr('远程控制')
                                    : session.type
                              ]),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: MdText.caption,
                            ),
                            trailing: _disconnectButton(
                              tr('断开远控'),
                              disconnecting
                                  ? null
                                  : () => incoming._disconnect(session.id),
                            ),
                          ),
                        )
                    else
                      Container(
                        height: 76,
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        decoration: mdCard(),
                        child: Row(
                          children: [
                            Container(
                              width: 40,
                              height: 40,
                              decoration: BoxDecoration(
                                color: MdColors.accent,
                                borderRadius: BorderRadius.circular(9),
                              ),
                              child: const Icon(
                                Icons.cast_connected_rounded,
                                size: 22,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    tr('{0} 台远程设备正在控制此电脑', [incoming.count]),
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w500,
                                      color: MdColors.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Row(
                                    children: [
                                      Text(tr('远程控制'), style: MdText.caption),
                                      Container(
                                        width: 1,
                                        height: 11,
                                        margin: const EdgeInsets.symmetric(
                                            horizontal: 8),
                                        color: MdColors.cardBorder,
                                      ),
                                      ValueListenableBuilder<Duration>(
                                        valueListenable: incoming._elapsed,
                                        builder: (_, elapsed, __) => Text(
                                          tr('连接时长 {0}', [
                                            MdIncomingState._formatDuration(
                                                elapsed)
                                          ]),
                                          style: MdText.caption.copyWith(
                                            fontFeatures: const [
                                              FontFeature.tabularFigures()
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 12),
                            Text(
                              tr('请在连接管理窗口中管理连接'),
                              style: TextStyle(
                                fontSize: 12,
                                color: MdColors.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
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
