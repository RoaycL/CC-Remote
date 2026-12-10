import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/mydesk/updater/update_model.dart';
import 'package:flutter_test/flutter_test.dart';

const release = {
  'newer': true,
  'version': '1.5.3+12',
  'total': 6,
  'canInstall': true,
  'releasePageUrl':
      'https://github.com/RoaycL/CC-Remote/releases/tag/v1.5.3-b12',
};

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  final fixture = jsonDecode(
    File('../custom/native_core/update_fixtures.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  test('checks and active-session warnings match the native fixture', () async {
    for (final check in fixture['checks'] as List<dynamic>) {
      final commands = <String>[];
      final model = MdUpdateModel.test(
        () async => fixture['currentVersion'] as String,
        (command) async {
          commands.add(command);
          return jsonEncode(switch (command) {
            'check' => check['reply'],
            'sessions' => fixture['activeSessions'],
            'install-confirmed' => fixture['missing'],
            _ => throw StateError(command),
          });
        },
      );
      addTearDown(model.dispose);
      await model.check();
      expect(model.phase.name, check['phase']);
      expect(model.latestVersion, check['latestVersion']);
      if (model.phase == MdUpdatePhase.ready) {
        expect(model.hasActiveSessions, isTrue);
        await model.installAndRestart();
        expect(model.phase, MdUpdatePhase.ready);
        expect(commands, ['check', 'sessions', 'sessions']);
        await model.installAndRestart(confirmActiveSessions: true);
        expect(commands.last, 'install-confirmed');
        expect(model.phase, MdUpdatePhase.failed);
        expect(model.downloadedPath, isNull);
      }
    }
  });

  test('a cancelled download returns to the available update', () async {
    final response = Completer<String>();
    final model = MdUpdateModel.test(
      () async => fixture['currentVersion'] as String,
      (command) async {
        return switch (command) {
          'check' => jsonEncode(fixture['checks'][2]['reply']),
          'download:1' => await response.future,
          'cancel:1' => '{}',
          'sessions' => jsonEncode(fixture['activeSessions']),
          _ => throw StateError(command),
        };
      },
    );
    addTearDown(model.dispose);
    await model.check();
    final download = model.download();
    model.cancelDownload();
    response.complete(jsonEncode(fixture['cancelled']));
    await download;
    expect(model.phase, MdUpdatePhase.available);
    expect(model.downloadedPath, isNull);
  });

  test('visible check joins the silent check and surfaces failure', () async {
    final response = Completer<String>();
    var requests = 0;
    final model = MdUpdateModel.test(() async => '1.5.3+1', (_) {
      requests++;
      return response.future;
    });
    addTearDown(model.dispose);

    final silent = model.check(silent: true);
    final visible = model.check();
    response.complete('{"failed":true}');
    await Future.wait([silent, visible]);

    expect(requests, 1);
    expect(model.phase, MdUpdatePhase.failed);
  });

  test(
    'retry targets the failed operation and downloads share one request',
    () async {
      final requests = <String>[];
      final response = Completer<String>();
      var checks = 0;
      var installs = 0;
      final model = MdUpdateModel.test(() async => '1.5.3+1', (action) async {
        requests.add(action);
        switch (action) {
          case 'check':
            return ++checks == 2
                ? '{"failed":true}'
                : jsonEncode({...release, 'silent': true});
          case 'download:1':
            return response.future;
          case 'download:2':
            return '{"path":"/verified"}';
          case 'sessions':
            return '{"active":false}';
          case 'install':
            return ++installs == 1 ? '{"failed":true}' : '{}';
        }
        throw StateError(action);
      });
      addTearDown(model.dispose);

      await model.check();
      expect(model.silentInstall, isTrue);
      await model.check();
      expect(model.phase, MdUpdatePhase.failed);
      await model
          .download(); // Current widget uses this entry when a version is visible.
      expect(requests, ['check', 'check', 'check']);

      final first = model.download();
      final second = model.download();
      response.complete('{"failed":true}');
      await Future.wait([first, second]);
      expect(requests.where((request) => request.startsWith('download:')), [
        'download:1',
      ]);
      await model.retry();
      expect(model.downloadedPath, '/verified');
      await model.installAndRestart();
      expect(model.phase, MdUpdatePhase.failed);
      await model.download();
      expect(requests.where((request) => request.startsWith('download:')), [
        'download:1',
        'download:2',
      ]);
      expect(installs, 2);
    },
  );

  test(
    'manual-only release exposes its page without starting a download',
    () async {
      final requests = <String>[];
      final checked = Completer<void>();
      final model = MdUpdateModel.test(() async => '1.5.3+1', (action) async {
        requests.add(action);
        return jsonEncode({...release, 'canInstall': false});
      });
      addTearDown(model.dispose);
      model.addListener(() {
        if (model.phase == MdUpdatePhase.available && !checked.isCompleted) {
          checked.complete();
        }
      });
      model.startAutoCheck();
      await checked.future;
      await model.download();
      expect(model.manualOnly, isTrue);
      expect(model.silentInstall, isFalse);
      expect(model.releasePageUrl, release['releasePageUrl']);
      expect(requests, ['check']);
    },
  );
}
