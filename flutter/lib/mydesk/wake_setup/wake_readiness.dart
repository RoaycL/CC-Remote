import 'package:flutter/foundation.dart';

import 'command_runner.dart';
import 'linux_probe.dart';
import 'macos_probe.dart';
import 'wake_check.dart';
import 'windows_probe.dart';

export 'wake_check.dart';

class MdWakeReadiness extends ChangeNotifier {
  MdWakeReadiness._({
    MdCommandRunner? runner,
    MdWakePlatform? platform,
  })  : _runner = runner ?? const MdProcessCommandRunner(),
        _platform = platform ?? detectMdWakePlatform() {
    _manualSteps = _manualStepsFor(_platform);
  }

  static final MdWakeReadiness instance = MdWakeReadiness._();

  @visibleForTesting
  factory MdWakeReadiness.forTesting({
    required MdCommandRunner runner,
    required MdWakePlatform platform,
  }) =>
      MdWakeReadiness._(runner: runner, platform: platform);

  final MdCommandRunner _runner;
  final MdWakePlatform _platform;

  List<MdWakeCheck> _targetChecks = const <MdWakeCheck>[];
  List<MdWakeCheck> _agentChecks = const <MdWakeCheck>[];
  List<String> _manualSteps = const <String>[];
  List<String> _linuxFixableInterfaces = const <String>[];

  bool _refreshing = false;
  bool _fixing = false;
  bool _hasRefreshed = false;
  bool _disposed = false;
  Future<void>? _activeRefresh;

  List<MdWakeCheck> get targetChecks => _targetChecks;
  List<MdWakeCheck> get agentChecks => _agentChecks;
  bool get checking => _refreshing || _fixing;
  List<String> get manualSteps => _manualSteps;

  bool get hasFixable =>
      _targetChecks.any((c) => c.fixable && c.status != MdCheckStatus.ok) ||
      _agentChecks.any((c) => c.fixable && c.status != MdCheckStatus.ok);

  static List<String> _manualStepsFor(MdWakePlatform platform) =>
      switch (platform) {
        MdWakePlatform.windows => windowsManualSteps,
        MdWakePlatform.macos => macOsManualSteps,
        MdWakePlatform.linux => linuxManualSteps,
        MdWakePlatform.other => const <String>[],
      };

  void _notifySafe() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> _probeIntoState() async {
    _manualSteps = _manualStepsFor(_platform);
    switch (_platform) {
      case MdWakePlatform.windows:
        _targetChecks = List<MdWakeCheck>.unmodifiable(
          await runWindowsProbe(_runner),
        );
        _agentChecks = const <MdWakeCheck>[];
        _linuxFixableInterfaces = const <String>[];
      case MdWakePlatform.macos:
        _targetChecks = const <MdWakeCheck>[];
        _agentChecks = List<MdWakeCheck>.unmodifiable(
          await runMacOsProbe(_runner),
        );
        _linuxFixableInterfaces = const <String>[];
      case MdWakePlatform.linux:
        final evaluation = await runLinuxProbe(_runner);
        _targetChecks = List<MdWakeCheck>.unmodifiable(evaluation.checks);
        _agentChecks = const <MdWakeCheck>[];
        _linuxFixableInterfaces = evaluation.fixableInterfaces;
      case MdWakePlatform.other:
        _targetChecks = const <MdWakeCheck>[];
        _agentChecks = const <MdWakeCheck>[];
        _linuxFixableInterfaces = const <String>[];
    }
    _hasRefreshed = true;
  }

  Future<void> refresh() {
    final active = _activeRefresh;
    if (active != null) return active;
    final future = _doRefresh();
    _activeRefresh = future;
    future.whenComplete(() {
      if (identical(_activeRefresh, future)) {
        _activeRefresh = null;
      }
    });
    return future;
  }

  Future<void> _doRefresh() async {
    _refreshing = true;
    _notifySafe();
    try {
      await _probeIntoState();
    } finally {
      _refreshing = false;
      _notifySafe();
    }
  }

  Future<bool> fixAll() async {
    if (_fixing) return false;
    _fixing = true;
    _notifySafe();
    try {
      final active = _activeRefresh;
      if (active != null) {
        await active;
      }
      if (!_hasRefreshed) {
        await _probeIntoState();
      }
      if (!hasFixable) {
        final hasAnyProblem =
            _targetChecks.any((c) => c.status == MdCheckStatus.problem) ||
                _agentChecks.any((c) => c.status == MdCheckStatus.problem);
        return !hasAnyProblem;
      }

      final bool fixed;
      switch (_platform) {
        case MdWakePlatform.windows:
          fixed = await runWindowsFixAll(_runner);
        case MdWakePlatform.macos:
          fixed = await runMacOsFixAll(_runner);
        case MdWakePlatform.linux:
          fixed = await runLinuxFixAll(_runner, _linuxFixableInterfaces);
        case MdWakePlatform.other:
          fixed = false;
      }

      await _probeIntoState();
      return fixed;
    } finally {
      _fixing = false;
      _notifySafe();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
