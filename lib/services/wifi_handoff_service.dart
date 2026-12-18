import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;

/// Offline local Wi-Fi handoff between Android phone and Windows/Mac/Linux PC.
/// Uses a 6-digit pairing PIN (`X-Pak-Pin`) over local LAN — zero cloud server needed.
class WifiHandoffService {
  static const int port = 41789;
  HttpServer? _server;
  String _pin = '';

  String get pin => _pin;
  bool get isListening => _server != null;

  final void Function(String url, String? kind) onIncomingLink;

  WifiHandoffService({required this.onIncomingLink});

  static String generatePin() {
    final rng = Random.secure();
    return (100000 + rng.nextInt(900000)).toString();
  }

  Future<List<String>> localIpAddresses() async {
    final ips = <String>[];
    try {
      final ifaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback) ips.add(addr.address);
        }
      }
    } catch (_) {}
    return ips;
  }

  Future<void> startReceiver() async {
    if (_server != null) return;
    _pin = generatePin();
    _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    _server!.listen((req) async {
      try {
        if (req.method == 'POST' && req.uri.path == '/handoff') {
          final providedPin = req.headers.value('x-pak-pin') ?? '';
          if (providedPin != _pin) {
            req.response.statusCode = HttpStatus.unauthorized;
            await req.response.close();
            return;
          }
          final body = await utf8.decoder.bind(req).join();
          final decoded = jsonDecode(body);
          if (decoded is Map<String, dynamic>) {
            final url = decoded['url']?.toString() ?? '';
            if (url.startsWith('http://') || url.startsWith('https://')) {
              onIncomingLink(url, decoded['kind']?.toString());
              req.response.statusCode = HttpStatus.ok;
              req.response.write('{"ok":true}');
              await req.response.close();
              return;
            }
          }
        }
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
      } catch (_) {
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      }
    });
  }

  Future<void> stopReceiver() async {
    await _server?.close(force: true);
    _server = null;
  }

  /// Sends a download URL to a paired device on the same Wi-Fi network.
  static Future<bool> sendToDevice({
    required String targetIp,
    required String pin,
    required String url,
    String kind = 'download',
  }) async {
    final uri = Uri.parse('http://${targetIp.trim()}:$port/handoff');
    final resp = await http
        .post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            'X-Pak-Pin': pin.trim(),
          },
          body: jsonEncode({'url': url.trim(), 'kind': kind}),
        )
        .timeout(const Duration(seconds: 6));
    return resp.statusCode == 200;
  }
}
