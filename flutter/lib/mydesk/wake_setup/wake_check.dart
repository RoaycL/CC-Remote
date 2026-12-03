import 'package:flutter/foundation.dart';

enum MdWakeCheckId {
  wiredAdapter,
  nicMagicPacket,
  nicAllowWake,
  fastStartupOff,
  macAgentNoSleep,
  macWakeForNetwork,
  macLocalNetwork,
}

enum MdCheckStatus { ok, problem, unknown, notApplicable }

@immutable
class MdWakeCheck {
  const MdWakeCheck({
    required this.id,
    required this.status,
    required this.title,
    required this.detail,
    this.fixable = false,
  });

  final MdWakeCheckId id;
  final MdCheckStatus status;
  final String title;
  final String detail;
  final bool fixable;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MdWakeCheck &&
          id == other.id &&
          status == other.status &&
          title == other.title &&
          detail == other.detail &&
          fixable == other.fixable;

  @override
  int get hashCode => Object.hash(id, status, title, detail, fixable);

  @override
  String toString() =>
      'MdWakeCheck(id: $id, status: $status, fixable: $fixable, title: $title)';
}
