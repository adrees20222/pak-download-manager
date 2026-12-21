import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/ipc_server.dart';

/// Pooled Active Progress Window (single OS window for all active/recent transfers).
class PooledProgressWindowApp extends StatelessWidget {
  const PooledProgressWindowApp({
    super.key,
    required this.windowController,
    required this.title,
    this.isDropBubble = false,
  });

  final WindowController windowController;
  final String title;
  final bool isDropBubble;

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
      home: isDropBubble
          ? _DropBubbleView(windowController: windowController)
          : _PooledProgressView(windowController: windowController),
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
    final req = method == 'POST' ? await client.postUrl(uri) : await client.getUrl(uri);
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

class _PooledProgressView extends StatefulWidget {
  const _PooledProgressView({required this.windowController});
  final WindowController windowController;

  @override
  State<_PooledProgressView> createState() => _PooledProgressViewState();
}

class _PooledProgressViewState extends State<_PooledProgressView> {
  List<Map<String, dynamic>> _tasks = const [];
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    widget.windowController.show();
    _poll();
    _timer = Timer.periodic(const Duration(milliseconds: 700), (_) => _poll());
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
      setState(() {
        _tasks = list.whereType<Map<String, dynamic>>().toList();
      });
    }
  }

  Future<void> _action(String action, int uiId) async {
    await _callMainIpc('POST', '/action', body: {'action': action, 'uiId': uiId});
    await _poll();
  }

  String _fmtBytes(num b) {
    if (b < 1024) return '${b.toInt()} B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(2)} MB';
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  @override
  Widget build(BuildContext context) {
    final active = _tasks.where((t) =>
        t['status'] == 'downloading' || t['status'] == 'queued' || t['status'] == 'paused').toList();
    final shown = active.isNotEmpty ? active : _tasks.take(6).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text('PakDM Active Transfers'),
        actions: [
          TextButton.icon(
            onPressed: () => _callMainIpc('POST', '/action', body: {'action': 'showMain'}),
            icon: const Icon(Icons.open_in_new, size: 18),
            label: const Text('Main Window'),
          ),
          IconButton(
            tooltip: 'Hide',
            onPressed: () => widget.windowController.hide(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      body: shown.isEmpty
          ? const Center(child: Text('No active downloads right now.'))
          : ListView.separated(
              padding: const EdgeInsets.all(12),
              itemCount: shown.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (context, i) {
                final t = shown[i];
                final uiId = (t['uiId'] as num?)?.toInt() ?? 0;
                final total = (t['totalBytes'] as num?)?.toInt();
                final done = (t['downloadedBytes'] as num?)?.toInt() ?? 0;
                final speed = (t['speedBps'] as num?)?.toInt() ?? 0;
                final status = (t['status'] as String?) ?? '';
                final frac = (total != null && total > 0) ? (done / total).clamp(0.0, 1.0) : null;

                return Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${t['filename'] ?? 'Download'}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ),
                            Text(status.toUpperCase(), style: const TextStyle(fontSize: 11)),
                          ],
                        ),
                        const SizedBox(height: 8),
                        LinearProgressIndicator(value: frac),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Text(
                              total != null
                                  ? '${_fmtBytes(done)} / ${_fmtBytes(total)} • ${_fmtBytes(speed)}/s'
                                  : '${_fmtBytes(done)} • ${_fmtBytes(speed)}/s',
                              style: const TextStyle(fontSize: 12),
                            ),
                            const Spacer(),
                            if (status == 'downloading')
                              IconButton(
                                tooltip: 'Pause',
                                icon: const Icon(Icons.pause_circle_outline),
                                onPressed: () => _action('pause', uiId),
                              )
                            else if (status == 'paused' || status == 'failed')
                              IconButton(
                                tooltip: 'Resume',
                                icon: const Icon(Icons.play_circle_outline),
                                onPressed: () => _action('resume', uiId),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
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
        if (t['status'] == 'downloading') {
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
        onTap: () => _callMainIpc('POST', '/action', body: {'action': 'showMain'}),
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
                    Text('PakDM ($_activeCount active)', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                    Text('$mbps MB/s • Click to open', style: const TextStyle(fontSize: 11)),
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
