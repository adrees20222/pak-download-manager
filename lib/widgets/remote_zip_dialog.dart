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
  final _ffi = PakEngineFfi();
  List<Map<String, dynamic>> _entries = const [];
  bool _loading = false;
  String _status = '';

  Future<void> _preview() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    setState(() {
      _loading = true;
      _status = 'Reading remote ZIP directory...';
      _entries = const [];
    });

    final res = await Future(() => _ffi.listRemoteZip(url));
    if (!mounted) return;
    if (res['ok'] == true && res['entries'] is List) {
      final list = (res['entries'] as List).whereType<Map<String, dynamic>>().toList();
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
  }

  Future<void> _extract(Map<String, dynamic> entry) async {
    setState(() {
      _loading = true;
      _status = 'Extracting ${entry['name']}...';
    });
    final res = await Future(() => _ffi.extractRemoteZipEntry(
          url: _urlCtrl.text.trim(),
          entry: entry,
          saveDir: widget.saveDir,
        ));
    if (!mounted) return;
    setState(() {
      _loading = false;
      _status = res['ok'] == true
          ? 'Extracted to ${res['path']}'
          : (res['error']?.toString() ?? 'Extraction failed.');
    });
  }

  @override
  void dispose() {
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
                FilledButton(
                  onPressed: _loading ? null : _preview,
                  child: const Text('Preview'),
                ),
              ],
            ),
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
