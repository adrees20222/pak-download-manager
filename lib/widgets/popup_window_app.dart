import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';

import '../services/ipc_server.dart';
import '../services/media_service.dart';
import '../services/pixeldrain_service.dart';

typedef PopupIpcTransport = Future<({int statusCode, Map<String, dynamic> body})>
    Function(String method, String path, Map<String, dynamic>? payload);

class PopupWindowApp extends StatelessWidget {
  const PopupWindowApp({
    super.key,
    this.windowController,
    required this.payload,
    this.ipcPortOverrideForTest,
    this.ipcTokenOverrideForTest,
    this.ipcTransportForTest,
    this.onCloseForTest,
  });

  final WindowController? windowController;
  final Map<String, dynamic> payload;
  final int? ipcPortOverrideForTest;
  final String? ipcTokenOverrideForTest;
  final PopupIpcTransport? ipcTransportForTest;
  final VoidCallback? onCloseForTest;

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
        ipcPortOverrideForTest: ipcPortOverrideForTest,
        ipcTokenOverrideForTest: ipcTokenOverrideForTest,
        ipcTransportForTest: ipcTransportForTest,
        onCloseForTest: onCloseForTest,
      ),
    );
  }
}

class _PopupCapturePage extends StatefulWidget {
  const _PopupCapturePage({
    this.windowController,
    required this.payload,
    this.ipcPortOverrideForTest,
    this.ipcTokenOverrideForTest,
    this.ipcTransportForTest,
    this.onCloseForTest,
  });

  final WindowController? windowController;
  final Map<String, dynamic> payload;
  final int? ipcPortOverrideForTest;
  final String? ipcTokenOverrideForTest;
  final PopupIpcTransport? ipcTransportForTest;
  final VoidCallback? onCloseForTest;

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
  bool _expired = false;
  bool _userEditedName = false;
  bool _usePixeldrainFastMirror = false;
  String? _error;
  String? _playlistRedirectUrl;
  int? _fileSizeBytes;
  String? _fileTypeLabel;
  String? _expectedSha256;
  PixeldrainFileInfo? _pixeldrainInfo;
  MediaInspectionResult? _inspect;
  final _sizes = <MediaFormatOption,String>{};
  MediaFormatOption? _selectedFormat;

  int get _ipcPort => widget.ipcPortOverrideForTest ?? LocalIpcServer.port;

  Future<String> _resolveIpcToken() async {
    if (widget.ipcTokenOverrideForTest != null) {
      return widget.ipcTokenOverrideForTest!;
    }
    return LocalIpcServer.readToken();
  }

  bool get _isPixeldrain =>
      PixeldrainService.isPixeldrainFileUrl(_urlCtrl.text.trim());

  static bool _isHlsOrDashUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('.m3u8') ||
        lower.contains('.mpd') ||
        lower.contains('mpegurl') ||
        lower.contains('/hls/');
  }

  static String resolveInitialFilename({
    required String url,
    required String filename,
    String? pageTitle,
  }) {
    final trimmedName = filename.trim();
    if (!_isHlsOrDashUrl(url)) {
      return trimmedName;
    }
    final lowerName = trimmedName.toLowerCase();
    final isGenericHls = lowerName.isEmpty ||
        lowerName == 'playlist.m3u8' ||
        lowerName == 'index.m3u8' ||
        lowerName == 'master.m3u8' ||
        lowerName == 'chunklist.m3u8' ||
        lowerName.endsWith('.m3u8') ||
        lowerName.endsWith('.mpd');
    if (isGenericHls) {
      final safeTitle = MediaService.sanitizeTitle(pageTitle ?? '');
      if (safeTitle.isNotEmpty) return '$safeTitle.mp4';
      if (lowerName.endsWith('.m3u8')) {
        return '${trimmedName.substring(0, trimmedName.length - 5)}.mp4';
      }
      if (lowerName.endsWith('.mpd')) {
        return '${trimmedName.substring(0, trimmedName.length - 4)}.mp4';
      }
    }
    return trimmedName;
  }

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
    final rawFilename = (widget.payload['filename'] ?? '').toString();
    final pageTitle =
        (widget.payload['pageTitle'] ?? widget.payload['title'])?.toString();
    final isHlsStream = _isHlsOrDashUrl(url);
    final filename = resolveInitialFilename(
      url: url,
      filename: rawFilename,
      pageTitle: pageTitle,
    );
    final saveDir = (widget.payload['saveDir'] ?? '').toString();
    final rawSize = widget.payload['fileSize'];
    if (rawSize is num && rawSize > 0 && !(isHlsStream && rawSize < 512 * 1024)) {
      _fileSizeBytes = rawSize.toInt();
    }
    if (isHlsStream && _fileTypeLabel == null) {
      _fileTypeLabel = 'HLS Stream (.mp4)';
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
    } else if (_isPixeldrain && url.isNotEmpty) {
      _inspectPixeldrain(url);
    } else if (_kind == 'download' &&
        !isHlsStream &&
        _fileSizeBytes == null &&
        url.startsWith('http')) {
      _probeDirectSize(url);
    }
  }

  Future<void> _inspectPixeldrain(String url) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final info = await PixeldrainService.inspect(url);
      if (!mounted) return;
      if (info != null) {
        setState(() {
          _pixeldrainInfo = info;
          _fileSizeBytes = info.sizeBytes;
          _fileTypeLabel = info.fileTypeLabel;
          _expectedSha256 = info.sha256;
          if (!_userEditedName && info.name.isNotEmpty) {
            _nameCtrl.text = info.name;
          }
        });
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _loading = false);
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

    // GUARD (#11): Bare social homepages/feeds are not downloadable videos.
    final feedGuidance = MediaService.bareSocialFeedGuidance(url);
    if (feedGuidance != null) {
      setState(() {
        _loading = false;
        _error = feedGuidance;
        _inspect = null;
        _selectedFormat = null;
        _playlistRedirectUrl = null;
      });
      return;
    }

    // ROUTE (#04): Full playlists always route to Playlist Downloader so
    // availability filtering, quality ceilings, and selection are never bypassed.
    final ytClass = MediaService.classifyYouTubeUrl(url);
    if (ytClass.kind == YouTubeUrlKind.fullPlaylist) {
      setState(() {
        _loading = false;
        _error = null;
        _inspect = null;
        _selectedFormat = null;
        _playlistRedirectUrl = ytClass.canonicalPlaylistUrl ?? url;
      });
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
      _inspect = null;
      _selectedFormat = null;
      _playlistRedirectUrl = null;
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
      if (res.isPlaylist) {
        setState(() {
          _inspect = null;
          _selectedFormat = null;
          _playlistRedirectUrl = url;
        });
        return;
      }
      setState(() {
        _inspect = res;
        _sizes.clear();
        unawaited(MediaService.fillMissingSizes(res, () => mounted &&
            identical(_inspect, res), (f,label) => setState(() => _sizes[f] = label)));
        if (res.formats.isNotEmpty) {
          _selectedFormat = res.formats.first;
        }
        if (res.title.isNotEmpty &&
            (!_userEditedName || _nameCtrl.text.trim().isEmpty)) {
          final ext = _selectedFormat?.extension.isNotEmpty == true
              ? _selectedFormat!.extension
              : 'mp4';
          final safeTitle = MediaService.sanitizeTitle(res.title);
          _nameCtrl.text =
              safeTitle.isNotEmpty ? '$safeTitle.$ext' : res.title;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = MediaService.classifyYtDlpError(e.toString()).userMessage);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String? _lastPlaylistTarget;
  String? _playlistRequestId;
  Future<void> _openInPlaylistDownloader() async {
    final target = (_playlistRedirectUrl ?? _urlCtrl.text).trim();
    if (target.isEmpty || _submitting || _expired) return;
    if (_lastPlaylistTarget != target) {
      _lastPlaylistTarget = target;
      _playlistRequestId = '$pid-${DateTime.now().microsecondsSinceEpoch}';
    }
    setState(() { _submitting = true; _error = null; });
    final ok = await _sendRemoteAction({
      'action': 'open_playlist',
      'url': target,
      'requestId': _playlistRequestId,
      'captureId': widget.payload['captureId'],
    });
    if (!mounted) return;
    if (ok) {
      await _closePopupWindow();
    } else {
      setState(() {
        _submitting = false;
        _error = 'Playlist window did not confirm. Retry to keep this link.';
      });
    }
  }

  Future<void> _openInBuiltInBrowser() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    await _sendRemoteAction({'action': 'open_browser', 'url': url});
    await _closePopupWindow();
  }

  Future<void> _closePopupWindow() async {
    if (widget.onCloseForTest != null) {
      widget.onCloseForTest!();
      return;
    }
    if (widget.windowController != null) {
      await widget.windowController!.hide();
    } else {
      exit(0);
    }
  }

  Future<bool> _sendRemoteAction(Map<String, dynamic> body) async {
    bool accepted(int code, Map data) => code == 200 && data['ok'] == true &&
        (body['action'] != 'open_playlist' || data['playlistAccepted'] == true);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final test = widget.ipcTransportForTest;
      if (test != null) {
        final result = await test('POST', '/action', body).timeout(const Duration(seconds: 4));
        return accepted(result.statusCode, result.body);
      }
      final token = await _resolveIpcToken();
      final req = await client.postUrl(Uri.parse('http://127.0.0.1:$_ipcPort/action'));
      req.headers.contentType = ContentType.json;
      if (token.isNotEmpty) req.headers.set('x-pak-token', token);
      req.write(jsonEncode(body));
      final resp = await req.close().timeout(const Duration(seconds: 4));
      final data = jsonDecode(await utf8.decoder.bind(resp).join().timeout(const Duration(seconds: 2)));
      return data is Map && accepted(resp.statusCode, data);
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _dismissPopup() async {
    final captureId = widget.payload['captureId']?.toString();
    if (captureId != null && captureId.isNotEmpty) {
      await _sendRemoteAction({
        'action': 'capture_dismissed',
        'captureId': captureId,
      });
    }
    await _closePopupWindow();
  }

  Future<void> _startDownload({bool queueOnly = false}) async {
    if (_submitting || _expired) return;
    setState(() => _submitting = true);
    try {
      final targetUrl = _selectedFormat?.directUrl.isNotEmpty == true
          ? _selectedFormat!.directUrl
          : _urlCtrl.text.trim();

      String filename = _nameCtrl.text.trim();
      if (_kind == 'media' &&
          _inspect != null &&
          _selectedFormat != null &&
          !_userEditedName) {
        final safeTitle = MediaService.sanitizeTitle(_inspect!.title);
        final ext = _selectedFormat!.extension.isNotEmpty
            ? _selectedFormat!.extension
            : 'mp4';
        if (safeTitle.isNotEmpty) {
          filename = '$safeTitle.$ext';
        }
      }
      final saveDir = _saveDirCtrl.text.trim();

      final token = await _resolveIpcToken();
      final Map<String, dynamic> capturePayload;
      if (_kind == 'media' &&
          _inspect != null &&
          _inspect!.isPlaylist &&
          _inspect!.playlistEntries.isNotEmpty) {
        capturePayload = {
          'confirmed': true,
          'captureId': widget.payload['captureId']?.toString(),
          'kind': 'media_playlist',
          'url': _urlCtrl.text.trim(),
          'saveDir': saveDir.isNotEmpty ? saveDir : null,
          'queueOnly': queueOnly,
          'entries': _inspect!.playlistEntries
              .map((e) => {'title': e.title, 'url': e.url})
              .toList(),
        };
      } else {
        final fmtUa = _selectedFormat?.userAgent;
        final useFmtHeaders = fmtUa != null && fmtUa.isNotEmpty;
        capturePayload = {
          'confirmed': true,
          'captureId': widget.payload['captureId']?.toString(),
          'kind': _kind == 'torrent' ? 'torrent' : 'download',
          'url': targetUrl,
          'filename': filename.isNotEmpty ? filename : null,
          'saveDir': saveDir.isNotEmpty ? saveDir : null,
          'queueOnly': queueOnly,
          'expectedSha256': _expectedSha256,
          'usePixeldrainFastMirror': _isPixeldrain ? _usePixeldrainFastMirror : null,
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
        };
      }

      late final int statusCode;
      late final String respBody;
      if (widget.ipcTransportForTest != null) {
        final res = await widget.ipcTransportForTest!(
          'POST',
          '/capture',
          capturePayload,
        );
        statusCode = res.statusCode;
        respBody = jsonEncode(res.body);
      } else {
        final client = HttpClient();
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:$_ipcPort/capture'),
        );
        req.headers.contentType = ContentType.json;
        if (token.isNotEmpty) {
          req.headers.set('x-pak-token', token);
        }
        req.write(jsonEncode(capturePayload));
        final resp = await req.close();
        respBody = await utf8.decoder.bind(resp).join();
        statusCode = resp.statusCode;
        client.close(force: true);
      }

      if (statusCode == HttpStatus.conflict ||
          respBody.contains('CAPTURE_EXPIRED')) {
        if (mounted) {
          setState(() {
            _expired = true;
            _error = 'Capture expired. Check your browser downloads before trying again.';
            _submitting = false;
          });
        }
        return;
      }

      if (statusCode < 200 || statusCode >= 300 ||
          (respBody.isNotEmpty && jsonDecode(respBody)['ok'] == false)) {
        throw HttpException(
          'Main window rejected capture (HTTP $statusCode): $respBody',
        );
      }

      // INVARIANT (#02 & #16): Close the standalone Details popup immediately
      // once the desktop engine confirms durable queue persistence (HTTP 200).
      // Never transition into a 2nd "Download in Background" progress view.
      await _closePopupWindow();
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
              onChanged: (_) => _userEditedName = true,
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
            if (_fileSizeBytes != null || _fileTypeLabel != null || _isPixeldrain) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  if (_fileTypeLabel != null)
                    Chip(
                      visualDensity: VisualDensity.compact,
                      avatar: const Icon(Icons.description_outlined, size: 16),
                      label: Text('Type: $_fileTypeLabel'),
                    ),
                  Chip(
                    visualDensity: VisualDensity.compact,
                    avatar: const Icon(Icons.data_usage_rounded, size: 16),
                    label: Text(
                      'Size: ${_fileSizeBytes != null ? _formatSize(_fileSizeBytes!) : (_isHlsOrDashUrl(_urlCtrl.text.trim()) ? 'HLS Stream (Auto)' : 'Unknown')}',
                    ),
                  ),
                  if (_isPixeldrain)
                    Chip(
                      visualDensity: VisualDensity.compact,
                      avatar: Icon(
                        _pixeldrainInfo?.hasSha256 == true
                            ? Icons.verified_outlined
                            : Icons.info_outline,
                        size: 16,
                      ),
                      label: Text(
                        _pixeldrainInfo?.hasSha256 == true
                            ? 'SHA-256 Ready'
                            : 'Unverified (No Hash)',
                      ),
                    ),
                ],
              ),
              if (_isPixeldrain)
                CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  value: _usePixeldrainFastMirror,
                  onChanged: _submitting
                      ? null
                      : (v) => setState(
                            () => _usePixeldrainFastMirror = v ?? false,
                          ),
                  title: const Text(
                    'Use optional third-party fast mirror (instead of official Pixeldrain)',
                    style: TextStyle(fontSize: 12),
                  ),
                  subtitle: const Text(
                    'No cookies/auth sent; verified against official SHA-256 when available.',
                    style: TextStyle(fontSize: 11),
                  ),
                ),
            ],
            const SizedBox(height: 10),
            if (_loading) ...[
              const LinearProgressIndicator(),
              const SizedBox(height: 8),
              Text(
                _isPixeldrain
                    ? 'Inspecting Pixeldrain file name, type, size & SHA-256...'
                    : 'Fetching available resolutions & file sizes...',
              ),
            ] else if (_playlistRedirectUrl != null) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Playlist detected — open in Playlist Downloader to pick videos, availability filters, and quality.',
                      style: TextStyle(color: cs.onPrimaryContainer, fontSize: 12),
                    ),
                    const SizedBox(height: 10),
                    if (_error != null) Text(_error!),
                    FilledButton.icon(
                      onPressed: _submitting ? null : _openInPlaylistDownloader,
                      icon: const Icon(Icons.playlist_play_rounded, size: 18),
                      label: const Text('Open in Playlist Downloader'),
                    ),
                  ],
                ),
              ),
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
                              '${f.label} (${_sizes[f] ?? f.sizeLabel})',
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
                  onPressed: (_expired || _submitting ||
                          (_kind == 'media' && (_loading || _inspect == null)))
                      ? null
                      : () => _startDownload(queueOnly: true),
                  icon: const Icon(Icons.schedule_rounded, size: 17),
                  label: const Text('Download Later'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: (_expired || _submitting ||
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
