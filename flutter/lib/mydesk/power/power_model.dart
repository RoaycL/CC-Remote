import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../wake/wake_model.dart' show mdWakeApiAllowed;

/// Local opt-out for incoming account power commands. Only 'N' disables them.
const mdAllowRemotePowerKey = 'mydesk-allow-remote-power';

enum MdPowerAction { restart, shutdown }

enum MdPowerStatus {
  queued,
  sent,
  deviceOffline,
  notAllowed,
  unsupportedPlatform,
  notLoggedIn,
  rateLimited,
  busy,
  expired,
  unconfirmed,
  executionFailed,
  invalidRequest,
  network,
}

class MdPowerResult {
  const MdPowerResult(this.status, {this.commandId});

  final MdPowerStatus status;
  final String? commandId;

  bool get ok => status == MdPowerStatus.queued || status == MdPowerStatus.sent;
}

MdPowerStatus _status(Map<String, dynamic> data) =>
    switch (data['status'] ?? data['error']) {
      'queued' || 'delivered' => MdPowerStatus.queued,
      'sent' => MdPowerStatus.sent,
      'device_offline' => MdPowerStatus.deviceOffline,
      'not_allowed' => MdPowerStatus.notAllowed,
      'unsupported_platform' => MdPowerStatus.unsupportedPlatform,
      'unauthorized' => MdPowerStatus.notLoggedIn,
      'rate_limited' => MdPowerStatus.rateLimited,
      'busy' => MdPowerStatus.busy,
      'expired' => MdPowerStatus.expired,
      'unconfirmed' => MdPowerStatus.unconfirmed,
      'execution_failed' => MdPowerStatus.executionFailed,
      'invalid_request' => MdPowerStatus.invalidRequest,
      _ => MdPowerStatus.network,
    };

Future<MdPowerResult> mdRequestPower(
  String deviceId,
  MdPowerAction action,
) async {
  final client = IOClient(
    HttpClient()
      ..findProxy = (uri) => uri.scheme == 'http'
          ? 'DIRECT'
          : HttpClient.findProxyFromEnvironment(uri),
  );
  try {
    String token() => bind.mainGetLocalOption(key: 'access_token');
    Future<String> apiBase() async =>
        (await bind.mainGetApiServer()).trim().replaceFirst(RegExp(r'/+$'), '');

    final accessToken = token();
    if (accessToken.isEmpty) {
      return const MdPowerResult(MdPowerStatus.notLoggedIn);
    }
    final base = await apiBase();
    final server = Uri.tryParse(base);
    if (server == null || !mdWakeApiAllowed(server)) {
      return const MdPowerResult(MdPowerStatus.network);
    }
    final endpoint =
        '$base/api/mydesk/devices/${Uri.encodeComponent(deviceId)}/power';
    Future<bool> current() async =>
        await apiBase() == base && token() == accessToken;

    Future<Map<String, dynamic>> request(
      String method,
      String url, {
      String? body,
      Duration timeout = const Duration(seconds: 4),
    }) async {
      if (!await current()) return {'error': 'unauthorized'};
      final request = http.Request(method, Uri.parse(url))
        ..followRedirects = false;
      request.headers[HttpHeaders.authorizationHeader] = 'Bearer $accessToken';
      if (body != null) {
        request.headers[HttpHeaders.contentTypeHeader] = 'application/json';
        request.body = body;
      }
      final response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
      if (!await current()) return {'error': 'unauthorized'};
      return jsonDecode(utf8.decode(response.bodyBytes))
          as Map<String, dynamic>;
    }

    final response = await request(
      'POST',
      endpoint,
      body: jsonEncode({'action': action.name}),
    );
    final status = _status(response);
    final commandId = response['command_id'];
    if (status != MdPowerStatus.queued || commandId is! String) {
      return MdPowerResult(status);
    }
    final elapsed = Stopwatch()..start();
    const wait = Duration(seconds: 6);
    while (elapsed.elapsed < wait) {
      await Future<void>.delayed(const Duration(milliseconds: 750));
      final remaining = wait - elapsed.elapsed;
      if (remaining <= Duration.zero) break;
      try {
        final result = _status(
          await request(
            'GET',
            '$endpoint/${Uri.encodeComponent(commandId)}',
            timeout: remaining,
          ),
        );
        if (result != MdPowerStatus.queued && result != MdPowerStatus.network) {
          return MdPowerResult(result, commandId: commandId);
        }
      } catch (_) {
        // Sync already accepted the command.
      }
    }
    return MdPowerResult(MdPowerStatus.queued, commandId: commandId);
  } catch (_) {
    return const MdPowerResult(MdPowerStatus.network);
  } finally {
    client.close();
  }
}
