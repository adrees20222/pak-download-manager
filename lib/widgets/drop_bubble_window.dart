import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/ipc_server.dart';

/// Standalone floating Drop Bubble mini-window showing active transfer count
/// and aggregate speed; clicking focuses the main PakDM window.
class DropBubbleWindowApp extends StatelessWidget {
  const DropBubbleWindowApp({
    super.key,
    required this.windowController,
    required this.title,
  });

  final WindowController windowController;
  final String title;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: title,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF0E7C5B),
        useMaterial3: true,
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF0E7C5B),
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      home: _DropBubbleView(windowController: windowController),
    );
  }
}

Future<Map<String, dynamic>> _callMainIpc(
  String method,
  String path, {
  Map<String, dynamic>? body,
}) async {
  final token = await LocalIpcServer.readToken();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    final uri = Uri.parse('http://127.0.0.1:${LocalIpcServer.port}$path');
    final req =
        method == 'POST' ? await client.postUrl(uri) : await client.getUrl(uri);
    req.headers.set('X-Pak-Token', token);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final resp = await req.close();
    final raw = await utf8.decodeStream(resp);
    if (resp.statusCode == 200 && raw.isNotEmpty) {
      return jsonDecode(raw) as Map<String, dynamic>;
    }
  } catch (_) {
  } finally {
    client.close(force: true);
  }
  return const {};
}

class _DropBubbleView extends StatefulWidget {
  const _DropBubbleView({required this.windowController});
  final WindowController windowController;

  @override
  State<_DropBubbleView> createState() => _DropBubbleViewState();
}

class _DropBubbleViewState extends State<_DropBubbleView> {
  int _activeCount = 0;
  int _speedBps = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    widget.windowController.show();
    _poll();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _poll());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _poll() async {
    final data = await _callMainIpc('GET', '/tasks');
    final list = data['tasks'];
    if (list is List && mounted) {
      int active = 0;
      int speed = 0;
      for (final t in list.whereType<Map<String, dynamic>>()) {
        if (t['status'] == 'downloading' || t['status'] == 'running') {
          active++;
          speed += (t['speedBps'] as num?)?.toInt() ?? 0;
        }
      }
      setState(() {
        _activeCount = active;
        _speedBps = speed;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final mbps = (_speedBps / (1024 * 1024)).toStringAsFixed(1);
    return Scaffold(
      body: InkWell(
        onTap: () =>
            _callMainIpc('POST', '/action', body: {'action': 'showMain'}),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.downloading_rounded, color: Color(0xFF0E7C5B)),
                const SizedBox(width: 8),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'PakDM ($_activeCount active)',
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                    Text(
                      '$mbps MB/s • Click to open',
                      style: const TextStyle(fontSize: 11),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
