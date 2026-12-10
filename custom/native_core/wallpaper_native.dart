  bool get scopeCurrent {
    final apiScope = nativeApiScope;
    if (apiScope == null) return true;
    if (token != _token() || apiScope != MdNativeDeviceServices.apiScope) {
      return false;
    }
    // Login can open the local wallpaper before its profile cache is written.
    final raw = bind.mainGetLocalOption(key: 'user_info');
    if (raw.isEmpty) return true;
    try {
      final account = jsonDecode(raw);
      final name = account is Map ? account['name'] : null;
      return name == null || name == '' || name == username;
    } on FormatException {
      return false;
    }
  }

  Future<http.Response> _requestNative(
    String method,
    String id,
    String? etag,
  ) async {
    final scope = MdNativeDeviceServices.scope;
    if (!scopeCurrent) {
      throw const FormatException('MyDesk wallpaper unavailable');
    }
    if (desktopType != DesktopType.main) {
      final jpeg = await MdNativeDeviceServices.sessionWallpaper(id, scope);
      if (jpeg != null) {
        return http.Response.bytes(
          base64Decode(jpeg),
          200,
          headers: {HttpHeaders.contentTypeHeader: _jpeg},
        );
      }
    } else {
      final value = await MdNativeDeviceServices.request(
        'md-native-wallpaper',
        scope,
        {'op': method == 'DELETE' ? 'delete' : 'get', 'id': id, 'etag': etag},
        timeout: const Duration(seconds: 34),
      );
      if (value is Map && value['status'] is int && scopeCurrent) {
        final jpeg = value['jpeg'];
        return http.Response.bytes(
          jpeg is String ? base64Decode(jpeg) : const [],
          value['status'] as int,
          headers: jpeg == null ? const {} : {HttpHeaders.contentTypeHeader: _jpeg},
        );
      }
    }
    throw const FormatException('MyDesk wallpaper unavailable');
  }

