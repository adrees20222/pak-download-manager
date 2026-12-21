import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';

/// Out-of-the-Box #4: Secured Local Web Remote (`http://<lan-ip>:<port>`) + Verified LAN Cache.
class WebRemoteService {
  HttpServer? _server;
  String _token = '';
  int _port = 41790;
  bool allowPowerControl = false;
  bool shutdownOnFinish = false;
  final Map<String, List<int>> _rateLog = {};

  bool get isRunning => _server != null;
  int get port => _port;
  String get token => _token;

  static String _generateToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static bool _isPrivateLanIp(InternetAddress addr) {
    final ip = addr.address;
    if (ip == '127.0.0.1') return true;
    if (ip.startsWith('192.168.') || ip.startsWith('10.')) return true;
    if (ip.startsWith('172.')) {
      final parts = ip.split('.');
      final second = int.tryParse(parts.length > 1 ? parts[1] : '') ?? 0;
      return second >= 16 && second <= 31;
    }
    return false;
  }

  Future<String?> getLanIp() async {
    try {
      final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final iface in ifs) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && _isPrivateLanIp(addr)) {
            return addr.address;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<String?> start(DownloadController controller, {int port = 41790}) async {
    if (_server != null) {
      final ip = await getLanIp() ?? '127.0.0.1';
      return 'http://$ip:$_port/?token=$_token';
    }
    _token = _generateToken();
    _port = port;
    _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    _server!.listen((req) => _handle(req, controller));
    final ip = await getLanIp() ?? '127.0.0.1';
    return 'http://$ip:$_port/?token=$_token';
  }

  Future<void> revokeAndStop() async {
    _token = _generateToken();
    await _server?.close(force: true);
    _server = null;
  }

  bool _rateAllowed(String ip) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final list = _rateLog.putIfAbsent(ip, () => <int>[]);
    list.removeWhere((t) => now - t > 10000);
    if (list.length >= 60) return false;
    list.add(now);
    return true;
  }

  bool _constTimeEq(String a, String b) {
    if (a.length != b.length || a.isEmpty) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  Future<void> _handle(HttpRequest req, DownloadController controller) async {
    try {
      final remote = req.connectionInfo?.remoteAddress;
      if (remote == null || !_isPrivateLanIp(remote)) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      if (!_rateAllowed(remote.address)) {
        req.response.statusCode = HttpStatus.tooManyRequests;
        await req.response.close();
        return;
      }

      // Reject cross-origin requests (anti-DNS-rebinding).
      final origin = req.headers.value('origin') ?? '';
      final host = req.headers.value(HttpHeaders.hostHeader) ?? '';
      if (origin.isNotEmpty && !origin.contains(host)) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      final provided = req.headers.value('x-pak-token') ??
          req.uri.queryParameters['token'] ??
          '';
      if (!_constTimeEq(provided, _token)) {
        req.response.statusCode = HttpStatus.unauthorized;
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/') {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.html;
        req.response.write(_dashboardHtml(_token));
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/api/tasks') {
        final tasks = controller.items
            .map((it) => {
                  'uiId': it.uiId,
                  'filename': it.filename,
                  'status': it.status.name,
                  'downloadedBytes': it.downloadedBytes,
                  'totalBytes': it.totalBytes,
                  'speedBps': it.speedBps,
                })
            .toList();
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': true,
          'tasks': tasks,
          'shutdownOnFinish': shutdownOnFinish,
        }));
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/api/add') {
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        final url = (body['url'] as String? ?? '').trim();
        if (url.startsWith('http://') ||
            url.startsWith('https://') ||
            url.startsWith('magnet:')) {
          controller.addDownload(url: url);
          req.response.statusCode = HttpStatus.ok;
          req.response.write('{"ok":true}');
        } else {
          req.response.statusCode = HttpStatus.badRequest;
          req.response.write('{"ok":false}');
        }
        await req.response.close();
        return;
      }

      // Verified LAN Cache: serve only completed PakDM files by uiId.
      if (req.method == 'GET' && req.uri.path.startsWith('/lan-cache/')) {
        final id = int.tryParse(req.uri.path.split('/').last) ?? 0;
        final item = controller.items
            .where((e) => e.uiId == id && e.status == DownloadItemStatus.completed)
            .firstOrNull;
        final path = item?.finalPath;
        if (item == null || path == null || !await File(path).exists()) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final f = File(path);
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(
          HttpHeaders.contentDisposition,
          'attachment; filename="${item.filename}"',
        );
        req.response.headers.set('X-Pak-Size', '${await f.length()}');
        await req.response.addStream(f.openRead());
        await req.response.close();
        return;
      }

      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    } catch (_) {
      req.response.statusCode = HttpStatus.internalServerError;
      await req.response.close();
    }
  }

  static String _dashboardHtml(String token) => '''
<!doctype html>
<html>
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>PakDM Local Web Remote</title>
<style>
body{font-family:system-ui,sans-serif;max-width:680px;margin:20px auto;padding:0 14px;background:#0f1714;color:#e6f2ed}
input,button{padding:10px;border-radius:8px;border:1px solid #2b453c}
input{width:70%;background:#182621;color:#fff}
button{background:#0e7c5b;color:#fff;cursor:pointer}
.card{background:#16241f;padding:12px;border-radius:10px;margin-top:10px}
</style>
</head>
<body>
<h2>PakDM Local Web Remote</h2>
<div>
  <input id="u" placeholder="Paste HTTP/Magnet URL..." />
  <button onclick="add()">Download</button>
</div>
<div id="list"></div>
<script>
const T = "$token";
async function add(){
  const u = document.getElementById('u').value.trim();
  if(!u) return;
  await fetch('/api/add?token='+T,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({url:u})});
  document.getElementById('u').value='';
  load();
}
async function load(){
  const r = await fetch('/api/tasks?token='+T);
  const d = await r.json();
  document.getElementById('list').innerHTML = (d.tasks||[]).map(t=>
    '<div class="card"><b>'+t.filename+'</b><br/>'+t.status+' • '+t.downloadedBytes+' / '+(t.totalBytes||'?')+
    (t.status==='completed'?' <a style="color:#5eead4" href="/lan-cache/'+t.uiId+'?token='+T+'">[Pull via LAN]</a>':'')+
    '</div>'
  ).join('');
}
load(); setInterval(load, 1500);
</script>
</body>
</html>
''';
}
