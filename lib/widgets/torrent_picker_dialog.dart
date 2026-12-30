import 'dart:async';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';

class TorrentPickerDialog extends StatefulWidget {
  final DownloadController controller;
  final String source;
  final ValueChanged<int>? onOpenMainWindow;

  const TorrentPickerDialog({
    super.key,
    required this.controller,
    required this.source,
    this.onOpenMainWindow,
  });

  static Future<void> show(
    BuildContext context, {
    required DownloadController controller,
    required String source,
    ValueChanged<int>? onOpenMainWindow,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => TorrentPickerDialog(
        controller: controller,
        source: source,
        onOpenMainWindow: onOpenMainWindow,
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
  bool _isPrivate = false;
  bool _fromCache = false;
  String _stage = 'validating';
  String _stageMsg = 'Validating torrent source...';
  int _peers = 0;
  int _elapsedSecs = 0;
  int _elapsedMs = 0;
  int _inspectId = 0;
  bool _allowPublicTrackers = false;
  Timer? _pollTimer;
  List<Map<String, dynamic>> _files = const [];
  final Set<int> _selected = <int>{};

  bool get _isMagnet => widget.source.trim().toLowerCase().startsWith('magnet:');

  @override
  void initState() {
    super.initState();
    _allowPublicTrackers = widget.controller.torrentPublicTrackersOptIn;
    _inspect();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    if (_loading && _inspectId > 0) {
      widget.controller.cancelTorrentInspect(_inspectId);
    }
    super.dispose();
  }

  Future<void> _inspect() async {
    _pollTimer?.cancel();
    _pollTimer = null;
    if (_inspectId > 0) {
      widget.controller.cancelTorrentInspect(_inspectId);
    }
    final id = widget.controller.allocateInspectId();
    setState(() {
      _inspectId = id;
      _loading = true;
      _error = null;
      _elapsedSecs = 0;
      _elapsedMs = 0;
      _peers = 0;
      _stage = 'validating';
      _stageMsg = _isMagnet
          ? 'Validating magnet link & initializing persistent DHT...'
          : 'Reading torrent metadata...';
    });

    _pollTimer = Timer.periodic(const Duration(milliseconds: 400), (_) {
      if (!mounted || !_loading || _inspectId != id) return;
      _elapsedMs += 400;
      final elapsed = _elapsedMs ~/ 1000;
      final polled = widget.controller.pollTorrentInspectStatus(id);
      final st = polled['status'];
      setState(() {
        _elapsedSecs = elapsed;
        if (st is Map) {
          _stage = (st['stage'] ?? _stage).toString();
          _stageMsg = (st['message'] ?? _stageMsg).toString();
          _peers = (st['peers'] as num?)?.toInt() ?? _peers;
        }
      });
    });

    try {
      final res = await widget.controller.inspectTorrent(
        widget.source,
        allowPublicTrackers: _isPrivate ? false : _allowPublicTrackers,
        timeoutSecs: 30,
        inspectId: id,
      );
      // Guard BEFORE cancelling _pollTimer so an older completing request
      // can NEVER cancel a newer Retry attempt's live progress timer.
      if (!mounted || _inspectId != id) return;
      _pollTimer?.cancel();
      if (res['ok'] == true && res['info'] is Map) {
        final info = Map<String, dynamic>.from(res['info'] as Map);
        final rawFiles = (info['files'] as List? ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        setState(() {
          _loading = false;
          _name = (info['name'] ?? 'Torrent Download').toString();
          _isPrivate = info['is_private'] == true;
          _fromCache = info['from_cache'] == true;
          _files = rawFiles;
          _selected
            ..clear()
            ..addAll(rawFiles.map((f) => (f['index'] as num).toInt()));
        });
      } else {
        setState(() {
          _loading = false;
          _error =
              (res['error'] ?? 'Could not fetch torrent metadata.').toString();
        });
      }
    } catch (e) {
      if (!mounted || _inspectId != id) return;
      _pollTimer?.cancel();
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  void _cancelAndClose() {
    _pollTimer?.cancel();
    if (_loading && _inspectId > 0) {
      widget.controller.cancelTorrentInspect(_inspectId);
    }
    Navigator.of(context).pop();
  }

  Future<void> _start({List<int>? onlyFiles}) async {
    _pollTimer?.cancel();
    if (_loading && _inspectId > 0) {
      widget.controller.cancelTorrentInspect(_inspectId);
    }
    final nav = Navigator.of(context);
    final rootCtx = nav.context;
    nav.pop();
    final uiId = widget.controller.addDownload(
      url: widget.source,
      filename: _name.isNotEmpty && _name != 'Torrent Download' ? _name : null,
      torrentOnlyFiles: onlyFiles,
    );
    if (DownloadLaunchPolicy.shouldShowProgressDialogAfterStart &&
        uiId > 0 &&
        rootCtx.mounted) {
      DownloadProgressDialog.show(
        rootCtx,
        controller: widget.controller,
        uiId: uiId,
        onOpenMainWindow: widget.onOpenMainWindow,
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
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const LinearProgressIndicator(),
                  const SizedBox(height: 12),
                  Text(
                    _stageMsg,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Stage: $_stage${_peers > 0 ? '  •  $_peers peers' : ''}  •  Elapsed: ${_elapsedSecs}s',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (_elapsedSecs >= 8) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Waiting for active peers to share metadata (low-seed magnets can take longer). You can retry or start directly in the Downloads queue.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                  if (_isMagnet) ...[
                    const SizedBox(height: 8),
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      value: _allowPublicTrackers,
                      onChanged: (v) {
                        setState(() => _allowPublicTrackers = v ?? false);
                      },
                      title: const Text(
                        'Assist public magnets with extra public trackers (opt-in)',
                        style: TextStyle(fontSize: 12),
                      ),
                      subtitle: const Text(
                        'Applied only to confirmed public torrents; private and unresolved magnets stay on original trackers (BEP 27).',
                        style: TextStyle(fontSize: 11),
                      ),
                    ),
                  ],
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
                        'You can retry inspection or start the torrent directly so it fetches metadata in the Downloads queue.',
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
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          if (_isPrivate)
                            const Chip(
                              visualDensity: VisualDensity.compact,
                              avatar: Icon(Icons.lock_outline, size: 15),
                              label: Text('Private Torrent (BEP 27 — DHT Off)'),
                            ),
                          if (_fromCache)
                            const Chip(
                              visualDensity: VisualDensity.compact,
                              avatar: Icon(Icons.bolt_rounded, size: 15),
                              label: Text('Loaded from Cache'),
                            ),
                        ],
                      ),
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
          onPressed: _cancelAndClose,
          child: const Text('Cancel'),
        ),
        if (_loading && _elapsedSecs >= 15) ...[
          OutlinedButton.icon(
            onPressed: _inspect,
            icon: const Icon(Icons.refresh, size: 17),
            label: const Text('Retry'),
          ),
          FilledButton.tonalIcon(
            onPressed: () => _start(),
            icon: const Icon(Icons.download_rounded, size: 17),
            label: const Text('Start Now'),
          ),
        ] else if (!_loading && _error != null) ...[
          OutlinedButton.icon(
            onPressed: _inspect,
            icon: const Icon(Icons.refresh, size: 17),
            label: const Text('Retry'),
          ),
          FilledButton.icon(
            onPressed: () => _start(),
            icon: const Icon(Icons.download_rounded),
            label: const Text('Start Full Torrent'),
          ),
        ] else if (!_loading)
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
