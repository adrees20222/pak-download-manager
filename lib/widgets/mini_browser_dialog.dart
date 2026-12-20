import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';

/// Lightweight VidMate-style Page Link Sniffer: scans any webpage for
/// video, audio, archive, and document links without a heavy WebView.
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
            ? 'No direct file links found. Try "Open in Media Downloader".'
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
        height: 420,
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
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    _status,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                TextButton.icon(
                  onPressed: _urlCtrl.text.trim().isEmpty
                      ? null
                      : () {
                          final u = _urlCtrl.text.trim();
                          Navigator.of(context).pop();
                          MediaDownloadDialog.show(
                            context,
                            controller: widget.controller,
                            initialUrl: u,
                          );
                        },
                  icon: const Icon(Icons.video_library_outlined, size: 18),
                  label: const Text('Media Extractor'),
                ),
              ],
            ),
            Expanded(
              child: ListView.builder(
                itemCount: _links.length,
                itemBuilder: (_, i) {
                  final link = _links[i];
                  return ListTile(
                    dense: true,
                    title: Text(link, maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: IconButton(
                      icon: const Icon(Icons.download_rounded),
                      onPressed: () {
                        widget.controller.addDownload(url: link);
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Added to download queue.')),
                        );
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
