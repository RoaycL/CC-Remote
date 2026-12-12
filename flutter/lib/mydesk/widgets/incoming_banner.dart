// "This computer is being controlled" banner (sidebar compact card + full-window
// expanded view).
//
// Main IPC syncs incoming remote sessions from the server. Older servers
// provide only video_conn_count.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../theme.dart';
import '../i18n/i18n.dart';
import 'drag_area.dart';
import 'remote_config_guard.dart';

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
  final Map<int, DateTime> _since = {};
  ({String message, Set<int> ids})? _disconnectError;

  int get count => _count;
  bool get expanded => _expanded;

  /// Whether this device is registered with the ID server right now
  /// (`status_num == 1`). The account device list lags behind after a
  /// restart, so 「本机」 uses this instead of the server's online flag.
  bool _selfOnline = false;
  bool get selfOnline => _selfOnline;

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
    var selfOnline = false;
    try {
      final raw = await bind.mainGetConnectStatus();
      final status = jsonDecode(raw);
      selfOnline = status is Map && status['status_num'] == 1;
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
    if (selfOnline != _selfOnline) {
      _selfOnline = selfOnline;
      notifyListeners();
    }
    final instanceChanged = _serverInstance != instance;
    final sessionsChanged = !_sameSessions(_sessions, sessions);
    final countChanged = _count != n;
    final newSession = _count == 0 && n > 0;
    final pending = _disconnecting;
    final error = _disconnectError;
    _serverInstance = instance;
    _sessions = sessions;
    final now = DateTime.now();
    final live = {
      for (final row in sessions ?? const <_IncomingSession>[]) row.id
    };
    _since.removeWhere((id, _) => !live.contains(id));
    for (final id in live) {
      _since.putIfAbsent(id, () => now);
    }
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

  Future<void> _disconnect([int? id, Set<int>? targets]) async {
    final instance = _serverInstance;
    final sessions = _sessions;
    if (instance == null || sessions == null || _disconnecting != null) return;
    final ids = sessions
        .where((session) =>
            targets?.contains(session.id) ?? (id == null || session.id == id))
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
      Future<void> send(int? target) => bind.mainSetCommon(
            key: 'mydesk-disconnect-incoming',
            value: jsonEncode([instance, target]),
          );
      if (targets == null) {
        await send(id);
      } else {
        await Future.wait(ids.map(send));
      }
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
///
/// Layout follows UU: an inset panel with a thin border, a blue hero that holds
/// the title, timer and the "disconnect all" pill, then grey session cards.
class BeingControlledView extends StatefulWidget {
  const BeingControlledView({Key? key}) : super(key: key);

  @override
  State<BeingControlledView> createState() => _BeingControlledViewState();
}

class _BeingControlledViewState extends State<BeingControlledView> {
  static const _inset = 5.0;
  static const _gutter = 40.0;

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
            const MdDragArea(child: SizedBox(height: 46)),
            Expanded(
              child: Container(
                margin: const EdgeInsets.fromLTRB(_inset, 0, _inset, _inset),
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: const BorderRadius.vertical(
                      bottom: Radius.circular(8), top: Radius.circular(2)),
                  border: Border.all(color: MdColors.cardBorder),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _hero(incoming, sessions, disconnecting),
                    Expanded(
                      child: SingleChildScrollView(
                        padding:
                            const EdgeInsets.fromLTRB(_gutter, 26, _gutter, 28),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              tr('当前远控连接'),
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: MdColors.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 12),
                            if (error != null || disconnecting)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 12),
                                child: Text(error ?? tr('正在断开远控…'),
                                    style: MdText.caption),
                              ),
                            if (sessions != null)
                              for (final session in sessions)
                                _SessionCard(
                                  icon: session.peerId.startsWith('web-')
                                      ? Icons.language_rounded
                                      : Icons.desktop_windows_rounded,
                                  title: session.name.trim().isEmpty
                                      ? session.peerId
                                      : session.name,
                                  kind: session.type == 'remote'
                                      ? tr('远程控制')
                                      : session.type,
                                  since: incoming._since[session.id],
                                  onDisconnect: disconnecting
                                      ? null
                                      : () => incoming._disconnect(session.id),
                                )
                            else
                              _SessionCard(
                                icon: Icons.desktop_windows_rounded,
                                title: tr('{0} 台远程设备正在控制此电脑', [incoming.count]),
                                kind: tr('远程控制'),
                                since: null,
                                trailingText: tr('请在连接管理窗口中管理连接'),
                              ),
                          ],
                        ),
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

  Widget _hero(MdIncomingState incoming, List<_IncomingSession>? sessions,
      bool disconnecting) {
    return Container(
      height: 140,
      clipBehavior: Clip.antiAlias,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [MdColors.bannerStart, MdColors.bannerEnd],
        ),
      ),
      child: Stack(
        children: [
          // Large faint mark, cropped by the hero's bottom edge.
          Positioned(
            right: 54,
            bottom: -26,
            child: Icon(
              Icons.cast_rounded,
              size: 150,
              color: Colors.white.mdAlpha(0.13),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: _gutter),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ValueListenableBuilder<Duration>(
                  valueListenable: incoming._elapsed,
                  builder: (_, elapsed, __) => Text(
                    '${tr('本机被控中')} ${MdIncomingState._formatDuration(elapsed)}',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 26,
                      height: 1.2,
                      fontWeight: FontWeight.w700,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('当前有 {0} 台设备正在控制此电脑', [incoming.count]),
                  style: TextStyle(
                    color: Colors.white.mdAlpha(0.95),
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            top: 10,
            right: 12,
            child: _HeroIconButton(
              icon: Icons.close_fullscreen_rounded,
              tooltip: tr('收起'),
              onTap: incoming.collapse,
            ),
          ),
          if (sessions != null && sessions.isNotEmpty)
            Positioned(
              right: _gutter,
              bottom: 38,
              child: mdRemoteConfigGuard(_Pill(
                label: tr('断开所有远控'),
                background: Colors.white,
                hover: const Color(0xFFF2F5FA),
                onTap: disconnecting ? null : () => incoming._disconnect(),
              )),
            ),
        ],
      ),
    );
  }
}

class _SessionCard extends StatelessWidget {
  const _SessionCard({
    required this.icon,
    required this.title,
    required this.kind,
    required this.since,
    this.onDisconnect,
    this.trailingText,
  });

  final IconData icon;
  final String title;
  final String kind;
  final DateTime? since;
  final VoidCallback? onDisconnect;
  final String? trailingText;

  @override
  Widget build(BuildContext context) {
    final incoming = MdIncomingState.instance;
    return Container(
      height: 82,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: const Color(0xFFF7F8FA),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFFEDEFF2)),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [MdColors.bannerEnd, MdColors.bannerStart],
              ),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, size: 22, color: Colors.white),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: MdColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 5),
                Row(
                  children: [
                    Text(kind, style: _meta),
                    Container(
                      width: 1,
                      height: 10,
                      margin: const EdgeInsets.symmetric(horizontal: 8),
                      color: const Color(0xFFD5D8DD),
                    ),
                    ValueListenableBuilder<Duration>(
                      valueListenable: incoming._elapsed,
                      builder: (_, elapsed, __) => Text(
                        tr('连接时长 {0}', [
                          MdIncomingState._formatDuration(since == null
                              ? elapsed
                              : DateTime.now().difference(since!))
                        ]),
                        style: _meta.copyWith(
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          if (trailingText != null)
            Text(trailingText!,
                style:
                    const TextStyle(fontSize: 12, color: MdColors.textTertiary))
          else
            mdRemoteConfigGuard(_Pill(
              label: tr('断开远控'),
              background: const Color(0xFFEBEDF0),
              hover: const Color(0xFFE1E4E8),
              onTap: onDisconnect,
            )),
        ],
      ),
    );
  }

  static const _meta = TextStyle(fontSize: 12, color: MdColors.textSecondary);
}

/// Small rounded button used in the hero and on session cards.
class _Pill extends StatefulWidget {
  const _Pill({
    required this.label,
    required this.background,
    required this.hover,
    required this.onTap,
  });

  final String label;
  final Color background;
  final Color hover;
  final VoidCallback? onTap;

  @override
  State<_Pill> createState() => _PillState();
}

class _PillState extends State<_Pill> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          // UU Windows controlled/disconnect_btn asset: 80×28.
          height: MdWin.on ? 28 : 26,
          constraints: BoxConstraints(minWidth: MdWin.on ? 80 : 0),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _hover && enabled ? widget.hover : widget.background,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: enabled ? MdColors.textPrimary : MdColors.textTertiary,
            ),
          ),
        ),
      ),
    );
  }
}

class _HeroIconButton extends StatefulWidget {
  const _HeroIconButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  State<_HeroIconButton> createState() => _HeroIconButtonState();
}

class _HeroIconButtonState extends State<_HeroIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: _hover ? Colors.white.mdAlpha(0.18) : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(widget.icon, size: 16, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ native
//
// macOS: the expanded view as a native full-window page (kind "incoming",
// MdIncomingPage in custom/macos/md_shell.swift). Same texts and actions as
// BeingControlledView above, which stays the fallback.

extension MdIncomingNative on MdIncomingState {
  Map<String, Object?>? nativeDeviceGridSessions() {
    final instance = _serverInstance;
    final sessions = _sessions;
    if (instance == null || sessions == null || sessions.isEmpty) return null;
    final notice = _disconnectError?.message;
    return {
      'instance': instance,
      'busy': _disconnecting != null,
      if (notice != null) 'notice': notice,
      'sessions': [
        for (final session in sessions)
          {
            'id': session.id,
            'name': session.name.trim().isEmpty ? session.peerId : session.name,
            if (_since[session.id] case final DateTime since)
              'connectedAt': since.millisecondsSinceEpoch,
          },
      ],
    };
  }

  Future<void> disconnectDeviceGridSessions(
      Object? event, Future<bool> Function() blocked) async {
    if (event case {'instance': final String instance, 'ids': final List ids}
        when instance == _serverInstance &&
            _disconnecting == null &&
            ids.isNotEmpty &&
            ids.every((id) => id is int)) {
      if (await blocked() || instance != _serverInstance) return;
      await _disconnect(null, ids.cast<int>().toSet());
    }
  }

  /// Ticks every second while sessions run (for the timers).
  Listenable get ticker => _elapsed;

  String get _nativeTitle =>
      '${tr('本机被控中')} ${MdIncomingState._formatDuration(_elapsed.value)}';

  String _nativeDuration(DateTime? since, DateTime now) => tr('连接时长 {0}', [
        MdIncomingState._formatDuration(
            since == null ? _elapsed.value : now.difference(since)),
      ]);

  Map<String, Object?> nativeTimers() {
    final sessions = _sessions;
    final now = DateTime.now();
    return {
      'title': _nativeTitle,
      'durations': {
        if (sessions != null)
          for (final s in sessions)
            '${s.id}': _nativeDuration(_since[s.id], now)
        else
          '-1': _nativeDuration(null, now),
      },
    };
  }

  Map<String, Object?> nativePage() {
    final sessions = _sessions;
    final disconnecting = _disconnecting != null;
    final error = _disconnectError?.message;
    final now = DateTime.now();
    return {
      'kind': 'incoming',
      'title': _nativeTitle,
      'subtitle': tr('当前有 {0} 台设备正在控制此电脑', [count]),
      'collapse': tr('收起'),
      if (sessions != null && sessions.isNotEmpty)
        'disconnectAll': tr('断开所有远控'),
      'busy': disconnecting,
      'heading': tr('当前远控连接'),
      if (error != null || disconnecting)
        'notice': error ?? tr('正在断开远控…'),
      'sessions': [
        if (sessions != null)
          for (final s in sessions)
            {
              'id': s.id,
              'symbol': s.peerId.startsWith('web-') ? 'globe' : 'desktopcomputer',
              'title': s.name.trim().isEmpty ? s.peerId : s.name,
              'kind': s.type == 'remote' ? tr('远程控制') : s.type,
              'duration': _nativeDuration(_since[s.id], now),
              'disconnect': tr('断开远控'),
            }
        else
          {
            'id': -1,
            'symbol': 'desktopcomputer',
            'title': tr('{0} 台远程设备正在控制此电脑', [count]),
            'kind': tr('远程控制'),
            'duration': _nativeDuration(null, now),
            'trailing': tr('请在连接管理窗口中管理连接'),
          },
      ],
    };
  }

  /// [blocked] is the remote-configuration guard (a controller may not
  /// disconnect sessions).
  Future<void> nativeEvent(
      String? id, Object? value, Future<bool> Function() blocked) async {
    switch (id) {
      case 'collapse':
        collapse();
      // The guard awaits: drop the click if the service changed meanwhile.
      case 'disconnectAll':
        final instance = _serverInstance;
        if (_disconnecting != null || await blocked()) return;
        if (instance != _serverInstance) return;
        await _disconnect();
      case 'disconnect':
        final instance = _serverInstance;
        if (value is! int || _disconnecting != null || await blocked()) return;
        if (instance != _serverInstance) return;
        await _disconnect(value);
    }
  }
}
