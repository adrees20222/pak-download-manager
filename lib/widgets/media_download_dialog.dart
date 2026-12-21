import 'package:flutter/material.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/mini_browser_dialog.dart';

class MediaDownloadDialog extends StatefulWidget {
  final DownloadController controller;
  final String? initialUrl;
  final DownloadItem? replaceItem;

  const MediaDownloadDialog({
    super.key,
    required this.controller,
    this.initialUrl,
    this.replaceItem,
  });

  static Future<void> show(
    BuildContext context, {
    required DownloadController controller,
    String? initialUrl,
    DownloadItem? replaceItem,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => MediaDownloadDialog(
        controller: controller,
        initialUrl: initialUrl,
        replaceItem: replaceItem,
      ),
    );
  }

  @override
  State<MediaDownloadDialog> createState() => _MediaDownloadDialogState();
}

class _MediaDownloadDialogState extends State<MediaDownloadDialog> {
  late final TextEditingController _urlCtrl;
  bool _loading = false;
  String? _error;
  MediaInspectionResult? _result;
  int _selectedFormatIdx = 0;
  MediaQuality _playlistQuality = MediaQuality.p720;

  static const _playlistOptions = [
    MediaQuality.p1080,
    MediaQuality.p720,
    MediaQuality.p480,
    MediaQuality.p360,
    MediaQuality.audioM4a,
    MediaQuality.audioMp3,
  ];

  String _approxPlaylistSize(int count) {
    final perVideoMb = switch (_playlistQuality) {
      MediaQuality.p1080 => 45,
      MediaQuality.p720 => 22,
      MediaQuality.p480 => 12,
      MediaQuality.p360 => 7,
      MediaQuality.audioM4a || MediaQuality.audioMp3 => 4,
      _ => 22,
    };
    final totalMb = count * perVideoMb;
    if (totalMb >= 1024) {
      return '~${(totalMb / 1024).toStringAsFixed(1)} GB';
    }
    return '~$totalMb MB';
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

    setState(() {
      _loading = true;
      _error = null;
      _result = null;
      _selectedFormatIdx = 0;
    });

    try {
      final res = await MediaService.inspectUrl(url);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _result = res;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _startDownload() async {
    final res = _result;
    if (res == null) return;

    if (res.isPlaylist) {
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
        entries: res.playlistEntries,
        maxHeight: maxHeight,
        audioOnly: audioOnly,
        preferMp3: preferMp3,
      );
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('Playlist queued — tap Downloads icon to view'),
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }

    if (res.formats.isEmpty) return;
    final fmt = res.formats[_selectedFormatIdx];
    final safeTitle = MediaService.sanitizeTitle(res.title);

    final messenger = ScaffoldMessenger.maybeOf(context);
    Navigator.of(context).pop();
    if (widget.replaceItem != null) {
      widget.controller.removeItem(widget.replaceItem!);
    }
    final uiId = widget.controller.addDownload(
      url: fmt.directUrl,
      filename: '$safeTitle.${fmt.extension}',
      audioUrl: fmt.audioUrl,
      sourcePageUrl: _urlCtrl.text.trim(),
      ytDlpFormat: fmt.formatSelector,
      userAgent: fmt.userAgent,
      referer: fmt.referer,
      cookies: fmt.cookies,
    );
    if (uiId > 0) {
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('Download started — tap Downloads icon to view'),
          duration: Duration(seconds: 3),
        ),
      );
      if (mounted) {
        DownloadProgressDialog.show(
          context,
          controller: widget.controller,
          uiId: uiId,
        );
      }
    }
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
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Playlist: ${res.playlistEntries.length} videos',
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                      Chip(
                        label: Text(
                          'Est. ${_approxPlaylistSize(res.playlistEntries.length)}',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<MediaQuality>(
                    initialValue: _playlistQuality,
                    decoration: const InputDecoration(
                      labelText: 'Playlist Resolution / Format',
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
                ] else ...[
                  const Text(
                    'Select Resolution & Size:',
                    style: TextStyle(fontWeight: FontWeight.w500),
                  ),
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
                          secondary: Chip(label: Text(f.sizeLabel)),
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
          onPressed: () => Navigator.of(context).pop(),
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
