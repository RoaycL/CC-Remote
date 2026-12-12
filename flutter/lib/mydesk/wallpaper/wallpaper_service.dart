import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_hbb/common.dart' show isDesktop, isTest, isWeb;
import 'package:flutter_hbb/models/platform_model.dart' show bind, platformFFI;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

import '../devices.dart' show MdDevices;
import '../devices/device_actions.dart' show mdPeerOnline;
import '../sync/account_events.dart';

const _shareOption = 'mydesk-share-wallpaper';
const _captureInterval = Duration(minutes: 1);
const _refreshInterval = Duration(minutes: 5);
const _requestTimeout = Duration(seconds: 15);
const _maxBytes = 200 * 1024;
const _jpeg = 'image/jpeg';

String _hash(List<int> bytes) => sha256.convert(bytes).toString();
String _scope(List<String> fields) => _hash(utf8.encode(jsonEncode(fields)));
String _token() => bind.mainGetLocalOption(key: 'access_token');
bool get _desktop => isDesktop && !isWeb && !isTest;

Uri? _wallpaperServer(String apiServer) {
  final uri = Uri.tryParse(apiServer.trim());
  if (uri == null ||
      uri.host.isEmpty ||
      uri.host == 'admin.rustdesk.com' ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment) {
    return null;
  }
  final loopback = uri.host == 'localhost' ||
      InternetAddress.tryParse(uri.host)?.isLoopback == true;
  return uri.scheme == 'https' || (uri.scheme == 'http' && loopback)
      ? uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''))
      : null;
}

bool _isJpeg(Uint8List bytes) =>
    bytes.length >= 5 &&
    bytes[0] == 0xff &&
    bytes[1] == 0xd8 &&
    bytes[2] == 0xff &&
    bytes[bytes.length - 2] == 0xff &&
    bytes.last == 0xd9;

class _RemoteWallpaper {
  MemoryImage? image;
  String? etag;
  DateTime? refreshAt;
  bool loading = false;
  bool pendingChange = false;
  bool checkedDisk = false;
}

class _WallpaperSession {
  _WallpaperSession(this.server, this.token, this.username, this.deviceId);

  final Uri? server;
  final String token;
  final String username;
  final String deviceId;
  final remote = <String, _RemoteWallpaper>{};
  final _clients = <http.Client>{};
  String? revision;
  bool capturing = false;
  bool pendingCapture = false;
  DateTime? changedAt;
  Future<Directory?>? _cacheDirectory;
  MemoryImage? local;
  String? localHash;

  Future<Directory?> cacheDirectory() => _cacheDirectory ??= _openCache();

  Future<Directory?> _openCache() async {
    try {
      final cache = await getApplicationCacheDirectory();
      final scope = _scope(['$server', username, token]);
      return await Directory('${cache.path}/wallpapers/$scope')
          .create(recursive: true);
    } catch (_) {
      return null;
    }
  }

  Future<http.Response> request(
    String method,
    String id, {
    String? etag,
  }) async {
    final uri = server!;
    final endpoint = uri.replace(
      pathSegments: [
        ...uri.pathSegments,
        'api',
        'mydesk',
        'devices',
        id,
        'wallpaper',
      ],
    );
    final request = http.Request(method, endpoint)..followRedirects = false;
    request.headers.addAll({
      HttpHeaders.authorizationHeader: 'Bearer $token',
      if (etag != null) HttpHeaders.ifNoneMatchHeader: etag,
    });

    final client = IOClient(HttpClient());
    _clients.add(client);
    try {
      return await (() async {
        final response = await client.send(request);
        final body = BytesBuilder(copy: false);
        await for (final chunk in response.stream) {
          if (body.length + chunk.length > _maxBytes) {
            throw const FormatException('Wallpaper response too large');
          }
          body.add(chunk);
        }
        return http.Response.bytes(
          body.takeBytes(),
          response.statusCode,
          headers: response.headers,
        );
      })()
          .timeout(_requestTimeout);
    } finally {
      _clients.remove(client);
      client.close();
    }
  }

  void close() {
    for (final client in _clients) {
      client.close();
    }
    _clients.clear();
  }
}

class MdWallpapers extends ChangeNotifier {
  static final instance = MdWallpapers._();
  MdWallpapers._();

  _WallpaperSession? _session;
  Timer? _captureTimer;
  Timer? _refreshTimer;
  int _generation = 0;
  Future<void> _preferenceWrite = Future<void>.value();

  bool get shareEnabled =>
      !_desktop || bind.mainGetLocalOption(key: _shareOption) != 'N';

  Future<void> setShareEnabled(bool enabled) async {
    if (!_desktop) return;
    final write = _preferenceWrite.then((_) async {
      if (enabled == shareEnabled) return;
      await bind.mainSetLocalOption(
        key: _shareOption,
        // Keep a re-enable visible even if both changes happen between uploads.
        value: enabled ? 'Y:${DateTime.now().microsecondsSinceEpoch}' : 'N',
      );
      notifyListeners();
      final session = _session;
      if (!enabled &&
          !shareEnabled &&
          session != null &&
          session.server != null &&
          _isCurrent(session)) {
        try {
          final response = await session.request('DELETE', session.deviceId);
          if (response.statusCode != 204) {
            debugPrint('Unable to delete the local device wallpaper');
          }
        } catch (_) {
          debugPrint('Unable to delete the local device wallpaper');
        }
      }
    });
    _preferenceWrite = write.catchError((Object _) {});
    await write;
  }

  /// A device's shared wallpaper for a window that does not run this service
  /// (a session window): the main window's disk cache, else one GET.
  static Future<Uint8List?> fetchFor(String peerId) async {
    if (!_desktop || peerId.isEmpty) return null;
    final token = _token();
    if (token.isEmpty) return null;
    var username = '';
    try {
      final info = jsonDecode(bind.mainGetLocalOption(key: 'user_info'));
      if (info is Map && info['name'] is String) username = info['name'];
    } catch (_) {}
    if (username.isEmpty) return null;
    final server = _wallpaperServer(await bind.mainGetApiServer());
    final session = _WallpaperSession(server, token, username, '');
    try {
      final directory = await session.cacheDirectory();
      if (directory != null) {
        try {
          final bytes = await File(
                  '${directory.path}/${_hash(utf8.encode(peerId))}.jpg')
              .readAsBytes();
          if (bytes.length <= _maxBytes && _isJpeg(bytes)) return bytes;
        } on FileSystemException {
          // Not cached yet: ask the server.
        }
      }
      if (server == null) return null;
      final response = await session.request('GET', peerId);
      if (response.statusCode == 200 &&
          response.headers[HttpHeaders.contentTypeHeader] == _jpeg &&
          _isJpeg(response.bodyBytes)) {
        return response.bodyBytes;
      }
    } catch (_) {
      debugPrint('Unable to load a remote device wallpaper');
    } finally {
      session.close();
    }
    return null;
  }

  /// Returns the current image and queues a lazy fetch for a remote device.
  ImageProvider? imageFor(String peerId) {
    final session = _session;
    if (session == null || !_isCurrent(session) || peerId.isEmpty) return null;
    if (peerId == session.deviceId) return session.local;
    if (session.server == null) return null;
    final remote = session.remote.putIfAbsent(peerId, _RemoteWallpaper.new);
    _scheduleRemote(session, peerId, remote);
    return remote.image;
  }

  Future<void> start(String token, String username, {String? apiServer}) async {
    if (!_desktop || token.isEmpty || token != _token() || username.isEmpty) {
      return;
    }
    final generation = ++_generation;
    try {
      final server = _wallpaperServer(
        apiServer ?? await bind.mainGetApiServer(),
      );
      final id = await bind.mainGetMyId();
      if (generation != _generation || token != _token() || id.isEmpty) return;
      final old = _session;
      if (old != null &&
          old.server == server &&
          old.token == token &&
          old.username == username &&
          old.deviceId == id) {
        return;
      }
      _clearSession();
      final session = _WallpaperSession(server, token, username, id);
      _session = session;
      platformFFI.registerEventHandler('md-wallpaper-changed', 'wallpaper',
          (_) async {
        await _captureLocal(session);
      });
      _captureTimer = Timer.periodic(
        _captureInterval,
        (_) => unawaited(_captureLocal(session)),
      );
      if (server != null) {
        // The account change feed pushes wallpaper changes; while it is up
        // this is only a 5-minute fallback.
        var ticks = 0;
        _refreshTimer = Timer.periodic(const Duration(minutes: 1), (_) {
          if (MdAccountEvents.instance.healthy && ++ticks % 5 != 0) return;
          refreshRemote();
        });
      }
      notifyListeners();
      unawaited(_captureLocal(session));
    } catch (_) {
      debugPrint('Unable to initialize the wallpaper service');
    }
  }

  /// Revalidate the cached wallpapers of online devices (ETag: unchanged
  /// ones cost a 304).
  void refreshRemote({bool changed = false}) {
    final session = _session;
    if (session == null || session.server == null || !_isCurrent(session)) {
      return;
    }
    if (changed) session.changedAt = DateTime.now();
    for (final entry in session.remote.entries) {
      // An offline device cannot have changed its wallpaper; keep the
      // cached one until it is back online.
      final peer = MdDevices.instance.byId(entry.key);
      if (!changed && peer != null && !mdPeerOnline(peer)) continue;
      if (changed) entry.value.pendingChange = true;
      _scheduleRemote(session, entry.key, entry.value);
    }
  }

  void stop() {
    _generation++;
    final hadSession = _session != null;
    _clearSession();
    if (hadSession) notifyListeners();
  }

  void _clearSession() {
    if (_session != null) {
      platformFFI.unregisterEventHandler('md-wallpaper-changed', 'wallpaper');
    }
    _captureTimer?.cancel();
    _refreshTimer?.cancel();
    _session?.close();
    _session = null;
  }

  bool _isCurrent(_WallpaperSession session) =>
      identical(_session, session) && _token() == session.token;

  Future<void> _captureLocal(_WallpaperSession session) async {
    if (!_isCurrent(session)) return;
    if (session.capturing) {
      session.pendingCapture = true;
      return;
    }
    session.capturing = true;
    try {
      final revision = await bind.mainGetCommon(key: 'md-wallpaper:revision');
      if (!_isCurrent(session) ||
          (revision.isNotEmpty && revision == session.revision)) {
        return;
      }
      final raw = await bind.mainGetCommon(key: 'md-wallpaper:local');
      if (!_isCurrent(session) || raw.isEmpty) return;
      final bytes = base64Decode(raw);
      final hash = _hash(bytes);
      session.revision = revision;
      if (hash != session.localHash) {
        session.localHash = hash;
        session.local = MemoryImage(bytes);
        notifyListeners();
      }
    } catch (_) {
      debugPrint('Unable to refresh the local device wallpaper');
    } finally {
      session.capturing = false;
      if (session.pendingCapture) {
        session.pendingCapture = false;
        unawaited(_captureLocal(session));
      }
    }
  }

  void _scheduleRemote(
    _WallpaperSession session,
    String id,
    _RemoteWallpaper remote,
  ) {
    final now = DateTime.now();
    if (remote.loading) return;
    if (!remote.pendingChange && remote.refreshAt?.isAfter(now) == true) return;
    if (remote.pendingChange) {
      remote.pendingChange = false;
      remote.checkedDisk = true;
    }
    remote.loading = true;
    unawaited(
      _fetchRemote(session, id, remote).whenComplete(() {
        remote.loading = false;
        if (remote.pendingChange && _isCurrent(session)) {
          _scheduleRemote(session, id, remote);
        }
      }),
    );
  }

  Future<void> _fetchRemote(
    _WallpaperSession session,
    String id,
    _RemoteWallpaper remote,
  ) async {
    final directory = await session.cacheDirectory();
    if (!_isCurrent(session)) return;
    final file = directory == null
        ? null
        : File('${directory.path}/${_hash(utf8.encode(id))}.jpg');

    if (!remote.checkedDisk && file != null) {
      remote.checkedDisk = true;
      try {
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file && stat.size <= _maxBytes) {
          final bytes = await file.readAsBytes();
          if (!_isCurrent(session)) return;
          if (bytes.length <= _maxBytes && _isJpeg(bytes)) {
            remote.etag = '"${_hash(bytes)}"';
            remote.image = MemoryImage(bytes);
            final now = DateTime.now();
            if (!stat.modified.isAfter(now) &&
                !(session.changedAt?.isAfter(stat.modified) ?? false)) {
              remote.refreshAt = stat.modified.add(_refreshInterval);
            }
            notifyListeners();
            if (remote.refreshAt?.isAfter(now) == true) return;
          }
        }
      } on FileSystemException {
        // A missing or unreadable cache entry is filled by the next GET.
      }
    }

    if (!_isCurrent(session)) return;
    remote.refreshAt = DateTime.now().add(_refreshInterval);
    try {
      final response = await session.request('GET', id, etag: remote.etag);
      if (!_isCurrent(session)) return;
      if (response.statusCode == 304) {
        await file?.setLastModified(DateTime.now());
      } else if (response.statusCode == 404) {
        if (remote.image != null) {
          remote.image = null;
          remote.etag = null;
          notifyListeners();
        }
        if (await file?.exists() == true && _isCurrent(session)) {
          await file!.delete();
        }
      } else if (response.statusCode == 200 &&
          response.headers[HttpHeaders.contentTypeHeader] == _jpeg &&
          _isJpeg(response.bodyBytes)) {
        final bytes = response.bodyBytes;
        // Sync computes strong ETags from the exact stored JPEG bytes.
        final etag = '"${_hash(bytes)}"';
        if (remote.etag != etag) {
          remote.etag = etag;
          remote.image = MemoryImage(bytes);
          notifyListeners();
        }
        if (file != null && _isCurrent(session)) {
          await _saveRemote(session, file, bytes);
        }
      }
    } catch (_) {
      debugPrint('Unable to refresh a remote device wallpaper');
    }
  }

  Future<void> _saveRemote(
    _WallpaperSession session,
    File file,
    Uint8List bytes,
  ) async {
    final temporary = File('${file.path}.$pid.$_generation.tmp');
    try {
      await temporary.writeAsBytes(bytes, flush: true);
      if (_isCurrent(session)) await temporary.rename(file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }
}
