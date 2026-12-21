import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/ipc_server.dart';

/// Standalone OS Window host for Desktop tools (Add URL, Diagnostics).
class ToolWindowApp extends StatelessWidget {
  const ToolWindowApp({
    super.key,
    required this.windowController,
    required this.payload,
  });

  final WindowController windowController;
  final Map<String, dynamic> payload;

  @override
  Widget build(BuildContext context) {
    final tool = payload['tool'] as String? ?? '';
    final title = payload['title'] as String? ?? 'Pak Download Manager';

    Widget home;
    if (tool == 'add_url') {
      home = _AddUrlWindow(windowController: windowController);
    } else {
      home = _DiagnosticsWindow(
        windowController: windowController,
        payload: payload,
      );
    }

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
      home: home,
    );
  }
}

class _AddUrlWindow extends StatefulWidget {
  const _AddUrlWindow({required this.windowController});
  final WindowController windowController;

  @override
  State<_AddUrlWindow> createState() => _AddUrlWindowState();
}

class _AddUrlWindowState extends State<_AddUrlWindow> {
  final _urlCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    widget.windowController.show();
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    setState(() => _sending = true);
    try {
      final token = await LocalIpcServer.readToken();
      final client = HttpClient();
      try {
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${LocalIpcServer.port}/action'),
        );
        req.headers.set('X-Pak-Token', token);
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode({
          'action': 'addUrl',
          'url': url,
          'filename': _nameCtrl.text.trim(),
        }));
        await req.close();
      } finally {
        client.close(force: true);
      }
      if (mounted) await widget.windowController.hide();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Add Download URL'),
        actions: [
          IconButton(
            onPressed: () => widget.windowController.hide(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _urlCtrl,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Download URL or Magnet Link',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: 'Custom Filename (optional)',
                border: OutlineInputBorder(),
              ),
            ),
            const Spacer(),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => widget.windowController.hide(),
                  child: const Text('Cancel'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _sending ? null : _submit,
                  icon: const Icon(Icons.download_rounded),
                  label: const Text('Start Download'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DiagnosticsWindow extends StatefulWidget {
  const _DiagnosticsWindow({
    required this.windowController,
    required this.payload,
  });

  final WindowController windowController;
  final Map<String, dynamic> payload;

  @override
  State<_DiagnosticsWindow> createState() => _DiagnosticsWindowState();
}

class _DiagnosticsWindowState extends State<_DiagnosticsWindow> {
  @override
  void initState() {
    super.initState();
    widget.windowController.show();
  }

  @override
  Widget build(BuildContext context) {
    final filename = widget.payload['filename'] as String? ?? 'Task';
    final status = widget.payload['status'] as String? ?? '';
    final error = widget.payload['error'] as String? ?? 'None';
    final url = widget.payload['url'] as String? ?? '';

    return Scaffold(
      appBar: AppBar(
        title: Text('Diagnostics — $filename'),
        actions: [
          IconButton(
            onPressed: () => widget.windowController.hide(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: SelectableText(
          'File: $filename\nStatus: $status\nError: $error\nSource: $url',
          style: const TextStyle(fontFamily: 'Consolas', fontSize: 13),
        ),
      ),
    );
  }
}
