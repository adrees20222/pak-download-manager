import 'dart:io';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/mini_browser_dialog.dart';

class MediaDownloadDialog extends StatefulWidget {
  final DownloadController controller;
  final String? initialUrl;
  final DownloadItem? replaceItem;
  final bool fromShare;
  final VoidCallback? onFlowFinished;
  final ValueChanged<int>? onOpenMainWindow;
  final ValueChanged<String>? onOpenPlaylistDownloader;

  const MediaDownloadDialog({
    super.key,
    required this.controller,
    this.initialUrl,
    this.replaceItem,
    this.fromShare = false,
    this.onFlowFinished,
    this.onOpenMainWindow,
    this.onOpenPlaylistDownloader,
  });

  static Future<void> show(
    BuildContext context, {
    required DownloadController controller,
    String? initialUrl,
    DownloadItem? replaceItem,
    bool fromShare = false,
    VoidCallback? onFlowFinished,
    ValueChanged<int>? onOpenMainWindow,
    ValueChanged<String>? onOpenPlaylistDownloader,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => MediaDownloadDialog(
        controller: controller,
        initialUrl: initialUrl,
        replaceItem: replaceItem,
        fromShare: fromShare,
        onFlowFinished: onFlowFinished,
        onOpenMainWindow: onOpenMainWindow,
        onOpenPlaylistDownloader: onOpenPlaylistDownloader,
      ),
    );
  }

  @override
  State<MediaDownloadDialog> createState() => _MediaDownloadDialogState();
}

class _MediaDownloadDialogState extends State<MediaDownloadDialog> {
  late final TextEditingController _urlCtrl;
  bool _loading = false;
  bool _submitting = false;
  String? _error;
  MediaInspectionResult? _result;
  String? _playlistRedirectUrl;
  int _selectedFormatIdx = 0;
  final _sizes = <MediaFormatOption,String>{};
  MediaQuality _playlistQuality = MediaQuality.p720;
  final Set<int> _selectedIndices = <int>{};
  bool _useSubfolder = true;
  bool _numberPrefix = true;
  bool _skipDuplicates = true;
  int _concurrency = 2;

  static const _playlistOptions = [
    MediaQuality.p1080,
    MediaQuality.p720,
    MediaQuality.p480,
    MediaQuality.p360,
    MediaQuality.audioM4a,
    MediaQuality.audioMp3,
  ];

  bool _isAlreadyDownloaded(PlaylistEntry entry) {
    if (entry.videoId.isEmpty) return false;
    return widget.controller.items.any((it) =>
        it.status == DownloadItemStatus.completed &&
        (it.videoId == entry.videoId ||
            it.url.contains(entry.videoId) ||
            (it.sourcePageUrl?.contains(entry.videoId) ?? false)));
  }

  void _initPlaylistSelection(MediaInspectionResult res) {
    _selectedIndices.clear();
    for (var i = 0; i < res.playlistEntries.length; i++) {
      final entry = res.playlistEntries[i];
      if (entry.availability.isConfirmedBlocked) continue;
      if (_skipDuplicates && _isAlreadyDownloaded(entry)) continue;
      _selectedIndices.add(i);
    }
  }

  String _formatApproxBytes(int totalBytes) {
    if (totalBytes <= 0) return 'Unknown';
    final mb = totalBytes / (1024 * 1024);
    if (mb >= 1024) {
      return '~${(mb / 1024).toStringAsFixed(1)} GB';
    }
    if (mb >= 1) {
      return '~${mb.toStringAsFixed(0)} MB';
    }
    return '~${(totalBytes / 1024).toStringAsFixed(0)} KB';
  }

  int _selectedApproxBytes(MediaInspectionResult res) {
    var total = 0;
    for (final idx in _selectedIndices) {
      if (idx < 0 || idx >= res.playlistEntries.length) continue;
      total += res.playlistEntries[idx].estimateBytes(_playlistQuality) ?? 0;
    }
    return total;
  }

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController(text: widget.initialUrl ?? '');
    if (_urlCtrl.text.trim().isNotEmpty) {
      _inspect();
    }
  }

  Future<void> _inspect() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;

    final feedGuidance = MediaService.bareSocialFeedGuidance(url);
    if (feedGuidance != null) {
      setState(() {
        _loading = false;
        _error = feedGuidance;
        _result = null;
        _playlistRedirectUrl = null;
      });
      return;
    }

    final ytClass = MediaService.classifyYouTubeUrl(url);
    if (ytClass.kind == YouTubeUrlKind.fullPlaylist) {
      setState(() {
        _loading = false;
        _error = null;
        _result = null;
        _playlistRedirectUrl = ytClass.canonicalPlaylistUrl ?? url;
      });
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
      _result = null;
      _playlistRedirectUrl = null;
      _selectedFormatIdx = 0;
    });

    try {
      final res = await MediaService.inspectUrl(url);
      if (!mounted) return;
      if (res.isPlaylist) {
        setState(() {
          _loading = false;
          _result = null;
          _playlistRedirectUrl = ytClass.canonicalPlaylistUrl ?? url;
        });
        return;
      }
      setState(() {
        _loading = false;
        _result = res;
        _sizes.clear();
      });
      unawaited(MediaService.fillMissingSizes(res, () => mounted &&
          identical(_result, res) && !_submitting, (f, label) => setState(() => _sizes[f] = label)));
    } catch (e) {
      if (!mounted) return;
      final classified = MediaService.classifyYtDlpError(e.toString());
      setState(() {
        _loading = false;
        _error = classified.userMessage;
      });
    }
  }

  Future<void> _startDownload() async {
    final res = _result;
    if (res == null) return;

    if (res.isPlaylist) {
      final selectedEntries = <PlaylistEntry>[];
      for (var i = 0; i < res.playlistEntries.length; i++) {
        if (_selectedIndices.contains(i)) {
          selectedEntries.add(res.playlistEntries[i]);
        }
      }
      if (selectedEntries.isEmpty) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('Select at least one video to queue.')),
        );
        return;
      }
      if (selectedEntries.length > 100) {
        final approx = _formatApproxBytes(_selectedApproxBytes(res));
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Large Playlist Confirmation'),
            content: Text(
              'You are about to queue ${selectedEntries.length} videos '
              '(Approx. $approx). Make sure you have enough free storage.\n\n'
              'Continue?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('Queue All'),
              ),
            ],
          ),
        );
        if (confirmed != true || !mounted) return;
      }

      final audioOnly = _playlistQuality.isAudioOnly;
      final preferMp3 = _playlistQuality == MediaQuality.audioMp3;
      final maxHeight = switch (_playlistQuality) {
        MediaQuality.p1080 => 1080,
        MediaQuality.p720 => 720,
        MediaQuality.p480 => 480,
        MediaQuality.p360 => 360,
        _ => 720,
      };
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).pop();
      if (widget.replaceItem != null) {
        widget.controller.removeItem(widget.replaceItem!);
      }
      widget.controller.queuePlaylist(
        entries: selectedEntries,
        maxHeight: maxHeight,
        audioOnly: audioOnly,
        preferMp3: preferMp3,
        formatSelector: _playlistQuality.formatSelector,
        playlistTitle: res.title,
        playlistId: res.playlistId,
        useSubfolder: _useSubfolder,
        numberPrefix: _numberPrefix,
        concurrency: _concurrency,
      );
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            'Queued ${selectedEntries.length} videos — tap Downloads icon to view',
          ),
          duration: const Duration(seconds: 3),
        ),
      );
      widget.onFlowFinished?.call();
      return;
    }

    if (_submitting || res.formats.isEmpty) return;
    final fmt = res.formats[_selectedFormatIdx];
    final safeTitle = MediaService.sanitizeTitle(res.title);

    setState(() {
      _submitting = true;
      _error = null;
    });

    final nav = Navigator.of(context);
    final rootCtx = nav.context;
    final messenger = ScaffoldMessenger.maybeOf(context);

    // SAFETY (#16): Confirm durable queue save BEFORE closing the Details dialog
    // or removing `replaceItem` (preserves original task on retry/disk failure).
    int uiId = -1;
    try {
      uiId = await widget.controller.addDownloadDurable(
        url: fmt.directUrl,
        filename: '$safeTitle.${fmt.extension}',
        audioUrl: fmt.audioUrl,
        sourcePageUrl: _urlCtrl.text.trim(),
        ytDlpFormat: fmt.formatSelector,
        userAgent: fmt.userAgent,
        referer: fmt.referer,
        cookies: fmt.cookies,
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = 'Failed to save download to queue: $e';
        });
      }
      return;
    }

    if (uiId <= 0) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = 'Could not save download to queue. Check storage space and retry.';
        });
      }
      return;
    }

    if (widget.replaceItem != null) {
      widget.controller.removeItem(widget.replaceItem!);
    }
    if (mounted) nav.pop();
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('Download started — tap Downloads icon to view'),
        duration: Duration(seconds: 3),
      ),
    );
    if (DownloadLaunchPolicy.shouldShowProgressDialogAfterStart &&
        rootCtx.mounted) {
      await DownloadProgressDialog.show(
        rootCtx,
        controller: widget.controller,
        uiId: uiId,
        fromShare: widget.fromShare,
        onOpenMainWindow: widget.onOpenMainWindow,
      );
    }
    widget.onFlowFinished?.call();
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final res = _result;
    return AlertDialog(
      title: const Text('Social & Video Downloader'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Supports TikTok (no watermark), YouTube & Playlists, Instagram, and Facebook.',
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _urlCtrl,
                      enabled: !_loading,
                      decoration: const InputDecoration(
                        labelText: 'Video or Playlist URL',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _loading ? null : _inspect,
                    child: const Text('Check'),
                  ),
                ],
              ),
              if (_loading) ...[
                const SizedBox(height: 16),
                const LinearProgressIndicator(),
                const SizedBox(height: 8),
                const Text('Fetching available resolutions & file sizes...'),
              ],
              if (_playlistRedirectUrl != null) ...[
                const SizedBox(height: 12),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Playlist link detected — playlists are fetched only in the dedicated Playlist Downloader.',
                          style: TextStyle(fontWeight: FontWeight.w500),
                        ),
                        const SizedBox(height: 10),
                        FilledButton.icon(
                          onPressed: () {
                            final target = _playlistRedirectUrl!;
                            Navigator.of(context).pop();
                            widget.onOpenPlaylistDownloader?.call(target);
                          },
                          icon: const Icon(Icons.playlist_play_rounded),
                          label: const Text('Fetch in Playlist Downloader'),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () {
                    final u = _urlCtrl.text.trim();
                    Navigator.of(context).pop();
                    MiniBrowserDialog.show(
                      context,
                      widget.controller,
                      initialUrl: u.isNotEmpty ? u : null,
                    );
                  },
                  icon: const Icon(Icons.public),
                  label: const Text('Open in Built-in Browser'),
                ),
              ],
              if (res != null) ...[
                const SizedBox(height: 14),
                Text(
                  res.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                if (res.isPlaylist) ...[
                  if (res.channelName != null && res.channelName!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        'Channel: ${res.channelName}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Chip(
                        visualDensity: VisualDensity.compact,
                        label: Text(
                          '${_selectedIndices.length}/${res.playlistEntries.length} selected',
                        ),
                      ),
                      Chip(
                        visualDensity: VisualDensity.compact,
                        label: Text(
                          'Approx. ${_formatApproxBytes(_selectedApproxBytes(res))}',
                        ),
                      ),
                      if (res.playlistEntries
                          .any((e) => e.availability.isConfirmedBlocked))
                        Chip(
                          visualDensity: VisualDensity.compact,
                          label: Text(
                            '${res.playlistEntries.where((e) => e.availability.isConfirmedBlocked).length} unavailable',
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<MediaQuality>(
                    initialValue: _playlistQuality,
                    decoration: const InputDecoration(
                      labelText: 'Playlist Resolution / Format',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    items: _playlistOptions
                        .map((q) => DropdownMenuItem(
                              value: q,
                              child: Text(q.label),
                            ))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setState(() => _playlistQuality = v);
                    },
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      FilterChip(
                        label: const Text('Subfolder'),
                        selected: _useSubfolder,
                        onSelected: (v) => setState(() => _useSubfolder = v),
                      ),
                      FilterChip(
                        label: const Text('01 - Numbering'),
                        selected: _numberPrefix,
                        onSelected: (v) => setState(() => _numberPrefix = v),
                      ),
                      FilterChip(
                        label: const Text('Skip downloaded'),
                        selected: _skipDuplicates,
                        onSelected: (v) {
                          setState(() {
                            _skipDuplicates = v;
                            _initPlaylistSelection(res);
                          });
                        },
                      ),
                      ChoiceChip(
                        label: Text(_concurrency == 1
                            ? 'Sequential (1)'
                            : 'Parallel (2)'),
                        selected: _concurrency == 2,
                        onSelected: (v) =>
                            setState(() => _concurrency = v ? 2 : 1),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Videos in Playlist',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TextButton(
                            onPressed: () {
                              setState(() {
                                _selectedIndices.clear();
                                for (var i = 0;
                                    i < res.playlistEntries.length;
                                    i++) {
                                  final e = res.playlistEntries[i];
                                  if (!e.availability.isConfirmedBlocked) {
                                    _selectedIndices.add(i);
                                  }
                                }
                              });
                            },
                            child: const Text('Select All'),
                          ),
                          TextButton(
                            onPressed: () =>
                                setState(() => _selectedIndices.clear()),
                            child: const Text('Deselect'),
                          ),
                        ],
                      ),
                    ],
                  ),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 240),
                    child: Container(
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: Theme.of(context).dividerColor,
                        ),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: res.playlistEntries.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (context, idx) {
                          final entry = res.playlistEntries[idx];
                          final blocked = entry.availability.isConfirmedBlocked;
                          final downloaded = _isAlreadyDownloaded(entry);
                          final estBytes =
                              entry.estimateBytes(_playlistQuality) ?? 0;
                          final isSelected = _selectedIndices.contains(idx);
                          final subParts = <String>[
                            if (entry.durationLabel.isNotEmpty)
                              entry.durationLabel,
                            'Approx. ${_formatApproxBytes(estBytes)}',
                            if (entry.availability !=
                                PlaylistItemAvailability.available)
                              entry.availability.label,
                            if (downloaded) 'Downloaded',
                          ];
                          return CheckboxListTile(
                            dense: true,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: !blocked && isSelected,
                            onChanged: blocked
                                ? null
                                : (val) {
                                    setState(() {
                                      if (val == true) {
                                        _selectedIndices.add(idx);
                                      } else {
                                        _selectedIndices.remove(idx);
                                      }
                                    });
                                  },
                            title: Text(
                              '${entry.index > 0 ? '${entry.index}. ' : ''}${entry.title}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: blocked
                                    ? Theme.of(context).disabledColor
                                    : null,
                              ),
                            ),
                            subtitle: Text(
                              subParts.join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ] else ...[
                  const Text(
                    'Select Resolution & Size:',
                    style: TextStyle(fontWeight: FontWeight.w500),
                  ),
                  if (MediaService.classifyYouTubeUrl(_urlCtrl.text.trim())
                      .hasOpenablePlaylist) ...[
                    const SizedBox(height: 6),
                    ActionChip(
                      avatar: const Icon(Icons.playlist_play_rounded, size: 18),
                      label: const Text('Fetch in Playlist Downloader'),
                      onPressed: () {
                        final pl = MediaService.classifyYouTubeUrl(
                          _urlCtrl.text.trim(),
                        ).canonicalPlaylistUrl;
                        if (pl != null) {
                          Navigator.of(context).pop();
                          widget.onOpenPlaylistDownloader?.call(pl);
                        }
                      },
                    ),
                  ],
                  const SizedBox(height: 6),
                  RadioGroup<int>(
                    groupValue: _selectedFormatIdx,
                    onChanged: (v) {
                      if (v != null) setState(() => _selectedFormatIdx = v);
                    },
                    child: Column(
                      children: List.generate(res.formats.length, (i) {
                        final f = res.formats[i];
                        return RadioListTile<int>(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          value: i,
                          title: Text(f.label),
                          secondary: Chip(label: Text(_sizes[f] ?? f.sizeLabel)),
                        );
                      }),
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            Navigator.of(context).pop();
            if (widget.fromShare && Platform.isAndroid) {
              const MethodChannel('com.pakdm/share')
                  .invokeMethod('moveTaskToBack')
                  .catchError((_) {});
            }
            widget.onFlowFinished?.call();
          },
          child: const Text('Close'),
        ),
        FilledButton.icon(
          onPressed: (_loading || res == null) ? null : _startDownload,
          icon: const Icon(Icons.download_rounded),
          label: Text(res?.isPlaylist == true ? 'Queue Playlist' : 'Download'),
        ),
      ],
    );
  }
}
