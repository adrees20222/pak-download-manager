import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';

class MediaDownloadDialog extends StatefulWidget {
  final DownloadController controller;
  final String? initialUrl;

  const MediaDownloadDialog({
    super.key,
    required this.controller,
    this.initialUrl,
  });

  static Future<void> show(
    BuildContext context, {
    required DownloadController controller,
    String? initialUrl,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => MediaDownloadDialog(
        controller: controller,
        initialUrl: initialUrl,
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
  bool _playlistAudioOnly = false;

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
      Navigator.of(context).pop();
      for (final entry in res.playlistEntries) {
        final stream = await MediaService.resolveBestYouTubeStream(
          entry.url,
          audioOnly: _playlistAudioOnly,
        );
        if (stream != null) {
          final safeTitle = MediaService.sanitizeTitle(entry.title);
          widget.controller.addDownload(
            url: stream.directUrl,
            filename: '$safeTitle.${stream.extension}',
          );
        }
      }
      return;
    }

    if (res.formats.isEmpty) return;
    final fmt = res.formats[_selectedFormatIdx];
    final safeTitle = MediaService.sanitizeTitle(res.title);

    Navigator.of(context).pop();
    final uiId = widget.controller.addDownload(
      url: fmt.directUrl,
      filename: '$safeTitle.${fmt.extension}',
    );
    if (uiId > 0 && mounted) {
      DownloadProgressDialog.show(
        context,
        controller: widget.controller,
        uiId: uiId,
      );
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
                  Text(
                    'Playlist detected: ${res.playlistEntries.length} videos',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Download Audio Only (M4A)'),
                    value: _playlistAudioOnly,
                    onChanged: (v) => setState(() => _playlistAudioOnly = v),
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
