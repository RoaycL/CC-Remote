// Thin typed wrapper over the Windows setup FFI (custom Rust backend, T103).
// The setup page only talks to this file.
import 'dart:convert';

import 'package:flutter_hbb/models/platform_model.dart';

enum MdSetupState { idle, elevating, running, done, failed, cancelled }

class MdSetupInfo {
  const MdSetupInfo({
    required this.version,
    required this.defaultPath,
    required this.installedVersion,
    required this.installedPath,
    required this.msiFound,
  });

  final String version;
  final String defaultPath;
  final String installedVersion;
  final String installedPath;
  final bool msiFound;

  bool get isInstalled => installedVersion.isNotEmpty;

  static MdSetupInfo read() {
    Map<String, dynamic> m = const {};
    try {
      m = jsonDecode(bind.mainMdSetupInfo()) as Map<String, dynamic>;
    } catch (_) {}
    String s(String k) => (m[k] ?? '').toString();
    return MdSetupInfo(
      version: s('version'),
      defaultPath: s('defaultPath'),
      installedVersion: s('installedVersion'),
      installedPath: s('installedPath'),
      msiFound: m['msiFound'] != false,
    );
  }
}

class MdSetupProgress {
  const MdSetupProgress(this.state, this.percent, this.error);
  final MdSetupState state;
  final double percent; // 0..1
  final String error;

  static MdSetupProgress read() {
    try {
      final m = jsonDecode(bind.mainMdSetupProgress()) as Map<String, dynamic>;
      final state = MdSetupState.values.firstWhere(
          (e) => e.name == m['state'],
          orElse: () => MdSetupState.idle);
      final p = ((m['percent'] ?? 0) as num).toDouble().clamp(0, 100) / 100;
      return MdSetupProgress(state, p, (m['error'] ?? '').toString());
    } catch (_) {
      return const MdSetupProgress(MdSetupState.idle, 0, '');
    }
  }
}

/// Starts the elevated MSI install. Returns an error code, or '' on success.
Future<String> mdSetupStart(String path,
        {required bool desktopShortcut, required bool startMenu}) =>
    bind.mainMdSetupStart(
        path: path, desktopShortcut: desktopShortcut, startMenu: startMenu);

Future<bool> mdSetupLaunch() => bind.mainMdSetupLaunch();
