  Set<int>? _nativeRequests;

  Future<Map<String, dynamic>> _requestNative(
    String scope,
    String path,
    Map<String, String>? query,
    Map<String, dynamic>? body,
    bool unregister,
    Duration timeout,
  ) async {
    final segments = Uri.parse(path).pathSegments;
    final input = switch (path) {
      _networkIndex => {'op': 'networkIndex'},
      _wakeAvailability => {'op': 'availability'},
      _agentPath => {
          'op': 'declare',
          'id': deviceId,
          'enabled': body?['enabled'],
          'unregister': unregister,
        },
      '$_agentPath/poll' => {'op': 'agentPoll', 'id': deviceId},
      _wakePath => {'op': 'submitWake', 'id': query?['target_id']},
      _ when segments.length == 5 && segments.last == 'network' => {
          'op': 'networkReport',
          'id': deviceId,
          'body': body,
        },
      _ when segments.length == 5 && segments.last == 'result' => {
          'op': 'agentResult',
          'job': segments[3],
          'body': body,
        },
      _ when segments.length == 4 && segments[2] == 'wake' => {
          'op': 'wakeJob',
          'job': segments[3],
        },
      _ => throw const FormatException('Unknown MyDesk wake operation'),
    };
    final reply = await MdNativeDeviceServices.request(
      'md-native-power-wake',
      scope,
      {...input, 'timeoutMs': timeout.inMilliseconds.clamp(1, 35000)},
      timeout: timeout + const Duration(seconds: 1),
      wakeRequests: _nativeRequests ??= <int>{},
    );
    if (scope != MdNativeDeviceServices.scope || (!unregister && !current)) {
      throw const _WakeHttpError(401);
    }
    if (reply is! Map || reply['status'] is! int) {
      throw const FormatException('MyDesk wake request failed');
    }
    final status = reply['status'] as int;
    final code = reply['code'] as String?;
    if (status == 429) {
      final retryAt = DateTime.now().add(
        Duration(seconds: reply['retryAfter'] as int? ?? 0),
      );
      final error = _WakeHttpError(status, code: code, retryAt: retryAt);
      if (code == 'too_many_polls') {
        _pollLimit = error;
      } else if (_rateLimit?.retryAt?.isAfter(retryAt) != true) {
        _rateLimit = error;
      }
      throw error;
    }
    if (status != 200) throw _WakeHttpError(status, code: code);
    return reply['body'] as Map<String, dynamic>;
  }

