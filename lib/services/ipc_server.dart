import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'app_profile.dart';

/// Token-protected localhost-only IPC server for PakDM internal multi-window
/// popups and the Native Messaging bridge (`pak-nmhost`).
///
/// Security guarantees:
///  - Binds strictly to `127.0.0.1` (loopback only).
///  - Rejects any request carrying a browser `Origin` header (`403 Forbidden`)
///    to prevent DNS rebinding and unauthorized third-party browser extensions.
///  - Requires constant-time verified `X-Pak-Token` on ALL endpoints.
///  - Enforces 64 KiB body cap, Protocol v3 versioning, and `requestId`
///    idempotency/deduplication on `/v3/rpc`.
class LocalIpcServer {
  static int get port => AppProfile.ipcPort;
  static const int protocolVersion = 3;
  static const int maxBodyBytes = 64 * 1024;
  static const int _maxDedupIds = 256;

  HttpServer? _server;
  String _token = '';
  int _boundPort = 0;
  final LinkedHashMap<String, String> _recentRequestTasks =
      LinkedHashMap<String, String>();
  final Map<String, Future<Map<String, dynamic>>> _inFlight = {};

  final FutureOr<Map<String, dynamic>?> Function(Map<String, dynamic> payload)
      onCapture;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> rpc)? onRpc;
  final Map<String, dynamic> Function()? getConfig;
  final void Function()? onExtensionPing;
  final Map<String, dynamic>? Function(int)? getProgress;
  final List<Map<String, dynamic>> Function()? getTasks;
  final void Function(Map<String, dynamic> action)? onWindowAction;
  final Future<bool> Function(Map<String, dynamic>)? onPlaylistAction;

  LocalIpcServer({
    required this.onCapture,
    this.onRpc,
    this.getConfig,
    this.onExtensionPing,
    this.getTasks,
    this.getProgress,
    this.onWindowAction,
    this.onPlaylistAction,
  });

  int get boundPort => _boundPort;
  String get token => _token;

  Future<void> start({int? listenPort, String? overrideToken}) async {
    // Allow explicit test bindings (listenPort / overrideToken) on Linux CI runners.
    if (!Platform.isWindows && listenPort == null && overrideToken == null) {
      return;
    }
    _token = overrideToken ?? await _ensureToken();
    try {
      _server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        listenPort ?? port,
      );
      _boundPort = _server!.port;
      _server!.listen(_handleRequest);
    } catch (_) {
      // Port may already be bound by another instance or test runner.
    }
  }

  static Future<File> tokenFile() async {
    final dir = await AppProfile.configDirectory();
    return File('${dir.path}${Platform.pathSeparator}ipc_token');
  }

  static Future<String> readToken() async {
    final file = await tokenFile();
    if (await file.exists()) {
      return (await file.readAsString()).trim();
    }
    return '';
  }

  Future<String> _ensureToken() async {
    final file = await tokenFile();
    await file.parent.create(recursive: true);
    if (await file.exists()) {
      final existing = (await file.readAsString()).trim();
      if (existing.length >= 32) return existing;
    }
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await file.writeAsString(hex, flush: true);
    return hex;
  }

  Future<String?> _readBoundedBody(HttpRequest req) async {
    final chunks = <int>[];
    var total = 0;
    var exceeded = false;
    await for (final chunk in req) {
      total += chunk.length;
      if (total > maxBodyBytes) {
        exceeded = true;
        if (total > maxBodyBytes * 4) break;
        continue;
      }
      chunks.addAll(chunk);
    }
    if (exceeded) return null;
    return utf8.decode(chunks);
  }

  void _recordRequestId(String requestId, String taskId) {
    if (requestId.isEmpty) return;
    _recentRequestTasks.remove(requestId);
    _recentRequestTasks[requestId] = taskId;
    while (_recentRequestTasks.length > _maxDedupIds) {
      _recentRequestTasks.remove(_recentRequestTasks.keys.first);
    }
  }

  Future<void> _sendJson(
    HttpResponse res,
    int statusCode,
    Map<String, dynamic> body,
  ) async {
    final encoded = utf8.encode(jsonEncode(body));
    res.statusCode = statusCode;
    res.headers.contentType = ContentType.json;
    res.contentLength = encoded.length;
    res.add(encoded);
    await res.close();
  }

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      // Block DNS rebinding: Host must match 127.0.0.1:<boundPort>.
      final host = req.headers.value(HttpHeaders.hostHeader) ?? '';
      if (host != '127.0.0.1:$_boundPort') {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      // Reject ALL requests carrying a browser Origin header (web pages OR
      // arbitrary third-party extensions). Legitimate native clients
      // (`pak-nmhost`, internal desktop windows) never send Origin and always
      // authenticate with `X-Pak-Token`.
      final origin = req.headers.value('origin') ?? '';
      if (origin.isNotEmpty) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      final provided = req.headers.value('x-pak-token') ?? '';
      if (!_constantTimeEquals(provided, _token)) {
        req.response.statusCode = HttpStatus.unauthorized;
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/v3/rpc') {
        final rawBody = await _readBoundedBody(req);
        if (rawBody == null) {
          await _sendJson(req.response, HttpStatus.requestEntityTooLarge, {
            'ok': false,
            'protocolVersion': protocolVersion,
            'status': 'ERROR',
            'errorCode': 'PAYLOAD_TOO_LARGE',
            'message': 'Request body exceeds 64 KiB.',
          });
          return;
        }
        final decoded = jsonDecode(rawBody);
        if (decoded is! Map<String, dynamic>) {
          await _sendJson(req.response, HttpStatus.badRequest, {
            'ok': false,
            'protocolVersion': protocolVersion,
            'status': 'ERROR',
            'errorCode': 'INVALID_REQUEST',
            'message': 'JSON object expected.',
          });
          return;
        }

        final ver = (decoded['protocolVersion'] as num?)?.toInt();
        if (ver != protocolVersion) {
          await _sendJson(req.response, HttpStatus.badRequest, {
            'ok': false,
            'protocolVersion': protocolVersion,
            'status': 'ERROR',
            'errorCode': 'PROTOCOL_MISMATCH',
            'message': 'Expected protocolVersion $protocolVersion.',
          });
          return;
        }

        final action = (decoded['action'] ?? '').toString();
        final requestId = (decoded['requestId'] ?? '').toString().trim();
        onExtensionPing?.call();

        if (action == 'enqueueDownload' &&
            requestId.isNotEmpty &&
            _recentRequestTasks.containsKey(requestId)) {
          final cached = _recentRequestTasks[requestId]!;
          final isPending = cached.startsWith('cap_');
          await _sendJson(req.response, HttpStatus.ok, {
            'ok': true,
            'protocolVersion': protocolVersion,
            'status': isPending ? 'PENDING_CAPTURE' : 'DUPLICATE_REQUEST',
            if (isPending) 'captureId': cached else 'taskId': cached,
            'errorCode': isPending ? null : 'DUPLICATE_REQUEST',
            'message': isPending
                ? 'Capture popup already open for this request.'
                : 'Request already accepted.',
          });
          return;
        }

        if (onRpc == null) {
          await _sendJson(req.response, HttpStatus.serviceUnavailable, {
            'ok': false,
            'protocolVersion': protocolVersion,
            'status': 'ERROR',
            'errorCode': 'APP_NOT_READY',
            'message': 'Desktop RPC handler not ready.',
          });
          return;
        }

        final coalesce = action == 'enqueueDownload' && requestId.isNotEmpty;
        final call = coalesce
            ? _inFlight.putIfAbsent(requestId, () => onRpc!(decoded))
            : onRpc!(decoded);
        late final Map<String, dynamic> rpcResp;
        try {
          rpcResp = await call;
        } finally {
          if (coalesce && identical(_inFlight[requestId],call)) {
            _inFlight.remove(requestId);
          }
        }
        if (action == 'enqueueDownload' && rpcResp['ok'] == true) {
          final realTask = rpcResp['taskId']?.toString();
          final capId = rpcResp['captureId']?.toString();
          if (realTask != null && realTask.isNotEmpty) {
            _recordRequestId(requestId, realTask);
          } else if (capId != null && capId.isNotEmpty) {
            _recordRequestId(requestId, capId);
          }
        }
        await _sendJson(req.response, HttpStatus.ok, rpcResp);
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/config') {
        final cfg = getConfig?.call() ?? <String, dynamic>{};
        await _sendJson(req.response, HttpStatus.ok, cfg);
        return;
      }

      final parts = req.uri.pathSegments;
      if (req.method == 'GET' && parts.length == 3 &&
          parts.first == 'tasks' && parts.last == 'progress') {
        final id = int.tryParse(parts[1]);
        final task = id == null || id <= 0 ? null : getProgress?.call(id);
        await _sendJson(req.response, task == null ? 404 : 200,
            {'ok': task != null, 'task': ?task});
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/tasks') {
        final tasks = getTasks?.call() ?? const <Map<String, dynamic>>[];
        await _sendJson(req.response, HttpStatus.ok, {'ok': true, 'tasks': tasks});
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/action') {
        final body = await _readBoundedBody(req);
        if (body == null) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
          await req.response.close();
          return;
        }
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          if (decoded['action'] == 'open_playlist' && onPlaylistAction != null) {
            final accepted = await onPlaylistAction!(decoded);
            await _sendJson(req.response, accepted ? HttpStatus.ok : HttpStatus.conflict,
                {'ok': accepted, 'playlistAccepted': accepted});
            return;
          }
          onWindowAction?.call(decoded);
          await _sendJson(req.response, HttpStatus.ok, {'ok': true});
          return;
        }
      }

      if (req.method == 'POST' && req.uri.path == '/capture') {
        final body = await _readBoundedBody(req);
        if (body == null) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
          await req.response.close();
          return;
        }
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          final result = await onCapture(decoded);
          if (result != null && result['ok'] == false) {
            final status = result['error'] == 'CAPTURE_EXPIRED'
                ? HttpStatus.conflict
                : HttpStatus.internalServerError;
            await _sendJson(
              req.response,
              status,
              result,
            );
            return;
          }
          await _sendJson(
            req.response,
            HttpStatus.ok,
            result ?? const {'ok': true},
          );
          return;
        }
      }

      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
    } catch (_) {
      try {
        await _sendJson(req.response, HttpStatus.internalServerError, {
          'ok': false,
          'protocolVersion': protocolVersion,
          'status': 'ERROR',
          'errorCode': 'INTERNAL_ERROR',
          'message': 'Internal desktop IPC error.',
        });
      } catch (_) {}
    }
  }

  bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length || a.isEmpty) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }
}
