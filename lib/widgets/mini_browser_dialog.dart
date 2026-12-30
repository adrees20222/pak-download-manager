import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/widgets/about_dialog.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';

/// Lightweight pure-HTTP Page Link Sniffer: scans any webpage for direct
/// video, audio, archive, and document links without bundling an embedded WebView.
class MiniBrowserDialog extends StatefulWidget {
  final DownloadController controller;
  final String? initialUrl;

  const MiniBrowserDialog({
    super.key,
    required this.controller,
    this.initialUrl,
  });

  static Future<void> show(
    BuildContext context,
    DownloadController controller, {
    String? initialUrl,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) =>
          MiniBrowserDialog(controller: controller, initialUrl: initialUrl),
    );
  }

  @override
  State<MiniBrowserDialog> createState() => _MiniBrowserDialogState();
}

class _MiniBrowserDialogState extends State<MiniBrowserDialog> {
  late final _urlCtrl = TextEditingController(text: widget.initialUrl ?? '');
  List<String> _links = const [];
  bool _loading = false;
  String _status = '';

  static final _attrRegex = RegExp(
    r'''(?:href|src|data-src)\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  static const _mediaExts = {
    'mp4', 'mkv', 'webm', 'm3u8', 'mp3', 'm4a', 'flac',
    'zip', 'rar', '7z', 'pdf', 'apk', 'exe', 'msi',
  };

  @override
  void initState() {
    super.initState();
    final initial = widget.initialUrl?.trim() ?? '';
    if (initial.startsWith('http')) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _sniff());
    }
  }

  Future<void> _sniff() async {
    final raw = _urlCtrl.text.trim();
    final base = Uri.tryParse(raw);
    if (base == null || !(base.isScheme('http') || base.isScheme('https'))) {
      setState(() => _status = 'Enter a valid http/https URL.');
      return;
    }

    setState(() {
      _loading = true;
      _status = 'Scanning page for media & file links...';
      _links = const [];
    });

    try {
      final resp = await http.get(base).timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        setState(() {
          _loading = false;
          _status = 'HTTP ${resp.statusCode}';
        });
        return;
      }

      final found = <String>{};
      for (final m in _attrRegex.allMatches(resp.body)) {
        final rawLink = m.group(1)?.trim() ?? '';
        if (rawLink.isEmpty) continue;
        final resolved = base.resolve(rawLink);
        if (!resolved.isScheme('http') && !resolved.isScheme('https')) continue;
        final path = resolved.path.toLowerCase();
        final dot = path.lastIndexOf('.');
        if (dot >= 0 && _mediaExts.contains(path.substring(dot + 1))) {
          found.add(resolved.toString());
        }
      }

      if (!mounted) return;
      setState(() {
        _loading = false;
        _links = found.toList();
        _status = found.isEmpty
            ? 'No direct file links found. Try "Open in Media Downloader" or open the page in your browser.'
            : 'Found ${found.length} downloadable links.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _status = 'Scan failed: $e';
      });
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Page Link Sniffer'),
      content: SizedBox(
        width: 500,
        height: 400,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _urlCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Webpage URL',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _sniff(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _loading ? null : _sniff,
                  child: const Text('Scan'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                OutlinedButton.icon(
                  onPressed: () {
                    final u = _urlCtrl.text.trim();
                    Navigator.of(context).pop();
                    MediaDownloadDialog.show(
                      context,
                      controller: widget.controller,
                      initialUrl: u.isNotEmpty ? u : null,
                    );
                  },
                  icon: const Icon(Icons.video_library_outlined, size: 16),
                  label: const Text('Media Downloader'),
                ),
                OutlinedButton.icon(
                  onPressed: () {
                    final u = _urlCtrl.text.trim();
                    if (u.startsWith('http')) {
                      DeveloperAboutDialog.openUrl(context, u);
                    }
                  },
                  icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                  label: const Text('Open in Browser'),
                ),
              ],
            ),
            if (_loading) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(),
            ],
            if (_status.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                _status,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: _links.isEmpty
                  ? const Center(
                      child: Text(
                        'Paste any webpage URL and tap Scan to list downloadable media & files.',
                        textAlign: TextAlign.center,
                      ),
                    )
                  : ListView.separated(
                      itemCount: _links.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, idx) {
                        final link = _links[idx];
                        return ListTile(
                          dense: true,
                          title: Text(
                            link.split('/').last.split('?').first,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            link,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: IconButton(
                            icon: const Icon(Icons.download_rounded),
                            tooltip: 'Download',
                            onPressed: () {
                              final uiId = widget.controller.addDownload(
                                url: link,
                                referer: _urlCtrl.text.trim(),
                              );
                              if (uiId > 0 && mounted) {
                                Navigator.of(context).pop();
                                if (DownloadLaunchPolicy
                                    .shouldShowProgressDialogAfterStart) {
                                  DownloadProgressDialog.show(
                                    context,
                                    controller: widget.controller,
                                    uiId: uiId,
                                  );
                                }
                              }
                            },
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
