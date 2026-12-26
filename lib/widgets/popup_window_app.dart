import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';

import '../services/ipc_server.dart';
import '../services/media_service.dart';

class PopupWindowApp extends StatelessWidget {
  const PopupWindowApp({
    super.key,
    this.windowController,
    required this.payload,
  });

  final WindowController? windowController;
  final Map<String, dynamic> payload;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pak Download Manager - Capture',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF006A4E),
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF006A4E),
        brightness: Brightness.dark,
      ),
      home: _PopupCapturePage(
        windowController: windowController,
        payload: payload,
      ),
    );
  }
}

class _PopupCapturePage extends StatefulWidget {
  const _PopupCapturePage({
    this.windowController,
    required this.payload,
  });

  final WindowController? windowController;
  final Map<String, dynamic> payload;

  @override
  State<_PopupCapturePage> createState() => _PopupCapturePageState();
}

class _PopupCapturePageState extends State<_PopupCapturePage> {
  late final TextEditingController _urlCtrl;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _saveDirCtrl;

  String get _kind => (widget.payload['kind'] ?? 'download').toString();

  bool _loading = false;
  bool _submitting = false;
  String? _error;
  int? _fileSizeBytes;
  MediaInspectionResult? _inspect;
  MediaFormatOption? _selectedFormat;

  bool get _isPixeldrain =>
      _urlCtrl.text.trim().toLowerCase().contains('pixeldrain.com/');

  String _formatSize(int bytes) {
    if (bytes <= 0) return 'Unknown';
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '$bytes B';
  }

  @override
  void initState() {
    super.initState();
    final url = (widget.payload['url'] ?? '').toString();
    final filename = (widget.payload['filename'] ?? '').toString();
    final saveDir = (widget.payload['saveDir'] ?? '').toString();
    final rawSize = widget.payload['fileSize'];
    if (rawSize is num && rawSize > 0) {
      _fileSizeBytes = rawSize.toInt();
    }
    _urlCtrl = TextEditingController(text: url);
    _nameCtrl = TextEditingController(
      text: filename.isNotEmpty ? filename : _deriveFallbackName(url),
    );
    _saveDirCtrl = TextEditingController(text: saveDir);

    if (widget.windowController != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        widget.windowController?.show();
      });
    }

    if (_kind == 'media' && url.isNotEmpty) {
      _inspectMedia();
    } else if (_kind == 'download' &&
        _fileSizeBytes == null &&
        url.startsWith('http')) {
      _probeDirectSize(url);
    }
  }

  Future<void> _probeDirectSize(String url) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 4);
    try {
      final uri = Uri.tryParse(url);
      if (uri == null) return;
      final req = await client.headUrl(uri);
      final ua = (widget.payload['ua'] ?? widget.payload['userAgent'])?.toString();
      if (ua != null && ua.isNotEmpty) req.headers.set('user-agent', ua);
      final ref = widget.payload['referer']?.toString();
      if (ref != null && ref.isNotEmpty) req.headers.set('referer', ref);
      final ck = widget.payload['cookies']?.toString();
      if (ck != null && ck.isNotEmpty) req.headers.set('cookie', ck);
      final resp = await req.close().timeout(const Duration(seconds: 4));
      await resp.drain<void>();
      if (resp.contentLength > 0 && mounted) {
        setState(() => _fileSizeBytes = resp.contentLength);
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _nameCtrl.dispose();
    _saveDirCtrl.dispose();
    super.dispose();
  }

  String _deriveFallbackName(String url) {
    if (url.startsWith('magnet:')) {
      final dn = Uri.tryParse(url)?.queryParameters['dn'];
      if (dn != null && dn.trim().isNotEmpty) return dn.trim();
      return 'Torrent Magnet Download';
    }
    final uri = Uri.tryParse(url);
    if (uri != null && uri.pathSegments.isNotEmpty) {
      final nonEmpty = uri.pathSegments.where((s) => s.trim().isNotEmpty).toList();
      if (nonEmpty.isNotEmpty) {
        final last = nonEmpty.last.trim();
        if (last.isNotEmpty) return last;
      }
    }
    return 'media_download';
  }

  Future<void> _inspectMedia() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    setState(() {
      _loading = true;
      _error = null;
      _inspect = null;
      _selectedFormat = null;
    });
    try {
      final rawCookies = widget.payload['cookies']?.toString();
      final res = await MediaService.inspectUrl(
        url,
        cookies: rawCookies != null && rawCookies.trim().isNotEmpty
            ? rawCookies
            : null,
      );
      if (!mounted) return;
      setState(() {
        _inspect = res;
        if (res.formats.isNotEmpty) {
          _selectedFormat = res.formats.first;
        }
        if (res.title.isNotEmpty && _nameCtrl.text.trim().isEmpty) {
          _nameCtrl.text = res.title;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = MediaService.classifyYtDlpError(e.toString()).userMessage);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _openInBuiltInBrowser() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    try {
      final token = await LocalIpcServer.readToken();
      final client = HttpClient();
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${LocalIpcServer.port}/action'),
      );
      req.headers.contentType = ContentType.json;
      if (token.isNotEmpty) {
        req.headers.set('x-pak-token', token);
      }
      req.write(jsonEncode({'action': 'open_browser', 'url': url}));
      final resp = await req.close();
      await resp.drain<void>();
      client.close(force: true);
    } catch (_) {}
    if (widget.windowController != null) {
      await widget.windowController!.hide();
    } else {
      exit(0);
    }
  }

  Future<void> _dismissPopup() async {
    final captureId = widget.payload['captureId']?.toString();
    if (captureId != null && captureId.isNotEmpty) {
      try {
        final token = await LocalIpcServer.readToken();
        final client = HttpClient();
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${LocalIpcServer.port}/action'),
        );
        req.headers.contentType = ContentType.json;
        if (token.isNotEmpty) req.headers.set('x-pak-token', token);
        req.write(jsonEncode({
          'action': 'capture_dismissed',
          'captureId': captureId,
        }));
        final resp = await req.close().timeout(const Duration(seconds: 2));
        await resp.drain<void>();
        client.close(force: true);
      } catch (_) {}
    }
    if (widget.windowController != null) {
      await widget.windowController!.hide();
    } else {
      exit(0);
    }
  }

  Future<void> _startDownload({bool queueOnly = false}) async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      final targetUrl = _selectedFormat?.directUrl.isNotEmpty == true
          ? _selectedFormat!.directUrl
          : _urlCtrl.text.trim();

      String filename = _nameCtrl.text.trim();
      if (_kind == 'media' && _inspect != null && _selectedFormat != null) {
        final safeTitle = MediaService.sanitizeTitle(_inspect!.title);
        final ext = _selectedFormat!.extension.isNotEmpty
            ? _selectedFormat!.extension
            : 'mp4';
        if (safeTitle.isNotEmpty) {
          filename = '$safeTitle.$ext';
        }
      }
      final saveDir = _saveDirCtrl.text.trim();

      final token = await LocalIpcServer.readToken();
      final client = HttpClient();
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${LocalIpcServer.port}/capture'),
      );
      req.headers.contentType = ContentType.json;
      if (token.isNotEmpty) {
        req.headers.set('x-pak-token', token);
      }
      if (_kind == 'media' &&
          _inspect != null &&
          _inspect!.isPlaylist &&
          _inspect!.playlistEntries.isNotEmpty) {
        req.write(jsonEncode({
          'confirmed': true,
          'captureId': widget.payload['captureId']?.toString(),
          'kind': 'media_playlist',
          'url': _urlCtrl.text.trim(),
          'saveDir': saveDir.isNotEmpty ? saveDir : null,
          'queueOnly': queueOnly,
          'entries': _inspect!.playlistEntries
              .map((e) => {'title': e.title, 'url': e.url})
              .toList(),
        }));
      } else {
        final fmtUa = _selectedFormat?.userAgent;
        final useFmtHeaders = fmtUa != null && fmtUa.isNotEmpty;
        req.write(jsonEncode({
          'confirmed': true,
          'captureId': widget.payload['captureId']?.toString(),
          'kind': _kind == 'torrent' ? 'torrent' : 'download',
          'url': targetUrl,
          'filename': filename.isNotEmpty ? filename : null,
          'saveDir': saveDir.isNotEmpty ? saveDir : null,
          'queueOnly': queueOnly,
          'audioUrl': _selectedFormat?.audioUrl,
          'sourcePageUrl': _kind == 'media' ? _urlCtrl.text.trim() : null,
          'ytDlpFormat': _selectedFormat?.formatSelector,
          'userAgent': useFmtHeaders
              ? fmtUa
              : (widget.payload['ua'] ?? widget.payload['userAgent'])
                  ?.toString(),
          'referer': useFmtHeaders
              ? _selectedFormat?.referer
              : widget.payload['referer']?.toString(),
          'cookies': useFmtHeaders
              ? _selectedFormat?.cookies
              : widget.payload['cookies']?.toString(),
        }));
      }
      final resp = await req.close();
      final respBody = await utf8.decoder.bind(resp).join();
      client.close(force: true);

      if (resp.statusCode == HttpStatus.conflict ||
          respBody.contains('CAPTURE_EXPIRED')) {
        if (mounted) {
          setState(() {
            _error =
                'Capture timed out — your browser has already resumed the download.';
            _submitting = false;
          });
        }
        return;
      }

      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException(
          'Main window rejected capture (HTTP ${resp.statusCode}): $respBody',
        );
      }

      if (widget.windowController != null) {
        await widget.windowController!.hide();
      } else {
        exit(0);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = 'Failed to queue download: $e';
          _submitting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final title = switch (_kind) {
      'media' => 'Media Download Capture',
      'torrent' => 'Torrent / Magnet Capture',
      _ => 'New Download Capture',
    };

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Icon(
              _kind == 'torrent'
                  ? Icons.hub_outlined
                  : _kind == 'media'
                      ? Icons.video_library_outlined
                      : Icons.download_rounded,
              color: cs.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Close',
            icon: const Icon(Icons.close),
            onPressed: _submitting ? null : _dismissPopup,
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _urlCtrl,
              readOnly: _kind != 'media',
              decoration: InputDecoration(
                labelText: _kind == 'torrent' ? 'Magnet / Torrent URL' : 'URL',
                border: const OutlineInputBorder(),
                isDense: true,
                suffixIcon: _kind == 'media'
                    ? IconButton(
                        icon: const Icon(Icons.refresh),
                        onPressed: _loading ? null : _inspectMedia,
                      )
                    : null,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: 'File / Task Name',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _saveDirCtrl,
              decoration: const InputDecoration(
                labelText: 'Save To Folder',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            if (_fileSizeBytes != null || _isPixeldrain) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  if (_fileSizeBytes != null)
                    Chip(
                      visualDensity: VisualDensity.compact,
                      avatar: const Icon(Icons.data_usage_rounded, size: 16),
                      label: Text('Size: ${_formatSize(_fileSizeBytes!)}'),
                    ),
                  if (_isPixeldrain)
                    const Chip(
                      visualDensity: VisualDensity.compact,
                      avatar: Icon(Icons.bolt_rounded, size: 16),
                      label: Text('Pixeldrain Fast Mirror'),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 10),
            if (_loading) ...[
              const LinearProgressIndicator(),
              const SizedBox(height: 8),
              const Text('Fetching available resolutions & file sizes...'),
            ] else if (_error != null) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.errorContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _error!,
                      style: TextStyle(color: cs.onErrorContainer, fontSize: 12),
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _loading ? null : _inspectMedia,
                          icon: const Icon(Icons.refresh, size: 16),
                          label: const Text('Retry'),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: _openInBuiltInBrowser,
                          icon: const Icon(Icons.travel_explore_rounded, size: 16),
                          label: const Text('Open in Browser'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ] else if (_inspect != null) ...[
              Text(
                _inspect!.title,
                style: const TextStyle(fontWeight: FontWeight.w600),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 8),
              if (_inspect!.isPlaylist)
                Text(
                  'Playlist detected: ${_inspect!.playlistEntries.length} items',
                  style: TextStyle(color: cs.primary, fontSize: 13),
                )
              else if (_inspect!.formats.isNotEmpty)
                Expanded(
                  child: DropdownButtonFormField<MediaFormatOption>(
                    initialValue: _selectedFormat,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Quality / Format / Size',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: _inspect!.formats
                        .map(
                          (f) => DropdownMenuItem(
                            value: f,
                            child: Text(
                              '${f.label} (${f.sizeLabel})',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) => setState(() => _selectedFormat = v),
                  ),
                ),
            ] else if (_kind == 'torrent') ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text(
                  'Ready to start torrent/magnet download via the Pak Download Manager engine.',
                  style: TextStyle(fontSize: 13),
                ),
              ),
            ],
            const Spacer(),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: _submitting ? null : _dismissPopup,
                  child: const Text('Cancel'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: (_submitting ||
                          (_kind == 'media' && (_loading || _inspect == null)))
                      ? null
                      : () => _startDownload(queueOnly: true),
                  icon: const Icon(Icons.schedule_rounded, size: 17),
                  label: const Text('Download Later'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: (_submitting ||
                          (_kind == 'media' && (_loading || _inspect == null)))
                      ? null
                      : () => _startDownload(queueOnly: false),
                  icon: _submitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.download_rounded),
                  label: Text(
                    _kind == 'torrent' ? 'Start Torrent' : 'Start Download',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
