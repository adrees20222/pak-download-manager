import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/media_service.dart';

class MediaDownloadDialog extends StatefulWidget {
  final String saveDir;
  final String? initialUrl;

  const MediaDownloadDialog({
    super.key,
    required this.saveDir,
    this.initialUrl,
  });

  static Future<void> show(
    BuildContext context, {
    required String saveDir,
    String? initialUrl,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          MediaDownloadDialog(saveDir: saveDir, initialUrl: initialUrl),
    );
  }

  @override
  State<MediaDownloadDialog> createState() => _MediaDownloadDialogState();
}

class _MediaDownloadDialogState extends State<MediaDownloadDialog> {
  late final TextEditingController _urlCtrl;
  MediaQuality _quality = MediaQuality.best;
  bool _allowPlaylist = false;
  bool _embedSubs = false;
  bool _skipSponsors = false;

  MediaToolStatus _tools = const MediaToolStatus();
  bool _busy = false;
  String _statusLine = '';

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController(text: widget.initialUrl ?? '');
    _refreshTools();
  }

  Future<void> _refreshTools() async {
    final t = await MediaService.detectTools();
    if (mounted) setState(() => _tools = t);
  }

  Future<void> _installYtDlp() async {
    setState(() {
      _busy = true;
      _statusLine = 'Downloading yt-dlp from GitHub...';
    });
    try {
      await MediaService.installOrUpdateYtDlp(
        onProgress: (got, total) {
          if (!mounted) return;
          final mb = (got / (1024 * 1024)).toStringAsFixed(1);
          setState(() => _statusLine = 'Downloading yt-dlp: $mb MB');
        },
      );
      await _refreshTools();
      if (mounted) {
        setState(() {
          _busy = false;
          _statusLine = 'yt-dlp installed & ready.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _statusLine = 'Install failed: $e';
        });
      }
    }
  }

  Future<void> _startMediaDownload() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty || !_tools.hasYtDlp) return;

    setState(() {
      _busy = true;
      _statusLine = 'Starting offline media extractor...';
    });

    final code = await MediaService.downloadMedia(
      ytDlpPath: _tools.ytDlpPath!,
      url: url,
      saveDir: widget.saveDir,
      quality: _quality,
      allowPlaylist: _allowPlaylist,
      embedSubtitles: _embedSubs,
      skipSponsors: _skipSponsors,
      ffmpegPath: _tools.ffmpegPath,
      onOutput: (line) {
        if (mounted && line.trim().isNotEmpty) {
          setState(() => _statusLine = line.trim());
        }
      },
    );

    if (!mounted) return;
    setState(() {
      _busy = false;
      _statusLine = code == 0
          ? 'Completed! Saved to ${widget.saveDir}'
          : 'Exited with code $code';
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
      title: const Text('Social & Video Downloader'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Supports TikTok (no watermark), Facebook, Instagram, YouTube & Playlists — 100% offline.',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _urlCtrl,
                enabled: !_busy,
                decoration: const InputDecoration(
                  labelText: 'Video, Reel, or Playlist URL',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<MediaQuality>(
                initialValue: _quality,
                decoration: const InputDecoration(
                  labelText: 'Quality / Format',
                  border: OutlineInputBorder(),
                ),
                items: MediaQuality.values
                    .map((q) => DropdownMenuItem(value: q, child: Text(q.label)))
                    .toList(),
                onChanged: _busy
                    ? null
                    : (v) {
                        if (v != null) setState(() => _quality = v);
                      },
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Bulk Playlist / Channel / Profile'),
                value: _allowPlaylist,
                onChanged: _busy ? null : (v) => setState(() => _allowPlaylist = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Embed Subtitles'),
                value: _embedSubs,
                onChanged: _busy ? null : (v) => setState(() => _embedSubs = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Skip Sponsors (SponsorBlock)'),
                value: _skipSponsors,
                onChanged: _busy ? null : (v) => setState(() => _skipSponsors = v),
              ),
              if (!_tools.hasYtDlp || !_tools.hasFfmpeg) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (!_tools.hasYtDlp)
                      FilledButton.tonalIcon(
                        onPressed: _busy ? null : _installYtDlp,
                        icon: const Icon(Icons.download_for_offline_outlined),
                        label: const Text('Install yt-dlp (1-click)'),
                      ),
                    if (!_tools.hasFfmpeg)
                      FilledButton.tonalIcon(
                        onPressed: _busy
                            ? null
                            : () async {
                                setState(() {
                                  _busy = true;
                                  _statusLine = 'Installing FFmpeg...';
                                });
                                try {
                                  await MediaService.installFfmpeg(
                                    onStatus: (s) {
                                      if (mounted) {
                                        setState(() => _statusLine = s);
                                      }
                                    },
                                  );
                                  await _refreshTools();
                                  if (mounted) {
                                    setState(() {
                                      _busy = false;
                                      _statusLine = 'FFmpeg installed & ready.';
                                    });
                                  }
                                } catch (e) {
                                  if (mounted) {
                                    setState(() {
                                      _busy = false;
                                      _statusLine = 'FFmpeg failed: $e';
                                    });
                                  }
                                }
                              },
                        icon: const Icon(Icons.audiotrack_outlined),
                        label: const Text('Install FFmpeg (for MP3/4K)'),
                      ),
                  ],
                ),
              ],
              if (_statusLine.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  _statusLine,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        FilledButton.icon(
          onPressed: (_busy || !_tools.hasYtDlp) ? null : _startMediaDownload,
          icon: const Icon(Icons.video_library_outlined),
          label: const Text('Download Media'),
        ),
      ],
    );
  }
}
