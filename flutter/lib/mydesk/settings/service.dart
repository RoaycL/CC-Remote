import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';

Future<void> setMdAssistanceEnabled(bool enabled) async {
  if (bind.mainIsInstalled() &&
      isMacOS &&
      !await callMainCheckSuperUserPermission()) {
    return;
  }
  await mainSetBoolOption(kOptionStopService, !enabled);
}
