import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/models/playlist_session.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/scheduler_dialog.dart';

/// Dedicated Playlist Downloader with clean default UI,
/// expandable "More options" (Pro engine always active), lazy list rendering,
/// chunked durable batch enqueue, and session persistence.
class PlaylistDownloaderPage extends StatefulWidget {
  final DownloadController controller;
  final String? initialUrl;
  final int inspectNonce;
  final ValueChanged<int>? onOpenMainWindow;
  final bool embedded;
  final VoidCallback? onViewDownloads;
  final VoidCallback? onFlowFinished;

  const PlaylistDownloaderPage({
    super.key,
    required this.controller,
    this.initialUrl,
    this.inspectNonce = 0,
    this.onOpenMainWindow,
    this.embedded = false,
    this.onViewDownloads,
    this.onFlowFinished,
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
  int _fetchGeneration = 0;
  int? _expectedCount;
  bool _partial = false;
  bool _rangeApplied = false;

  String? _error;
  PlaylistSession? _session;
  String _search = '';
  bool _moreOptionsExpanded = false;
  bool _enqueuing = false;
  bool _probingSizes = false;
  bool _hasSavedSession = false;
  int _probeGeneration = 0;
  final Map<String, ({int bytes, bool approx})> _probedItemSizes = {};
  String? _batchBanner;

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController(text: widget.initialUrl ?? '');
    if (widget.initialUrl != null && widget.initialUrl!.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _inspect());
    } else {
      _checkSavedSession();
    }
  }

  @override
  void didUpdateWidget(covariant PlaylistDownloaderPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextUrl = widget.initialUrl?.trim() ?? '';
    if (nextUrl.isNotEmpty &&
        (widget.inspectNonce != oldWidget.inspectNonce ||
            nextUrl != (oldWidget.initialUrl?.trim() ?? ''))) {
      _urlCtrl.text = nextUrl;
      WidgetsBinding.instance.addPostFrameCallback((_) => _inspect());
    }
  }

  @override
  void dispose() {
    _fetchGeneration++;
    _probeGeneration++;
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

  Future<void> _checkSavedSession() async {
    final file = await _sessionFile();
    final exists = await file.exists();
    if (mounted && exists) {
      setState(() => _hasSavedSession = true);
    }
  }

  Future<void> _restoreSession() async {
    final file = await _sessionFile();
    final loaded = await PlaylistSession.loadFromFile(file);
    if (!mounted || loaded == null) return;
    setState(() {
      _session = loaded;
      _hasSavedSession = false;
      _urlCtrl.text = loaded.playlistUrl;
      _templateCtrl.text = loaded.filenameTemplate;
      _toCtrl.text = loaded.items.isNotEmpty ? '${loaded.items.length}' : '';
    });
  }

  bool _sessionFromTab = false;
  Future<void> _persistSession() async {
    if (_sessionFromTab) return;
    final s = _session;
    if (s == null) return;
    final file = await _sessionFile();
    await s.saveToFile(file);
  }

  Future<void> _clearSession() async {
    _fetchGeneration++;
    _loading = false;
    _partial = false;
    _expectedCount = null;
    _probeGeneration++;
    _urlCtrl.clear();
    setState(() {
      _session = null;
      _error = null;
      _batchBanner = null;
      _probingSizes = false;
      _hasSavedSession = false;
      _probedItemSizes.clear();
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

  Future<void> _inspect({bool singleVideoOnly = false, bool openTab = false}) async {
    var rawUrl = _urlCtrl.text.trim();
    if (rawUrl.isEmpty) return;
    if (singleVideoOnly) {
      final uri = Uri.tryParse(rawUrl);
      if (uri != null && uri.queryParameters.containsKey('v')) {
        rawUrl = 'https://www.youtube.com/watch?v=${uri.queryParameters['v']}';
      }
    }

    final generation = ++_fetchGeneration;
    bool cancelled() => !mounted || generation != _fetchGeneration;
    final previous = _partial && _session?.playlistUrl == rawUrl ? _session : null;
    _probeGeneration++;
    setState(() {
      _probingSizes = false;
      _sessionFromTab = openTab;
      _session = previous;
      _expectedCount = null;
      _partial = false;
      if (previous == null) _rangeApplied = false;
      _loading = true;
      _error = null;
      _batchBanner = null;
    });

    try {
      final playlist = !singleVideoOnly && !openTab &&
          MediaService.classifyYouTubeUrl(rawUrl).playlistId?.isNotEmpty == true;
      if (playlist) {
        var received = 0;
        await for (final page in MediaService.playlistPages(rawUrl, cancelled: cancelled)) {
          if (cancelled()) return;
          _expectedCount ??= page.expectedCount;
          _partial |= page.incomplete;
          received += page.playlistEntries.length;
          _applyInspection(rawUrl, page);
        }
        if (cancelled()) return;
        if (received == 0) throw StateError('Empty playlist');
        setState(() {
          _loading = false;
          _partial |= _expectedCount != null && received < _expectedCount!;
        });
        await _persistSession();
        return;
      }
      final readTab = widget.controller.readOpenPlaylist;
      final res = openTab
          ? (readTab == null ? null : await readTab(rawUrl).timeout(const Duration(seconds: 8)))
          : await MediaService.inspectUrl(
        rawUrl,
        forcePlaylist: !singleVideoOnly && rawUrl.contains('list='),
      ).timeout(const Duration(seconds: 35));
      if (cancelled()) return;

      if (res == null) {
        setState(() {
          _loading = false;
          _error = 'Open this playlist in the active built-in Browser tab first.';
        });
        return;
      }
      _applyInspection(rawUrl, res);
      setState(() {
        _loading = false;
        if (openTab) _batchBanner = 'Visible rows only. Login stays in the browser.';
      });
      await _persistSession();
    } catch (e) {
      if (cancelled()) return;
      setState(() {
        _loading = false;
        _partial = _session != null;
        _error = _partial ? 'Partial list. Retry fetch to keep your choices.'
            : MediaService.classifyYtDlpError(e.toString()).userMessage;
      });
    }
  }

  void _applyInspection(String rawUrl, MediaInspectionResult res) {
      final uri = Uri.tryParse(rawUrl);
      final listId = uri?.queryParameters['list'] ?? '';
      final items = <PlaylistSessionItem>[];

      if (res.isPlaylist) {
        for (var i = 0; i < res.playlistEntries.length; i++) {
          final e = res.playlistEntries[i];
          final pos = e.index > 0 ? e.index : i + 1;
          // Preserve distinct availability states instead of collapsing
          // loginRequired / ageRestricted / unknown into `available`.
          final avail = switch (e.availability) {
            PlaylistItemAvailability.available =>
              PlaylistAvailabilityState.available,
            PlaylistItemAvailability.privateVideo =>
              PlaylistAvailabilityState.privateVideo,
            PlaylistItemAvailability.deleted =>
              PlaylistAvailabilityState.deletedVideo,
            PlaylistItemAvailability.regionRestricted =>
              PlaylistAvailabilityState.blockedOrDrm,
            PlaylistItemAvailability.loginRequired ||
            PlaylistItemAvailability.ageRestricted =>
              PlaylistAvailabilityState.loginRequired,
            PlaylistItemAvailability.unavailable =>
              PlaylistAvailabilityState.unavailable,
            PlaylistItemAvailability.unknown =>
              PlaylistAvailabilityState.unknown,
          };
          items.add(
            PlaylistSessionItem(
              index: pos,
              title: e.title,
              url: e.url,
              durationSeconds: e.durationSeconds,
              thumbnailUrl: e.thumbnailUrl,
              identity: PlaylistItemIdentity(
                sourcePlatform: 'youtube',
                playlistId: listId,
                sourceVideoId: e.videoId,
                playlistItemId: '$pos',
                formatProfile: 'mp4_best',
              ),
              availability: e.url.isEmpty ? PlaylistAvailabilityState.metadataFailed : avail,
              availabilityDetail: e.availability.label,
              selected: !avail.isBlocked && e.url.isNotEmpty && !_rangeApplied,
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

      final current = _session;
      final positions = {for (final item in current?.items ?? const <PlaylistSessionItem>[])
        item.index: item};
      for (final row in items) {
        final previous = positions[row.index];
        if (previous != null && previous.identity.sourceVideoId != row.identity.sourceVideoId) {
          throw StateError('Playlist changed during fetch');
        }
        positions[row.index] = previous == null ? row : row.copyWith(
            selected: previous.selected && !row.availability.isBlocked);
      }
      final end = positions.length.toString();
      final followEnd = current == null || _toCtrl.text == current.items.length.toString();
      final all = positions.values.toList();
      setState(() {
        _session = current?.copyWith(items: all) ?? PlaylistSession(
          sessionId: generateTaskUuid(), playlistUrl: rawUrl,
          playlistId: listId, title: res.title, channelName: res.channelName, items: all,
        );
        if (current == null) _fromCtrl.text = '1';
        if (followEnd && !_rangeApplied) _toCtrl.text = end;
      });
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
    _rangeApplied = true;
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

  String _probeKey(PlaylistSession s, PlaylistSessionItem item) =>
      '${MediaService.sessionRevision}|${item.url}|${_ytDlpFormatFor(s, override: item.formatOverride)}';

  void _changeProfile(PlaylistSession next) {
    _probeGeneration++;
    _probingSizes = false;
    _session = next;
  }

  String _estimateLabel(PlaylistSession session) {
    var total = 0, known = 0, selected = 0;
    for (final item in session.items) {
      if (!item.selected || item.availability.isBlocked) continue;
      selected++;
      final size = _probedItemSizes[_probeKey(session, item)];
      if (size == null) continue;
      known++;
      total += size.bytes;
    }
    if (known == 0) return _probingSizes ? 'Checking sizes…' : 'Estimate Size';
    return 'Approx. ${DownloadItem.formatBytes(total)} ($known/$selected)';
  }

  Future<void> _probeSelectedSizes() async {
    final s = _session;
    if (s == null || _probingSizes || _enqueuing) return;
    final visible = _filteredItems(s).map((i) => i.index).toSet();
    final selected = s.items.where((it) => it.selected && !it.availability.isBlocked).toList()
      ..sort((a, b) => visible.contains(a.index) == visible.contains(b.index)
          ? a.index.compareTo(b.index) : visible.contains(a.index) ? -1 : 1);
    final gen = ++_probeGeneration;
    final revision = MediaService.sessionRevision;
    setState(() => _probingSizes = true);
    var idx = 0;
    bool active() => mounted && gen == _probeGeneration &&
        revision == MediaService.sessionRevision && !widget.controller.playlistHeld(s.playlistId);
    Future<void> worker() async {
      while (idx < selected.length && active()) {
        final item = selected[idx++];
        final key = _probeKey(s, item);
        if (_probedItemSizes.containsKey(key)) continue;
        if (_session?.items.any((v) => v.index == item.index && v.selected) != true) continue;
        try {
          final result = await MediaService.inspectUrl(item.url);
          if (!active()) return;
          final picked = MediaService.selectForPlan(result.formats,
              _ytDlpFormatFor(s, override: item.formatOverride));
          if (picked == null) continue;
          final bytes = await MediaService.missingSize(picked) ?? 0;
          if (!active()) return;
          if (bytes > 0) {
            setState(() {
              _probedItemSizes[key] = (bytes: bytes, approx: picked.isApproximateSize);
            });
          }
        } catch (_) {
          // A failed estimate is unknown and must not prevent queueing.
        }
      }
    }
    await Future.wait(List.generate(s.concurrency == 1 ? 1 : 2, (_) => worker()));
    if (mounted && gen == _probeGeneration) setState(() => _probingSizes = false);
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
      _fetchGeneration++;
      _loading = false;
      _probeGeneration++;
      _probingSizes = false;
      _enqueuing = true;
      _batchBanner = null;
    });

    final safeFolder = s.useSubfolder
        ? s.title.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim()
        : '';
    final targetDir = safeFolder.isNotEmpty
        ? '${widget.controller.defaultSaveDir}${Platform.pathSeparator}$safeFolder'
        : null;

    final entries = candidates.map((it) {
      final mode = it.formatOverride ?? (s.isAudioMode ? s.audioFormat : s.videoQuality);
      final audio = mode == 'm4a' || mode == 'mp3';
      final ext = audio ? mode : s.videoContainer;
      final numStr = it.index.toString().padLeft(2, '0');
      final cleanTitle =
          it.title.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim();
      final name = s.numberPrefix ? '$numStr - $cleanTitle.$ext' : '$cleanTitle.$ext';
      return {
        'playlistEntryKey': s.queueKey(it),
        'url': it.url,
        'filename': name,
        'ytDlpFormat': _ytDlpFormatFor(s, override: it.formatOverride),
        'sourcePageUrl': it.url,
        'videoId': it.identity.sourceVideoId,
        'playlistId': s.playlistId,
        'playlistTitle': s.title,
        'audioOnly': audio,
        'embedSubtitles': s.embedSubtitles,
        'embedAudioTags': s.embedAudioTags,
        'convertToMp3': mode == 'mp3',
      };
    }).toList();

    final chunks = PlaylistSession.chunkItems(entries, chunkSize: 50);
    var acceptedTotal = 0;
    var failedTotal = 0;
    String? lastError;
    final acceptedKeys = <String>{};
    try {
      for (var c = 0; c < chunks.length; c++) {
        final chunk = chunks[c];
        final res = await widget.controller.addDownloadsBatchDurable(
          entries: chunk,
          saveDir: targetDir,
          startPaused: schedulePaused,
          maxParallelOverride: s.concurrency,
        );
        if (!res.ok) {
          failedTotal += chunk.length;
          lastError ??= res.error ?? 'Failed to save playlist batch to queue.';
          continue;
        }
        acceptedTotal += res.acceptedIds.length;
        final failedSet = res.failedIndices.toSet();
        failedTotal += failedSet.length;
        if (res.error != null && res.error!.isNotEmpty) {
          lastError ??= res.error;
        }
        for (var i = 0; i < chunk.length; i++) {
          if (!failedSet.contains(i)) {
            acceptedKeys.add(chunk[i]['playlistEntryKey'] as String);
          }
        }
      }
    } catch (e) {
      failedTotal = entries.length - acceptedTotal;
      lastError = e.toString();
    } finally {
      if (mounted) {
        setState(() {
          _enqueuing = false;
        });
      }
    }

    if (!mounted) return;

    // SAFETY (#16): Never clear the playlist session when any items failed to
    // persist. Unselect only the successfully queued items so the user can
    // retry the remaining failed items without creating duplicates.
    if (failedTotal > 0 || acceptedTotal == 0) {
      final updatedItems = s.items.map((item) {
        if (acceptedKeys.contains(s.queueKey(item))) {
          return item.copyWith(selected: false);
        }
        return item;
      }).toList();
      final errMsg = acceptedTotal > 0
          ? 'Queued $acceptedTotal video(s), but $failedTotal failed (${lastError ?? 'storage error'}). Failed items remain selected for Retry.'
          : 'Could not save playlist to queue (${lastError ?? 'storage error'}). Check storage space and retry.';
      setState(() {
        _session = s.copyWith(items: updatedItems);
        _batchBanner = errMsg;
      });
      await _persistSession();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(errMsg), duration: const Duration(seconds: 4)),
        );
      }
      return;
    }

    final msg = schedulePaused
        ? 'Scheduled $acceptedTotal video(s) (paused until Scheduler runs).'
        : 'Queued $acceptedTotal video(s) into PakDM Downloads.';
    if (DownloadLaunchPolicy.playlistAutoClearEnabled) {
      await _clearSession();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
        );
      }
    } else {
      setState(() => _batchBanner = msg);
      await _persistSession();
    }
    if (schedulePaused && mounted) {
      await SchedulerDialog.show(context, widget.controller);
    }
    if (acceptedTotal > 0 && mounted) {
      widget.onFlowFinished?.call();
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

    final content = CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          sliver: SliverToBoxAdapter(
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
                if (s == null && _hasSavedSession)
                  TextButton.icon(
                    onPressed: _loading ? null : _restoreSession,
                    icon: const Icon(Icons.restore_rounded, size: 18),
                    label: const Text('Restore last playlist'),
                  ),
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
                    enabled: !_loading && !_enqueuing,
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
                              onPressed: _enqueuing ? null : _clearSession,
                            )
                          : null,
                    ),
                    onSubmitted: (_) => _inspect(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _loading || _enqueuing ? null : () => _inspect(),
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
            if (widget.controller.readOpenPlaylist != null && !_loading &&
                _urlCtrl.text.contains('list='))
              TextButton(onPressed: () => _inspect(openTab: true),
                child: const Text('Use visible rows from my open Browser playlist once')),
            if (s != null)
              Text('${s.items.length}${_expectedCount == null ? '' : ' / $_expectedCount'} loaded'
                  ' · $selectedCount selected · ${s.items.where((i) => i.availability.isBlocked).length} skipped'
                  '${_partial ? ' · Partial list' : ''}'),
            if (_loading) ...[
              TextButton(onPressed: () => setState(() {
                _fetchGeneration++;
                _loading = false;
                _partial = s != null;
              }), child: const Text('Stop fetching')),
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
                      onPressed: _loading || _enqueuing ? null : () => _inspect(),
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
                        _changeProfile(s.copyWith(isAudioMode: sel.first));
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
                                    () => _changeProfile(s.copyWith(videoQuality: v)));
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
                                    () => _changeProfile(s.copyWith(audioFormat: v)));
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
                                  () => _changeProfile(s.copyWith(concurrency: v)));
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
                          .map((it) => it.copyWith(
                                selected: it.selected &&
                                    !it.availability.isConfirmedBlocked,
                              ))
                          .toList();
                      setState(() => _session = s.copyWith(items: updated));
                      _persistSession();
                    },
                    child: const Text('Unselect Unavailable'),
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
            ],
          ],
        ),
      ),
    ),
    if (s != null) ...[
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList.builder(
          itemCount: filtered.length,
          itemBuilder: (context, idx) {
            final item = filtered[idx];
            final done = _isAlreadyDownloaded(item);
            final queued = _isAlreadyQueued(item);
            final blocked = item.availability.isBlocked;
            final probed = _probedItemSizes[_probeKey(s, item)];
            final sizeText = probed != null && probed.bytes > 0
                ? ' · ${probed.approx ? '~' : ''}${(probed.bytes / (1024 * 1024)).toStringAsFixed(1)} MB${probed.approx ? ' Approx.' : ''}'
                : '';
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
                blocked || item.availability == PlaylistAvailabilityState.unknown
                    ? item.availability.badgeLabel
                    : done
                        ? 'Already downloaded · ${_formatDuration(item.durationSeconds)}$sizeText'
                        : queued
                            ? 'Already queued · ${_formatDuration(item.durationSeconds)}$sizeText'
                            : '${_formatDuration(item.durationSeconds)}$sizeText',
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
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        sliver: SliverToBoxAdapter(
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                    ),
                    onPressed: (selectedCount == 0 || _probingSizes)
                        ? null
                        : _probeSelectedSizes,
                    icon: _probingSizes
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.data_usage_rounded, size: 15),
                    label: Text(
                      _estimateLabel(s),
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                    ),
                    onPressed: (selectedCount == 0 || _enqueuing)
                        ? null
                        : () => _downloadSelected(schedulePaused: true),
                    icon: const Icon(Icons.schedule, size: 16),
                    label: const Text(
                      'Add to Scheduler',
                      style: TextStyle(fontSize: 12.5),
                    ),
                  ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                    ),
                    onPressed: (selectedCount == 0 || _enqueuing)
                        ? null
                        : () => _downloadSelected(schedulePaused: false),
                    icon: const Icon(Icons.download_rounded, size: 17),
                    label: Text(
                      _enqueuing
                          ? 'Adding...'
                          : 'Start Download ($selectedCount)',
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ],
  ],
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
