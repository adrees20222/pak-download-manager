import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';

/// Dedicated Torrent Downloader workspace accessible from the Tools sidebar.
/// Supports magnet URIs, local `.torrent` files (Windows file dialog & Android SAF),
/// 30s magnet inspection with Cancel/Retry, BEP-27 private protection,
/// durable file selection (`torrentOnlyFiles`), and live active/completed torrents.
class TorrentDownloaderPage extends StatefulWidget {
  const TorrentDownloaderPage({
    super.key,
    required this.controller,
    this.embedded = true,
    this.onViewDownloads,
  });

  final DownloadController controller;
  final bool embedded;
  final VoidCallback? onViewDownloads;

  @override
  State<TorrentDownloaderPage> createState() => _TorrentDownloaderPageState();
}

class _TorrentDownloaderPageState extends State<TorrentDownloaderPage> {
  static const _shareChannel = MethodChannel('com.pakdm/share');

  final TextEditingController _sourceCtrl = TextEditingController();
  late final TextEditingController _saveDirCtrl;

  bool _inspecting = false;
  bool _submitting = false;
  String? _error;
  String _name = 'Torrent Download';
  bool _isPrivate = false;
  bool _fromCache = false;
  bool _allowPublicTrackers = false;
  String _stage = 'idle';
  String _stageMsg = '';
  int _peers = 0;
  int _elapsedSecs = 0;
  int _elapsedMs = 0;
  int _inspectId = 0;
  Timer? _pollTimer;
  List<Map<String, dynamic>> _files = const [];
  final Set<int> _selected = <int>{};

  @override
  void initState() {
    super.initState();
    _saveDirCtrl = TextEditingController(
      text: widget.controller.defaultSaveDir,
    );
    _allowPublicTrackers = widget.controller.torrentPublicTrackersOptIn;
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    if (_inspecting && _inspectId > 0) {
      widget.controller.cancelTorrentInspect(_inspectId);
    }
    _sourceCtrl.dispose();
    _saveDirCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickTorrentFile() async {
    try {
      String? picked;
      if (Platform.isWindows) {
        final res = await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          "Add-Type -AssemblyName System.Windows.Forms; "
              "\$d = New-Object System.Windows.Forms.OpenFileDialog; "
              "\$d.Filter = 'Torrent files (*.torrent)|*.torrent|All files (*.*)|*.*'; "
              "if (\$d.ShowDialog() -eq 'OK') { \$d.FileName }",
        ]);
        if (res.exitCode == 0) {
          final out = res.stdout.toString().trim();
          if (out.isNotEmpty) picked = out;
        }
      } else if (Platform.isAndroid) {
        picked = await _shareChannel.invokeMethod<String>('pickTorrentFile');
      }
      if (picked != null && picked.trim().isNotEmpty && mounted) {
        _sourceCtrl.text = picked.trim();
        await _inspect();
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'Could not open .torrent picker: $e');
      }
    }
  }

  Future<void> _inspect() async {
    final src = _sourceCtrl.text.trim();
    if (src.isEmpty) return;
    _pollTimer?.cancel();
    _pollTimer = null;
    if (_inspectId > 0) {
      widget.controller.cancelTorrentInspect(_inspectId);
    }
    final id = widget.controller.allocateInspectId();
    final isMagnet = src.toLowerCase().startsWith('magnet:');

    setState(() {
      _inspectId = id;
      _inspecting = true;
      _error = null;
      _files = const [];
      _selected.clear();
      _isPrivate = false;
      _elapsedSecs = 0;
      _elapsedMs = 0;
      _peers = 0;
      _stage = 'validating';
      _stageMsg = isMagnet
          ? 'Contacting peers & DHT for magnet metadata (30s timeout)...'
          : 'Reading .torrent metadata...';
    });

    _pollTimer = Timer.periodic(const Duration(milliseconds: 400), (_) {
      if (!mounted || !_inspecting || _inspectId != id) return;
      _elapsedMs += 400;
      final polled = widget.controller.pollTorrentInspectStatus(id);
      final st = polled['status'];
      setState(() {
        _elapsedSecs = _elapsedMs ~/ 1000;
        if (st is Map) {
          _stage = (st['stage'] ?? _stage).toString();
          _stageMsg = (st['message'] ?? _stageMsg).toString();
          _peers = (st['peers'] as num?)?.toInt() ?? _peers;
        }
      });
    });

    try {
      final res = await widget.controller.inspectTorrent(
        src,
        allowPublicTrackers: _isPrivate ? false : _allowPublicTrackers,
        timeoutSecs: 30,
        inspectId: id,
      );
      if (!mounted || _inspectId != id) return;
      _pollTimer?.cancel();
      if (res['ok'] == true && res['info'] is Map) {
        final info = Map<String, dynamic>.from(res['info'] as Map);
        final rawFiles = (info['files'] as List? ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        setState(() {
          _inspecting = false;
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
          _inspecting = false;
          _error = (res['error'] ?? 'Could not fetch torrent metadata.')
              .toString();
        });
      }
    } catch (e) {
      if (!mounted || _inspectId != id) return;
      _pollTimer?.cancel();
      setState(() {
        _inspecting = false;
        _error = e.toString();
      });
    }
  }

  void _cancelInspect() {
    _pollTimer?.cancel();
    if (_inspecting && _inspectId > 0) {
      widget.controller.cancelTorrentInspect(_inspectId);
    }
    setState(() {
      _inspecting = false;
      _stageMsg = 'Inspection cancelled.';
    });
  }

  Future<void> _enqueue({required bool startPaused}) async {
    final src = _sourceCtrl.text.trim();
    if (src.isEmpty || _submitting) return;
    setState(() => _submitting = true);
    try {
      final onlyFiles = _files.isNotEmpty && _selected.length < _files.length
          ? (_selected.toList()..sort())
          : null;
      final dir = _saveDirCtrl.text.trim();
      final uiId = await widget.controller.addDownloadDurable(
        url: src,
        filename: _name.isNotEmpty && _name != 'Torrent Download' ? _name : null,
        saveDir: dir.isNotEmpty ? dir : null,
        torrentOnlyFiles: onlyFiles,
        startPaused: startPaused,
      );
      if (!mounted) return;
      setState(() {
        _submitting = false;
        if (uiId > 0) {
          _sourceCtrl.clear();
          _files = const [];
          _selected.clear();
        }
      });
      if (uiId > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              startPaused
                  ? 'Torrent added paused to queue.'
                  : 'Torrent started in Downloads queue.',
            ),
            action: widget.onViewDownloads != null
                ? SnackBarAction(
                    label: 'View',
                    onPressed: widget.onViewDownloads!,
                  )
                : null,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = 'Failed to add torrent: $e';
        });
      }
    }
  }

  Future<void> _confirmDeleteTorrent(DownloadItem item) async {
    var deleteFiles = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Remove Torrent?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.filename,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: deleteFiles,
                title: const Text('Also delete downloaded files from disk'),
                onChanged: (v) => setDlg(() => deleteFiles = v ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Remove'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      widget.controller.removeItem(item, deleteFileFromDisk: deleteFiles);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final totalSelectedBytes = _files
        .where((f) => _selected.contains((f['index'] as num).toInt()))
        .fold<int>(0, (acc, f) => acc + ((f['length'] as num?)?.toInt() ?? 0));

    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final torrents = widget.controller.items
            .where((i) =>
                i.taskKind == TaskKind.torrent ||
                i.url.toLowerCase().startsWith('magnet:') ||
                i.url.toLowerCase().endsWith('.torrent'))
            .toList();
        return CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.hub_outlined),
                        const SizedBox(width: 8),
                        Text(
                          'Torrent Downloader',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        const Spacer(),
                        if (widget.controller.defaultSaveDir.isNotEmpty)
                          TextButton.icon(
                            onPressed: () =>
                                OpenFilex.open(widget.controller.defaultSaveDir),
                            icon: const Icon(Icons.folder_open_outlined,
                                size: 18),
                            label: const Text('Open Folder'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _sourceCtrl,
                            enabled: !_inspecting,
                            decoration: InputDecoration(
                              labelText: 'Magnet Link or .torrent File Path',
                              hintText: 'magnet:?xt=urn:btih:...',
                              isDense: true,
                              border: const OutlineInputBorder(),
                              suffixIcon: _sourceCtrl.text.isNotEmpty
                                  ? IconButton(
                                      icon: const Icon(Icons.clear_rounded),
                                      onPressed: _inspecting
                                          ? null
                                          : () => setState(
                                              () => _sourceCtrl.clear()),
                                    )
                                  : null,
                            ),
                            onChanged: (_) => setState(() {}),
                            onSubmitted: (_) => _inspect(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          onPressed: _inspecting ? null : _pickTorrentFile,
                          icon: const Icon(Icons.file_open_outlined, size: 18),
                          label: const Text('Browse'),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.icon(
                          onPressed:
                              _inspecting || _sourceCtrl.text.trim().isEmpty
                                  ? null
                                  : _inspect,
                          icon: const Icon(Icons.search_rounded, size: 18),
                          label: const Text('Inspect'),
                        ),
                      ],
                    ),
                    if (_inspecting) ...[
                      const SizedBox(height: 12),
                      const LinearProgressIndicator(),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '$_stageMsg (${_elapsedSecs}s • $_peers peers)',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          TextButton(
                            onPressed: _cancelInspect,
                            child: const Text('Cancel'),
                          ),
                        ],
                      ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: cs.errorContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                _error!,
                                style: TextStyle(color: cs.onErrorContainer),
                              ),
                            ),
                            TextButton(
                              onPressed: _inspect,
                              child: const Text('Retry'),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (_files.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    _name,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 15,
                                    ),
                                  ),
                                  if (_isPrivate)
                                    Chip(
                                      visualDensity: VisualDensity.compact,
                                      avatar: const Icon(Icons.lock_outline,
                                          size: 14),
                                      label: const Text(
                                          'BEP-27 Private (DHT/PEX Off)'),
                                    ),
                                  if (_fromCache)
                                    const Chip(
                                      visualDensity: VisualDensity.compact,
                                      label: Text('Cached Metadata'),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: [
                                  Text(
                                    '${_selected.length}/${_files.length} files • ${DownloadItem.formatBytes(totalSelectedBytes)}',
                                    style: const TextStyle(fontSize: 12.5),
                                  ),
                                  const Spacer(),
                                  TextButton(
                                    onPressed: () => setState(() {
                                      _selected.addAll(_files.map(
                                          (f) => (f['index'] as num).toInt()));
                                    }),
                                    child: const Text('Select All'),
                                  ),
                                  TextButton(
                                    onPressed: () =>
                                        setState(_selected.clear),
                                    child: const Text('Deselect All'),
                                  ),
                                ],
                              ),
                              ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxHeight: 240),
                                child: ListView.builder(
                                  shrinkWrap: true,
                                  itemCount: _files.length,
                                  itemBuilder: (_, idx) {
                                    final f = _files[idx];
                                    final fIdx = (f['index'] as num).toInt();
                                    final fName =
                                        (f['name'] ?? 'file_$fIdx').toString();
                                    final fLen =
                                        (f['length'] as num?)?.toInt() ?? 0;
                                    return CheckboxListTile(
                                      dense: true,
                                      contentPadding: EdgeInsets.zero,
                                      value: _selected.contains(fIdx),
                                      title: Text(
                                        fName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 12.5),
                                      ),
                                      subtitle: Text(
                                        DownloadItem.formatBytes(fLen),
                                        style: const TextStyle(fontSize: 11),
                                      ),
                                      onChanged: (v) => setState(() {
                                        if (v == true) {
                                          _selected.add(fIdx);
                                        } else {
                                          _selected.remove(fIdx);
                                        }
                                      }),
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(height: 8),
                              TextField(
                                controller: _saveDirCtrl,
                                decoration: const InputDecoration(
                                  labelText: 'Save To Folder',
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                children: [
                                  OutlinedButton.icon(
                                    onPressed: _selected.isEmpty || _submitting
                                        ? null
                                        : () => _enqueue(startPaused: true),
                                    icon: const Icon(Icons.pause_rounded,
                                        size: 17),
                                    label: const Text('Add Paused'),
                                  ),
                                  FilledButton.icon(
                                    onPressed: _selected.isEmpty || _submitting
                                        ? null
                                        : () => _enqueue(startPaused: false),
                                    icon: const Icon(Icons.download_rounded,
                                        size: 17),
                                    label: Text(_submitting
                                        ? 'Adding...'
                                        : 'Start Download'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    Text(
                      'Torrents (${torrents.length})',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 6),
                  ],
                ),
              ),
            ),
            if (torrents.isEmpty)
              const SliverPadding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                sliver: SliverToBoxAdapter(
                  child: Text(
                    'No active or completed torrents yet. Paste a magnet link or browse a .torrent file above.',
                    style: TextStyle(fontSize: 12.5),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                sliver: SliverList.builder(
                  itemCount: torrents.length,
                  itemBuilder: (_, idx) {
                    final item = torrents[idx];
                    final isRunning =
                        item.status == DownloadItemStatus.running ||
                            item.status == DownloadItemStatus.queued;
                    final statusLabel = item.error ??
                        (item.status == DownloadItemStatus.running &&
                                item.speedBps > 0
                            ? 'Downloading • ${DownloadItem.formatBytes(item.speedBps)}/s'
                            : item.status.name);
                    return Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: ListTile(
                        leading: Icon(
                          item.status == DownloadItemStatus.completed
                              ? Icons.check_circle_rounded
                              : Icons.hub_outlined,
                        ),
                        title: Text(
                          item.filename,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${DownloadItem.formatBytes(item.downloadedBytes)} / ${item.totalBytes != null ? DownloadItem.formatBytes(item.totalBytes!) : 'Unknown'} • $statusLabel',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12),
                            ),
                            const SizedBox(height: 4),
                            LinearProgressIndicator(
                              value: (item.totalBytes ?? 0) > 0
                                  ? (item.downloadedBytes / item.totalBytes!)
                                      .clamp(0.0, 1.0)
                                  : null,
                            ),
                          ],
                        ),
                        trailing: Wrap(
                          spacing: 2,
                          children: [
                            IconButton(
                              tooltip: isRunning ? 'Pause' : 'Resume',
                              icon: Icon(isRunning
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded),
                              onPressed: () {
                                if (isRunning) {
                                  widget.controller.pauseOrCancel(item);
                                } else {
                                  widget.controller.resumeOrRetry(item);
                                }
                              },
                            ),
                            IconButton(
                              tooltip: 'Open Folder',
                              icon: const Icon(Icons.folder_open_outlined),
                              onPressed: () => OpenFilex.open(item.saveDir),
                            ),
                            IconButton(
                              tooltip: 'Remove',
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () => _confirmDeleteTorrent(item),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
  }
}
