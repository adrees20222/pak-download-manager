import 'dart:async';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

class RemoteZipDialog extends StatefulWidget {
  final String saveDir;

  const RemoteZipDialog({super.key, required this.saveDir});

  static Future<void> show(BuildContext context, {required String saveDir}) {
    return showDialog<void>(
      context: context,
      builder: (_) => RemoteZipDialog(saveDir: saveDir),
    );
  }

  @override
  State<RemoteZipDialog> createState() => _RemoteZipDialogState();
}

class _RemoteZipDialogState extends State<RemoteZipDialog> {
  final _urlCtrl = TextEditingController();
  List<Map<String, dynamic>> _entries = const [];
  bool _loading = false;
  int _activeOpId = 0;
  String _status = '';

  static const Duration _opTimeout = Duration(seconds: 45);

  Future<void> _preview() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    final opId = ++_activeOpId;
    setState(() {
      _loading = true;
      _status = 'Reading remote ZIP directory...';
      _entries = const [];
    });

    try {
      final res = await Isolate.run(() {
        final ffi = PakEngineFfi();
        return ffi.listRemoteZip(url);
      }).timeout(_opTimeout);

      if (!mounted || opId != _activeOpId) return;
      if (res['ok'] == true && res['entries'] is List) {
        final list = (res['entries'] as List)
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList();
        setState(() {
          _loading = false;
          _entries = list;
          _status = 'Found ${list.length} files inside remote ZIP.';
        });
      } else {
        setState(() {
          _loading = false;
          _status = res['error']?.toString() ?? 'Preview failed.';
        });
      }
    } on TimeoutException {
      if (!mounted || opId != _activeOpId) return;
      setState(() {
        _loading = false;
        _status = 'Timed out reading remote ZIP directory.';
      });
    } catch (e) {
      if (!mounted || opId != _activeOpId) return;
      setState(() {
        _loading = false;
        _status = 'Preview error: $e';
      });
    }
  }

  Future<void> _extract(Map<String, dynamic> entry) async {
    final url = _urlCtrl.text.trim();
    final saveDir = widget.saveDir;
    final entryCopy = Map<String, dynamic>.from(entry);
    final opId = ++_activeOpId;
    setState(() {
      _loading = true;
      _status = 'Streaming & verifying ${entry['name']}...';
    });

    try {
      final res = await Isolate.run(() {
        final ffi = PakEngineFfi();
        return ffi.extractRemoteZipEntry(
          url: url,
          entry: entryCopy,
          saveDir: saveDir,
        );
      }).timeout(const Duration(minutes: 3));

      if (!mounted || opId != _activeOpId) return;
      setState(() {
        _loading = false;
        _status = res['ok'] == true
            ? 'Verified & extracted to ${res['path']}'
            : (res['error']?.toString() ?? 'Extraction failed.');
      });
    } on TimeoutException {
      if (!mounted || opId != _activeOpId) return;
      setState(() {
        _loading = false;
        _status = 'Extraction timed out.';
      });
    } catch (e) {
      if (!mounted || opId != _activeOpId) return;
      setState(() {
        _loading = false;
        _status = 'Extraction error: $e';
      });
    }
  }

  void _cancelActiveOp() {
    _activeOpId++;
    setState(() {
      _loading = false;
      _status = 'Operation cancelled.';
    });
  }

  @override
  void dispose() {
    _activeOpId++; // Invalidate any in-flight isolate callbacks cleanly
    _urlCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Remote ZIP Preview'),
      content: SizedBox(
        width: 500,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _urlCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Remote .zip URL',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (_loading)
                  OutlinedButton(
                    onPressed: _cancelActiveOp,
                    child: const Text('Cancel'),
                  )
                else
                  FilledButton(
                    onPressed: _preview,
                    child: const Text('Preview'),
                  ),
              ],
            ),
            if (_loading) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ],
            if (_status.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(_status, style: Theme.of(context).textTheme.bodySmall),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: ListView.builder(
                itemCount: _entries.length,
                itemBuilder: (_, i) {
                  final e = _entries[i];
                  final size = (e['uncompressed_size'] as num?)?.toInt() ?? 0;
                  return ListTile(
                    dense: true,
                    title: Text(
                      e['name']?.toString() ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(DownloadItem.formatBytes(size)),
                    trailing: IconButton(
                      tooltip: 'Extract only this file',
                      icon: const Icon(Icons.download_rounded),
                      onPressed: _loading ? null : () => _extract(e),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
