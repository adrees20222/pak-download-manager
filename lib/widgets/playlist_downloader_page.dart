import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/models/playlist_session.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/scheduler_dialog.dart';

/// Dedicated Playlist Downloader with clean default UI,
/// expandable "More options" (Pro engine always active), lazy list rendering,
/// chunked durable batch enqueue, and session persistence.
class PlaylistDownloaderPage extends StatefulWidget {
  final DownloadController controller;
  final String? initialUrl;
  final ValueChanged<int>? onOpenMainWindow;
  final bool embedded;
  final VoidCallback? onViewDownloads;

  const PlaylistDownloaderPage({
    super.key,
    required this.controller,
    this.initialUrl,
    this.onOpenMainWindow,
    this.embedded = false,
    this.onViewDownloads,
  });

  static Future<void> open(
    BuildContext context, {
    required DownloadController controller,
    String? initialUrl,
    ValueChanged<int>? onOpenMainWindow,
  }) {
    return Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlaylistDownloaderPage(
          controller: controller,
          initialUrl: initialUrl,
          onOpenMainWindow: onOpenMainWindow,
        ),
      ),
    );
  }

  @override
  State<PlaylistDownloaderPage> createState() => _PlaylistDownloaderPageState();
}

class _PlaylistDownloaderPageState extends State<PlaylistDownloaderPage> {
  late final TextEditingController _urlCtrl;
  final _searchCtrl = TextEditingController();
  final _fromCtrl = TextEditingController(text: '1');
  final _toCtrl = TextEditingController();
  final _templateCtrl = TextEditingController(text: '{index} - {title}');

  bool _loading = false;
  String? _error;
  PlaylistSession? _session;
  String _search = '';
  bool _moreOptionsExpanded = false;
  bool _enqueuing = false;
  bool _probingSizes = false;
  int _estimatedSelectedBytes = 0;
  final Map<String, int> _probedItemBytes = {};
  String? _batchBanner;

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController(text: widget.initialUrl ?? '');
    if (widget.initialUrl != null && widget.initialUrl!.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _inspect());
    } else {
      _restoreSession();
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _searchCtrl.dispose();
    _fromCtrl.dispose();
    _toCtrl.dispose();
    _templateCtrl.dispose();
    super.dispose();
  }

  Future<File> _sessionFile() async {
    final base = await AppProfile.supportDirectory();
    return File('${base.path}${Platform.pathSeparator}playlist_session.json');
  }

  Future<void> _restoreSession() async {
    final file = await _sessionFile();
    final loaded = await PlaylistSession.loadFromFile(file);
    if (!mounted || loaded == null) return;
    setState(() {
      _session = loaded;
      _urlCtrl.text = loaded.playlistUrl;
      _templateCtrl.text = loaded.filenameTemplate;
      _toCtrl.text = loaded.items.isNotEmpty ? '${loaded.items.length}' : '';
    });
  }

  Future<void> _persistSession() async {
    final s = _session;
    if (s == null) return;
    final file = await _sessionFile();
    await s.saveToFile(file);
  }

  Future<void> _clearSession() async {
    _urlCtrl.clear();
    setState(() {
      _session = null;
      _error = null;
      _batchBanner = null;
      _estimatedSelectedBytes = 0;
      _probedItemBytes.clear();
      _toCtrl.clear();
    });
    try {
      final file = await _sessionFile();
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  bool _isAlreadyDownloaded(PlaylistSessionItem item) {
    final vid = item.identity.sourceVideoId;
    if (vid.isEmpty) return false;
    return widget.controller.items.any((it) =>
        it.status == DownloadItemStatus.completed &&
        (it.videoId == vid ||
            it.url.contains(vid) ||
            (it.sourcePageUrl?.contains(vid) ?? false)));
  }

  bool _isAlreadyQueued(PlaylistSessionItem item) {
    final vid = item.identity.sourceVideoId;
    if (vid.isEmpty) return false;
    return widget.controller.items.any((it) =>
        it.status != DownloadItemStatus.completed &&
        it.status != DownloadItemStatus.failed &&
        (it.videoId == vid || it.url.contains(vid)));
  }

  Future<void> _inspect({bool singleVideoOnly = false}) async {
    var rawUrl = _urlCtrl.text.trim();
    if (rawUrl.isEmpty) return;
    if (singleVideoOnly) {
      final uri = Uri.tryParse(rawUrl);
      if (uri != null && uri.queryParameters.containsKey('v')) {
        rawUrl = 'https://www.youtube.com/watch?v=${uri.queryParameters['v']}';
      }
    }

    setState(() {
      _loading = true;
      _error = null;
      _batchBanner = null;
    });

    try {
      final res = await MediaService.inspectUrl(
        rawUrl,
        forcePlaylist: !singleVideoOnly && rawUrl.contains('list='),
      );
      if (!mounted) return;

      final uri = Uri.tryParse(rawUrl);
      final listId = uri?.queryParameters['list'] ?? '';
      final items = <PlaylistSessionItem>[];

      if (res.isPlaylist) {
        for (var i = 0; i < res.playlistEntries.length; i++) {
          final e = res.playlistEntries[i];
          final avail = e.availability.isConfirmedBlocked
              ? PlaylistAvailabilityExt.fromError(e.availability.label)
              : PlaylistAvailabilityState.available;
          items.add(
            PlaylistSessionItem(
              index: i + 1,
              title: e.title,
              url: e.url,
              durationSeconds: e.durationSeconds,
              thumbnailUrl: e.thumbnailUrl,
              identity: PlaylistItemIdentity(
                sourcePlatform: 'youtube',
                playlistId: listId,
                sourceVideoId: e.videoId,
                playlistItemId: '${i + 1}',
                formatProfile: 'mp4_best',
              ),
              availability: avail,
              availabilityDetail: e.availability.label,
              selected: !avail.isBlocked,
            ),
          );
        }
      } else {
        final vid = uri?.queryParameters['v'] ?? '';
        items.add(
          PlaylistSessionItem(
            index: 1,
            title: res.title,
            url: rawUrl,
            identity: PlaylistItemIdentity(
              sourcePlatform: 'youtube',
              playlistId: '',
              sourceVideoId: vid,
              playlistItemId: '1',
              formatProfile: 'mp4_best',
            ),
            selected: true,
          ),
        );
      }

      final nextSession = PlaylistSession(
        playlistUrl: rawUrl,
        playlistId: listId,
        title: res.title,
        channelName: res.channelName,
        items: items,
      );
      setState(() {
        _loading = false;
        _session = nextSession;
        _fromCtrl.text = '1';
        _toCtrl.text = items.length.toString();
      });
      await _persistSession();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Inspection failed: $e';
      });
    }
  }

  List<PlaylistSessionItem> _filteredItems(PlaylistSession s) {
    if (_search.isEmpty) return s.items;
    return s.items
        .where((it) => it.title.toLowerCase().contains(_search))
        .toList();
  }

  void _applyRangeSelection() {
    final s = _session;
    if (s == null) return;
    final from = int.tryParse(_fromCtrl.text.trim()) ?? 1;
    final to = int.tryParse(_toCtrl.text.trim()) ?? s.items.length;
    final lo = from < to ? from : to;
    final hi = from < to ? to : from;
    final visibleIds = _filteredItems(s).map((e) => e.index).toSet();

    final updated = s.items.map((it) {
      final inRange = visibleIds.contains(it.index) &&
          it.index >= lo &&
          it.index <= hi &&
          !it.availability.isBlocked;
      return it.copyWith(selected: inRange);
    }).toList();
    setState(() => _session = s.copyWith(items: updated));
    _persistSession();
  }

  String _formatDuration(int? secs) {
    if (secs == null || secs <= 0) return '--:--';
    final h = secs ~/ 3600;
    final m = (secs % 3600) ~/ 60;
    final s = secs % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String _ytDlpFormatFor(PlaylistSession s, {String? override}) {
    final mode = override ?? (s.isAudioMode ? s.audioFormat : s.videoQuality);
    if (mode == 'm4a') return 'bestaudio[ext=m4a]/bestaudio';
    if (mode == 'mp3') return 'bestaudio/best';
    return switch (mode) {
      '2160' => 'bestvideo[height<=2160]+bestaudio/best[height<=2160]',
      '1440' => 'bestvideo[height<=1440]+bestaudio/best[height<=1440]',
      '1080' => 'bestvideo[height<=1080]+bestaudio/best[height<=1080]',
      '720' => 'bestvideo[height<=720]+bestaudio/best[height<=720]',
      '480' => 'bestvideo[height<=480]+bestaudio/best[height<=480]',
      '360' => 'bestvideo[height<=360]+bestaudio/best[height<=360]',
      _ => 'bv*+ba/b',
    };
  }

  Future<void> _probeSelectedSizes() async {
    final s = _session;
    if (s == null || _probingSizes) return;
    final selected = s.items
        .where((it) => it.selected && !it.availability.isBlocked)
        .toList();
    if (selected.isEmpty) return;

    setState(() {
      _probingSizes = true;
      _estimatedSelectedBytes = 0;
    });

    const maxConcurrent = 3;
    var idx = 0;
    Future<void> worker() async {
      while (idx < selected.length && mounted) {
        final item = selected[idx++];
        final cached = _probedItemBytes[item.url];
        if (cached != null) {
          if (mounted) {
            setState(() => _estimatedSelectedBytes += cached);
          }
          continue;
        }
        try {
          final res = await MediaService.inspectUrl(item.url);
          final int bytes = res.formats.isNotEmpty
              ? (res.formats.first.sizeBytes ?? 0)
              : 0;
          if (bytes > 0) {
            _probedItemBytes[item.url] = bytes;
            if (mounted) {
              setState(() => _estimatedSelectedBytes += bytes);
            }
          }
        } catch (_) {}
      }
    }

    await Future.wait(List.generate(maxConcurrent, (_) => worker()));
    if (mounted) setState(() => _probingSizes = false);
  }

  Future<void> _downloadSelected({bool schedulePaused = false}) async {
    final s = _session;
    if (s == null || _enqueuing) return;
    final candidates = s.items.where((it) {
      if (!it.selected || it.availability.isBlocked) return false;
      if (s.skipDuplicates &&
          (_isAlreadyDownloaded(it) || _isAlreadyQueued(it))) {
        return false;
      }
      return true;
    }).toList();
    if (candidates.isEmpty) {
      setState(() => _batchBanner = 'No new items selected to download.');
      return;
    }

    setState(() {
      _enqueuing = true;
      _batchBanner = null;
    });

    final ext = s.isAudioMode ? s.audioFormat : s.videoContainer;
    final safeFolder = s.useSubfolder
        ? s.title.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim()
        : '';
    final targetDir = safeFolder.isNotEmpty
        ? '${widget.controller.defaultSaveDir}${Platform.pathSeparator}$safeFolder'
        : null;

    final entries = candidates.map((it) {
      final numStr = it.index.toString().padLeft(2, '0');
      final cleanTitle =
          it.title.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim();
      final name = s.numberPrefix ? '$numStr - $cleanTitle.$ext' : '$cleanTitle.$ext';
      return {
        'url': it.url,
        'filename': name,
        'ytDlpFormat': _ytDlpFormatFor(s, override: it.formatOverride),
        'sourcePageUrl': it.url,
        'videoId': it.identity.sourceVideoId,
        'playlistId': s.playlistId,
        'playlistTitle': s.title,
        'audioOnly': s.isAudioMode,
        'embedSubtitles': s.embedSubtitles,
        'embedAudioTags': s.embedAudioTags,
        'convertToMp3': s.isAudioMode && s.audioFormat == 'mp3',
      };
    }).toList();

    final chunks = PlaylistSession.chunkItems(entries, chunkSize: 50);
    var acceptedTotal = 0;
    for (var c = 0; c < chunks.length; c++) {
      final res = await widget.controller.addDownloadsBatchDurable(
        batchKey: 'pl_${s.playlistId}_${DateTime.now().millisecondsSinceEpoch}_$c',
        entries: chunks[c],
        saveDir: targetDir,
        startPaused: schedulePaused,
        maxParallelOverride: s.concurrency,
      );
      acceptedTotal += res.acceptedIds.length;
    }

    if (!mounted) return;
    setState(() {
      _enqueuing = false;
      _batchBanner = schedulePaused
          ? 'Scheduled $acceptedTotal video(s) (paused until Scheduler runs).'
          : 'Queued $acceptedTotal video(s) into PakDM Downloads.';
    });
    await _persistSession();
    if (schedulePaused && mounted) {
      await SchedulerDialog.show(context, widget.controller);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _session;
    final filtered = s == null ? const <PlaylistSessionItem>[] : _filteredItems(s);
    final selectedCount =
        s?.items.where((e) => e.selected && !e.availability.isBlocked).length ?? 0;
    final failedMetaCount = s?.items
            .where((e) =>
                e.availability == PlaylistAvailabilityState.metadataFailed)
            .length ??
        0;

    final content = Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.embedded) ...[
            Row(
              children: [
                const Icon(Icons.playlist_play_rounded),
                const SizedBox(width: 8),
                Text(
                  'Playlist Downloader',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const Spacer(),
                if (s != null && s.items.isNotEmpty)
                  TextButton.icon(
                    onPressed: () {
                      final dir = widget.controller.defaultSaveDir;
                      if (dir.isNotEmpty) OpenFilex.open(dir);
                    },
                    icon: const Icon(Icons.folder_open_outlined),
                    label: const Text('Open Folder'),
                  ),
              ],
            ),
            const SizedBox(height: 10),
          ],
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _urlCtrl,
                    enabled: !_loading,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      labelText: 'Paste YouTube Playlist or Channel URL',
                      hintText: 'https://www.youtube.com/playlist?list=...',
                      isDense: true,
                      border: const OutlineInputBorder(),
                      suffixIcon: (_urlCtrl.text.isNotEmpty || _session != null)
                          ? IconButton(
                              tooltip: 'Clear playlist',
                              icon: const Icon(Icons.clear_rounded),
                              onPressed: _loading ? null : _clearSession,
                            )
                          : null,
                    ),
                    onSubmitted: (_) => _inspect(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _loading ? null : () => _inspect(),
                  icon: const Icon(Icons.playlist_play_rounded),
                  label: const Text('Fetch Playlist'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Download only content you own or have permission to save.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (_loading) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            if (_batchBanner != null) ...[
              const SizedBox(height: 8),
              MaterialBanner(
                content: Text(_batchBanner!),
                actions: [
                  TextButton(
                    onPressed: () {
                      if (widget.embedded) {
                        widget.onViewDownloads?.call();
                      } else {
                        Navigator.of(context).pop();
                      }
                    },
                    child: const Text('View Downloads'),
                  ),
                ],
              ),
            ],
            if (s != null) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Chip(
                    avatar: const Icon(Icons.playlist_add_check, size: 18),
                    label: Text(
                      s.items.length > 1
                          ? 'Playlist detected — ${s.items.length} videos'
                          : s.title,
                    ),
                  ),
                  if (s.playlistUrl.contains('watch?v=') &&
                      s.playlistUrl.contains('list='))
                    OutlinedButton(
                      onPressed: _loading
                          ? null
                          : () => _inspect(singleVideoOnly: true),
                      child: const Text('Download current video only'),
                    ),
                  if (failedMetaCount > 0)
                    OutlinedButton.icon(
                      onPressed: _loading ? null : () => _inspect(),
                      icon: const Icon(Icons.refresh, size: 18),
                      label: Text('Retry metadata ($failedMetaCount)'),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(
                        value: false,
                        icon: Icon(Icons.movie_outlined),
                        label: Text('Video (MP4)'),
                      ),
                      ButtonSegment(
                        value: true,
                        icon: Icon(Icons.audiotrack_outlined),
                        label: Text('Audio (M4A)'),
                      ),
                    ],
                    selected: {s.isAudioMode},
                    onSelectionChanged: (sel) {
                      setState(() {
                        _session = s.copyWith(isAudioMode: sel.first);
                      });
                      _persistSession();
                    },
                  ),
                  FilterChip(
                    label: const Text('Subfolder'),
                    selected: s.useSubfolder,
                    onSelected: (v) {
                      setState(() => _session = s.copyWith(useSubfolder: v));
                      _persistSession();
                    },
                  ),
                  FilterChip(
                    label: const Text('01 - Numbering'),
                    selected: s.numberPrefix,
                    onSelected: (v) {
                      setState(() => _session = s.copyWith(numberPrefix: v));
                      _persistSession();
                    },
                  ),
                  FilterChip(
                    label: const Text('Skip downloaded'),
                    selected: s.skipDuplicates,
                    onSelected: (v) {
                      setState(() => _session = s.copyWith(skipDuplicates: v));
                      _persistSession();
                    },
                  ),
                  TextButton.icon(
                    onPressed: () => setState(
                      () => _moreOptionsExpanded = !_moreOptionsExpanded,
                    ),
                    icon: Icon(_moreOptionsExpanded
                        ? Icons.expand_less
                        : Icons.expand_more),
                    label: const Text('More options'),
                  ),
                ],
              ),
              if (_moreOptionsExpanded) ...[
                const SizedBox(height: 8),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (!s.isAudioMode)
                          DropdownButton<String>(
                            value: s.videoQuality,
                            items: const [
                              DropdownMenuItem(
                                  value: 'best', child: Text('Best MP4')),
                              DropdownMenuItem(
                                  value: '2160', child: Text('4K (2160p)')),
                              DropdownMenuItem(
                                  value: '1440', child: Text('1440p QHD')),
                              DropdownMenuItem(
                                  value: '1080', child: Text('1080p HD')),
                              DropdownMenuItem(
                                  value: '720', child: Text('720p HD')),
                              DropdownMenuItem(
                                  value: '480', child: Text('480p')),
                              DropdownMenuItem(
                                  value: '360', child: Text('360p')),
                            ],
                            onChanged: (v) {
                              if (v != null) {
                                setState(
                                    () => _session = s.copyWith(videoQuality: v));
                                _persistSession();
                              }
                            },
                          )
                        else
                          DropdownButton<String>(
                            value: s.audioFormat,
                            items: const [
                              DropdownMenuItem(
                                  value: 'm4a',
                                  child: Text('M4A (Fast, Recommended)')),
                              DropdownMenuItem(
                                  value: 'mp3',
                                  child: Text('MP3 (FFmpeg Convert)')),
                            ],
                            onChanged: (v) {
                              if (v != null) {
                                setState(
                                    () => _session = s.copyWith(audioFormat: v));
                                _persistSession();
                              }
                            },
                          ),
                        FilterChip(
                          label: const Text('Subtitles (if available)'),
                          selected: s.embedSubtitles,
                          onSelected: (v) {
                            setState(
                                () => _session = s.copyWith(embedSubtitles: v));
                            _persistSession();
                          },
                        ),
                        FilterChip(
                          label: const Text('Audio Tags/Cover'),
                          selected: s.embedAudioTags,
                          onSelected: (v) {
                            setState(
                                () => _session = s.copyWith(embedAudioTags: v));
                            _persistSession();
                          },
                        ),
                        DropdownButton<int>(
                          value: s.concurrency,
                          items: const [
                            DropdownMenuItem(
                                value: 1, child: Text('Parallel: 1')),
                            DropdownMenuItem(
                                value: 2, child: Text('Parallel: 2 (Safe)')),
                            DropdownMenuItem(
                                value: 3, child: Text('Parallel: 3')),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              setState(
                                  () => _session = s.copyWith(concurrency: v));
                              _persistSession();
                            }
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: 220,
                    child: TextField(
                      controller: _searchCtrl,
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search, size: 18),
                        hintText: 'Search playlist...',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      onChanged: (v) =>
                          setState(() => _search = v.trim().toLowerCase()),
                    ),
                  ),
                  SizedBox(
                    width: 68,
                    child: TextField(
                      controller: _fromCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'From #',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 68,
                    child: TextField(
                      controller: _toCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'To #',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  OutlinedButton(
                    onPressed: _applyRangeSelection,
                    child: const Text('Apply Range'),
                  ),
                  TextButton(
                    onPressed: () {
                      final updated = s.items
                          .map((it) => it.copyWith(
                              selected: !it.availability.isBlocked))
                          .toList();
                      setState(() => _session = s.copyWith(items: updated));
                      _persistSession();
                    },
                    child: const Text('Select All'),
                  ),
                  TextButton(
                    onPressed: () {
                      final updated = s.items
                          .map((it) => it.copyWith(
                                selected: !it.availability.isBlocked &&
                                    !_isAlreadyDownloaded(it) &&
                                    !_isAlreadyQueued(it),
                              ))
                          .toList();
                      setState(() => _session = s.copyWith(items: updated));
                      _persistSession();
                    },
                    child: const Text('Select New'),
                  ),
                  TextButton(
                    onPressed: () {
                      final updated = s.items
                          .map((it) => it.copyWith(
                                selected: !it.availability.isBlocked &&
                                    !it.selected,
                              ))
                          .toList();
                      setState(() => _session = s.copyWith(items: updated));
                      _persistSession();
                    },
                    child: const Text('Invert'),
                  ),
                  TextButton(
                    onPressed: () {
                      final updated = s.items
                          .map((it) => it.copyWith(selected: false))
                          .toList();
                      setState(() => _session = s.copyWith(items: updated));
                      _persistSession();
                    },
                    child: const Text('Deselect'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: ListView.builder(
                  itemCount: filtered.length,
                  itemBuilder: (context, idx) {
                    final item = filtered[idx];
                    final done = _isAlreadyDownloaded(item);
                    final queued = _isAlreadyQueued(item);
                    final blocked = item.availability.isBlocked;
                    return CheckboxListTile(
                      dense: true,
                      value: item.selected && !blocked,
                      enabled: !blocked,
                      secondary: Text(
                        item.index.toString().padLeft(2, '0'),
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      title: Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        blocked
                            ? item.availability.badgeLabel
                            : done
                                ? 'Already downloaded · ${_formatDuration(item.durationSeconds)}'
                                : queued
                                    ? 'Already queued · ${_formatDuration(item.durationSeconds)}'
                                    : _formatDuration(item.durationSeconds),
                      ),
                      onChanged: (val) {
                        final updated = s.items
                            .map((it) => it.index == item.index
                                ? it.copyWith(selected: val == true)
                                : it)
                            .toList();
                        setState(() => _session = s.copyWith(items: updated));
                        _persistSession();
                      },
                    );
                  },
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OutlinedButton.icon(
                        onPressed: (selectedCount == 0 || _probingSizes)
                            ? null
                            : _probeSelectedSizes,
                        icon: _probingSizes
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.data_usage_rounded, size: 16),
                        label: Text(
                          _probingSizes
                              ? 'Checking sizes...'
                              : _estimatedSelectedBytes > 0
                                  ? 'Est. ${DownloadItem.formatBytes(_estimatedSelectedBytes)}'
                                  : 'Estimate Size',
                        ),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OutlinedButton.icon(
                        onPressed: (selectedCount == 0 || _enqueuing)
                            ? null
                            : () => _downloadSelected(schedulePaused: true),
                        icon: const Icon(Icons.schedule, size: 18),
                        label: const Text('Add to Scheduler'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: (selectedCount == 0 || _enqueuing)
                            ? null
                            : () => _downloadSelected(schedulePaused: false),
                        icon: const Icon(Icons.download_rounded),
                        label: Text(
                          _enqueuing
                              ? 'Adding...'
                              : 'Start Download ($selectedCount)',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ],
        ),
      );
    if (widget.embedded) return content;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Playlist Downloader'),
        actions: [
          if (s != null && s.items.isNotEmpty)
            TextButton.icon(
              onPressed: () {
                final dir = widget.controller.defaultSaveDir;
                if (dir.isNotEmpty) OpenFilex.open(dir);
              },
              icon: const Icon(Icons.folder_open_outlined),
              label: const Text('Open Folder'),
            ),
        ],
      ),
      body: content,
    );
  }
}
