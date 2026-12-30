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
  bool _userEditedName = false;
  bool _usePixeldrainFastMirror = false;
  String? _error;
  int? _fileSizeBytes;
  String? _fileTypeLabel;
  String? _expectedSha256;
  PixeldrainFileInfo? _pixeldrainInfo;
  MediaInspectionResult? _inspect;
  MediaFormatOption? _selectedFormat;

  // Standalone tray progress mode (BUG 06): when main window is hidden in tray,
  // transition this lightweight OS window in-place into a live progress view
  // with Pause/Resume, Cancel, Download in Background, and Open Main Window.
  int? _progressTaskId;
  Map<String, dynamic>? _progressTask;
  Timer? _progressPollTimer;
  String _ipcToken = '';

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
    _progressPollTimer?.cancel();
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

  Future<void> _openInBuiltInBrowser() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    await _sendRemoteAction({'action': 'open_browser', 'url': url});
    await _closePopupWindow();
  }

  Future<void> _closePopupWindow() async {
    _progressClosed = true;
    _progressPollTimer?.cancel();
    _progressPollTimer = null;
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

  Future<void> _sendRemoteAction(Map<String, dynamic> body) async {
    if (widget.ipcTransportForTest != null) {
      try {
        await widget.ipcTransportForTest!('POST', '/action', body);
      } catch (_) {}
      return;
    }
    try {
      final token = _ipcToken.isNotEmpty ? _ipcToken : await _resolveIpcToken();
      final client = HttpClient();
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:$_ipcPort/action'),
      );
      req.headers.contentType = ContentType.json;
      if (token.isNotEmpty) req.headers.set('x-pak-token', token);
      req.write(jsonEncode(body));
      final resp = await req.close().timeout(const Duration(seconds: 2));
      await resp.drain<void>();
      client.close(force: true);
    } catch (_) {}
  }

  void _enterProgressMode(
    int taskId,
    String token, {
    required String fallbackName,
  }) {
    _progressPollTimer?.cancel();
    _ipcToken = token;
    setState(() {
      _submitting = false;
      _progressTaskId = taskId;
      _progressTask = {
        'uiId': taskId,
        'filename': fallbackName.isNotEmpty ? fallbackName : 'Downloading...',
        'status': 'running',
        'downloadedBytes': 0,
        'totalBytes': _fileSizeBytes,
        'speedBps': 0,
        'expectedSha256': _expectedSha256,
      };
    });
    unawaited(_pollProgressTask());
  }

  bool _polling = false;
  int _pollFailures = 0;
  bool _progressClosed = false;

  Future<void> _pollProgressTask() async {
    final tid = _progressTaskId;
    if (tid == null || !mounted || _progressClosed || _polling) return;
    _progressPollTimer?.cancel();
    _polling = true;
    var terminal = false;
    HttpClient? client;
    try {
      final path = '/tasks/$tid/progress';
      final transport = widget.ipcTransportForTest;
      final int status;
      final Map<String, dynamic> body;
      if (transport != null) {
        final res = await transport('GET', path, null).timeout(const Duration(seconds: 2));
        status = res.statusCode;
        body = res.body;
      } else {
        client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
        final req = await client.getUrl(Uri.parse('http://127.0.0.1:$_ipcPort$path'));
        req.headers.set('x-pak-token', _ipcToken);
        final resp = await req.close().timeout(const Duration(seconds: 2));
        status = resp.statusCode;
        body = jsonDecode(await utf8.decoder.bind(resp).join().timeout(const Duration(seconds: 2))) as Map<String,dynamic>;
      }
      if (!mounted || _progressClosed || _progressTaskId != tid) return;
      if (status == 404) {
        terminal = true;
        setState(() => _progressTask = {...?_progressTask, 'status':'removed'});
        return;
      }
      final raw = body['task'];
      if (status != 200 || raw is! Map || raw['uiId'] != tid) {
        throw const FormatException('Missing task progress');
      }
      terminal = const {'completed','failed','cancelled'}.contains(raw['status']);
      setState(() {
        _progressTask = Map<String,dynamic>.from(raw);
        _pollFailures = 0;
      });
    } catch (_) {
      if (mounted && !_progressClosed) setState(() => _pollFailures++);
    } finally {
      client?.close(force: true);
      _polling = false;
      if (!terminal && mounted && !_progressClosed && _progressTaskId == tid) {
        _progressPollTimer = Timer(Duration(milliseconds: 400 << _pollFailures.clamp(0, 4)),
            () => unawaited(_pollProgressTask()));
      }
    }
  }

  Future<void> _confirmCancelFromProgress() async {
    final tid = _progressTaskId;
    if (tid == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cancel Download?'),
        content: const Text(
          'Stop and remove this active download from Pak Download Manager?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep Downloading'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Cancel Download'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _sendRemoteAction({'action': 'cancel', 'uiId': tid});
      await _closePopupWindow();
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
    if (_submitting) return;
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
            _error =
                'Capture timed out — your browser has already resumed the download.';
            _submitting = false;
          });
        }
        return;
      }

      if (statusCode < 200 || statusCode >= 300) {
        throw HttpException(
          'Main window rejected capture (HTTP $statusCode): $respBody',
        );
      }

      // If the main window is minimized to the Windows system tray and the user
      // started downloading immediately, transition this lightweight popup into
      // the live progress view so Pause / Cancel / Background / Open Main Window
      // remain immediately accessible without restoring the tray prematurely.
      if (!queueOnly) {
        try {
          final decoded = jsonDecode(respBody);
          if (decoded is Map && decoded['mainWindowHidden'] == true) {
            final tid = int.tryParse('${decoded['taskId'] ?? ''}') ?? 0;
            if (tid > 0 && mounted) {
              _enterProgressMode(
                tid,
                token,
                fallbackName: filename.isNotEmpty
                    ? filename
                    : _deriveFallbackName(targetUrl),
              );
              return;
            }
          }
        } catch (_) {}
      }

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

  Widget _buildStandaloneProgressView(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = _progressTask ?? const <String, dynamic>{};
    final tid = _progressTaskId ?? 0;
    final filename = (t['filename'] ?? 'Downloading...').toString();
    final status = (t['status'] ?? 'running').toString();
    final done = (t['downloadedBytes'] as num?)?.toInt() ?? 0;
    final total = (t['totalBytes'] as num?)?.toInt();
    final speed = (t['speedBps'] as num?)?.toInt() ?? 0;
    final err = t['error']?.toString();
    final sha = t['expectedSha256']?.toString();
    final removed = status == 'removed' || status == 'cancelled';
    final isRunning = status == 'running';
    final isDone = status == 'completed';
    final isFailed = status == 'failed';
    final progress = (total != null && total > 0)
        ? (done / total).clamp(0.0, 1.0)
        : (isDone ? 1.0 : null);
    final pctLabel = progress != null ? '${(progress * 100).round()}%' : '...';

    String etaText = '--';
    if (isRunning && speed > 0 && total != null && total > done) {
      final secs = ((total - done) / speed).round();
      if (secs < 60) {
        etaText = '${secs}s';
      } else if (secs < 3600) {
        etaText = '${secs ~/ 60}m ${secs % 60}s';
      } else {
        etaText = '${secs ~/ 3600}h ${(secs % 3600) ~/ 60}m';
      }
    }

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Icon(
              isDone
                  ? Icons.check_circle_rounded
                  : isFailed
                      ? Icons.error_outline_rounded
                      : Icons.downloading_rounded,
              color: isFailed ? cs.error : cs.primary,
            ),
            const SizedBox(width: 8),
            Text(
              isDone
                  ? 'Download Complete'
                  : isFailed
                      ? 'Download Failed'
                      : 'Downloading',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Download in Background',
            icon: const Icon(Icons.close),
            onPressed: _closePopupWindow,
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              filename,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            if (removed) const Text('Task removed')
            else if (_pollFailures > 0) const Text('Connection lost. Reconnecting…'),
            LinearProgressIndicator(
              value: progress,
              minHeight: 8,
              borderRadius: BorderRadius.circular(6),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  '${_formatSize(done)} / ${total != null && total > 0 ? _formatSize(total) : 'Unknown'} ($pctLabel)',
                  style: const TextStyle(fontSize: 12.5),
                ),
                Text(
                  status.toUpperCase(),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: isFailed ? cs.error : cs.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Speed: ${speed > 0 ? '${_formatSize(speed)}/s' : '--'}  •  Remaining: $etaText',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (sha != null && sha.length == 64) ...[
              const SizedBox(height: 6),
              Text(
                'Integrity: Official SHA-256 verification active',
                style: TextStyle(fontSize: 12, color: cs.primary),
              ),
            ],
            if (err != null && err.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                err,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: cs.error),
              ),
            ],
            const Spacer(),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              children: [
                if (!isDone && !removed && _pollFailures == 0)
                  OutlinedButton.icon(
                    onPressed: () async {
                      await _sendRemoteAction({
                        'action': isRunning ? 'pause' : 'resume',
                        'uiId': tid,
                      });
                      await _pollProgressTask();
                    },
                    icon: Icon(
                      isRunning ? Icons.pause_rounded : Icons.play_arrow_rounded,
                      size: 18,
                    ),
                    label: Text(isRunning ? 'Pause' : 'Resume'),
                  ),
                if (!isDone && !removed && _pollFailures == 0)
                  OutlinedButton.icon(
                    onPressed: _confirmCancelFromProgress,
                    icon: const Icon(Icons.cancel_outlined, size: 18),
                    label: const Text('Cancel'),
                  ),
                TextButton(
                  onPressed: _closePopupWindow,
                  child: Text(isDone ? 'Close' : 'Download in Background'),
                ),
                FilledButton.icon(
                  onPressed: () async {
                    await _sendRemoteAction({'action': 'showMain', 'uiId': tid});
                    await _closePopupWindow();
                  },
                  icon: const Icon(Icons.open_in_new_rounded, size: 17),
                  label: const Text('Open Main Window'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_progressTaskId != null) {
      return _buildStandaloneProgressView(context);
    }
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
