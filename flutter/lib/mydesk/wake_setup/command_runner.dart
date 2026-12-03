import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';

enum MdWakePlatform { windows, macos, linux, other }

MdWakePlatform detectMdWakePlatform() {
  if (kIsWeb) return MdWakePlatform.other;
  if (Platform.isWindows) return MdWakePlatform.windows;
  if (Platform.isMacOS) return MdWakePlatform.macos;
  if (Platform.isLinux) return MdWakePlatform.linux;
  return MdWakePlatform.other;
}

@immutable
class MdCommandResult {
  const MdCommandResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.timedOut = false,
    this.error,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
  final bool timedOut;
  final String? error;

  bool get ok => !timedOut && error == null && exitCode == 0;
}

abstract class MdCommandRunner {
  Future<MdCommandResult> run(
    String executable,
    List<String> arguments, {
    Duration timeout = const Duration(seconds: 15),
  });
}

class MdProcessCommandRunner implements MdCommandRunner {
  const MdProcessCommandRunner({this.maxOutputBytes = 1024 * 1024});

  final int maxOutputBytes;

  @override
  Future<MdCommandResult> run(
    String executable,
    List<String> arguments, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    Process process;
    try {
      process = await Process.start(
        executable,
        arguments,
        runInShell: false,
      );
    } on ProcessException catch (e) {
      return MdCommandResult(
        exitCode: -1,
        stdout: '',
        stderr: '',
        error: e.message,
      );
    } catch (e) {
      return MdCommandResult(
        exitCode: -1,
        stdout: '',
        stderr: '',
        error: e.toString(),
      );
    }

    // Close stdin immediately so non-interactive child commands cannot hang on input.
    unawaited(process.stdin.close().catchError((Object _) {}));

    final stdoutBuffer = BytesBuilder(copy: false);
    final stderrBuffer = BytesBuilder(copy: false);
    var stdoutLength = 0;
    var stderrLength = 0;

    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();

    final stdoutSub = process.stdout.listen(
      (chunk) {
        if (stdoutLength < maxOutputBytes) {
          final remaining = maxOutputBytes - stdoutLength;
          if (chunk.length <= remaining) {
            stdoutBuffer.add(chunk);
            stdoutLength += chunk.length;
          } else {
            stdoutBuffer.add(chunk.sublist(0, remaining));
            stdoutLength += remaining;
          }
        }
      },
      onDone: () {
        if (!stdoutDone.isCompleted) stdoutDone.complete();
      },
      onError: (Object _) {
        if (!stdoutDone.isCompleted) stdoutDone.complete();
      },
      cancelOnError: true,
    );

    final stderrSub = process.stderr.listen(
      (chunk) {
        if (stderrLength < maxOutputBytes) {
          final remaining = maxOutputBytes - stderrLength;
          if (chunk.length <= remaining) {
            stderrBuffer.add(chunk);
            stderrLength += chunk.length;
          } else {
            stderrBuffer.add(chunk.sublist(0, remaining));
            stderrLength += remaining;
          }
        }
      },
      onDone: () {
        if (!stderrDone.isCompleted) stderrDone.complete();
      },
      onError: (Object _) {
        if (!stderrDone.isCompleted) stderrDone.complete();
      },
      cancelOnError: true,
    );

    try {
      final exitCode = await process.exitCode.timeout(timeout);
      // Allow pipes to flush briefly after process exit without hanging on inherited FDs.
      await Future.wait([stdoutDone.future, stderrDone.future])
          .timeout(const Duration(seconds: 2), onTimeout: () => const []);
      await stdoutSub.cancel();
      await stderrSub.cancel();
      return MdCommandResult(
        exitCode: exitCode,
        stdout: utf8.decode(stdoutBuffer.takeBytes(), allowMalformed: true),
        stderr: utf8.decode(stderrBuffer.takeBytes(), allowMalformed: true),
      );
    } on TimeoutException {
      process.kill();
      await stdoutSub.cancel();
      await stderrSub.cancel();
      return MdCommandResult(
        exitCode: -1,
        stdout: utf8.decode(stdoutBuffer.takeBytes(), allowMalformed: true),
        stderr: utf8.decode(stderrBuffer.takeBytes(), allowMalformed: true),
        timedOut: true,
        error: 'Command timed out after ${timeout.inSeconds}s',
      );
    } catch (e) {
      process.kill();
      await stdoutSub.cancel();
      await stderrSub.cancel();
      return MdCommandResult(
        exitCode: -1,
        stdout: utf8.decode(stdoutBuffer.takeBytes(), allowMalformed: true),
        stderr: utf8.decode(stderrBuffer.takeBytes(), allowMalformed: true),
        error: e.toString(),
      );
    }
  }
}
