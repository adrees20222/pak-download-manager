import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';
import 'package:webview_flutter/webview_flutter.dart';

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
  WebViewController? _webCtrl;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) {
      final ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageStarted: (u) {
              if (mounted) {
                setState(() {
                  _loading = true;
                  _urlCtrl.text = u;
                  _status = 'Loading page...';
                });
              }
            },
            onPageFinished: (u) {
              _webCtrl?.runJavaScript('''
                (function() {
                  if (window.__pakHooked) return;
                  window.__pakHooked = true;
                  window.__pakBestVideoUrl = '';
                  window.__pakSniffedUrl = '';
                  function cleanRangeParams(u) {
                    try {
                      var parsed = new URL(u);
                      parsed.searchParams.delete('bytestart');
                      parsed.searchParams.delete('byteend');
                      return parsed.toString();
                    } catch(e) {
                      return u;
                    }
                  }
                  function checkUrl(u) {
                    if (typeof u !== 'string' || u.indexOf('http') !== 0) return;
                    var l = u.toLowerCase();
                    if ((l.indexOf('.mp4') !== -1 || l.indexOf('fbcdn.net') !== -1 || l.indexOf('cdninstagram.com') !== -1) &&
                        l.indexOf('.js') === -1 && l.indexOf('.css') === -1 && l.indexOf('.jpg') === -1 && l.indexOf('.webp') === -1 && l.indexOf('.png') === -1) {
                      var cleaned = cleanRangeParams(u);
                      if (l.indexOf('audio') === -1) {
                        window.__pakSniffedUrl = cleaned;
                      } else if (!window.__pakSniffedUrl) {
                        window.__pakSniffedUrl = cleaned;
                      }
                    }
                  }
                  function scanJsonText(txt) {
                    if (typeof txt !== 'string' || txt.indexOf('video_versions') === -1) return;
                    var m = txt.match(/"video_versions"\\s*:\\s*\\[\\s*\\{[^\\}]*"url"\\s*:\\s*"(https:[^"]+)"/);
                    if (m && m[1]) {
                      window.__pakBestVideoUrl = m[1].replace(/\\\\\\//g, '/').replace(/\\\\u0026/g, '&');
                    }
                  }
                  var origFetch = window.fetch;
                  if (origFetch) {
                    window.fetch = function(input) {
                      try { checkUrl(typeof input === 'string' ? input : (input && input.url)); } catch(e) {}
                      var p = origFetch.apply(this, arguments);
                      try {
                        p.then(function(res) {
                          if (!res || !res.clone) return;
                          var ct = (res.headers && res.headers.get('content-type')) || '';
                          if (ct.indexOf('json') !== -1 || ct.indexOf('javascript') !== -1 || ct.indexOf('text') !== -1) {
                            res.clone().text().then(scanJsonText).catch(function(){});
                          }
                        }).catch(function(){});
                      } catch(e) {}
                      return p;
                    };
                  }
                  var origOpen = XMLHttpRequest.prototype.open;
                  XMLHttpRequest.prototype.open = function(m, url) {
                    try { checkUrl(url); } catch(e) {}
                    try {
                      this.addEventListener('load', function() {
                        try {
                          if (typeof this.responseText === 'string') {
                            scanJsonText(this.responseText);
                          }
                        } catch(e) {}
                      });
                    } catch(e) {}
                    return origOpen.apply(this, arguments);
                  };
                })();
              ''').catchError((_) {});
              if (mounted) {
                setState(() {
                  _loading = false;
                  _status = 'Sign in if needed, play the video, then tap Capture Video.';
                });
              }
            },
          ),
        );
      final initial = widget.initialUrl?.trim() ?? '';
      if (initial.startsWith('http')) {
        ctrl.loadRequest(Uri.parse(initial));
      }
      _webCtrl = ctrl;
    }
  }

  Future<void> _captureFromWebView() async {
    final ctrl = _webCtrl;
    if (ctrl == null) return;
    try {
      final raw = await ctrl.runJavaScriptReturningResult('''
        (function() {
          var src = window.__pakBestVideoUrl || '';
          if (!src) {
            var v = document.querySelector('video');
            src = (v && (v.currentSrc || v.src)) || '';
            if (src.indexOf('http') !== 0) src = '';
          }
          if (!src) {
            var s = document.querySelector('video source');
            if (s && s.src && s.src.indexOf('http') === 0) src = s.src;
          }
          if (!src && window.__pakSniffedUrl) {
            src = window.__pakSniffedUrl;
          }
          if (!src) {
            var m = document.querySelector('meta[property="og:video"]');
            if (m && m.content) src = m.content;
          }
          return JSON.stringify({url: src, title: document.title || 'video'});
        })();
      ''');
      var text = raw.toString();
      if (text.startsWith('"') && text.endsWith('"')) {
        text = jsonDecode(text).toString();
      }
      final parsed = jsonDecode(text);
      final vidUrl = (parsed is Map ? parsed['url'] : '')?.toString() ?? '';
      final rawTitle = (parsed is Map ? parsed['title'] : '')?.toString().trim() ?? '';
      if (!vidUrl.startsWith('http')) {
        if (mounted) {
          setState(() => _status = 'No playing video found yet. Tap Play on the video first.');
        }
        return;
      }
      final cleanTitle = MediaService.sanitizeTitle(rawTitle);
      final baseName = (cleanTitle.isEmpty ||
              cleanTitle.toLowerCase() == 'video' ||
              cleanTitle.toLowerCase() == 'instagram')
          ? 'video_${DateTime.now().millisecondsSinceEpoch}'
          : cleanTitle;
      final safeName = '$baseName.mp4';
      final uiId = widget.controller.addDownload(
        url: vidUrl,
        filename: safeName,
        referer: _urlCtrl.text.trim(),
      );
      if (mounted && uiId > 0) {
        Navigator.of(context).pop();
        DownloadProgressDialog.show(
          context,
          controller: widget.controller,
          uiId: uiId,
        );
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'Capture failed: $e');
    }
  }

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
                  onPressed: _loading
                      ? null
                      : () {
                          if (_webCtrl != null) {
                            var raw = _urlCtrl.text.trim();
                            if (!raw.startsWith('http')) raw = 'https://$raw';
                            _webCtrl!.loadRequest(Uri.parse(raw));
                          } else {
                            _sniff();
                          }
                        },
                  child: Text(_webCtrl != null ? 'Go' : 'Scan'),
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
                if (_webCtrl != null)
                  FilledButton.icon(
                    onPressed: _captureFromWebView,
                    icon: const Icon(Icons.download_rounded, size: 18),
                    label: const Text('Capture Video'),
                  )
                else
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
            const SizedBox(height: 6),
            Expanded(
              child: _webCtrl != null
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: WebViewWidget(controller: _webCtrl!),
                    )
                  : ListView.builder(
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
