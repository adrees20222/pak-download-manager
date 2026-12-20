import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/services/vault_service.dart';
import 'package:path_provider/path_provider.dart';

enum StatusFilter {
  all('All'),
  inProgress('In Progress'),
  completed('Completed'),
  paused('Paused'),
  queued('Queued'),
  failed('Failed');

  final String label;
  const StatusFilter(this.label);
}

enum OnFinishAction {
  none('Do Nothing'),
  exitApp('Exit App'),
  shutdownPc('Shutdown PC');

  final String label;
  const OnFinishAction(this.label);
}

class DownloadController extends ChangeNotifier {
  final PakEngineFfi _ffi;
  final List<DownloadItem> _items = [];
  final Map<int, bool> _dartCancelFlags = {};
  final Map<int, Process> _ytDlpProcs = {};
  final Set<int> _muxingIds = {};
  bool _androidBgActive = false;
  Timer? _pollTimer;
  Timer? _schedulerTimer;
  int _nextUiId = 1;

  bool proMode = true;
  bool wifiOnlyMode = false;
  bool batteryGuardEnabled = true;
  bool vaultUnlocked = false;
  bool clipboardAutoDetect = true;
  bool minimizeToTray = true;
  bool confirmDelete = false;
  bool useDoh = false;
  bool customSaveDirSet = false;
  bool welcomeShown = false;
  String duplicateRule = 'rename'; // rename, overwrite, skip
  String proxyMode = 'system'; // system, manual, none
  String proxyHost = '';
  int proxyPort = 8080;
  String browserCaptureExts =
      'zip,rar,7z,tar,gz,xz,bz2,exe,msi,apk,dmg,deb,appimage,iso,mp4,mkv,webm,avi,mov,mp3,flac,aac,m4a,pdf,docx,xlsx,pptx,epub';
  String browserExcludePatterns =
      '*gstatic.com/*/sounds/*, *doubleclick.net/*, *google-analytics.com/*';

  bool schedulerEnabled = false;
  int scheduleStartHour = 1;
  int scheduleStartMinute = 0;
  int scheduleStopHour = 7;
  int scheduleStopMinute = 0;
  OnFinishAction onFinishAction = OnFinishAction.none;

  int defaultMaxConnections = 8;
  int globalSpeedLimitKbps = 0;
  String defaultSaveDir = '';
  String _pakDmDefaultDir = '';
  DownloadCategory selectedCategory = DownloadCategory.all;
  StatusFilter selectedStatus = StatusFilter.all;
  String searchQuery = '';

  String get pakDmDefaultDir =>
      _pakDmDefaultDir.isNotEmpty ? _pakDmDefaultDir : defaultSaveDir;

  void markWelcomeShown() {
    if (welcomeShown) return;
    welcomeShown = true;
    _saveState();
  }

  DownloadController({PakEngineFfi? ffi}) : _ffi = ffi ?? PakEngineFfi();

  bool get engineReady => _ffi.isAvailable;

  int countForCategory(DownloadCategory c) {
    final visible = _items.where((i) => !i.isVaulted || vaultUnlocked);
    if (c == DownloadCategory.all) return visible.length;
    return visible.where((i) => i.category == c).length;
  }

  DownloadItem? findByUiId(int uiId) {
    for (final item in _items) {
      if (item.uiId == uiId) return item;
    }
    return null;
  }

  List<DownloadItem> get items {
    return _items.where((item) {
      if (item.isVaulted && !vaultUnlocked) {
        return false;
      }
      if (selectedStatus != StatusFilter.all) {
        final match = switch (selectedStatus) {
          StatusFilter.inProgress => item.status == DownloadItemStatus.running,
          StatusFilter.completed => item.status == DownloadItemStatus.completed,
          StatusFilter.paused => item.status == DownloadItemStatus.paused,
          StatusFilter.queued => item.status == DownloadItemStatus.queued,
          StatusFilter.failed => item.status == DownloadItemStatus.failed,
          StatusFilter.all => true,
        };
        if (!match) return false;
      }
      if (selectedCategory != DownloadCategory.all &&
          item.category != selectedCategory) {
        return false;
      }
      if (searchQuery.trim().isNotEmpty) {
        final q = searchQuery.trim().toLowerCase();
        if (!item.filename.toLowerCase().contains(q) &&
            !item.url.toLowerCase().contains(q)) {
          return false;
        }
      }
      return true;
    }).toList();
  }

  int get totalSpeedBps => _items
      .where((i) => i.status == DownloadItemStatus.running)
      .fold(0, (sum, i) => sum + i.speedBps);

  int get activeCount =>
      _items.where((i) => i.status == DownloadItemStatus.running).length;

  int get queuedCount =>
      _items.where((i) => i.status == DownloadItemStatus.queued).length;

  int get pausedCount =>
      _items.where((i) => i.status == DownloadItemStatus.paused).length;

  int get completedCount =>
      _items.where((i) => i.status == DownloadItemStatus.completed).length;

  int get failedCount =>
      _items.where((i) => i.status == DownloadItemStatus.failed).length;

  Future<void> init() async {
    await _resolveDefaultSaveDir();
    await _loadState();
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _drainEngineEvents(),
    );
    _schedulerTimer?.cancel();
    _schedulerTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _checkScheduler(),
    );
  }

  void _checkScheduler() {
    if (!schedulerEnabled) return;
    final now = DateTime.now();
    if (now.hour == scheduleStartHour && now.minute == scheduleStartMinute) {
      startAll();
    } else if (now.hour == scheduleStopHour && now.minute == scheduleStopMinute) {
      stopAll();
    }
  }

  /// Builds the canonical `PakDM` subfolder path inside a given Downloads root.
  static String buildPakDmDir(String downloadsRoot) {
    final trimmed = downloadsRoot.trim().replaceAll(RegExp(r'[/\\]+$'), '');
    if (trimmed.isEmpty) return 'PakDM';
    if (trimmed.toLowerCase().endsWith('${Platform.pathSeparator}pakdm') ||
        trimmed.toLowerCase().endsWith('/pakdm')) {
      return trimmed;
    }
    return '$trimmed${Platform.pathSeparator}PakDM';
  }

  Future<void> _resolveDefaultSaveDir() async {
    if (Platform.isAndroid) {
      try {
        final pubDir = Directory('/storage/emulated/0/Download/PakDM');
        await pubDir.create(recursive: true);
        _pakDmDefaultDir = pubDir.path;
        if (defaultSaveDir.isEmpty) defaultSaveDir = _pakDmDefaultDir;
        return;
      } catch (_) {}
    }
    try {
      final dl = await getDownloadsDirectory();
      if (dl != null) {
        final pakDir = Directory(buildPakDmDir(dl.path));
        await pakDir.create(recursive: true);
        _pakDmDefaultDir = pakDir.path;
        if (defaultSaveDir.isEmpty) defaultSaveDir = _pakDmDefaultDir;
        return;
      }
    } catch (_) {}
    try {
      final docs = await getApplicationDocumentsDirectory();
      final pakDir = Directory(buildPakDmDir(docs.path));
      await pakDir.create(recursive: true);
      _pakDmDefaultDir = pakDir.path;
      if (defaultSaveDir.isEmpty) defaultSaveDir = _pakDmDefaultDir;
    } catch (_) {
      _pakDmDefaultDir = buildPakDmDir(Directory.current.path);
      if (defaultSaveDir.isEmpty) defaultSaveDir = _pakDmDefaultDir;
    }
  }

  Future<void> _notifyAndroidGallery(String? filePath) async {
    if (!Platform.isAndroid || filePath == null || filePath.isEmpty) return;
    try {
      const ch = MethodChannel('com.pakdm/share');
      await ch.invokeMethod('scanMediaFile', filePath);
    } catch (_) {}
  }

  DateTime _lastAndroidNotifUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  final Set<int> _notifiedTerminalIds = <int>{};

  void _syncAndroidBackgroundService() {
    if (!Platform.isAndroid) return;
    const ch = MethodChannel('com.pakdm/share');

    // Fire one-shot completion or failure notifications for newly finished items.
    for (final item in _items) {
      if ((item.status == DownloadItemStatus.completed ||
              item.status == DownloadItemStatus.failed) &&
          !_notifiedTerminalIds.contains(item.uiId)) {
        _notifiedTerminalIds.add(item.uiId);
        final isError = item.status == DownloadItemStatus.failed;
        ch.invokeMethod('showDownloadResult', {
          'id': item.uiId,
          'title': item.filename,
          'body': isError
              ? (item.error ?? 'Download failed')
              : '${DownloadItem.formatBytes(item.downloadedBytes)} saved',
          'isError': isError,
        }).catchError((_) {});
      }
    }

    final active = activeCount;
    if (active > 0) {
      final now = DateTime.now();
      if (!_androidBgActive ||
          now.difference(_lastAndroidNotifUpdate).inMilliseconds >= 900) {
        _androidBgActive = true;
        _lastAndroidNotifUpdate = now;
        final current = _items.firstWhere(
          (e) => e.status == DownloadItemStatus.running,
          orElse: () => _items.first,
        );
        final tot = current.totalBytes;
        final pct = (tot != null && tot > 0)
            ? ((current.downloadedBytes * 100) / tot).clamp(0, 100).round()
            : -1;
        final pctLabel = pct >= 0 ? '$pct%' : '...';
        final totLabel =
            tot != null ? DownloadItem.formatBytes(tot) : 'Unknown';
        final detail = active > 1
            ? '$pctLabel • ${DownloadItem.formatBytes(current.speedBps)}/s • $active active'
            : '$pctLabel • ${DownloadItem.formatBytes(current.speedBps)}/s • ${DownloadItem.formatBytes(current.downloadedBytes)} / $totLabel';
        ch.invokeMethod('updateBackgroundProgress', {
          'activeCount': active,
          'title': current.filename,
          'progress': pct,
          'detail': detail,
        }).catchError((_) {});
      }
    } else if (_androidBgActive) {
      _androidBgActive = false;
      ch.invokeMethod('stopBackgroundService').catchError((_) {});
    }
  }

  @override
  void notifyListeners() {
    _syncAndroidBackgroundService();
    super.notifyListeners();
  }

  Future<File> _stateFile() async {
    final support = await getApplicationSupportDirectory();
    return File('${support.path}${Platform.pathSeparator}downloads_ui.json');
  }

  Future<void> _loadState() async {
    try {
      final file = await _stateFile();
      if (!await file.exists()) return;
      final raw = jsonDecode(await file.readAsString());
      if (raw is Map<String, dynamic>) {
        final list = raw['items'];
        if (list is List) {
          _items
            ..clear()
            ..addAll(list
                .whereType<Map<String, dynamic>>()
                .map(DownloadItem.fromJson));
          final maxId =
              _items.fold<int>(0, (m, i) => i.uiId > m ? i.uiId : m);
          _nextUiId = maxId + 1;
          for (final it in _items) {
            if (it.status == DownloadItemStatus.completed ||
                it.status == DownloadItemStatus.failed) {
              _notifiedTerminalIds.add(it.uiId);
            }
          }
        }
        proMode = raw['proMode'] as bool? ?? true;
        welcomeShown = raw['welcomeShown'] as bool? ?? false;
        customSaveDirSet = raw['customSaveDirSet'] as bool? ?? false;
        defaultMaxConnections =
            (raw['defaultMaxConnections'] as num?)?.toInt() ?? 8;
        globalSpeedLimitKbps =
            (raw['globalSpeedLimitKbps'] as num?)?.toInt() ?? 0;
        final savedDup = raw['duplicateRule']?.toString();
        if (savedDup == 'rename' ||
            savedDup == 'overwrite' ||
            savedDup == 'skip') {
          duplicateRule = savedDup!;
        }
        final savedDir = raw['defaultSaveDir']?.toString().trim() ?? '';
        if (savedDir.isNotEmpty) {
          final normSaved =
              savedDir.replaceAll(RegExp(r'[/\\]+$'), '').toLowerCase();
          final normPakParent = _pakDmDefaultDir.isNotEmpty
              ? Directory(_pakDmDefaultDir)
                  .parent
                  .path
                  .replaceAll(RegExp(r'[/\\]+$'), '')
                  .toLowerCase()
              : '';
          final isLegacyDefault = !customSaveDirSet &&
              (normSaved == '/storage/emulated/0/download/pakdownloadmanager' ||
                  normSaved == '/storage/emulated/0/download' ||
                  (normPakParent.isNotEmpty && normSaved == normPakParent));
          if (!isLegacyDefault) {
            defaultSaveDir = savedDir;
          } else if (_pakDmDefaultDir.isNotEmpty) {
            defaultSaveDir = _pakDmDefaultDir;
          }
        }
        final exts = raw['browserCaptureExts']?.toString();
        if (exts != null && exts.trim().isNotEmpty) {
          browserCaptureExts = exts.trim();
        }
        final excl = raw['browserExcludePatterns']?.toString();
        if (excl != null) {
          browserExcludePatterns = excl.trim();
        }
        notifyListeners();
      }
    } catch (_) {
      // Ignore corrupt/missing state on startup.
    }
  }

  Future<void> _saveState() async {
    try {
      final file = await _stateFile();
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.tmp');
      final payload = jsonEncode({
        'proMode': proMode,
        'welcomeShown': welcomeShown,
        'customSaveDirSet': customSaveDirSet,
        'duplicateRule': duplicateRule,
        'defaultMaxConnections': defaultMaxConnections,
        'globalSpeedLimitKbps': globalSpeedLimitKbps,
        'defaultSaveDir': defaultSaveDir,
        'browserCaptureExts': browserCaptureExts,
        'browserExcludePatterns': browserExcludePatterns,
        'items': _items.map((e) => e.toJson()).toList(),
      });
      await tmp.writeAsString(payload, flush: true);
      await tmp.rename(file.path);
    } catch (_) {}
  }

  /// Returns a filename that does not collide with existing files in [dirPath]
  /// or with [reservedNames] (case-insensitive), appending ` (1)`, ` (2)`, etc.
  static String resolveUniqueFilename(
    String dirPath,
    String rawFilename, {
    Set<String> reservedNames = const {},
  }) {
    final clean = rawFilename.trim().isEmpty ? 'download.bin' : rawFilename.trim();
    final reservedLower = reservedNames.map((e) => e.toLowerCase()).toSet();

    bool isTaken(String name) {
      if (reservedLower.contains(name.toLowerCase())) return true;
      try {
        return File('$dirPath${Platform.pathSeparator}$name').existsSync();
      } catch (_) {
        return false;
      }
    }

    if (!isTaken(clean)) return clean;

    final dot = clean.lastIndexOf('.');
    final hasExt = dot > 0 && dot < clean.length - 1;
    final stem = hasExt ? clean.substring(0, dot) : clean;
    final ext = hasExt ? clean.substring(dot) : '';

    for (var n = 1; n <= 999; n++) {
      final candidate = '$stem ($n)$ext';
      if (!isTaken(candidate)) return candidate;
    }
    return '$stem (${DateTime.now().millisecondsSinceEpoch})$ext';
  }

  int addDownload({
    required String url,
    String? filename,
    String? saveDir,
    int? maxConnections,
    int? speedLimitKbps,
    String? expectedSha256,
    String? audioUrl,
    String? sourcePageUrl,
    String? ytDlpFormat,
    String? userAgent,
    String? referer,
    String? cookies,
  }) {
    final trimmedUrl = _normalizeDownloadUrl(url.trim());
    if (trimmedUrl.isEmpty) return 0;

    final explicitName =
        (filename != null && filename.trim().isNotEmpty) ? filename.trim() : null;
    final baseName = explicitName ?? _guessFilename(trimmedUrl);
    final dir = (saveDir != null && saveDir.trim().isNotEmpty)
        ? saveDir.trim()
        : defaultSaveDir;
    try {
      Directory(dir).createSync(recursive: true);
    } catch (_) {}

    final activeReserved = <String>{
      for (final it in _items)
        if (it.saveDir == dir &&
            (it.status == DownloadItemStatus.running ||
                it.status == DownloadItemStatus.queued ||
                it.status == DownloadItemStatus.paused))
          it.filename,
    };

    if (duplicateRule == 'skip') {
      try {
        if (File('$dir${Platform.pathSeparator}$baseName').existsSync()) {
          return 0;
        }
      } catch (_) {}
    }

    final resolvedName = (duplicateRule == 'overwrite' && !Platform.isAndroid)
        ? baseName
        : resolveUniqueFilename(dir, baseName, reservedNames: activeReserved);
    final isGoogleVideo = trimmedUrl.contains('googlevideo.com');
    final conns = isGoogleVideo ? 1 : (maxConnections ?? defaultMaxConnections);
    final limitBps =
        ((speedLimitKbps ?? globalSpeedLimitKbps) * 1024).clamp(0, 1 << 30);

    final item = DownloadItem(
      uiId: _nextUiId++,
      url: trimmedUrl,
      filename: resolvedName,
      saveDir: dir,
      category: DownloadCategory.fromFilename(resolvedName),
      maxConnections: conns,
      speedLimitBps: limitBps,
      expectedSha256:
          expectedSha256?.trim().isEmpty == true ? null : expectedSha256?.trim(),
      audioUrl: audioUrl?.trim().isEmpty == true ? null : audioUrl?.trim(),
      sourcePageUrl: sourcePageUrl?.trim().isEmpty == true
          ? null
          : sourcePageUrl?.trim(),
      ytDlpFormat:
          ytDlpFormat?.trim().isEmpty == true ? null : ytDlpFormat?.trim(),
      userAgent: userAgent?.trim().isEmpty == true ? null : userAgent?.trim(),
      referer: referer?.trim().isEmpty == true ? null : referer?.trim(),
      cookies: cookies?.trim().isEmpty == true ? null : cookies?.trim(),
      status: DownloadItemStatus.running,
    );

    final isTorrent = trimmedUrl.startsWith('magnet:') ||
        trimmedUrl.toLowerCase().endsWith('.torrent');

    final lowerUrl = trimmedUrl.toLowerCase();
    final isHlsOrDash = lowerUrl.contains('.m3u8') || lowerUrl.contains('.mpd');
    final isDesktop =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    final isYouTubePage = sourcePageUrl != null &&
        (sourcePageUrl.contains('youtube.com') ||
            sourcePageUrl.contains('youtu.be'));
    final useManagedYtDlp = isDesktop &&
        ((isYouTubePage && ytDlpFormat != null) || isHlsOrDash);

    if (useManagedYtDlp) {
      _items.insert(0, item);
      notifyListeners();
      _saveState();
      _startYtDlpDownload(
        item,
        isHlsOrDash ? trimmedUrl : sourcePageUrl!,
        isHlsOrDash ? (ytDlpFormat ?? 'bestvideo+bestaudio/best') : ytDlpFormat!,
      );
      return item.uiId;
    }

    if (!_ffi.isAvailable && !isTorrent) {
      _items.insert(0, item);
      notifyListeners();
      _saveState();
      _startDartDownload(item);
      return item.uiId;
    }

    final engineId = isTorrent
        ? _ffi.startTorrent(source: item.url, saveDir: item.saveDir)
        : _ffi.startDownload(
            url: item.url,
            saveDir: item.saveDir,
            filename: explicitName != null ? resolvedName : null,
            maxConnections: item.maxConnections,
            speedLimitBps: item.speedLimitBps,
            userAgent: item.userAgent,
            referer: item.referer,
            cookies: item.cookies,
            expectedSha256: item.expectedSha256,
          );

    if (engineId == 0) {
      item.status = DownloadItemStatus.failed;
      item.error = _ffi.isAvailable
          ? 'Invalid download URL or parameters.'
          : 'BitTorrent requires native engine (pak_ffi).';
    } else {
      item.engineId = engineId;
    }

    _items.insert(0, item);
    notifyListeners();
    _saveState();
    return item.uiId;
  }

  /// Immediately queues all playlist entries in the UI and resolves/downloads
  /// their streams concurrently in small batches.
  Future<void> queuePlaylist({
    required List<PlaylistEntry> entries,
    required int maxHeight,
    required bool audioOnly,
    required bool preferMp3,
  }) async {
    final queuedItems = <(DownloadItem item, String pageUrl)>[];
    for (final entry in entries.reversed) {
      final safeTitle = MediaService.sanitizeTitle(entry.title);
      final ext = audioOnly ? (preferMp3 ? 'mp3' : 'm4a') : 'mp4';
      final item = DownloadItem(
        uiId: _nextUiId++,
        url: entry.url,
        filename: '$safeTitle.$ext',
        saveDir: defaultSaveDir,
        category: audioOnly ? DownloadCategory.music : DownloadCategory.video,
        maxConnections: defaultMaxConnections,
        speedLimitBps: (globalSpeedLimitKbps * 1024).clamp(0, 1 << 30),
        status: DownloadItemStatus.queued,
      );
      _items.insert(0, item);
      queuedItems.add((item, entry.url));
    }
    notifyListeners();
    _saveState();

    // Process 3 playlist items concurrently so downloads start immediately.
    const concurrency = 3;
    for (var i = 0; i < queuedItems.length; i += concurrency) {
      final batch = queuedItems.skip(i).take(concurrency);
      await Future.wait(batch.map((pair) async {
        final (item, pageUrl) = pair;
        if (item.status == DownloadItemStatus.paused) return;
        try {
          item.status = DownloadItemStatus.running;
          notifyListeners();
          final stream = await MediaService.resolveBestYouTubeStream(
            pageUrl,
            maxHeight: maxHeight,
            audioOnly: audioOnly,
          );
          if (stream == null) {
            item.status = DownloadItemStatus.failed;
            item.error = 'No matching stream found.';
            notifyListeners();
            return;
          }
          final ext = (audioOnly && preferMp3) ? 'mp3' : stream.extension;
          final base = item.filename.replaceFirst(RegExp(r'\.[^.]+$'), '');
          item.filename = '$base.$ext';
          item.totalBytes = stream.sizeBytes;

          if (!_ffi.isAvailable) {
            await _startDartDownloadUrl(item, stream.directUrl);
          } else {
            final engineId = _ffi.startDownload(
              url: stream.directUrl,
              saveDir: item.saveDir,
              filename: item.filename,
              maxConnections: item.maxConnections,
              speedLimitBps: item.speedLimitBps,
            );
            if (engineId == 0) {
              item.status = DownloadItemStatus.failed;
              item.error = 'Could not start stream.';
            } else {
              item.engineId = engineId;
            }
            notifyListeners();
          }
        } catch (e) {
          item.status = DownloadItemStatus.failed;
          item.error = e.toString();
          notifyListeners();
        }
      }));
    }
    _saveState();
  }

  Future<void> _startDartDownloadUrl(DownloadItem item, String directUrl) async {
    _dartCancelFlags[item.uiId] = false;
    final client = http.Client();
    IOSink? sink;
    RandomAccessFile? raf;
    try {
      final ua = item.userAgent ??
          'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/120.0 Mobile Safari/537.36';
      final baseHeaders = <String, String>{
        'User-Agent': ua,
        if (item.referer != null && item.referer!.isNotEmpty)
          'Referer': item.referer!,
        if (item.cookies != null && item.cookies!.isNotEmpty)
          'Cookie': item.cookies!,
      };

      final dir = Directory(item.saveDir);
      await dir.create(recursive: true);
      final partFile = File(
        '${dir.path}${Platform.pathSeparator}${item.filename}.pak.${item.uiId}.part',
      );

      // Probe Range support with a 1-byte request to enable 4-connection acceleration on Android.
      int? probedTotal;
      bool supportsRange = false;
      try {
        final probeReq = http.Request('GET', Uri.parse(directUrl))
          ..headers.addAll(baseHeaders)
          ..headers['Range'] = 'bytes=0-0';
        final probeRes =
            await client.send(probeReq).timeout(const Duration(seconds: 10));
        await probeRes.stream.drain<void>();
        if (probeRes.statusCode == 206) {
          final cr = probeRes.headers['content-range'] ?? '';
          final slash = cr.lastIndexOf('/');
          if (slash >= 0) {
            probedTotal = int.tryParse(cr.substring(slash + 1).trim());
            if (probedTotal != null && probedTotal > 0) {
              supportsRange = true;
            }
          }
        }
      } catch (_) {}

      final conns =
          (supportsRange && probedTotal != null && probedTotal >= 1024 * 1024)
              ? 4
              : 1;

      if (conns > 1 && probedTotal != null) {
        final total = probedTotal;
        item.totalBytes = total;
        item.downloadedBytes = 0;
        item.activeConnections = conns;
        final outRaf = await partFile.open(mode: FileMode.write);
        raf = outRaf;
        await outRaf.truncate(total);

        final partSize = (total / conns).ceil();
        final segStarts = List<int>.generate(conns, (i) => i * partSize);
        final segEnds = List<int>.generate(
          conns,
          (i) => ((i + 1) * partSize - 1).clamp(0, total - 1),
        );
        final segPos = List<int>.from(segStarts);
        var lastBytes = 0;
        var lastTick = DateTime.now();

        void updateSegProgress() {
          final now = DateTime.now();
          final ms = now.difference(lastTick).inMilliseconds;
          if (ms >= 300) {
            item.speedBps =
                (((item.downloadedBytes - lastBytes) * 1000) / ms).round();
            lastBytes = item.downloadedBytes;
            lastTick = now;
            item.segments = List.generate(
              conns,
              (i) => SegmentInfo(
                id: i,
                start: segStarts[i],
                pos: segPos[i],
                end: segEnds[i],
              ),
            );
            notifyListeners();
          }
        }

        // Write sequentially through a simple future-chain lock so RandomAccessFile never races.
        Future<void> writeChain = Future<void>.value();
        Future<void> writeAt(int offset, List<int> data) {
          writeChain = writeChain.then((_) async {
            if (raf == null) return;
            await outRaf.setPosition(offset);
            await outRaf.writeFrom(data);
          });
          return writeChain;
        }

        await Future.wait(List.generate(conns, (i) async {
          final start = segStarts[i];
          final end = segEnds[i];
          if (start > end) return;
          final wClient = http.Client();
          try {
            final req = http.Request('GET', Uri.parse(directUrl))
              ..headers.addAll(baseHeaders)
              ..headers['Range'] = 'bytes=$start-$end';
            final res = await wClient.send(req);
            if (res.statusCode != 206 && res.statusCode != 200) {
              throw HttpException('HTTP ${res.statusCode}');
            }
            var cursor = start;
            await for (final chunk in res.stream) {
              if (_dartCancelFlags[item.uiId] == true) return;
              final pos = cursor;
              cursor += chunk.length;
              segPos[i] = cursor;
              item.downloadedBytes += chunk.length;
              await writeAt(pos, chunk);
              updateSegProgress();
            }
          } finally {
            wClient.close();
          }
        }));
        await writeChain;
        await outRaf.flush();
        await outRaf.close();
        raf = null;

        if (_dartCancelFlags[item.uiId] == true) {
          item.status = DownloadItemStatus.paused;
          item.speedBps = 0;
          item.activeConnections = 0;
          notifyListeners();
          _saveState();
          return;
        }
      } else {
        final req = http.Request('GET', Uri.parse(directUrl))
          ..headers.addAll(baseHeaders);
        final streamed = await client.send(req);
        if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
          throw HttpException('HTTP ${streamed.statusCode}');
        }
        item.totalBytes = streamed.contentLength ?? probedTotal ?? item.totalBytes;
        item.activeConnections = 1;
        sink = partFile.openWrite();

        var lastBytes = 0;
        var lastTick = DateTime.now();
        await for (final chunk in streamed.stream) {
          if (_dartCancelFlags[item.uiId] == true) {
            item.status = DownloadItemStatus.paused;
            item.speedBps = 0;
            item.activeConnections = 0;
            notifyListeners();
            _saveState();
            return;
          }
          sink.add(chunk);
          item.downloadedBytes += chunk.length;
          final now = DateTime.now();
          final ms = now.difference(lastTick).inMilliseconds;
          if (ms >= 300) {
            item.speedBps =
                (((item.downloadedBytes - lastBytes) * 1000) / ms).round();
            lastBytes = item.downloadedBytes;
            lastTick = now;
            notifyListeners();
          }
        }
        await sink.flush();
        await sink.close();
        sink = null;
      }

      if ((item.category == DownloadCategory.video ||
              item.category == DownloadCategory.music) &&
          item.downloadedBytes < 1024) {
        if (await partFile.exists()) await partFile.delete();
        throw Exception(
          'Downloaded media was empty (${item.downloadedBytes} B). Stream may be protected or expired.',
        );
      }
      var finalName = item.filename;
      var finalOutPath = '${dir.path}${Platform.pathSeparator}$finalName';
      final target = File(finalOutPath);
      if (await target.exists()) {
        if (duplicateRule == 'overwrite' && !Platform.isAndroid) {
          try {
            await target.delete();
          } catch (_) {
            finalName = resolveUniqueFilename(dir.path, finalName);
            finalOutPath = '${dir.path}${Platform.pathSeparator}$finalName';
          }
        } else {
          finalName = resolveUniqueFilename(dir.path, finalName);
          finalOutPath = '${dir.path}${Platform.pathSeparator}$finalName';
        }
      }
      try {
        await partFile.rename(finalOutPath);
      } catch (_) {
        // Fallback if another file appeared concurrently or Android FUSE rejected rename.
        finalName = resolveUniqueFilename(dir.path, finalName);
        finalOutPath = '${dir.path}${Platform.pathSeparator}$finalName';
        try {
          await partFile.rename(finalOutPath);
        } catch (_) {
          await partFile.copy(finalOutPath);
          try {
            if (await partFile.exists()) await partFile.delete();
          } catch (_) {}
        }
      }
      item.filename = finalName;
      item.finalPath = finalOutPath;
      item.status = DownloadItemStatus.completed;
      item.speedBps = 0;
      item.activeConnections = 0;
      _notifyAndroidGallery(finalOutPath);
      notifyListeners();
      _saveState();
      await _muxAudioIfNeeded(item);
    } catch (e) {
      item.status = DownloadItemStatus.failed;
      item.speedBps = 0;
      item.activeConnections = 0;
      item.error = e.toString();
      notifyListeners();
      _saveState();
    } finally {
      await sink?.close();
      await raf?.close();
      client.close();
      _dartCancelFlags.remove(item.uiId);
    }
  }

  Future<void> _startDartDownload(DownloadItem item) =>
      _startDartDownloadUrl(item, item.url);

  void pauseOrCancel(DownloadItem item) {
    _dartCancelFlags[item.uiId] = true;
    _ytDlpProcs.remove(item.uiId)?.kill();
    if (item.engineId != null) {
      _ffi.cancelDownload(item.engineId!);
    }
    item.status = DownloadItemStatus.paused;
    item.speedBps = 0;
    item.activeConnections = 0;
    notifyListeners();
    _saveState();
  }

  void resumeOrRetry(DownloadItem item) {
    item.error = null;
    item.status = DownloadItemStatus.running;
    final isDesktop =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    final lowerUrl = item.url.toLowerCase();
    final isHlsOrDash =
        lowerUrl.contains('.m3u8') || lowerUrl.contains('.mpd');
    final ytPage = item.sourcePageUrl ??
        (item.referer != null &&
                (item.referer!.contains('youtube.com') ||
                    item.referer!.contains('youtu.be'))
            ? item.referer
            : null);
    if (isDesktop &&
        ((ytPage != null &&
                (ytPage.contains('youtube.com') ||
                    ytPage.contains('youtu.be'))) ||
            isHlsOrDash)) {
      notifyListeners();
      _saveState();
      _startYtDlpDownload(
        item,
        isHlsOrDash ? item.url : ytPage!,
        item.ytDlpFormat ?? 'bv*+ba/b',
      );
      return;
    }
    if (!_ffi.isAvailable &&
        !item.url.startsWith('magnet:') &&
        !item.url.toLowerCase().endsWith('.torrent')) {
      item.downloadedBytes = 0;
      notifyListeners();
      _startDartDownload(item);
      return;
    }
    final engineId = _ffi.startDownload(
      url: item.url,
      saveDir: item.saveDir,
      filename: item.filename,
      maxConnections: item.maxConnections,
      speedLimitBps: item.speedLimitBps,
      userAgent: item.userAgent,
      referer: item.referer,
      cookies: item.cookies,
      expectedSha256: item.expectedSha256,
    );
    if (engineId == 0) {
      item.status = DownloadItemStatus.failed;
      item.error = 'Could not start download.';
    } else {
      item.engineId = engineId;
    }
    notifyListeners();
    _saveState();
  }

  void removeItem(DownloadItem item) {
    _ytDlpProcs.remove(item.uiId)?.kill();
    if (item.status == DownloadItemStatus.running && item.engineId != null) {
      _ffi.cancelDownload(item.engineId!);
    }
    if (item.isVaulted && item.finalPath != null) {
      try {
        File(item.finalPath!).deleteSync();
      } catch (_) {}
    }
    _items.removeWhere((e) => e.uiId == item.uiId);
    notifyListeners();
    _saveState();
  }

  Future<bool> moveToVault(DownloadItem item) async {
    if (item.status != DownloadItemStatus.completed || item.isVaulted) {
      return false;
    }
    final srcPath =
        item.finalPath ?? '${item.saveDir}${Platform.pathSeparator}${item.filename}';
    try {
      final vaultPath = await VaultService.moveFileToVault(srcPath);
      item.finalPath = vaultPath;
      item.isVaulted = true;
      notifyListeners();
      _saveState();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> restoreFromVault(DownloadItem item) async {
    if (!item.isVaulted || item.finalPath == null) return false;
    try {
      final restoredPath = await VaultService.restoreFileFromVault(
        item.finalPath!,
        item.saveDir,
        item.filename,
      );
      item.finalPath = restoredPath;
      item.isVaulted = false;
      _notifyAndroidGallery(restoredPath);
      notifyListeners();
      _saveState();
      return true;
    } catch (_) {
      return false;
    }
  }

  void setCategory(DownloadCategory cat) {
    selectedCategory = cat;
    notifyListeners();
  }

  void setStatusFilter(StatusFilter filter) {
    selectedStatus = filter;
    notifyListeners();
  }

  void startAll() {
    for (final item in _items) {
      if (item.status == DownloadItemStatus.paused ||
          item.status == DownloadItemStatus.queued ||
          item.status == DownloadItemStatus.failed) {
        resumeOrRetry(item);
      }
    }
  }

  void stopAll() {
    for (final item in _items) {
      if (item.status == DownloadItemStatus.running ||
          item.status == DownloadItemStatus.queued) {
        pauseOrCancel(item);
      }
    }
  }

  void clearCompleted() {
    _items.removeWhere((i) => i.status == DownloadItemStatus.completed);
    notifyListeners();
    _saveState();
  }

  String exportUrlsText() => _items.map((i) => i.url).join('\n');

  int importUrlsText(String raw) {
    var count = 0;
    for (final line in raw.split(RegExp(r'[\r\n]+'))) {
      final u = line.trim();
      if (u.startsWith('http://') ||
          u.startsWith('https://') ||
          u.startsWith('magnet:')) {
        addDownload(url: u);
        count++;
      }
    }
    return count;
  }

  void updateScheduler({
    required bool enabled,
    required int startHour,
    required int startMinute,
    required int stopHour,
    required int stopMinute,
    required OnFinishAction onFinish,
  }) {
    schedulerEnabled = enabled;
    scheduleStartHour = startHour;
    scheduleStartMinute = startMinute;
    scheduleStopHour = stopHour;
    scheduleStopMinute = stopMinute;
    onFinishAction = onFinish;
    notifyListeners();
    _saveState();
  }

  void setSearchQuery(String q) {
    searchQuery = q;
    notifyListeners();
  }

  void toggleProMode() {
    proMode = !proMode;
    notifyListeners();
    _saveState();
  }

  void toggleVaultLock(bool unlocked) {
    vaultUnlocked = unlocked;
    notifyListeners();
  }

  void toggleItemVault(DownloadItem item) {
    item.isVaulted = !item.isVaulted;
    notifyListeners();
    _saveState();
  }

  void updateSettings({
    required int maxConnections,
    required int globalLimitKbps,
    required String saveDir,
    bool? wifiOnly,
    bool? batteryGuard,
    bool? clipboardDetect,
    bool? trayMinimize,
    bool? confirmDel,
    bool? doh,
    String? dupRule,
    String? pMode,
    String? pHost,
    int? pPort,
    String? captureExts,
    String? excludePatterns,
  }) {
    defaultMaxConnections = maxConnections.clamp(1, 32);
    globalSpeedLimitKbps = globalLimitKbps.clamp(0, 1000000);
    if (wifiOnly != null) wifiOnlyMode = wifiOnly;
    if (batteryGuard != null) batteryGuardEnabled = batteryGuard;
    if (clipboardDetect != null) clipboardAutoDetect = clipboardDetect;
    if (trayMinimize != null) minimizeToTray = trayMinimize;
    if (confirmDel != null) confirmDelete = confirmDel;
    if (doh != null) useDoh = doh;
    if (dupRule != null) duplicateRule = dupRule;
    if (captureExts != null && captureExts.trim().isNotEmpty) {
      browserCaptureExts = captureExts.trim();
    }
    if (excludePatterns != null) {
      browserExcludePatterns = excludePatterns.trim();
    }
    if (pMode != null) proxyMode = pMode;
    if (pHost != null) proxyHost = pHost;
    if (pPort != null) proxyPort = pPort;
    if (saveDir.trim().isNotEmpty) {
      final clean = saveDir.trim();
      defaultSaveDir = clean;
      customSaveDirSet =
          clean.replaceAll(RegExp(r'[/\\]+$'), '').toLowerCase() !=
              _pakDmDefaultDir.replaceAll(RegExp(r'[/\\]+$'), '').toLowerCase();
      try {
        Directory(clean).createSync(recursive: true);
      } catch (_) {}
    }
    notifyListeners();
    _saveState();
  }

  void _drainEngineEvents() {
    final events = _ffi.pollEvents();
    if (events.isEmpty) return;

    var changed = false;
    var shouldSave = false;

    for (final ev in events) {
      final id = (ev['id'] as num?)?.toInt();
      if (id == null) continue;
      final idx = _items.indexWhere((i) => i.engineId == id);
      if (idx < 0) continue;
      final item = _items[idx];

      switch (ev['type']) {
        case 'progress':
          item.downloadedBytes =
              (ev['downloaded_bytes'] as num?)?.toInt() ?? item.downloadedBytes;
          item.totalBytes = (ev['total_bytes'] as num?)?.toInt();
          item.speedBps = (ev['speed_bps'] as num?)?.toInt() ?? 0;
          item.activeConnections =
              (ev['active_connections'] as num?)?.toInt() ?? 0;
          final segs = ev['segments'];
          if (segs is List) {
            item.segments = segs
                .whereType<Map<String, dynamic>>()
                .map(SegmentInfo.fromJson)
                .toList();
          }
          changed = true;
          break;
        case 'completed':
          item.status = DownloadItemStatus.completed;
          item.speedBps = 0;
          item.activeConnections = 0;
          item.finalPath = ev['final_path']?.toString();
          if (item.finalPath != null) {
            final sep = Platform.pathSeparator;
            final name = item.finalPath!.split(sep).last;
            if (name.isNotEmpty) {
              item.filename = name;
              item.category = DownloadCategory.fromFilename(name);
            }
          }
          if (item.totalBytes != null) {
            item.downloadedBytes = item.totalBytes!;
          }
          _notifyAndroidGallery(item.finalPath);
          if (item.audioUrl != null && item.audioUrl!.isNotEmpty) {
            _muxAudioIfNeeded(item);
          }
          changed = true;
          shouldSave = true;
          break;
        case 'failed':
          item.status = DownloadItemStatus.failed;
          item.speedBps = 0;
          item.activeConnections = 0;
          item.error = ev['error']?.toString() ?? 'Download failed';
          changed = true;
          shouldSave = true;
          break;
        case 'cancelled':
          if (item.status == DownloadItemStatus.running) {
            item.status = DownloadItemStatus.paused;
          }
          item.speedBps = 0;
          item.activeConnections = 0;
          changed = true;
          shouldSave = true;
          break;
      }
    }

    if (changed) notifyListeners();
    if (shouldSave) _saveState();
  }

  String _guessFilename(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri != null) {
      if (uri.scheme == 'magnet') {
        final dn = uri.queryParameters['dn']?.trim();
        if (dn != null && dn.isNotEmpty) return dn;
        return 'Torrent Download';
      }
      if (uri.pathSegments.isNotEmpty) {
        final last = uri.pathSegments.last.trim();
        if (last.isNotEmpty) return last;
      }
    }
    return 'download.bin';
  }

  Future<void> _muxAudioIfNeeded(DownloadItem item) async {
    final audioUrl = item.audioUrl;
    final videoPath = item.finalPath;
    if (audioUrl == null ||
        audioUrl.isEmpty ||
        videoPath == null ||
        videoPath.isEmpty ||
        _muxingIds.contains(item.uiId)) {
      return;
    }
    if (!Platform.isWindows &&
        !Platform.isLinux &&
        !Platform.isMacOS &&
        !Platform.isAndroid) {
      return;
    }

    _muxingIds.add(item.uiId);
    final audioFile = File('$videoPath.audio.m4a');
    final muxedFile = File('$videoPath.muxed.mp4');
    final client = http.Client();
    IOSink? sink;
    try {
      String? ffmpeg;
      if (!Platform.isAndroid) {
        var tools = await MediaService.detectTools();
        if (!tools.hasFfmpeg && Platform.isWindows) {
          await MediaService.installFfmpeg();
          tools = await MediaService.detectTools();
        }
        ffmpeg = tools.ffmpegPath;
        if (ffmpeg == null) return;
      }

      final req = http.Request('GET', Uri.parse(audioUrl));
      req.headers['User-Agent'] = item.userAgent ??
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124.0 Safari/537.36';
      if (item.referer != null && item.referer!.isNotEmpty) {
        req.headers['Referer'] = item.referer!;
      }
      if (item.cookies != null && item.cookies!.isNotEmpty) {
        req.headers['Cookie'] = item.cookies!;
      }
      final resp = await client.send(req);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return;

      sink = audioFile.openWrite();
      await for (final chunk in resp.stream) {
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
      sink = null;

      bool muxOk = false;
      if (Platform.isAndroid) {
        const ch = MethodChannel('com.pakdm/share');
        muxOk = await ch.invokeMethod<bool>('muxAudioVideo', {
              'videoPath': videoPath,
              'audioPath': audioFile.path,
              'outPath': muxedFile.path,
            }) ??
            false;
      } else {
        final proc = await Process.run(ffmpeg!, [
          '-y',
          '-i',
          videoPath,
          '-i',
          audioFile.path,
          '-c',
          'copy',
          '-map',
          '0:v:0',
          '-map',
          '1:a:0',
          '-movflags',
          '+faststart',
          muxedFile.path,
        ]);
        muxOk = proc.exitCode == 0;
      }

      if (muxOk && await muxedFile.exists()) {
        final orig = File(videoPath);
        if (await orig.exists()) await orig.delete();
        await muxedFile.rename(videoPath);
        final len = await File(videoPath).length();
        item.totalBytes = len;
        item.downloadedBytes = len;
        item.audioUrl = null;
        _notifyAndroidGallery(videoPath);
        notifyListeners();
        _saveState();
      }
    } catch (_) {
      // Keep downloaded file if muxing fails
    } finally {
      await sink?.close();
      client.close();
      if (await audioFile.exists()) {
        try {
          await audioFile.delete();
        } catch (_) {}
      }
      if (await muxedFile.exists()) {
        try {
          await muxedFile.delete();
        } catch (_) {}
      }
      _muxingIds.remove(item.uiId);
    }
  }

  Future<void> _startYtDlpDownload(
    DownloadItem item,
    String pageUrl,
    String formatSelector,
  ) async {
    try {
      var tools = await MediaService.detectTools();
      if (!tools.hasYtDlp && Platform.isWindows) {
        await MediaService.installOrUpdateYtDlp();
        tools = await MediaService.detectTools();
      }
      if (!tools.hasFfmpeg && Platform.isWindows) {
        await MediaService.installFfmpeg();
        tools = await MediaService.detectTools();
      }
      final ytDlp = tools.ytDlpPath;
      if (ytDlp == null) {
        // Fall back to pure-Dart download if yt-dlp could not be provisioned.
        await _startDartDownload(item);
        return;
      }

      await Directory(item.saveDir).create(recursive: true);
      final baseName = item.filename.replaceFirst(RegExp(r'\.[^.]+$'), '');
      final outPath = '${item.saveDir}${Platform.pathSeparator}$baseName.mp4';
      final isAudioOnly = item.filename.toLowerCase().endsWith('.m4a') ||
          item.filename.toLowerCase().endsWith('.mp3');
      final finalTarget = isAudioOnly
          ? '${item.saveDir}${Platform.pathSeparator}${item.filename}'
          : outPath;

      final isYouTube =
          pageUrl.contains('youtube.com') || pageUrl.contains('youtu.be');

      final args = <String>[
        '--ignore-config',
        '--no-playlist',
        '--newline',
        '--no-warnings',
        '-N',
        '8',
        '-f',
        formatSelector,
        if (!isYouTube &&
            item.userAgent != null &&
            item.userAgent!.isNotEmpty) ...[
          '--user-agent',
          item.userAgent!,
        ],
        if (!isYouTube &&
            item.referer != null &&
            item.referer!.isNotEmpty) ...[
          '--referer',
          item.referer!,
        ],
        if (!isYouTube &&
            item.cookies != null &&
            item.cookies!.isNotEmpty) ...[
          '--add-header',
          'Cookie:${item.cookies!}',
        ],
        if (!isAudioOnly) ...['--merge-output-format', 'mp4'],
        if (tools.ffmpegPath != null) ...['--ffmpeg-location', tools.ffmpegPath!],
        '-o',
        finalTarget,
        '--',
        pageUrl,
      ];

      final proc = await Process.start(
        ytDlp,
        args,
        environment: {'PYTHONIOENCODING': 'utf-8'},
      );
      _ytDlpProcs[item.uiId] = proc;
      item.activeConnections = 1;

      final progressRe = RegExp(
        r'\[download\]\s+(\d+(?:\.\d+)?)%\s+of\s+~?\s*(\d+(?:\.\d+)?)(KiB|MiB|GiB|B)',
      );
      final speedRe = RegExp(r'at\s+(\d+(?:\.\d+)?)(KiB|MiB|GiB|B)/s');

      double toBytes(double v, String unit) => switch (unit) {
            'GiB' => v * 1024 * 1024 * 1024,
            'MiB' => v * 1024 * 1024,
            'KiB' => v * 1024,
            _ => v,
          };

      final stderrBuf = StringBuffer();
      proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);
      proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        final pm = progressRe.firstMatch(line);
        if (pm != null) {
          final pct = double.tryParse(pm.group(1)!) ?? 0;
          final tot = toBytes(
            double.tryParse(pm.group(2)!) ?? 0,
            pm.group(3)!,
          ).round();
          if (tot > 0) {
            item.totalBytes = tot;
            item.downloadedBytes = ((pct / 100.0) * tot).round();
          }
          final sm = speedRe.firstMatch(line);
          if (sm != null) {
            item.speedBps = toBytes(
              double.tryParse(sm.group(1)!) ?? 0,
              sm.group(2)!,
            ).round();
          }
          notifyListeners();
        }
      });

      final code = await proc.exitCode;
      _ytDlpProcs.remove(item.uiId);
      if (item.status == DownloadItemStatus.paused) return;

      if (code == 0 && await File(finalTarget).exists()) {
        final len = await File(finalTarget).length();
        item.finalPath = finalTarget;
        item.filename = finalTarget.split(Platform.pathSeparator).last;
        item.totalBytes = len;
        item.downloadedBytes = len;
        item.speedBps = 0;
        item.activeConnections = 0;
        item.status = DownloadItemStatus.completed;
        notifyListeners();
        _saveState();
      } else {
        final err = stderrBuf.toString().trim();
        final fallbackSelector = isAudioOnly ? 'ba/b' : 'bv*+ba/b';
        if (err.contains('Requested format is not available') &&
            formatSelector != fallbackSelector) {
          await _startYtDlpDownload(item, pageUrl, fallbackSelector);
          return;
        }
        item.status = DownloadItemStatus.failed;
        item.speedBps = 0;
        item.activeConnections = 0;
        item.error = err.isNotEmpty ? err.split('\n').last : 'yt-dlp exit $code';
        notifyListeners();
        _saveState();
      }
    } catch (e) {
      _ytDlpProcs.remove(item.uiId);
      item.status = DownloadItemStatus.failed;
      item.speedBps = 0;
      item.activeConnections = 0;
      item.error = e.toString();
      notifyListeners();
      _saveState();
    }
  }

  String _normalizeDownloadUrl(String rawUrl) {
    final m = RegExp(
      r'^https?://(?:www\.)?pixeldrain\.com/(?:u|api/file)/([a-zA-Z0-9_-]+)',
      caseSensitive: false,
    ).firstMatch(rawUrl);
    if (m != null) {
      final id = m.group(1)!;
      return 'https://cdn.pixeldrain.eu.cc/$id?download';
    }
    return rawUrl;
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _schedulerTimer?.cancel();
    super.dispose();
  }
}
