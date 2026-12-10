extension MdIncomingCoreInputs on MdIncomingState {
  String? get nativeServerInstance => _serverInstance;

  Map<String, Object?> nativeInputs({
    required bool expanded,
    required bool windows,
  }) => {
    'count': _count,
    'expanded': expanded,
    'windows': windows,
    'busy': _disconnecting != null,
    'notice':
        _disconnectError?.message ??
        (_disconnecting != null ? tr('正在断开远控…') : null),
    'sessions': _sessions
        ?.map(
          (session) => {
            'id': session.id,
            'peerId': session.peerId,
            'name': session.name,
            'kind': session.type,
          },
        )
        .toList(),
    'labels': {
      'title': tr('本机被控中'),
      'subtitle': tr('当前有 {0} 台设备正在控制此电脑'),
      'tooltip': tr('展开详情'),
      'collapse': tr('收起'),
      'disconnectAll': tr('断开所有远控'),
      'heading': tr('当前远控连接'),
      'remote': tr('远程控制'),
      'disconnect': tr('断开远控'),
      'countOnly': tr('{0} 台远程设备正在控制此电脑'),
      'trailing': tr('请在连接管理窗口中管理连接'),
      'duration': tr('连接时长 {0}'),
    },
  };

  Map<String, Object?> nativeClock(DateTime now) => {
    'elapsed': _elapsed.value.inSeconds,
    'rows': [
      for (final row in _sessions ?? const <_IncomingSession>[])
        (_since[row.id] == null
                ? _elapsed.value
                : now.difference(_since[row.id]!))
            .inSeconds,
    ],
  };
}
