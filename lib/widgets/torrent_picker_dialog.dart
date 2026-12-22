import 'package:flutter/material.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';

class TorrentPickerDialog extends StatefulWidget {
  final DownloadController controller;
  final String source;

  const TorrentPickerDialog({
    super.key,
    required this.controller,
    required this.source,
  });

  static Future<void> show(
    BuildContext context, {
    required DownloadController controller,
    required String source,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => TorrentPickerDialog(
        controller: controller,
        source: source,
      ),
    );
  }

  @override
  State<TorrentPickerDialog> createState() => _TorrentPickerDialogState();
}

class _TorrentPickerDialogState extends State<TorrentPickerDialog> {
  bool _loading = true;
  String? _error;
  String _name = 'Torrent Download';
  List<Map<String, dynamic>> _files = const [];
  final Set<int> _selected = <int>{};

  @override
  void initState() {
    super.initState();
    _inspect();
  }

  Future<void> _inspect() async {
    try {
      final res = await widget.controller.inspectTorrent(widget.source);
      if (!mounted) return;
      if (res['ok'] == true && res['info'] is Map) {
        final info = Map<String, dynamic>.from(res['info'] as Map);
        final rawFiles = (info['files'] as List? ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        setState(() {
          _loading = false;
          _name = (info['name'] ?? 'Torrent Download').toString();
          _files = rawFiles;
          _selected
            ..clear()
            ..addAll(rawFiles.map((f) => (f['index'] as num).toInt()));
        });
      } else {
        setState(() {
          _loading = false;
          _error = (res['error'] ?? 'Could not fetch torrent metadata.').toString();
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _start({List<int>? onlyFiles}) async {
    final nav = Navigator.of(context);
    final rootCtx = nav.context;
    nav.pop();
    final uiId = widget.controller.addDownload(
      url: widget.source,
      filename: _name.isNotEmpty && _name != 'Torrent Download' ? _name : null,
      torrentOnlyFiles: onlyFiles,
    );
    if (uiId > 0 && rootCtx.mounted) {
      DownloadProgressDialog.show(
        rootCtx,
        controller: widget.controller,
        uiId: uiId,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final totalSelectedBytes = _files
        .where((f) => _selected.contains((f['index'] as num).toInt()))
        .fold<int>(0, (acc, f) => acc + ((f['length'] as num?)?.toInt() ?? 0));

    return AlertDialog(
      title: const Text('Torrent Files & Options'),
      content: SizedBox(
        width: 480,
        child: _loading
            ? const Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  LinearProgressIndicator(),
                  SizedBox(height: 12),
                  Text('Fetching torrent metadata & file list from DHT/peers...'),
                ],
              )
            : _error != null
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'You can still start the torrent directly and it will fetch metadata in the background.',
                        style: TextStyle(fontSize: 12.5),
                      ),
                    ],
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Selected: ${_selected.length}/${_files.length} (${DownloadItem.formatBytes(totalSelectedBytes)})',
                            style: const TextStyle(fontSize: 12.5),
                          ),
                          TextButton(
                            onPressed: () {
                              setState(() {
                                if (_selected.length == _files.length) {
                                  _selected.clear();
                                } else {
                                  _selected.addAll(
                                    _files.map((f) => (f['index'] as num).toInt()),
                                  );
                                }
                              });
                            },
                            child: Text(
                              _selected.length == _files.length
                                  ? 'Deselect All'
                                  : 'Select All',
                            ),
                          ),
                        ],
                      ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 260),
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: _files.length,
                          itemBuilder: (_, i) {
                            final f = _files[i];
                            final idx = (f['index'] as num).toInt();
                            final len = (f['length'] as num?)?.toInt() ?? 0;
                            return CheckboxListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              value: _selected.contains(idx),
                              onChanged: (v) {
                                setState(() {
                                  if (v == true) {
                                    _selected.add(idx);
                                  } else {
                                    _selected.remove(idx);
                                  }
                                });
                              },
                              title: Text(
                                (f['name'] ?? 'file_$idx').toString(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12.5),
                              ),
                              subtitle: Text(
                                DownloadItem.formatBytes(len),
                                style: const TextStyle(fontSize: 11),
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
          child: const Text('Cancel'),
        ),
        if (!_loading && _error != null)
          FilledButton.icon(
            onPressed: () => _start(),
            icon: const Icon(Icons.download_rounded),
            label: const Text('Start Full Torrent'),
          )
        else if (!_loading)
          FilledButton.icon(
            onPressed: _files.isEmpty || _selected.isNotEmpty
                ? () => _start(
                      onlyFiles: _files.isEmpty ||
                              _selected.length == _files.length
                          ? null
                          : _selected.toList(),
                    )
                : null,
            icon: const Icon(Icons.download_rounded),
            label: const Text('Download Selected'),
          ),
      ],
    );
  }
}
