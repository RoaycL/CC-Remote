extension<T extends StatefulWidget> on MdHomeShell<T> {
  void _reportNativeIncoming(
    Map<String, Object?> report, {
    bool expanded = false,
  }) {
    if (!_nativePresentationEligible) return;
    final incoming = MdIncomingState.instance;
    if (expanded && isWindows) {
      report['banner'] = {
        'title': tr('本机被控中'),
        'subtitle': tr('当前有 {0} 台设备正在控制此电脑', [incoming.count]),
        'tooltip': tr('展开详情'),
      };
    }
    final revision = (_nativeCoreIncoming ??= _MdNativePresentation()).report(
      report,
      'nativeCoreIncoming',
      incoming.nativeInputs(expanded: expanded, windows: isWindows),
      instance: incoming.nativeServerInstance,
    );
    for (final field in ['banner', 'full']) {
      final card = report[field];
      if (card is Map<String, Object?>) {
        card['nativeCoreInputRevision'] = revision;
      }
    }
  }

  bool _nativeIncomingMatches(Object? revision, {required bool expanded}) {
    final incoming = MdIncomingState.instance;
    return _nativeCoreIncoming?.accepts(
          revision,
          incoming.nativeInputs(expanded: expanded, windows: isWindows),
          instance: incoming.nativeServerInstance,
        ) ==
        true;
  }

  Future<void> _onNativeIncomingAction(String? id, Object? event) async {
    if (event is! Map || !shellOn || !_nativePresentationEligible) return;
    final revision = event['revision'];
    final incoming = MdIncomingState.instance;
    final expanded = shellIncomingNative;
    if (!expanded && shellFullWindow) return;
    if (!_nativeIncomingMatches(revision, expanded: expanded)) return;
    if (id == 'banner') {
      if (expanded && isWindows) {
        incoming.collapse();
      } else if (!expanded) {
        incoming.expand();
      }
      return;
    }
    if (!expanded) return;
    await incoming.nativeEvent(id, event['value'], () async {
      return await mdRemoteBlocked() ||
          !mounted ||
          !shellOn ||
          !_nativePresentationEligible ||
          !shellIncomingNative ||
          !_nativeIncomingMatches(revision, expanded: true);
    });
  }

  void _sendNativeIncomingTimers() {
    final incoming = MdIncomingState.instance;
    if (!_nativePresentationEligible) {
      MdShell.incomingTimers(incoming.nativeTimers());
      return;
    }
    final revision = _nativeCoreIncoming?.revision;
    if (!_nativeIncomingMatches(revision, expanded: true)) return;
    final now = DateTime.now();
    MdShell.incomingTimers({
      ...incoming.nativeTimers(sampledAt: now),
      'nativeCoreIncoming': {
        'revision': revision,
        'payload': incoming.nativeClock(now),
      },
    });
  }
}
