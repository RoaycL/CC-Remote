import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/painting.dart';
import 'package:flutter_hbb/common.dart'
    show decode_http_response, getHttpHeaders, gFFI;
import 'package:flutter_hbb/common/hbbs/hbbs.dart' show UserPayload;
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import 'package:flutter_hbb/utils/http_service.dart' as http;
import 'package:image/image.dart' as im;

enum MdProfileErrorKind { network, invalid, tooLarge, unauthorized }

class MdProfileError implements Exception {
  const MdProfileError(this.kind);

  final MdProfileErrorKind kind;
}

const _avatarSize = 256;
const _maxAvatarBytes = 128 * 1024;

class MdProfile {
  MdProfile._();

  // The Rust HTTP bridge tracks pending requests by URL.
  static Future<void> _pending = Future<void>.value();

  static Future<void> setNickname(String nickname) =>
      _save('profile', () async => {'nickname': nickname});

  static Future<void> setAvatar(Uint8List imageBytes) =>
      _save('avatar', () async => {'avatar': await _avatarDataUrl(imageBytes)});

  static Future<void> removeAvatar() =>
      _save('avatar', () async => {'avatar': ''});

  static DateTime? _lastSync;

  /// Pulls the nickname and avatar from /api/currentUser so a change made on
  /// another device shows up here (UU syncs the profile across devices).
  /// Throttled; failures are silent and keep the cached profile.
  static Future<void> sync({bool force = false}) async {
    final now = DateTime.now();
    if (!force &&
        _lastSync != null &&
        now.difference(_lastSync!) < const Duration(seconds: 60)) {
      return;
    }
    _lastSync = now;
    try {
      final headers = getHttpHeaders();
      final user = gFFI.userModel;
      final username = user.userName.value;
      if (headers['Authorization'] == 'Bearer ' || username.isEmpty) return;
      final server = await bind.mainGetApiServer();
      if (server.isEmpty) return;
      final base = server.replaceFirst(RegExp(r'/+$'), '');
      final response = await http.post(
        Uri.parse('$base/api/currentUser'),
        headers: {...headers, 'Content-Type': 'application/json'},
        body: jsonEncode({
          'id': await bind.mainGetMyId(),
          'uuid': await bind.mainGetUuid(),
        }),
      );
      if (response.statusCode != 200) return;
      final result = jsonDecode(decode_http_response(response));
      if (result is! Map<String, dynamic> || result['error'] != null) return;
      final payload = UserPayload.fromJson(result);
      if (payload.name != username ||
          headers['Authorization'] != getHttpHeaders()['Authorization']) {
        return;
      }
      if (user.displayName.value == payload.displayName &&
          user.avatar.value == payload.avatar) {
        return;
      }
      user.displayName.value = payload.displayName;
      user.avatar.value = payload.avatar;
      await bind.mainSetLocalOption(
          key: 'user_info', value: jsonEncode(payload));
    } catch (_) {}
  }

  static Future<void> _save(
    String path,
    Future<Map<String, String>> Function() body,
  ) async {
    try {
      final headers = getHttpHeaders();
      final user = gFFI.userModel;
      final username = user.userName.value;
      if (headers['Authorization'] == 'Bearer ' || username.isEmpty) {
        throw const MdProfileError(MdProfileErrorKind.unauthorized);
      }
      final server = await bind.mainGetApiServer();
      if (server.isEmpty) {
        throw const MdProfileError(MdProfileErrorKind.network);
      }
      final base = server.replaceFirst(RegExp(r'/+$'), '');
      final endpoint = Uri.parse('$base/api/user/$path');

      Future<void> requireSameAccount() async {
        final currentServer = await bind.mainGetApiServer();
        if (server != currentServer ||
            headers['Authorization'] != getHttpHeaders()['Authorization'] ||
            username != user.userName.value) {
          throw const MdProfileError(MdProfileErrorKind.unauthorized);
        }
      }

      final update = _pending.then((_) async {
        final data = await body();
        await requireSameAccount();
        final response = await http.post(
          endpoint,
          headers: {...headers, 'Content-Type': 'application/json'},
          body: jsonEncode(data),
        );
        if (response.statusCode != 200) {
          throw MdProfileError(switch (response.statusCode) {
            400 || 422 => MdProfileErrorKind.invalid,
            401 || 403 => MdProfileErrorKind.unauthorized,
            413 => MdProfileErrorKind.tooLarge,
            _ => MdProfileErrorKind.network,
          });
        }
        final result = jsonDecode(decode_http_response(response));
        if (result is! Map<String, dynamic> ||
            result['name'] is! String ||
            result['display_name'] is! String ||
            result['avatar'] is! String) {
          throw const MdProfileError(MdProfileErrorKind.network);
        }
        final payload = UserPayload.fromJson(result);
        if (payload.name != username) {
          throw const MdProfileError(MdProfileErrorKind.unauthorized);
        }
        await requireSameAccount();
        user.displayName.value = payload.displayName;
        user.avatar.value = payload.avatar;
        await bind.mainSetLocalOption(
          key: 'user_info',
          value: jsonEncode(payload),
        );
      });
      _pending =
          update.then<void>((_) {}, onError: (Object _, StackTrace __) {});
      await update;
    } on MdProfileError {
      rethrow;
    } catch (_) {
      throw const MdProfileError(MdProfileErrorKind.network);
    }
  }
}

Future<String> _avatarDataUrl(Uint8List imageBytes) async {
  final Uint8List jpeg;
  try {
    jpeg = await compute(_encodeAvatar, imageBytes) ??
        _encodeJpeg(await _decodeWithPlatform(imageBytes));
  } catch (_) {
    throw const MdProfileError(MdProfileErrorKind.invalid);
  }
  if (jpeg.length > _maxAvatarBytes) {
    throw const MdProfileError(MdProfileErrorKind.tooLarge);
  }
  return 'data:image/jpeg;base64,${base64Encode(jpeg)}';
}

Uint8List? _encodeAvatar(Uint8List bytes) {
  final image = im.decodeImage(bytes, frame: 0);
  return image == null ? null : _encodeJpeg(im.bakeOrientation(image));
}

Future<im.Image> _decodeWithPlatform(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    final frame = (await codec.getNextFrame()).image;
    try {
      final rgba = (await frame.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      ))!;
      return im.Image.fromBytes(
        width: frame.width,
        height: frame.height,
        bytes: rgba.buffer,
        bytesOffset: rgba.offsetInBytes,
        numChannels: 4,
      );
    } finally {
      frame.dispose();
    }
  } finally {
    codec.dispose();
  }
}

Uint8List _encodeJpeg(im.Image image) {
  final side = math.min(image.width, image.height);
  final square = im.copyCrop(
    image,
    x: (image.width - side) ~/ 2,
    y: (image.height - side) ~/ 2,
    width: side,
    height: side,
  );
  final resized = im
      .copyResize(
        square,
        width: _avatarSize,
        height: _avatarSize,
        interpolation: im.Interpolation.linear,
      )
      .convert(format: im.Format.uint8);
  final rgb = im.Image(width: _avatarSize, height: _avatarSize);
  im.fill(rgb, color: im.ColorRgb8(255, 255, 255));
  im.compositeImage(rgb, resized);
  return im.encodeJpg(rgb, quality: 85);
}

final _avatarProviders = <String, MemoryImage>{};
final _avatarData = RegExp(
  r'^data:image/(jpeg|png|webp);base64,([A-Za-z0-9+/]+={0,2})$',
);

ImageProvider? mdAvatarImage(String avatar) {
  final cached = _avatarProviders[avatar];
  if (cached != null) return cached;
  if (avatar.isEmpty || avatar.length > 4 * ((_maxAvatarBytes + 2) ~/ 3) + 23) {
    return null;
  }
  final match = _avatarData.firstMatch(avatar);
  if (match == null || match.end != avatar.length) return null;
  try {
    final encoded = match[2]!;
    if (encoded.length % 4 != 0) return null;
    final bytes = base64Decode(encoded);
    if (bytes.length > _maxAvatarBytes) return null;
    final im.Decoder decoder = switch (match[1]) {
      'jpeg' => im.JpegDecoder(),
      'png' => im.PngDecoder(),
      _ => im.WebPDecoder(),
    };
    final image = decoder.startDecode(bytes);
    if (image == null || image.width <= 0 || image.height <= 0) return null;
    if (_avatarProviders.length == 8) {
      _avatarProviders.remove(_avatarProviders.keys.first);
    }
    return _avatarProviders[avatar] = MemoryImage(bytes);
  } catch (_) {
    return null;
  }
}

Future<Uint8List?> mdPickAvatarFile() async {
  try {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['png', 'jpg', 'jpeg', 'webp', 'heic'],
      withData: true,
    );
    if (result == null) return null;
    final bytes = result.files.single.bytes;
    if (bytes != null && bytes.isNotEmpty) return bytes;
  } catch (_) {
    throw const MdProfileError(MdProfileErrorKind.invalid);
  }
  throw const MdProfileError(MdProfileErrorKind.invalid);
}
