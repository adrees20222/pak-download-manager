import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Token-protected localhost-only IPC server for browser Native Messaging (`pak-nmhost`).
/// Rejects web `Origin` headers, validates `Host`, and requires `X-Pak-Token`.
class LocalIpcServer {
  static const int port = 41788;
  HttpServer? _server;
  String _token = '';

  final void Function(Map<String, dynamic> payload) onCapture;
  final Map<String, dynamic> Function()? getConfig;
  final void Function()? onExtensionPing;
  final List<Map<String, dynamic>> Function()? getTasks;
  final void Function(Map<String, dynamic> action)? onWindowAction;

  LocalIpcServer({
    required this.onCapture,
    this.getConfig,
    this.onExtensionPing,
    this.getTasks,
    this.onWindowAction,
  });

  Future<void> start() async {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      return;
    }
    _token = await _ensureToken();
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      _server!.listen(_handleRequest);
    } catch (_) {
      // Port may already be bound by another instance or test runner.
    }
  }

  static Future<File> tokenFile() async {
    final String base;
    if (Platform.isWindows) {
      base = Platform.environment['APPDATA'] ?? Directory.current.path;
    } else {
      final home = Platform.environment['HOME'] ?? Directory.current.path;
      base = '$home/.local/share';
    }
    return File(
        '$base${Platform.pathSeparator}pak_download_manager${Platform.pathSeparator}ipc_token');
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

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      // Block DNS rebinding and cross-origin browser requests.
      final host = req.headers.value(HttpHeaders.hostHeader) ?? '';
      if (host != '127.0.0.1:$port') {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      final origin = req.headers.value('origin') ?? '';
      final isExtension = origin.startsWith('chrome-extension://') ||
          origin.startsWith('moz-extension://');
      if (isExtension) {
        onExtensionPing?.call();
      }
      if (origin.isNotEmpty && !isExtension) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      if (!isExtension) {
        final provided = req.headers.value('x-pak-token') ?? '';
        if (!_constantTimeEquals(provided, _token)) {
          req.response.statusCode = HttpStatus.unauthorized;
          await req.response.close();
          return;
        }
      }

      if (req.method == 'GET' && req.uri.path == '/config') {
        final cfg = getConfig?.call() ?? <String, dynamic>{};
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(cfg));
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/tasks') {
        final tasks = getTasks?.call() ?? const <Map<String, dynamic>>[];
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'ok': true, 'tasks': tasks}));
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/action') {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          onWindowAction?.call(decoded);
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          req.response.write('{"ok":true}');
          await req.response.close();
          return;
        }
      }

      if (req.method == 'POST' && req.uri.path == '/capture') {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          onCapture(decoded);
          req.response.statusCode = HttpStatus.ok;
          req.response.write('{"ok":true}');
          await req.response.close();
          return;
        }
      }

      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
    } catch (_) {
      req.response.statusCode = HttpStatus.internalServerError;
      await req.response.close();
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
