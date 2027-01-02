import 'dart:async';
import 'package:crypto/crypto.dart';
import 'queue_store.dart';
import 'media_retry_policy.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/models/capture_rules.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/models/sound_policy.dart';
import 'package:pak_download_manager/services/address_refresh_session.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/category_router.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/services/hls_pipeline_service.dart';
import 'package:pak_download_manager/services/hls_remux_service.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/media_stream_ranker.dart';
import 'package:pak_download_manager/services/desktop_window_service.dart';
import 'package:pak_download_manager/services/offline_bundle_runner.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/services/pixeldrain_service.dart';
import 'package:pak_download_manager/services/safe_redirect_http.dart';
import 'package:pak_download_manager/services/secret_vault_service.dart';
import 'package:pak_download_manager/services/torrent_status_formatter.dart';
import 'package:pak_download_manager/services/url_sanitizer.dart';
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

enum CaptureOutcome { committed, alreadyAccepted, duplicateSkipped, failed }

class DownloadController extends ChangeNotifier {
  final PakEngineFfi _ffi;
  final List<DownloadItem> _items = [];
  final Map<int, DownloadItem> _byUiId = {};
  final Map<String, DownloadItem> _byTaskUuid = {};
  final Set<String> _removedTaskUuids = {};
  final Map<String, bool> _reservedSlots = {};
  final Map<String, Set<http.Client>> _activeDartClients = {};
  String? lastMockFinishAction;

  int get reservedSlotsCount => _reservedSlots.length;

  /// Atomically reserves an execution slot for [taskUuid] before a consuming
  /// single-use request starts. Returns false when `queueOnlyMode` is active or
  /// `activeCount + reservedSlotsCount >= maxParallelDownloads`.
  bool reserveRefreshSlot(String taskUuid) {
    if (queueOnlyMode) return false;
    if (_reservedSlots.containsKey(taskUuid)) return true;
    if (activeCount + _reservedSlots.length >= maxParallelDownloads) {
      return false;
    }
    _reservedSlots[taskUuid] = true;
    return true;
  }

  void releaseRefreshSlot(String taskUuid) {
    _reservedSlots.remove(taskUuid);
  }

  void _registerDartClient(String taskUuid, http.Client client) {
    _activeDartClients.putIfAbsent(taskUuid, () => <http.Client>{}).add(client);
  }

  void _unregisterDartClient(String taskUuid, http.Client client) {
    final set = _activeDartClients[taskUuid];
    if (set != null) {
      set.remove(client);
      if (set.isEmpty) _activeDartClients.remove(taskUuid);
    }
  }

  void _closeDartClientsFor(String taskUuid) {
    final set = _activeDartClients.remove(taskUuid);
    if (set != null) {
      for (final c in set) {
        try {
          c.close();
        } catch (_) {}
      }
    }
  }

  /// Per-row progress tick notifiers (P3-C) so active download progress
  /// coalesces cleanly (6 Hz) without triggering unnecessary full-tree rebuilds.
  final Map<String, ValueNotifier<int>> _rowNotifiers = {};
  /// Bounded rolling speed history (max 30 samples per active task) for
  /// expandable row sparkline graphs; cleared when tasks complete or are removed.
  final Map<String, List<int>> _speedHistory = {};
  static const int maxSpeedSamples = 30;
  DateTime _lastProgressNotifyAt = DateTime.fromMillisecondsSinceEpoch(0);

  ValueNotifier<int> rowNotifierFor(String taskUuid) =>
      _rowNotifiers.putIfAbsent(taskUuid, () => ValueNotifier<int>(0));

  List<int> speedHistoryFor(String taskUuid) =>
      List<int>.unmodifiable(_speedHistory[taskUuid] ?? const <int>[]);

  void _recordSpeedSample(DownloadItem item) {
    final buf = _speedHistory.putIfAbsent(item.taskUuid, () => <int>[]);
    buf.add(item.speedBps);
    if (buf.length > maxSpeedSamples) {
      buf.removeAt(0);
    }
    final rn = _rowNotifiers[item.taskUuid];
    if (rn != null) rn.value += 1;
  }

  /// Notifies coalesced progress ticks at most ~6 Hz (160ms), while status,
  /// error, and completion changes always invoke [notifyListeners] immediately.
  void _notifyProgressCoalesced() {
    final now = DateTime.now();
    if (now.difference(_lastProgressNotifyAt).inMilliseconds >= (_items.length > 100 ? 480 : 160)) {
      _lastProgressNotifyAt = now;
      notifyListeners();
    }
  }

  /// Feature switch guarding Refresh Download Address (P2-A/B). Turning it off
  /// cleanly leaves ordinary verified resume and all saved tasks unaffected.
  bool enableAddressRefresh = true;

  Map<String, dynamic>? taskProgress(int id) {
    final item = _byUiId[id];
    if (item == null) return null;
    return {
      'uiId': id,
      'taskUuid': item.taskUuid,
      'filename': item.filename,
      'status': item.status.name,
      'downloadedBytes': item.downloadedBytes,
      'totalBytes': item.totalBytes,
      'speedBps': item.speedBps,
      'expectedSha256': item.expectedSha256,
      if (item.status == DownloadItemStatus.failed)
        'error': 'Download failed. Open the main window for details.',
    };
  }

  void _prepend(DownloadItem item) {
    _byUiId[item.uiId] = item;
    _byTaskUuid[item.taskUuid] = item;
    _items.insert(0, item);
  }

  DownloadItem? findByTaskUuid(String taskUuid) => _byTaskUuid[taskUuid];
  /// Raw records from any legacy pre-v1.6.3 Privacy Vault items preserved
  /// verbatim outside the active download list on upgrade so user metadata is
  /// never shown as broken ordinary downloads and never discarded on save.
  final List<Map<String, dynamic>> _legacyVaultItems = [];
  final Map<int, bool> _dartCancelFlags = {};
  final _mediaRuns = MediaTaskRuns();
  final _mediaBackoff = MediaBackoff();

  // One user gesture reads only rows already rendered in the chosen tab.
  // No ambient grant, saved account, cookie export or authenticated retry.
  Future<MediaInspectionResult?> Function(String)? readOpenPlaylist;

  final Map<int, Process> _ytDlpProcs = {};
  final Map<int, BundleCancelToken> _bundleTokens = {};
  final Map<int, int> _bundleRunGen = {};
  final Map<int, Future<void>> _bundleRunFutures = {};
  final Set<int> _muxingIds = {};
  bool _androidBgActive = false;
  Timer? _pollTimer;
  bool _pollEnabled = false;
  bool _idlePoll = false;
  bool _polling = false;

  bool get _busy => _pendingUris.isNotEmpty || _muxingIds.isNotEmpty ||
      _items.any((i) => i.status == DownloadItemStatus.running ||
          (i.status == DownloadItemStatus.queued && !queueOnlyMode && !i.awaitingAccess));

  void _schedulePoll() {
    if (!_pollEnabled || _polling) return;
    _pollTimer?.cancel();
    _idlePoll = !_busy;
    _pollTimer = Timer(Duration(milliseconds: _idlePoll ? 2000 : 250), () async {
      _polling = true;
      try {
        await _drainEngineEvents();
        if (_pollEnabled && !queueOnlyMode) _promoteQueue();
      } finally {
        _polling = false;
        _schedulePoll();
      }
    });
  }
  Timer? _schedulerTimer;
  int _nextUiId = 1;

  bool proMode = false;
  CaptureRules captureRules = CaptureRules.defaults();
  SoundPolicy soundPolicy = const SoundPolicy();
  CategoryRouter categoryRouter = const CategoryRouter();
  bool autoRouteCategories = true;
  bool wifiOnlyMode = false;
  bool batteryGuardEnabled = true;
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
  int maxParallelDownloads = 3;
  bool queueOnlyMode = false;
  bool showCapturePopup = true;
  bool pixeldrainFastMirror = false;
  bool torrentPublicTrackersOptIn = false;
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

  int get legacyVaultItemCount => _legacyVaultItems.length;

  List<Map<String, dynamic>> get legacyVaultItemsSnapshot =>
      List<Map<String, dynamic>>.unmodifiable(_legacyVaultItems);

  int countForCategory(DownloadCategory c) {
    if (c == DownloadCategory.all) return _items.length;
    return _items.where((i) => i.category == c).length;
  }

  DownloadItem? findByUiId(int uiId) {
    for (final item in _items) {
      if (item.uiId == uiId) return item;
    }
    return null;
  }

  List<DownloadItem> get items {
    return _items.where((item) {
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
    if (DownloadLaunchPolicy.privateTempStagingEnabled) {
      final liveUuids = _items
          .where((i) =>
              i.status == DownloadItemStatus.running ||
              i.status == DownloadItemStatus.failed ||
              i.status == DownloadItemStatus.paused ||
              i.status == DownloadItemStatus.queued)
          .map((i) => i.taskUuid)
          .toSet();
      unawaited(DownloadLaunchPolicy.cleanupOrphanMediaStages(liveUuids));
    }
    _pollEnabled = true;
    _schedulePoll();
    _schedulerTimer?.cancel();
    _schedulerTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) {
        _checkScheduler();
        if (Platform.isAndroid &&
            (wifiOnlyMode || batteryGuardEnabled) &&
            !Platform.environment.containsKey('FLUTTER_TEST')) {
          unawaited(_pollAndroidEnvironmentPolicies());
        }
      },
    );
  }

  Future<void> _pollAndroidEnvironmentPolicies() async {
    try {
      const ch = MethodChannel('com.pakdm/share');
      final res = await ch.invokeMethod('getDeviceNetworkAndBattery');
      if (res is Map) {
        final isWifi = res['isWifi'] as bool? ?? true;
        final battery = (res['batteryPercent'] as num?)?.toInt() ?? 100;
        final isCharging = res['isCharging'] as bool? ?? true;
        applyEnvironmentPolicies(
          isWifiConnected: isWifi,
          batteryPercent: battery,
          isCharging: isCharging,
        );
      }
    } catch (_) {}
  }

  void _checkScheduler() {
    if (!schedulerEnabled) return;
    final now = DateTime.now();
    if (now.hour == scheduleStartHour && now.minute == scheduleStartMinute) {
      startAll(scheduled: true);
    } else if (now.hour == scheduleStopHour && now.minute == scheduleStopMinute) {
      stopAll();
    }
  }

  /// Builds the canonical PakDM subfolder path inside a given Downloads root
  /// (`PakDM_Debug` in isolated debug mode, `PakDM` in production).
  static String buildPakDmDir(String downloadsRoot, {String? folderName}) {
    final folder = folderName ?? 'PakDM';
    final trimmed = downloadsRoot.trim().replaceAll(RegExp(r'[/\\]+$'), '');
    if (trimmed.isEmpty) return folder;
    final lowFolder = folder.toLowerCase();
    if (trimmed.toLowerCase().endsWith('${Platform.pathSeparator}$lowFolder') ||
        trimmed.toLowerCase().endsWith('/$lowFolder')) {
      return trimmed;
    }
    return '$trimmed${Platform.pathSeparator}$folder';
  }

  Future<void> _resolveDefaultSaveDir() async {
    final folder = AppProfile.defaultDownloadFolderName;
    if (Platform.isAndroid) {
      try {
        final pubDir = Directory('/storage/emulated/0/Download/$folder');
        await pubDir.create(recursive: true);
        _pakDmDefaultDir = pubDir.path;
        if (defaultSaveDir.isEmpty) defaultSaveDir = _pakDmDefaultDir;
        return;
      } catch (_) {}
    }
    try {
      final dl = await getDownloadsDirectory();
      if (dl != null) {
        final pakDir = Directory(buildPakDmDir(dl.path, folderName: folder));
        await pakDir.create(recursive: true);
        _pakDmDefaultDir = pakDir.path;
        if (defaultSaveDir.isEmpty) defaultSaveDir = _pakDmDefaultDir;
        return;
      }
    } catch (_) {}
    try {
      final docs = await getApplicationDocumentsDirectory();
      final pakDir = Directory(buildPakDmDir(docs.path, folderName: folder));
      await pakDir.create(recursive: true);
      _pakDmDefaultDir = pakDir.path;
      if (defaultSaveDir.isEmpty) defaultSaveDir = _pakDmDefaultDir;
    } catch (_) {
      _pakDmDefaultDir = buildPakDmDir(Directory.current.path, folderName: folder);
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
    if (Platform.isWindows) {
      for (final item in _items) {
        if ((item.status == DownloadItemStatus.completed ||
                item.status == DownloadItemStatus.failed) &&
            !_notifiedTerminalIds.contains(item.uiId)) {
          _notifiedTerminalIds.add(item.uiId);
          final isError = item.status == DownloadItemStatus.failed;
          DesktopWindowService.notifyResult(
            title: isError ? 'Download Failed' : 'Download Complete',
            body: isError
                ? '${item.filename}: ${item.error ?? 'Failed'}'
                : '${item.filename} (${DownloadItem.formatBytes(item.downloadedBytes)})',
            isError: isError,
          );
        }
      }
      return;
    }
    if (!Platform.isAndroid) return;
    const ch = MethodChannel('com.pakdm/share');

    // Fire one-shot completion or failure notifications for newly finished items.
    for (final item in _items) {
      if ((item.status == DownloadItemStatus.completed ||
              item.status == DownloadItemStatus.failed) &&
          !_notifiedTerminalIds.contains(item.uiId)) {
        _notifiedTerminalIds.add(item.uiId);
        final isError = item.status == DownloadItemStatus.failed;
        if (soundPolicy.showNotifications) {
          ch.invokeMethod('showDownloadResult', {
            'id': item.uiId,
            'title': item.filename,
            'body': isError
                ? (item.error ?? 'Download failed')
                : '${DownloadItem.formatBytes(item.downloadedBytes)} saved',
            'isError': isError,
            'playSound': soundPolicy.shouldPlaySound(isError: isError),
          }).catchError((_) {});
        }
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
    if (_idlePoll && _busy) _schedulePoll();
    if (_accessProbes.isNotEmpty) _settleProbes();
    _syncAndroidBackgroundService();
    super.notifyListeners();
  }

  /// Exposes sanitized last persistence error (never contains URLs/cookies).
  String? lastStorageError;
  int _stateRevision = 0;
  int _persistedRevision = 0;
  int _stateWriteCount = 0;
  Future<void> _stateWriteChain = Future<void>.value();
  Timer? _stateCoalesceTimer;

  @visibleForTesting
  int get stateWriteCountForTest => _stateWriteCount;

  @visibleForTesting
  int get persistedRevisionForTest => _persistedRevision;

  @visibleForTesting
  Future<void> loadStateForTest() => _loadState();

  Future<File> _stateFile() async {
    final support = await AppProfile.supportDirectory();
    return File('${support.path}${Platform.pathSeparator}downloads_ui.json');
  }

  /// Cleans up orphaned `.tmp` files left behind by unexpected crashes.
  Future<void> _cleanupOrphanStateTemps(Directory support) async {
    try {
      await for (final entity in support.list(followLinks: false)) {
        if (entity is File) {
          final name = entity.path.split(Platform.pathSeparator).last;
          if (name.startsWith('downloads_ui.json.') && name.endsWith('.tmp')) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  /// Validates that [segments] are sorted, non-overlapping, have
  /// `start <= pos <= end`, and stay within [totalBytes] when known.
  static bool areSegmentsValid(List<SegmentInfo> segments, int? totalBytes) {
    if (segments.isEmpty) return true;
    int prevEnd = -1;
    for (final s in segments) {
      if (s.start < 0 || s.pos < s.start || s.end < s.pos) return false;
      if (s.start < prevEnd) return false;
      if (totalBytes != null && totalBytes > 0 && s.end > totalBytes) {
        return false;
      }
      prevEnd = s.end;
    }
    return true;
  }

  /// Authoritative SQLite-vs-JSON checkpoint reconciliation (P1-B).
  ///
  /// Rust SQLite WAL is the single authoritative owner of durable progress for
  /// native HTTP/SAF tasks. Display JSON (`downloads_ui.json`) can NEVER
  /// overwrite or inflate a validated SQLite checkpoint.
  /// Returns `true` if any item was updated during reconciliation.
  static bool reconcileWithNativeTasks(
    List<DownloadItem> items,
    List<Map<String, dynamic>> nativeTasks,
  ) {
    if (items.isEmpty || nativeTasks.isEmpty) return false;
    final byUuid = <String, Map<String, dynamic>>{};
    final byId = <int, Map<String, dynamic>>{};
    for (final rec in nativeTasks) {
      final uuid = (rec['task_uuid'] ?? '').toString().trim();
      if (uuid.isNotEmpty) byUuid[uuid] = rec;
      final id = (rec['id'] as num?)?.toInt();
      if (id != null && id > 0) byId[id] = rec;
    }

    var mutated = false;
    for (final item in items) {
      if (item.taskKind != TaskKind.http && item.taskKind != TaskKind.saf) {
        continue;
      }
      var rec = byUuid[item.taskUuid];
      if (rec == null) {
        final byLegacyId = byId[item.uiId];
        if (byLegacyId != null) {
          final recDir = (byLegacyId['save_dir'] ?? '').toString().toLowerCase();
          final recName = (byLegacyId['filename'] ?? '').toString().toLowerCase();
          final recLocked =
              (byLegacyId['locked_filename'] ?? '').toString().toLowerCase();
          if (recDir == item.saveDir.toLowerCase() &&
              (recName == item.filename.toLowerCase() ||
                  (recLocked.isNotEmpty &&
                      recLocked == item.filename.toLowerCase()))) {
            rec = byLegacyId;
          }
        }
      }
      if (rec == null) continue;

      final dbRev = (rec['checkpoint_revision'] as num?)?.toInt() ?? 0;
      final dbGen = ((rec['generation'] as num?)?.toInt() ?? 1).clamp(1, 1 << 30);
      final dbTotal = (rec['total_size'] as num?)?.toInt();
      final dbDownloaded = (rec['downloaded'] as num?)?.toInt() ?? 0;
      final dbStatus = (rec['status'] ?? '').toString().toLowerCase();
      final dbLocked = (rec['locked_filename'] ?? '').toString().trim();
      final dbEtag = (rec['etag'] ?? '').toString().trim();
      final dbLastMod = (rec['last_modified'] ?? '').toString().trim();

      final rawSegs = rec['segments'];
      final dbSegs = <SegmentInfo>[
        if (rawSegs is List)
          for (final s in rawSegs.whereType<Map>())
            SegmentInfo.fromJson(Map<String, dynamic>.from(s)),
      ];

      if (!areSegmentsValid(dbSegs, dbTotal)) {
        // Corrupt checkpoint bounds: never invent bytes from JSON; mark review.
        if (item.recoveryState != 'needs_review') {
          item.recoveryState = 'needs_review';
          mutated = true;
        }
        continue;
      }

      final segSum = dbSegs.isNotEmpty
          ? dbSegs.fold<int>(0, (acc, s) => acc + (s.pos - s.start))
          : dbDownloaded;
      final authoritativeBytes = dbSegs.isNotEmpty ? segSum : dbDownloaded;

      final sqliteAheadOrAuthoritative = dbRev >= item.checkpointRevision &&
          (dbRev > item.checkpointRevision ||
              authoritativeBytes != item.downloadedBytes ||
              dbSegs.length != item.segments.length);

      if (sqliteAheadOrAuthoritative) {
        item.checkpointRevision = dbRev;
        if (dbGen > item.generation) item.generation = dbGen;
        if (dbTotal != null && dbTotal > 0) item.totalBytes = dbTotal;
        item.downloadedBytes = authoritativeBytes;
        if (dbSegs.isNotEmpty) {
          item.segments = dbSegs;
        } else if (dbStatus == 'completed') {
          item.segments = const [];
        }
        if (dbLocked.isNotEmpty &&
            (item.lockedFilename == null || item.lockedFilename!.isEmpty)) {
          item.lockedFilename = dbLocked;
        }
        if (dbEtag.isNotEmpty) item.etag = dbEtag;
        if (dbLastMod.isNotEmpty) item.lastModified = dbLastMod;
        if (dbStatus == 'completed' &&
            item.status != DownloadItemStatus.completed) {
          item.status = DownloadItemStatus.completed;
          if (item.totalBytes != null) {
            item.downloadedBytes = item.totalBytes!;
          }
        }
        mutated = true;
      } else if (item.downloadedBytes > authoritativeBytes && dbRev > 0) {
        // Display JSON must NEVER inflate bytes beyond authoritative SQLite.
        item.downloadedBytes = authoritativeBytes;
        if (dbSegs.isNotEmpty) item.segments = dbSegs;
        item.checkpointRevision = dbRev;
        mutated = true;
      }
    }
    return mutated;
  }

  Future<void> _loadState() async {
    try {
      final support = await AppProfile.supportDirectory();
      await _cleanupOrphanStateTemps(support);
      if (_ffi.isAvailable) {
        final dbPath = '${support.path}${Platform.pathSeparator}pakdm_engine.db';
        final legacyPath = '${support.path}${Platform.pathSeparator}rust_state.json';
        _ffi.initDb(dbPath: dbPath, legacyJsonPath: legacyPath);
      }
      final file = await _stateFile();
      final raw = await _store.load(file);
      var needsMigrationSave = false;
      if (raw != null) {
        if (raw['acceptedTasks'] is Map) {
          _acceptedTasks.addAll(Map<String,int>.from(raw['acceptedTasks'] as Map));
        }
        _legacyVaultItems.clear();
        final priorLegacy = raw['legacyVaultItems'];
        if (priorLegacy is List) {
          for (final entry in priorLegacy.whereType<Map>()) {
            _legacyVaultItems.add(Map<String, dynamic>.from(entry));
          }
        }
        final list = raw['items'];
        if (list is List) {
          _items.clear();
          _byUiId.clear();
          _byTaskUuid.clear();
          for (final entry in list.whereType<Map>()) {
            final map = Map<String, dynamic>.from(entry);
            // Segregate any pre-v1.6.3 vaulted items without mutating or deleting them.
            if (map['isVaulted'] == true) {
              _legacyVaultItems.add(map);
            } else {
              final loaded = DownloadItem.fromJson(map)
                ..awaitingAccess = map['awaitingAccess'] == true
                ..confirmedUnavailable = map['confirmedUnavailable'] == true;
              if (loaded.migratedTaskUuid) {
                loaded.migratedTaskUuid = false;
                needsMigrationSave = true;
              }
              _items.add(loaded);
              _byUiId[loaded.uiId] = loaded;
              _byTaskUuid[loaded.taskUuid] = loaded;
            }
          }
          var maxId =
              _items.fold<int>(0, (m, i) => i.uiId > m ? i.uiId : m);
          for (final legacy in _legacyVaultItems) {
            final lid = (legacy['uiId'] as num?)?.toInt() ?? 0;
            if (lid > maxId) maxId = lid;
          }
          _nextUiId = maxId + 1;
          for (final it in _items) {
            if (it.status == DownloadItemStatus.completed ||
                it.status == DownloadItemStatus.failed) {
              _notifiedTerminalIds.add(it.uiId);
            }
          }

          // P1-B: Restore OS-protected secrets for incomplete signed URLs, and
          // migrate any legacy plaintext signed URLs into SecretVaultService.
          for (final it in _items) {
            if (it.status == DownloadItemStatus.completed) {
              if (it.protectedUrlRef != null) {
                await SecretVaultService.shared.deleteSecret(it.protectedUrlRef);
                it.protectedUrlRef = null;
                needsMigrationSave = true;
              }
              if (UrlSanitizer.isLikelySignedOrSensitive(it.url)) {
                it.url = UrlSanitizer.redactForDisplay(it.url);
                needsMigrationSave = true;
              }
              continue;
            }
            if (it.protectedUrlRef != null) {
              final restored =
                  await SecretVaultService.shared.getSecret(it.protectedUrlRef);
              if (restored != null && restored.isNotEmpty) {
                it.url = restored;
              } else {
                // OS keystore unavailable/reset: preserve partial bytes safely
                // and mark task for address refresh without deleting data.
                it.status = DownloadItemStatus.paused;
                it.recoveryState = 'lost_secret';
                needsMigrationSave = true;
              }
            } else if (it.taskKind != TaskKind.torrent &&
                UrlSanitizer.isLikelySignedOrSensitive(it.url)) {
              it.protectedUrlRef =
                  await SecretVaultService.shared.putSecret(it.taskUuid, it.url);
              needsMigrationSave = true;
            }
          }

          // P1-B / D8: Authoritative paged SQLite reconciliation (native HTTP/SAF tasks).
          if (_ffi.isAvailable) {
            const pageSize = 500;
            var offset = 0;
            final allNativeTasks = <Map<String, dynamic>>[];
            while (true) {
              final listed = _ffi.listTasks(limit: pageSize, offset: offset);
              if (listed['ok'] != true || listed['tasks'] is! List) break;
              final batch = (listed['tasks'] as List)
                  .whereType<Map>()
                  .map((e) => Map<String, dynamic>.from(e))
                  .toList();
              if (batch.isEmpty) break;
              allNativeTasks.addAll(batch);
              if (batch.length < pageSize) break;
              offset += batch.length;
            }
            if (allNativeTasks.isNotEmpty &&
                reconcileWithNativeTasks(_items, allNativeTasks)) {
              needsMigrationSave = true;
            }
          }
        }
        // Preserve existing user's mode on upgrade; new installs default to Standard.
        proMode = raw['proMode'] as bool? ?? true;
        if (raw['captureRules'] is Map) {
          captureRules = CaptureRules.fromJsonSafe(raw['captureRules']);
        } else if (raw['browserCaptureExts'] is String ||
            raw['browserExcludePatterns'] is String) {
          captureRules = CaptureRules.fromLegacyStrings(
            captureExtsStr: raw['browserCaptureExts']?.toString() ?? '',
            excludePatternsStr:
                raw['browserExcludePatterns']?.toString() ?? '',
          );
          needsMigrationSave = true;
        }
        browserCaptureExts = captureRules.enabledExtensions.join(',');
        browserExcludePatterns =
            captureRules.excludedAddressPatterns.join(', ');
        welcomeShown = raw['welcomeDismissedV2'] as bool? ?? false;
        customSaveDirSet = raw['customSaveDirSet'] as bool? ?? false;
        defaultMaxConnections =
            (raw['defaultMaxConnections'] as num?)?.toInt() ?? 8;
        maxParallelDownloads =
            ((raw['maxParallelDownloads'] as num?)?.toInt() ?? 3).clamp(1, 8);
        queueOnlyMode = raw['queueOnlyMode'] as bool? ?? false;
        globalSpeedLimitKbps =
            (raw['globalSpeedLimitKbps'] as num?)?.toInt() ?? 0;
        _ffi.setGlobalSpeedLimit(globalSpeedLimitKbps * 1024);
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
        if (raw['showCapturePopup'] is bool) {
          showCapturePopup = raw['showCapturePopup'] as bool;
        }
        if (raw['pixeldrainFastMirror'] is bool) {
          pixeldrainFastMirror = raw['pixeldrainFastMirror'] as bool;
        }
        if (raw['torrentPublicTrackersOptIn'] is bool) {
          torrentPublicTrackersOptIn =
              raw['torrentPublicTrackersOptIn'] as bool;
        }
        if (raw['enableAddressRefresh'] is bool) {
          enableAddressRefresh = raw['enableAddressRefresh'] as bool;
        }
        if (raw['wifiOnlyMode'] is bool) {
          wifiOnlyMode = raw['wifiOnlyMode'] as bool;
        }
        if (raw['batteryGuardEnabled'] is bool) {
          batteryGuardEnabled = raw['batteryGuardEnabled'] as bool;
        }
        if (raw['clipboardAutoDetect'] is bool) {
          clipboardAutoDetect = raw['clipboardAutoDetect'] as bool;
        }
        if (raw['minimizeToTray'] is bool) {
          minimizeToTray = raw['minimizeToTray'] as bool;
        }
        if (raw['confirmDelete'] is bool) {
          confirmDelete = raw['confirmDelete'] as bool;
        }
        if (raw['useDoh'] is bool) {
          useDoh = raw['useDoh'] as bool;
        }
        if (raw['proxyMode'] is String) {
          final pm = raw['proxyMode'].toString();
          if (pm == 'system' || pm == 'none' || pm == 'manual') {
            proxyMode = pm;
          }
        }
        if (raw['proxyHost'] is String) {
          proxyHost = raw['proxyHost'].toString();
        }
        if (raw['proxyPort'] is num) {
          proxyPort = (raw['proxyPort'] as num).toInt().clamp(1, 65535);
        }
        if (raw['schedulerEnabled'] is bool) {
          schedulerEnabled = raw['schedulerEnabled'] as bool;
        }
        if (raw['scheduleStartHour'] is num) {
          scheduleStartHour = (raw['scheduleStartHour'] as num).toInt().clamp(0, 23);
        }
        if (raw['scheduleStartMinute'] is num) {
          scheduleStartMinute = (raw['scheduleStartMinute'] as num).toInt().clamp(0, 59);
        }
        if (raw['scheduleStopHour'] is num) {
          scheduleStopHour = (raw['scheduleStopHour'] as num).toInt().clamp(0, 23);
        }
        if (raw['scheduleStopMinute'] is num) {
          scheduleStopMinute = (raw['scheduleStopMinute'] as num).toInt().clamp(0, 59);
        }
        if (raw['onFinishAction'] is String) {
          final act = raw['onFinishAction'].toString();
          onFinishAction = OnFinishAction.values.firstWhere(
            (e) => e.name == act,
            orElse: () => OnFinishAction.none,
          );
        }
        if (raw['soundPolicy'] is Map) {
          soundPolicy = SoundPolicy.fromJson(
            Map<String, dynamic>.from(raw['soundPolicy'] as Map),
          );
        } else {
          soundPolicy = SoundPolicy.fromJson(
            null,
            legacySound: raw['soundAlertsEnabled'] as bool?,
          );
        }
        DesktopWindowService.soundPolicy = soundPolicy;
        notifyListeners();
        if (needsMigrationSave) {
          await flushStateNow();
        }
      }
    } catch (_) {
      _store.blocked = true;
      lastStorageError = 'History could not be loaded. Writes disabled for recovery.';
    }
  }

  final Map<String,int> _acceptedTasks = {};
  int? acceptedTask(String id) => _acceptedTasks[id];
  final Set<DownloadItem> _pendingWrites = {};
  Map<String,dynamic> _snapshot(DownloadItem? pending,String? key, {List<DownloadItem>? pendingBatch}) {
    final extraItems = <Map<String, dynamic>>[
      if (pendingBatch != null)
        for (final e in pendingBatch) e.toJson(),
      if (pending != null) pending.toJson(),
    ];
    final firstBatchId =
        (pendingBatch != null && pendingBatch.isNotEmpty) ? pendingBatch.first.uiId : null;
    final keyId = pending?.uiId ?? firstBatchId;
    return {
      'acceptedTasks': {..._acceptedTasks, if (key != null && keyId != null) key: keyId},
      'schemaVersion': 2,
      'proMode': proMode,
      'captureRules': captureRules.toJson(),
      'welcomeDismissedV2': welcomeShown,
      'customSaveDirSet': customSaveDirSet,
      'duplicateRule': duplicateRule,
      'defaultMaxConnections': defaultMaxConnections,
      'maxParallelDownloads': maxParallelDownloads,
      'queueOnlyMode': queueOnlyMode,
      'showCapturePopup': showCapturePopup,
      'pixeldrainFastMirror': pixeldrainFastMirror,
      'torrentPublicTrackersOptIn': torrentPublicTrackersOptIn,
      'enableAddressRefresh': enableAddressRefresh,
      'wifiOnlyMode': wifiOnlyMode,
      'batteryGuardEnabled': batteryGuardEnabled,
      'clipboardAutoDetect': clipboardAutoDetect,
      'minimizeToTray': minimizeToTray,
      'confirmDelete': confirmDelete,
      'useDoh': useDoh,
      'proxyMode': proxyMode,
      'proxyHost': proxyHost,
      'proxyPort': proxyPort,
      'schedulerEnabled': schedulerEnabled,
      'scheduleStartHour': scheduleStartHour,
      'scheduleStartMinute': scheduleStartMinute,
      'scheduleStopHour': scheduleStopHour,
      'scheduleStopMinute': scheduleStopMinute,
      'onFinishAction': onFinishAction.name,
      'soundPolicy': soundPolicy.toJson(),
      'globalSpeedLimitKbps': globalSpeedLimitKbps,
      'defaultSaveDir': defaultSaveDir,
      'browserCaptureExts': browserCaptureExts,
      'browserExcludePatterns': browserExcludePatterns,
      'items': [...extraItems, for(final e in _items) e.toJson()],
      if (_legacyVaultItems.isNotEmpty) 'legacyVaultItems': _legacyVaultItems.toList(),
    };
  }

  /// Schedules a coalesced state save (non-blocking). Progress ticks collapse
  /// into at most one disk write every 1500ms; critical lifecycle transitions
  /// should pass `immediate: true` or await [flushStateNow].
  void _saveState({bool immediate = true}) {
    _stateRevision++;
    if (!immediate) {
      _stateCoalesceTimer ??= Timer(const Duration(milliseconds: 1500), () {
        _stateCoalesceTimer = null;
        unawaited(flushStateNow());
      });
      return;
    }
    _stateCoalesceTimer?.cancel();
    _stateCoalesceTimer = null;
    unawaited(flushStateNow());
  }

  /// Takes an immutable snapshot of the current revision and persists it
  /// through a single serialized writer queue using a unique sibling `.tmp`
  /// file and atomic replacement. Returns `true` iff the snapshot was durably
  /// written to disk.
  Future<bool> flushStateNow({
    DownloadItem? pending,
    List<DownloadItem>? pendingBatch,
    String? key,
  }) {
    _stateCoalesceTimer?.cancel();
    _stateCoalesceTimer = null;
    final targetRev = ++_stateRevision;
    final completer = Completer<bool>();

    _stateWriteChain = _stateWriteChain.then((_) async {
      if (targetRev < _persistedRevision) {
        completer.complete(true);
        return;
      }
      final snapshot = _snapshot(pending, key, pendingBatch: pendingBatch);
      final payload = (_items.length + (pendingBatch?.length ?? 0)) < 200
          ? jsonEncode(snapshot)
          : await compute(_encodeQueue, snapshot);
      final ok = await _writeStateAtomically(payload, targetRev);
      if (ok) {
        if (pendingBatch != null && pendingBatch.isNotEmpty) {
          // Insert the entire group once. Disk order, UI and dispatch agree.
          for (final item in pendingBatch) {
            _byUiId[item.uiId] = item;
            _byTaskUuid[item.taskUuid] = item;
          }
          _items.insertAll(0, pendingBatch);
          if (key != null) {
            _acceptedTasks[key] = pendingBatch.first.uiId;
            if (_acceptedTasks.length > 512) {
              _acceptedTasks.remove(_acceptedTasks.keys.first);
            }
          }
        }
        if(pending!=null) {
          _prepend(pending);
          if(key!=null) {
            _acceptedTasks[key]=pending.uiId;
            if(_acceptedTasks.length>512) _acceptedTasks.remove(_acceptedTasks.keys.first);
          }
        }
        _persistedRevision = targetRev;
        _stateWriteCount++;
        lastStorageError = null;
      }
      completer.complete(ok);
    }).catchError((Object _) {
      lastStorageError = 'Queue snapshot failed.';
      if(!completer.isCompleted) completer.complete(false);
    });

    return completer.future;
  }

  final _store = QueueStore();
  static String _encodeQueue(Map<String,dynamic> data) => jsonEncode(data);
  String? get lastRecoveryNotice => _store.notice;

  Future<bool> _writeStateAtomically(String payload, int rev) async {
    try {
      await _store.commit(await _stateFile(),payload);
      return true;
    } on FileSystemException catch(e) {
      lastStorageError = 'Queue write failed (OS error ${e.osError?.errorCode ?? "unknown"}).';
    } catch (_) {
      lastStorageError = 'Queue write failed. Original state preserved.';
    }
    return false;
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

  /// Asynchronous variant of [resolveUniqueFilename] that avoids synchronous
  /// `existsSync()` probes on the UI isolate.
  static Future<String> resolveUniqueFilenameAsync(
    String dirPath,
    String rawFilename, {
    Set<String> reservedNames = const {},
  }) async {
    final clean =
        rawFilename.trim().isEmpty ? 'download.bin' : rawFilename.trim();
    final reservedLower = reservedNames.map((e) => e.toLowerCase()).toSet();

    Future<bool> isTaken(String name) async {
      if (reservedLower.contains(name.toLowerCase())) return true;
      try {
        return await File('$dirPath${Platform.pathSeparator}$name').exists();
      } catch (_) {
        return false;
      }
    }

    if (!await isTaken(clean)) return clean;

    final dot = clean.lastIndexOf('.');
    final hasExt = dot > 0 && dot < clean.length - 1;
    final stem = hasExt ? clean.substring(0, dot) : clean;
    final ext = hasExt ? clean.substring(dot) : '';

    for (var n = 1; n <= 999; n++) {
      final candidate = '$stem ($n)$ext';
      if (!await isTaken(candidate)) return candidate;
    }
    return '$stem (${DateTime.now().millisecondsSinceEpoch})$ext';
  }

  int _nextInspectId = 1;
  int allocateInspectId() => _nextInspectId++;

  Future<Map<String, dynamic>> inspectTorrent(
    String source, {
    bool? allowPublicTrackers,
    int timeoutSecs = 30,
    int inspectId = 0,
  }) async {
    var dir = defaultSaveDir;
    if (Platform.isAndroid) {
      final base =
          await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
      dir = '${base.path}${Platform.pathSeparator}Torrents';
    }
    final usePublic = allowPublicTrackers ?? torrentPublicTrackersOptIn;
    return Isolate.run(() {
      final ffi = PakEngineFfi();
      return ffi.inspectTorrent(
        source: source,
        saveDir: dir,
        allowPublicTrackers: usePublic,
        timeoutSecs: timeoutSecs,
        inspectId: inspectId,
      );
    });
  }

  bool cancelTorrentInspect(int inspectId) =>
      _ffi.cancelTorrentInspect(inspectId);

  Map<String, dynamic> pollTorrentInspectStatus(int inspectId) =>
      _ffi.pollTorrentInspectStatus(inspectId);

  /// Atomic single-flush batch registration for playlists (100+ items persist in
  /// ONE durable write so capture popups never stall sequentially).
  Future<({bool ok, List<int> acceptedIds, List<int> failedIndices, String? error})>
      addDownloadsBatchDurable({
    String? batchKey,
    required List<Map<String, dynamic>> entries,
    String? saveDir,
    bool startPaused = false,
    int? maxParallelOverride,
  }) async {
    // Batch concurrency belongs to these records, never the global preference.
    final group = maxParallelOverride == null ? null : generateTaskUuid();
    final parallel = maxParallelOverride?.clamp(1, 8);
    if (batchKey != null && batchKey.isNotEmpty) {
      final existingId = _acceptedTasks[batchKey];
      if (existingId != null) {
        return (
          ok: true,
          acceptedIds: [existingId],
          failedIndices: const <int>[],
          error: null,
        );
      }
    }
    if (entries.isEmpty) {
      return (
        ok: false,
        acceptedIds: const <int>[],
        failedIndices: const <int>[],
        error: 'Playlist has no entries.',
      );
    }

    final dir = (saveDir?.trim().isNotEmpty == true)
        ? saveDir!.trim()
        : (autoRouteCategories && entries.isNotEmpty
            ? categoryRouter.resolveSaveDirectory(
                defaultRootDir:
                    defaultSaveDir.isNotEmpty ? defaultSaveDir : Directory.current.path,
                filename: entries.first['filename']?.toString() ?? 'download.bin',
                sourceUrl: entries.first['url']?.toString(),
              )
            : (defaultSaveDir.isNotEmpty ? defaultSaveDir : Directory.current.path));
    try {
      await Directory(dir).create(recursive: true);
    } catch (_) {}

    final reserved = _items
        .followedBy(_pendingWrites)
        .where((i) => i.saveDir.toLowerCase() == dir.toLowerCase())
        .map((i) => i.filename)
        .toSet();
    final existing = {
      for (final item in _items)
        if (item.playlistEntryKey != null) item.playlistEntryKey!: item.uiId,
    };
    final reused = <int>[];
    final batchItems = <DownloadItem>[];
    final failedIndices = <int>[];
    final conns = defaultMaxConnections.clamp(1, 32);

    for (var idx = 0; idx < entries.length; idx++) {
      final entry = entries[idx];
      final entryKey = entry['playlistEntryKey']?.toString();
      final priorId = existing[entryKey];
      if (priorId != null) {
        reused.add(priorId);
        continue;
      }
      final rawUrl = (entry['url'] ?? '').toString().trim();
      final trimmed = _normalizeDownloadUrl(rawUrl);
      if (trimmed.isEmpty) {
        failedIndices.add(idx);
        continue;
      }
      final rawTitle = (entry['title'] ?? '').toString().trim();
      final rawFilename = (entry['filename'] ?? '').toString().trim();
      final baseName = rawFilename.isNotEmpty
          ? rawFilename
          : (rawTitle.isNotEmpty
              ? '${MediaService.sanitizeTitle(rawTitle)}.mp4'
              : _guessFilename(trimmed));
      final resolvedName =
          await resolveUniqueFilenameAsync(dir, baseName, reservedNames: reserved);
      reserved.add(resolvedName);
      final item = DownloadItem(
        uiId: _nextUiId++,
        url: trimmed,
        filename: resolvedName,
        saveDir: dir,
        category: DownloadCategory.fromFilename(resolvedName),
        maxConnections: conns,
        speedLimitBps: 0,
        sourcePageUrl: (entry['sourcePageUrl'] ?? rawUrl).toString().trim(),
        ytDlpFormat: (entry['ytDlpFormat'] ?? 'bv*+ba/b').toString(),
        playlistId: entry['playlistId']?.toString(),
        playlistEntryKey: entryKey,
        playlistBatch: group,
        playlistParallel: parallel,
        playlistTitle: entry['playlistTitle']?.toString(),
        videoId: entry['videoId']?.toString(),
        embedSubtitles: entry['embedSubtitles'] == true,
        embedAudioTags: entry['embedAudioTags'] == true,
        convertToMp3: entry['convertToMp3'] == true,
        taskKind: TaskKind.media,
        status: startPaused ? DownloadItemStatus.paused : DownloadItemStatus.queued,
      );
      item.awaitingAccess = playlistHeld(item.playlistId ?? '');
      batchItems.add(item);
    }

    if (batchItems.isEmpty && reused.isNotEmpty) {
      return (ok: true, acceptedIds: reused, failedIndices: failedIndices, error: null);
    }
    if (batchItems.isEmpty) {
      return (
        ok: false,
        acceptedIds: const <int>[],
        failedIndices: failedIndices,
        error: 'No valid entries found in playlist.',
      );
    }

    _pendingWrites.addAll(batchItems);
    final persisted = await flushStateNow(
      pendingBatch: batchItems,
      key: batchKey,
    );
    _pendingWrites.removeAll(batchItems);
    if (!persisted) {
      return (
        ok: false,
        acceptedIds: const <int>[],
        failedIndices: List<int>.generate(entries.length, (i) => i),
        error: lastStorageError ?? 'Could not persist playlist batch.',
      );
    }
    notifyListeners();

    if (!startPaused && !queueOnlyMode) {
      _promoteQueue();
    }

    return (
      ok: true,
      acceptedIds: [...reused, ...batchItems.map((e) => e.uiId)],
      failedIndices: failedIndices,
      error: null,
    );
  }

  /// Durable awaited enqueue for automatic browser capture and confirmed popup
  /// handoff. Persists the queued/paused task to disk BEFORE returning a real
  /// positive `uiId` (and before dispatching active network I/O). Returns `-1`
  /// and rolls back the in-memory record if durable persistence fails.
  Future<int> addDownloadDurable({
    void Function(CaptureOutcome outcome)? onOutcome,
    String? captureKey,
    required String url,
    String? filename,
    String? saveDir,
    int? maxConnections,
    int? speedLimitBps,
    String? expectedSha256,
    String? audioUrl,
    String? sourcePageUrl,
    String? fallbackPageUrl,
    String? ytDlpFormat,
    String? userAgent,
    String? referer,
    String? cookies,
    List<int>? torrentOnlyFiles,
    bool? usePixeldrainFastMirror,
    bool startPaused = false,
  }) async {
    if (captureKey != null && captureKey.isNotEmpty) {
      final existing = acceptedTask(captureKey);
      if (existing != null) {
        onOutcome?.call(CaptureOutcome.alreadyAccepted);
        return existing;
      }
    }
    var effectiveUrl = url.trim();
    var effectiveFilename = filename;
    var effectiveSha256 = expectedSha256;
    var effectiveCookies = cookies;
    int? preInspectedTotalBytes;

    // Centralized Pixeldrain preparation across ALL durable entry points
    // (silent auto-capture, popup capture, browser interception, media capture).
    if (PixeldrainService.isPixeldrainFileUrl(effectiveUrl)) {
      final useFast = usePixeldrainFastMirror ?? pixeldrainFastMirror;
      final prepared = await PixeldrainService.prepareDownload(
        rawUrl: effectiveUrl,
        filename: effectiveFilename,
        expectedSha256: effectiveSha256,
        cookies: effectiveCookies,
        useFastMirror: useFast,
      );
      effectiveUrl = prepared.url;
      effectiveFilename = prepared.filename;
      effectiveSha256 = prepared.expectedSha256;
      effectiveCookies = prepared.cookies;
      preInspectedTotalBytes = prepared.sizeBytes;
    }

    final trimmed = _normalizeDownloadUrl(
      effectiveUrl,
      useFastMirrorOverride: usePixeldrainFastMirror,
    );
    if (trimmed.isEmpty) return -1;
    final stripMirrorAuth = PixeldrainService.isThirdPartyMirrorUrl(trimmed);
    final safeCookies = stripMirrorAuth ? null : effectiveCookies;

    final explicitName = effectiveFilename?.trim().isNotEmpty == true
        ? effectiveFilename!.trim()
        : null;
    final baseName = explicitName ?? _guessFilename(trimmed);
    final lowerUrl = trimmed.toLowerCase();
    final isTorrent =
        lowerUrl.startsWith('magnet:') || lowerUrl.endsWith('.torrent');
    final rootDir =
        defaultSaveDir.isNotEmpty ? defaultSaveDir : Directory.current.path;
    final dir = (saveDir?.trim().isNotEmpty == true &&
            saveDir!.trim() != rootDir.trim())
        ? saveDir.trim()
        : (autoRouteCategories
            ? categoryRouter.resolveSaveDirectory(
                defaultRootDir: rootDir,
                filename: baseName,
                sourceUrl: sourcePageUrl ?? trimmed,
                isTorrent: isTorrent,
              )
            : rootDir);
    final conns = (maxConnections ?? defaultMaxConnections).clamp(1, 32);
    // Keep per-job speedLimitBps independent from the process-wide shared
    // aggregate global speed cap managed inside pak-ffi.
    final limitBps = (speedLimitBps ?? 0).clamp(0, 1 << 30);

    if (!isTorrent) {
      final exactExists = _items.followedBy(_pendingWrites).any(
        (i) =>
            i.saveDir.toLowerCase() == dir.toLowerCase() &&
            i.filename.toLowerCase() == baseName.toLowerCase(),
      );
      final diskExists =
          await File('$dir${Platform.pathSeparator}$baseName').exists();
      if (exactExists || diskExists) {
        if (duplicateRule == 'skip') {
          onOutcome?.call(CaptureOutcome.duplicateSkipped);
          return -1;
        }
      }
    }

    final reserved = _items.followedBy(_pendingWrites)
        .where((i) => i.saveDir.toLowerCase() == dir.toLowerCase())
        .map((i) => i.filename)
        .toSet();
    final resolvedName = (isTorrent || (duplicateRule == 'overwrite' &&
        !_items.followedBy(_pendingWrites).any((i) => i.saveDir == dir &&
            i.filename.toLowerCase() == baseName.toLowerCase() &&
            i.status != DownloadItemStatus.completed && i.status != DownloadItemStatus.failed)))
        ? baseName
        : await resolveUniqueFilenameAsync(dir, baseName, reservedNames: reserved);

    final isMediaPage = sourcePageUrl != null &&
        sourcePageUrl.trim().isNotEmpty &&
        MediaService.isMediaSiteUrl(sourcePageUrl);
    final inferredKind = isTorrent
        ? TaskKind.torrent
        : (isMediaPage ||
                (ytDlpFormat != null && ytDlpFormat.trim().isNotEmpty) ||
                (audioUrl != null && audioUrl.trim().isNotEmpty) ||
                lowerUrl.contains('.m3u8') ||
                lowerUrl.contains('.mpd') ||
                lowerUrl.contains('hls_playlist') ||
                lowerUrl.contains('manifest/hls'))
            ? TaskKind.media
            : TaskKind.http;

    final item = DownloadItem(
      uiId: _nextUiId++,
      url: trimmed,
      filename: resolvedName,
      lockedFilename: resolvedName,
      saveDir: dir,
      totalBytes: preInspectedTotalBytes,
      category: DownloadCategory.fromFilename(resolvedName),
      maxConnections: conns,
      speedLimitBps: limitBps,
      expectedSha256: effectiveSha256?.trim().isEmpty == true
          ? null
          : effectiveSha256?.trim(),
      audioUrl: audioUrl?.trim().isEmpty == true ? null : audioUrl?.trim(),
      sourcePageUrl: sourcePageUrl?.trim().isEmpty == true
          ? null
          : sourcePageUrl?.trim(),
      fallbackPageUrl: fallbackPageUrl?.trim().isEmpty == true
          ? null
          : UrlSanitizer.sanitizeRecoveryPageUrl(fallbackPageUrl),
      ytDlpFormat:
          ytDlpFormat?.trim().isEmpty == true ? null : ytDlpFormat?.trim(),
      userAgent: userAgent?.trim().isEmpty == true ? null : userAgent?.trim(),
      referer: stripMirrorAuth || referer?.trim().isEmpty == true ? null : referer?.trim(),
      cookies: safeCookies?.trim().isEmpty == true ? null : safeCookies?.trim(),
      taskKind: inferredKind,
      torrentOnlyFiles:
          torrentOnlyFiles != null ? List<int>.from(torrentOnlyFiles) : null,
      status: startPaused ? DownloadItemStatus.paused : DownloadItemStatus.queued,
    );

    if (!isTorrent && UrlSanitizer.isLikelySignedOrSensitive(trimmed)) {
      item.protectedUrlRef =
          await SecretVaultService.shared.putSecret(item.taskUuid, trimmed);
    }

    _pendingWrites.add(item);
    final persisted = await flushStateNow(pending:item,key:captureKey);
    _pendingWrites.remove(item);
    if (!persisted) {
      if (item.protectedUrlRef != null) {
        unawaited(SecretVaultService.shared.deleteSecret(item.protectedUrlRef));
      }
      onOutcome?.call(CaptureOutcome.failed);
      return -1;
    }
    onOutcome?.call(CaptureOutcome.committed);
    notifyListeners();

    if (!startPaused && !queueOnlyMode && activeCount < maxParallelDownloads) {
      item.status = DownloadItemStatus.running;
      _dispatchTask(item, explicitFilename: explicitName != null);
    }
    return item.uiId;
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
    String? fallbackPageUrl,
    String? ytDlpFormat,
    String? userAgent,
    String? referer,
    String? cookies,
    List<int>? torrentOnlyFiles,
    bool? usePixeldrainFastMirror,
    bool startPaused = false,
  }) {
    final trimmedUrl = _normalizeDownloadUrl(
      url.trim(),
      useFastMirrorOverride: usePixeldrainFastMirror,
    );
    if (trimmedUrl.isEmpty) return 0;
    final stripMirrorAuth = PixeldrainService.isThirdPartyMirrorUrl(trimmedUrl);
    final safeCookies = stripMirrorAuth ? null : cookies;

    final explicitName =
        (filename != null && filename.trim().isNotEmpty) ? filename.trim() : null;
    final baseName = explicitName ?? _guessFilename(trimmedUrl);
    final isTorrentUrl = trimmedUrl.toLowerCase().startsWith('magnet:') ||
        trimmedUrl.toLowerCase().endsWith('.torrent');
    final dir = (saveDir != null &&
            saveDir.trim().isNotEmpty &&
            saveDir.trim() != defaultSaveDir.trim())
        ? saveDir.trim()
        : (autoRouteCategories
            ? categoryRouter.resolveSaveDirectory(
                defaultRootDir: defaultSaveDir,
                filename: baseName,
                sourceUrl: sourcePageUrl ?? trimmedUrl,
                isTorrent: isTorrentUrl,
              )
            : defaultSaveDir);
    try {
      Directory(dir).createSync(recursive: true);
    } catch (_) {}

    final activeReserved = <String>{
      for (final it in _items.followedBy(_pendingWrites))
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

    final resolvedName = (duplicateRule == 'overwrite' && !Platform.isAndroid &&
            !activeReserved.any((n) => n.toLowerCase() == baseName.toLowerCase()))
        ? baseName
        : resolveUniqueFilename(dir, baseName, reservedNames: activeReserved);
    final isGoogleVideo = trimmedUrl.contains('googlevideo.com');
    final conns = isGoogleVideo ? 1 : (maxConnections ?? defaultMaxConnections);
    // Individual job limit only (0 = governed by shared aggregate global cap).
    final limitBps = ((speedLimitKbps ?? 0) * 1024).clamp(0, 1 << 30);

    final isTorrent = trimmedUrl.startsWith('magnet:') ||
        trimmedUrl.toLowerCase().endsWith('.torrent');
    final lowerUrl = trimmedUrl.toLowerCase();
    final isHlsOrDash = lowerUrl.contains('.m3u8') ||
        lowerUrl.contains('.mpd') ||
        lowerUrl.contains('hls_playlist') ||
        lowerUrl.contains('manifest/hls');
    final isYouTubePage = sourcePageUrl != null &&
        (sourcePageUrl.contains('youtube.com') ||
            sourcePageUrl.contains('youtu.be'));
    final inferredKind = isTorrent
        ? TaskKind.torrent
        : (isYouTubePage || isHlsOrDash)
            ? TaskKind.media
            : (Platform.isAndroid && !_isDirDirectlyWritable(dir))
                ? TaskKind.saf
                : TaskKind.http;

    final item = DownloadItem(
      uiId: _nextUiId++,
      url: trimmedUrl,
      filename: resolvedName,
      lockedFilename: resolvedName,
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
      fallbackPageUrl: fallbackPageUrl?.trim().isEmpty == true
          ? null
          : UrlSanitizer.sanitizeRecoveryPageUrl(fallbackPageUrl),
      ytDlpFormat:
          ytDlpFormat?.trim().isEmpty == true ? null : ytDlpFormat?.trim(),
      userAgent: userAgent?.trim().isEmpty == true ? null : userAgent?.trim(),
      referer: stripMirrorAuth || referer?.trim().isEmpty == true ? null : referer?.trim(),
      cookies: safeCookies?.trim().isEmpty == true ? null : safeCookies?.trim(),
      taskKind: inferredKind,
      torrentOnlyFiles: torrentOnlyFiles != null ? List<int>.from(torrentOnlyFiles) : null,
      status: startPaused
          ? DownloadItemStatus.paused
          : (queueOnlyMode || activeCount >= maxParallelDownloads)
              ? DownloadItemStatus.queued
              : DownloadItemStatus.running,
    );

    if (!isTorrent && UrlSanitizer.isLikelySignedOrSensitive(trimmedUrl)) {
      item.protectedUrlRef = 'sec:${item.taskUuid}';
      unawaited(SecretVaultService.shared.putSecret(item.taskUuid, trimmedUrl));
    }

    _prepend(item);
    if (item.status == DownloadItemStatus.queued ||
        item.status == DownloadItemStatus.paused) {
      notifyListeners();
      _saveState();
      return item.uiId;
    }

    _dispatchTask(item, explicitFilename: explicitName != null);
    return item.uiId;
  }

  static final Map<String, bool> _dirWritableCache = <String, bool>{};

  static bool _isDirDirectlyWritable(String dirPath) {
    final key = dirPath.toLowerCase();
    final cached = _dirWritableCache[key];
    if (cached != null) return cached;
    try {
      final testDir = Directory(dirPath);
      if (!testDir.existsSync()) {
        testDir.createSync(recursive: true);
      }
      // Never truncate an existing user file named .pak_probe.
      final probe = testDir.createTempSync('.pak-probe-');
      try {
        final file = File('${probe.path}/probe');
        file.writeAsBytesSync(const [0]);
      } finally {
        probe.deleteSync(recursive:true);
      }
      _dirWritableCache[key] = true;
      return true;
    } catch (_) {
      _dirWritableCache.remove(key);
      return false;
    }
  }

  /// Registers an Offline Study Bundle as a first-class managed download task
  /// (`TaskKind.bundle`) with live progress, Pause, Resume, Cancel, and restart recovery.
  Future<int> addOfflineBundle({
    required String pageUrl,
    required String pageTitle,
    required String htmlContent,
    required List<String> assetUrls,
    String? saveDir,
    String? cookies,
    bool startPaused = false,
  }) async {
    final rootDir =
        defaultSaveDir.isNotEmpty ? defaultSaveDir : Directory.current.path;
    final dir = (saveDir?.trim().isNotEmpty == true)
        ? saveDir!.trim()
        : (autoRouteCategories
            ? categoryRouter.resolveSaveDirectory(
                defaultRootDir: rootDir,
                filename: '$pageTitle.html',
                sourceUrl: pageUrl,
              )
            : rootDir);
    try {
      await Directory(dir).create(recursive: true);
    } catch (_) {}

    final bundleDirPath = await OfflineBundleRunner.prepareBundle(
      pageUrl: pageUrl,
      pageTitle: pageTitle,
      htmlContent: htmlContent,
      assetUrls: assetUrls,
      saveRootDir: dir,
    );
    final folderName = bundleDirPath.split(Platform.pathSeparator).last;
    final cleanLabel = pageTitle.trim().isNotEmpty
        ? '${pageTitle.trim()} (Offline Bundle)'
        : '$folderName (Offline Bundle)';

    final item = DownloadItem(
      uiId: _nextUiId++,
      url: pageUrl,
      filename: cleanLabel,
      saveDir: dir,
      category: DownloadCategory.documents,
      taskKind: TaskKind.bundle,
      bundleDir: bundleDirPath,
      bundleAssetsTotal: assetUrls
          .toSet()
          .length
          .clamp(0, OfflineBundleRunner.defaultMaxAssets),
      cookies: cookies,
      status: startPaused ? DownloadItemStatus.paused : DownloadItemStatus.queued,
    );

    _pendingWrites.add(item);
    final persisted = await flushStateNow(pending: item);
    _pendingWrites.remove(item);
    if (!persisted) {
      await OfflineBundleRunner.deleteOwnedBundle(bundleDirPath);
      return -1;
    }
    notifyListeners();

    if (!startPaused && !queueOnlyMode && activeCount < maxParallelDownloads) {
      item.status = DownloadItemStatus.running;
      _dispatchTask(item);
    }
    return item.uiId;
  }

  Future<void> _startOfflineBundle(DownloadItem item) async {
    final bDir = item.bundleDir;
    if (bDir == null || bDir.isEmpty) {
      item.status = DownloadItemStatus.failed;
      item.error = 'Offline bundle directory missing.';
      notifyListeners();
      _saveState();
      return;
    }

    // Monotonic generation ID + serialized shutdown wait eliminates Pause ->
    // immediate Resume race conditions and concurrent writers on the same bundle.
    final gen = (_bundleRunGen[item.uiId] ?? 0) + 1;
    _bundleRunGen[item.uiId] = gen;
    final previousRun = _bundleRunFutures[item.uiId];

    late final Future<void> runFuture;
    runFuture = () async {
      if (previousRun != null) {
        try {
          await previousRun;
        } catch (_) {}
      }
      if (_bundleRunGen[item.uiId] != gen ||
          !_items.any((e) => e.uiId == item.uiId)) {
        return;
      }

      final token = BundleCancelToken();
      _bundleTokens[item.uiId] = token;
      notifyListeners();
      _saveState();

      try {
        final res = await OfflineBundleRunner.runBundle(
          bundleDirPath: bDir,
          token: token,
          cookies: item.cookies,
          onProgress: (p) {
            if (_bundleRunGen[item.uiId] != gen) return;
            item.bundleAssetsDone = p.assetsDone;
            item.bundleAssetsTotal = p.assetsTotal;
            item.bundleAssetsFailed = p.assetsFailed;
            item.downloadedBytes = p.bytesDownloaded;
            item.speedBps = p.speedBps;
            item.activeConnections = p.assetsDone < p.assetsTotal
                ? OfflineBundleRunner.defaultConcurrency
                : 0;
            notifyListeners();
          },
        );
        if (_bundleRunGen[item.uiId] != gen) return;
        if (identical(_bundleTokens[item.uiId], token)) {
          _bundleTokens.remove(item.uiId);
        }
        item.speedBps = 0;
        item.activeConnections = 0;
        item.bundleAssetsDone = res.assetsDone;
        item.bundleAssetsTotal = res.assetsTotal;
        item.bundleAssetsFailed = res.assetsFailed;
        item.downloadedBytes = res.totalBytes;

        if (res.cancelled) {
          return;
        }
        if (res.paused) {
          item.status = DownloadItemStatus.paused;
          notifyListeners();
          _saveState();
          return;
        }
        if (res.completed) {
          item.status = DownloadItemStatus.completed;
          item.finalPath = res.indexPath;
          item.totalBytes = res.totalBytes;
          item.error = res.assetsFailed > 0
              ? 'Saved ${res.assetsDone}/${res.assetsTotal} resources (${res.assetsFailed} failed — tap Retry Failed).'
              : null;
          notifyListeners();
          _saveState();
          _promoteQueue();
          return;
        }
        item.status = DownloadItemStatus.failed;
        item.error = res.error ?? 'Offline bundle failed.';
        notifyListeners();
        _saveState();
      } catch (e) {
        if (_bundleRunGen[item.uiId] != gen) return;
        if (identical(_bundleTokens[item.uiId], token)) {
          _bundleTokens.remove(item.uiId);
        }
        item.status = DownloadItemStatus.failed;
        item.speedBps = 0;
        item.activeConnections = 0;
        item.error = e.toString();
        notifyListeners();
        _saveState();
      } finally {
        if (identical(_bundleRunFutures[item.uiId], runFuture)) {
          _bundleRunFutures.remove(item.uiId);
        }
      }
    }();
    _bundleRunFutures[item.uiId] = runFuture;
    await runFuture;
  }

  /// Retries ONLY failed assets in a partially completed Offline Study Bundle
  /// without re-downloading assets that already succeeded.
  Future<void> retryFailedBundleAssets(DownloadItem item) async {
    if (item.taskKind != TaskKind.bundle) return;
    final bDir = item.bundleDir;
    if (bDir == null || bDir.isEmpty) return;
    final resetCount = await OfflineBundleRunner.resetFailedAssets(bDir);
    if (resetCount <= 0 && item.status == DownloadItemStatus.completed) {
      return;
    }
    item.bundleAssetsFailed = 0;
    item.error = null;
    item.status = DownloadItemStatus.running;
    notifyListeners();
    _saveState();
    unawaited(_startOfflineBundle(item));
  }

  /// Finds the first missing byte gap `[pos, end)` for single-use candidate
  /// stream reuse (REF-03).
  static ({int start, int end})? firstMissingGap(DownloadItem item) {
    if (item.segments.isEmpty) return null;
    final sorted = List<SegmentInfo>.from(item.segments)
      ..sort((a, b) => a.start.compareTo(b.start));
    for (final s in sorted) {
      if (s.pos < s.end) {
        return (start: s.pos, end: s.end);
      }
    }
    return null;
  }

  /// Resolves the on-disk partial path for an HTTP download (task-scoped
  /// `.pak.<id>.part` or legacy `.pak.part`).
  String resolvePartialPathFor(DownloadItem item) {
    final name = item.lockedFilename ?? item.filename;
    final scoped = '${item.saveDir}${Platform.pathSeparator}$name.pak.${item.uiId}.part';
    if (File(scoped).existsSync()) return scoped;
    final legacy = '${item.saveDir}${Platform.pathSeparator}$name.pak.part';
    if (File(legacy).existsSync()) return legacy;
    return scoped;
  }

  Map<String, dynamic> _buildExpectedIdentityPayload(DownloadItem item) {
    final snap = item.originalIdentity;
    if (snap != null) {
      return {
        'canonical_url': item.url,
        'final_url': snap.canonicalObjectId.isNotEmpty
            ? snap.canonicalObjectId
            : item.url,
        'original_origin': snap.originalOrigin,
        'final_origin': snap.finalOrigin,
        'canonical_object_id': snap.canonicalObjectId,
        'normalized_path': snap.normalizedPath,
        'representation_params': snap.representationParams,
        'content_encoding': snap.contentEncoding,
        'total_size': snap.expectedTotalSize ?? item.totalBytes,
        'etag': snap.etag ?? item.etag,
        'is_weak_etag': snap.isWeakEtag,
        'last_modified': snap.lastModified ?? item.lastModified,
        'last_modified_strong': snap.lastModifiedStrong,
        'accept_ranges': snap.acceptRanges,
        'locked_filename': snap.lockedFilename.isNotEmpty
            ? snap.lockedFilename
            : (item.lockedFilename ?? item.filename),
        'trusted_digest': snap.trustedDigest ?? item.expectedSha256,
        'trusted_digest_source': snap.trustedDigestSource,
      };
    }
    final rebuilt = ResourceIdentitySnapshot.fromUrlAndHeaders(
      originalUrl: item.url,
      totalSize: item.totalBytes,
      etag: item.etag,
      isWeakEtag: item.isWeakEtag,
      lastModified: item.lastModified,
      acceptRanges: item.segments.isNotEmpty,
      lockedFilename: item.lockedFilename ?? item.filename,
      trustedDigest: item.expectedSha256,
    );
    return {
      'canonical_url': item.url,
      'final_url': item.url,
      'original_origin': rebuilt.originalOrigin,
      'final_origin': rebuilt.finalOrigin,
      'canonical_object_id': rebuilt.canonicalObjectId,
      'normalized_path': rebuilt.normalizedPath,
      'representation_params': rebuilt.representationParams,
      'content_encoding': rebuilt.contentEncoding,
      'total_size': rebuilt.expectedTotalSize,
      'etag': rebuilt.etag,
      'is_weak_etag': rebuilt.isWeakEtag,
      'last_modified': rebuilt.lastModified,
      'accept_ranges': rebuilt.acceptRanges,
      'locked_filename': rebuilt.lockedFilename,
      'trusted_digest': rebuilt.trustedDigest,
    };
  }

  bool get hasAddressRefreshEngineSupport =>
      enableAddressRefresh && _ffi.hasCandidateProbeSupport;

  /// Probes a replacement URL strictly per RFC 9110 off the UI isolate without
  /// touching the saved task or its `.part` file.
  Future<Map<String, dynamic>> probeRefreshCandidate({
    required DownloadItem item,
    required String candidateUrl,
    String? userAgent,
    String? referer,
    String? cookies,
    bool suspectedSingleUse = false,
  }) async {
    if (!enableAddressRefresh) {
      return const {
        'ok': false,
        'error': 'Refresh Download Address is disabled.',
      };
    }
    if (!_ffi.hasCandidateProbeSupport) {
      return const {
        'ok': false,
        'error': 'Native candidate verifier is unavailable in this build.',
      };
    }
    if (suspectedSingleUse && !reserveRefreshSlot(item.taskUuid)) {
      return {
        'ok': false,
        'slotBlocked': true,
        'error': queueOnlyMode
            ? 'Queue Only is active — tap Play when ready to consume this single-use link.'
            : 'Queue is full — pause a running download before consuming this single-use link.',
      };
    }
    final gap = suspectedSingleUse ? firstMissingGap(item) : null;
    final req = <String, dynamic>{
      'mode': 'probe',
      'url': candidateUrl,
      'save_dir': item.saveDir,
      'filename': item.lockedFilename ?? item.filename,
      if (userAgent != null && userAgent.isNotEmpty) 'user_agent': userAgent,
      if (referer != null && referer.isNotEmpty) 'referer': referer,
      if (cookies != null && cookies.isNotEmpty) 'cookies': cookies,
      'expected_identity': _buildExpectedIdentityPayload(item),
      'saved_bytes': item.downloadedBytes,
      if (gap != null) 'single_use_start': gap.start,
      if (gap != null) 'single_use_end': gap.end,
    };
    try {
      final res = await Isolate.run(() {
        final ffi = PakEngineFfi();
        return ffi.probeCandidate(req);
      });
      if (res['ok'] != true && suspectedSingleUse) {
        releaseRefreshSlot(item.taskUuid);
      }
      return res;
    } catch (e) {
      if (suspectedSingleUse) releaseRefreshSlot(item.taskUuid);
      rethrow;
    }
  }

  /// Drops a held single-use stream cleanly if the user cancels or session expires.
  void dropHeldCandidateStream(int? heldStreamId) {
    if (heldStreamId == null || heldStreamId <= 0) return;
    _ffi.probeCandidate({
      'mode': 'drop_held',
      'held_stream_id': heldStreamId,
    });
  }

  /// Optional consented "Verify Existing Download" (P2-B §9.3): compares every
  /// committed byte interval in the local `.part` file against a pinned
  /// candidate URL off the UI isolate without modifying saved bytes.
  Future<Map<String, dynamic>> verifyExistingAgainstCandidate({
    required DownloadItem item,
    required String candidateUrl,
    required String pinnedValidator,
    String? userAgent,
    String? referer,
    String? cookies,
  }) async {
    final partPath = resolvePartialPathFor(item);
    final req = <String, dynamic>{
      'mode': 'verify_existing',
      'url': candidateUrl,
      'save_dir': item.saveDir,
      'filename': item.lockedFilename ?? item.filename,
      if (userAgent != null && userAgent.isNotEmpty) 'user_agent': userAgent,
      if (referer != null && referer.isNotEmpty) 'referer': referer,
      if (cookies != null && cookies.isNotEmpty) 'cookies': cookies,
      'part_path': partPath,
      'pinned_validator': pinnedValidator,
      'saved_segments': item.segments.map((s) => s.toJson()).toList(),
    };
    return Isolate.run(() {
      final ffi = PakEngineFfi();
      return ffi.probeCandidate(req);
    });
  }

  /// Atomically commits a verified replacement address under `(taskUuid, generation,
  /// checkpointRevision)` guard, protects any signed URL via OS vault, and
  /// resumes ONLY missing gaps through the normal scheduler (P2-B §9.5).
  Future<bool> commitVerifiedRefreshAddress({
    required String sessionToken,
    required DownloadItem item,
    required String newUrl,
    String? userAgent,
    String? referer,
    String? cookies,
    String? newValidator,
    int? heldStreamId,
  }) async {
    final coord = AddressRefreshCoordinator.shared;
    if (!coord.isSessionValid(sessionToken, currentItem: item)) {
      dropHeldCandidateStream(heldStreamId);
      return false;
    }

    // Do not consume/drop a live single-use held stream when no execution slot
    // is available; keep existing metadata intact until a slot is free.
    if (heldStreamId != null &&
        heldStreamId > 0 &&
        !reserveRefreshSlot(item.taskUuid)) {
      dropHeldCandidateStream(heldStreamId);
      releaseRefreshSlot(item.taskUuid);
      item.error =
          'Queue is full. Pause a running download before refreshing this address.';
      notifyListeners();
      return false;
    }

    final prevUrl = item.url;
    final prevUa = item.userAgent;
    final prevReferer = item.referer;
    final prevCookies = item.cookies;
    final prevEtag = item.etag;
    final prevIsWeakEtag = item.isWeakEtag;
    final prevRecoveryState = item.recoveryState;
    final prevError = item.error;
    final prevInterruption = item.interruptionReason;
    final prevCheckpointRev = item.checkpointRevision;
    final prevProtectedRef = item.protectedUrlRef;

    // Preserve immutable originalIdentity BEFORE updating item.url!
    item.lockedFilename ??= item.filename;
    item.originalIdentity ??= ResourceIdentitySnapshot.fromUrlAndHeaders(
      originalUrl: item.url,
      totalSize: item.totalBytes,
      etag: item.etag,
      isWeakEtag: item.isWeakEtag,
      lastModified: item.lastModified,
      acceptRanges: item.segments.isNotEmpty,
      lockedFilename: item.lockedFilename ?? item.filename,
      trustedDigest: item.expectedSha256,
    );

    item.url = newUrl;
    if (userAgent != null && userAgent.isNotEmpty) item.userAgent = userAgent;
    item.referer = referer;
    item.cookies = cookies;
    if (newValidator != null && newValidator.isNotEmpty) {
      item.etag = newValidator;
      item.isWeakEtag = newValidator.startsWith('W/');
    }
    item.recoveryState = null;
    item.error = null;
    item.interruptionReason = null;
    item.checkpointRevision += 1;

    if (UrlSanitizer.isLikelySignedOrSensitive(newUrl)) {
      item.protectedUrlRef =
          await SecretVaultService.shared.putSecret(item.taskUuid, newUrl);
    } else if (item.protectedUrlRef != null) {
      await SecretVaultService.shared.deleteSecret(item.protectedUrlRef);
      item.protectedUrlRef = null;
    }

    final persisted = await flushStateNow();
    if (!persisted) {
      // Restore previous metadata on persistence failure.
      item.url = prevUrl;
      item.userAgent = prevUa;
      item.referer = prevReferer;
      item.cookies = prevCookies;
      item.etag = prevEtag;
      item.isWeakEtag = prevIsWeakEtag;
      item.recoveryState = prevRecoveryState;
      item.error = prevError;
      item.interruptionReason = prevInterruption;
      item.checkpointRevision = prevCheckpointRev;
      item.protectedUrlRef = prevProtectedRef;
      dropHeldCandidateStream(heldStreamId);
      notifyListeners();
      return false;
    }

    coord.markResumed(sessionToken);
    final canRunNow = !queueOnlyMode &&
        (activeCount + (_reservedSlots.containsKey(item.taskUuid) ? 0 : reservedSlotsCount) <
            maxParallelDownloads);
    releaseRefreshSlot(item.taskUuid);
    if (canRunNow) {
      item.status = DownloadItemStatus.running;
      _dispatchTask(
        item,
        explicitFilename: true,
        heldStreamId: heldStreamId,
      );
    } else {
      dropHeldCandidateStream(heldStreamId);
      item.status = DownloadItemStatus.queued;
      notifyListeners();
      _saveState();
    }
    return true;
  }

  /// Unified task lifecycle dispatcher used by both `addDownload` and `resumeOrRetry`.
  void _dispatchTask(
    DownloadItem item, {
    bool explicitFilename = true,
    int? heldStreamId,
  }) {
    if (item.taskKind == TaskKind.bundle) {
      unawaited(_startOfflineBundle(item));
      return;
    }
    final isDesktop = Platform.isWindows;
    final lowerUrl = item.url.toLowerCase();
    final isTorrent = item.taskKind == TaskKind.torrent ||
        lowerUrl.startsWith('magnet:') ||
        lowerUrl.endsWith('.torrent');
    final isHlsOrDash = lowerUrl.contains('.m3u8') ||
        lowerUrl.contains('.mpd') ||
        lowerUrl.contains('hls_playlist') ||
        lowerUrl.contains('manifest/hls');
    final ytPage = item.sourcePageUrl ??
        (item.referer != null &&
                (item.referer!.contains('youtube.com') ||
                    item.referer!.contains('youtu.be'))
            ? item.referer
            : null);

    // 1. Torrent lifecycle (consistent across add, queue, pause, resume)
    if (isTorrent) {
      item.taskKind = TaskKind.torrent;
      if (Platform.isAndroid && !_isDirDirectlyWritable(item.saveDir)) {
        notifyListeners();
        _saveState();
        _startAndroidTorrent(item, onlyFiles: item.torrentOnlyFiles);
        return;
      }
      final engineId = _ffi.startTorrent(
        source: item.url,
        saveDir: item.saveDir,
        onlyFiles: item.torrentOnlyFiles,
        seedRatioLimit: item.seedRatioLimit,
        allowPublicTrackers: torrentPublicTrackersOptIn,
      );
      if (engineId == 0) {
        item.status = DownloadItemStatus.failed;
        item.error = _ffi.isAvailable
            ? 'Could not start torrent download.'
            : 'BitTorrent requires native engine (pak_ffi).';
      } else {
        item.engineId = engineId;
      }
      notifyListeners();
      _saveState();
      return;
    }

    // 2. Media lifecycle (YouTube -> yt-dlp on desktop; direct HLS/DASH -> dedicated HLS pipeline)
    final isYouTubePage = ytPage != null &&
        (ytPage.contains('youtube.com') || ytPage.contains('youtu.be'));
    final useManagedYtDlp = isDesktop &&
        isYouTubePage &&
        (item.ytDlpFormat != null || item.taskKind == TaskKind.media);
    if (useManagedYtDlp) {
      item.taskKind = TaskKind.media;
      notifyListeners();
      _saveState();
      _startYtDlpDownload(
        item,
        isHlsOrDash ? item.url : ytPage,
        isHlsOrDash
            ? (item.ytDlpFormat ?? 'bestvideo+bestaudio/best')
            : (item.ytDlpFormat ?? 'bv*+ba/b'),
      );
      return;
    }

    if (!isDesktop &&
        item.sourcePageUrl != null &&
        item.sourcePageUrl!.isNotEmpty &&
        (item.url.contains('googlevideo.com') ||
            (item.taskKind == TaskKind.media && item.downloadedBytes == 0 && !isHlsOrDash))) {
      item.taskKind = TaskKind.media;
      notifyListeners();
      _saveState();
      _refreshExpiredMediaAndRetry(item);
      return;
    }

    if (!_ffi.isAvailable || isHlsOrDash) {
      notifyListeners();
      _saveState();
      _startDartDownload(item);
      return;
    }

    // 3. Prepare checkpoint & identity before Android SAF or Desktop native engine
    item.generation += 1;
    item.lockedFilename ??= item.filename;
    final savedSegs = item.segments.isNotEmpty
        ? item.segments.map((s) => s.toJson()).toList()
        : null;
    final expectedId = (savedSegs != null &&
            (item.etag != null || item.lastModified != null || item.totalBytes != null))
        ? <String, dynamic>{
            'canonical_url': item.url,
            'final_url': item.url,
            'total_size': item.totalBytes,
            'etag': item.etag,
            'is_weak_etag': item.isWeakEtag,
            'last_modified': item.lastModified,
            'accept_ranges': true,
          }
        : null;

    // 3a. Android SAF scoped storage lifecycle (forwards heldStreamId & identity)
    if (Platform.isAndroid &&
        (item.taskKind == TaskKind.saf || !_isDirDirectlyWritable(item.saveDir))) {
      item.taskKind = TaskKind.saf;
      notifyListeners();
      _saveState();
      _startAndroidScopedDownload(
        item,
        resolvedName:
            (explicitFilename && item.filename.isNotEmpty) ? item.filename : 'download.bin',
        savedSegments: savedSegs,
        expectedIdentity: expectedId,
        heldStreamId: heldStreamId,
      );
      return;
    }

    // 4. Native Rust HTTP/HTTPS engine with persisted checkpoint & ETag identity
    final engineId = _ffi.startDownload(
      taskId: item.uiId,
      taskUuid: item.taskUuid,
      generation: item.generation,
      checkpointRevision: item.checkpointRevision,
      lockedFilename: item.lockedFilename,
      url: item.url,
      saveDir: item.saveDir,
      filename: explicitFilename ? (item.lockedFilename ?? item.filename) : null,
      maxConnections: item.maxConnections,
      speedLimitBps: item.speedLimitBps,
      userAgent: item.userAgent,
      referer: item.referer,
      cookies: item.cookies,
      expectedSha256: item.expectedSha256,
      savedSegments: savedSegs,
      expectedIdentity: expectedId,
      heldStreamId: heldStreamId,
    );

    if (engineId == 0) {
      item.status = DownloadItemStatus.failed;
      item.error = 'Invalid download URL or parameters.';
    } else {
      item.engineId = engineId;
    }
    notifyListeners();
    _saveState();
  }

  Future<void> _startAndroidTorrent(
    DownloadItem item, {
    List<int>? onlyFiles,
  }) async {
    try {
      final base =
          await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
      final torrentDir =
          Directory('${base.path}${Platform.pathSeparator}Torrents');
      await torrentDir.create(recursive: true);
      item.saveDir = torrentDir.path;
      final engineId = _ffi.startTorrent(
        source: item.url,
        saveDir: torrentDir.path,
        onlyFiles: onlyFiles,
        allowPublicTrackers: torrentPublicTrackersOptIn,
      );
      if (engineId == 0) {
        item.status = DownloadItemStatus.failed;
        item.error = _ffi.isAvailable
            ? 'Invalid torrent or magnet link.'
            : 'BitTorrent requires native engine (pak_ffi).';
      } else {
        item.engineId = engineId;
      }
    } catch (e) {
      item.status = DownloadItemStatus.failed;
      item.error = 'Torrent storage error: $e';
    }
    notifyListeners();
    _saveState();
  }

  Future<void> _startAndroidScopedDownload(
    DownloadItem item, {
    required String resolvedName,
    List<Map<String, dynamic>>? savedSegments,
    Map<String, dynamic>? expectedIdentity,
    int? heldStreamId,
  }) async {
    int? androidFd;
    String? outputUri;
    final existingContentUri = (item.finalPath != null &&
            item.finalPath!.startsWith('content://'))
        ? item.finalPath
        : null;
    try {
      const ch = MethodChannel('com.pakdm/share');
      final androidSubDir = autoRouteCategories
          ? CategoryRouter.subfolderName(
              item.category,
              isTorrent: item.url.toLowerCase().startsWith('magnet:') ||
                  item.url.toLowerCase().endsWith('.torrent'),
              prefix: AppProfile.defaultDownloadFolderName,
            )
          : AppProfile.defaultDownloadFolderName;
      final res = await ch.invokeMethod('openTargetFd', {
        'filename': resolvedName,
        'mimeType': 'application/octet-stream',
        'subDir': androidSubDir,
        'existingUri': ?existingContentUri,
      });
      if (res is Map && res['fd'] is int) {
        androidFd = res['fd'] as int;
        outputUri = res['uri'] as String?;
      }
    } catch (_) {}

    if (androidFd == null) {
      dropHeldCandidateStream(heldStreamId);
      item.status = DownloadItemStatus.failed;
      item.error = 'Storage permission denied for Downloads/PakDM.';
      notifyListeners();
      _saveState();
      return;
    }

    // Recheck active state after async openTargetFd (A3): if paused/removed in
    // the meantime, do NOT start a native download over a cancelled task.
    if (item.status != DownloadItemStatus.running ||
        item.isPausing ||
        _removedTaskUuids.contains(item.taskUuid)) {
      dropHeldCandidateStream(heldStreamId);
      if (outputUri != null && existingContentUri == null) {
        await _finishOutput(outputUri, false);
      }
      return;
    }

    item.lockedFilename ??= resolvedName;
    final engineId = _ffi.startDownload(
      taskId: item.uiId,
      taskUuid: item.taskUuid,
      generation: item.generation,
      checkpointRevision: item.checkpointRevision,
      lockedFilename: item.lockedFilename,
      url: item.url,
      saveDir: item.saveDir,
      filename: item.lockedFilename ?? resolvedName,
      maxConnections: item.maxConnections,
      speedLimitBps: item.speedLimitBps,
      userAgent: item.userAgent,
      referer: item.referer,
      cookies: item.cookies,
      expectedSha256: item.expectedSha256,
      savedSegments: savedSegments,
      expectedIdentity: expectedIdentity,
      heldStreamId: heldStreamId,
      outputFd: androidFd,
    );
    if (outputUri != null) {
      if (engineId == 0) {
        if (existingContentUri == null) {
          await _finishOutput(outputUri, false);
        }
      } else {
        item.finalPath = outputUri;
        _pendingUris[engineId] = outputUri;
      }
    }
    if (engineId == 0) {
      item.status = DownloadItemStatus.failed;
      item.error = 'Invalid download URL or parameters.';
    } else {
      item.engineId = engineId;
    }
    notifyListeners();
    _saveState();
  }

  /// Immediately queues all playlist entries in the UI and resolves/downloads
  /// their streams concurrently in small batches.
  Future<void> queuePlaylist({
    required List<PlaylistEntry> entries,
    required int maxHeight,
    required bool audioOnly,
    required bool preferMp3,
    String? formatSelector,
    String? playlistTitle,
    String? playlistId,
    bool useSubfolder = true,
    bool numberPrefix = true,
    int concurrency = 2,
  }) async {
    final isDesktop = Platform.isWindows;
    final effectiveSelector = formatSelector ??
        (audioOnly
            ? 'ba/b'
            : 'bv*[height<=$maxHeight]+ba/b[height<=$maxHeight]');

    var targetDir = defaultSaveDir;
    if (useSubfolder &&
        playlistTitle != null &&
        playlistTitle.trim().isNotEmpty) {
      final safeFolder = MediaService.sanitizeTitle(playlistTitle.trim());
      if (safeFolder.isNotEmpty) {
        targetDir = '$defaultSaveDir${Platform.pathSeparator}$safeFolder';
      }
    }
    try {
      await Directory(targetDir).create(recursive: true);
    } catch (_) {}

    final quality = audioOnly
        ? (preferMp3 ? MediaQuality.audioMp3 : MediaQuality.audioM4a)
        : (maxHeight >= 1080
            ? MediaQuality.p1080
            : maxHeight >= 720
                ? MediaQuality.p720
                : maxHeight >= 480
                    ? MediaQuality.p480
                    : MediaQuality.p360);

    final queuedItems = <(DownloadItem item, PlaylistEntry entry)>[];
    for (final entry in entries.reversed) {
      final safeTitle = MediaService.sanitizeTitle(entry.title);
      final prefix = (numberPrefix && entry.index > 0)
          ? '${entry.index.toString().padLeft(2, '0')} - '
          : '';
      final ext = audioOnly ? (preferMp3 ? 'mp3' : 'm4a') : 'mp4';
      final resolvedName = resolveUniqueFilename(
        targetDir,
        '$prefix$safeTitle.$ext',
      );
      final estBytes = entry.estimateBytes(quality);
      final item = DownloadItem(
        uiId: _nextUiId++,
        url: entry.url,
        filename: resolvedName,
        saveDir: targetDir,
        category: audioOnly ? DownloadCategory.music : DownloadCategory.video,
        totalBytes: (estBytes != null && estBytes > 0) ? estBytes : null,
        maxConnections: defaultMaxConnections,
        speedLimitBps: (globalSpeedLimitKbps * 1024).clamp(0, 1 << 30),
        sourcePageUrl: entry.url,
        ytDlpFormat: effectiveSelector,
        playlistId: playlistId,
        playlistTitle: playlistTitle,
        videoId: entry.videoId.isNotEmpty ? entry.videoId : null,
        status: DownloadItemStatus.queued,
      );
      _prepend(item);
      queuedItems.add((item, entry));
    }
    notifyListeners();
    _saveState();

    // Reverse back so playlist downloads in original order (#1, #2, ...).
    final ordered = queuedItems.reversed.toList();
    final step = concurrency.clamp(1, 3);
    for (var i = 0; i < ordered.length; i += step) {
      final batch = ordered.skip(i).take(step);
      await Future.wait(batch.map((pair) async {
        final (item, entry) = pair;
        if (item.status == DownloadItemStatus.paused) return;
        try {
          item.status = DownloadItemStatus.running;
          notifyListeners();

          if (isDesktop) {
            await _startYtDlpDownload(item, entry.url, effectiveSelector);
            return;
          }

          // Android / mobile path: use MediaService.inspectUrl (the same
          // pipeline that works for single YouTube videos) with fallback to
          // resolveBestYouTubeStream.
          MediaFormatOption? chosen;
          try {
            final res = await MediaService.inspectUrl(entry.url);
            if (res.formats.isNotEmpty) {
              chosen = MediaService.selectForPlan(
                  res.formats, 'best[height<=$maxHeight]', audio: audioOnly);
            }
          } catch (_) {}

          if (chosen != null) {
            final ext = (audioOnly && preferMp3) ? 'mp3' : chosen.extension;
            final base = item.filename.replaceFirst(RegExp(r'\.[^.]+$'), '');
            item.filename = '$base.$ext';
            item.url = chosen.directUrl;
            item.audioUrl = chosen.audioUrl;
            item.userAgent = chosen.userAgent;
            item.referer = chosen.referer;
            item.cookies = chosen.cookies;
            if (chosen.sizeBytes != null && chosen.sizeBytes! > 0) {
              item.totalBytes = chosen.sizeBytes;
            }
          } else {
            final stream = await MediaService.resolveBestYouTubeStream(
              entry.url,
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
            item.url = stream.directUrl;
            item.totalBytes = stream.sizeBytes;
          }

          final lowerStreamUrl = item.url.toLowerCase();
          final isHlsOrDash = lowerStreamUrl.contains('.m3u8') ||
              lowerStreamUrl.contains('.mpd') ||
              lowerStreamUrl.contains('hls_playlist') ||
              lowerStreamUrl.contains('manifest/hls');

          if (!_ffi.isAvailable || isHlsOrDash) {
            await _startDartDownload(item);
          } else if (Platform.isAndroid) {
            bool directWritable = false;
            try {
              final probe = await Directory(item.saveDir).createTemp('.pak-probe-');
              try {
                await File('${probe.path}/probe').writeAsBytes(const [0]);
              } finally {
                await probe.delete(recursive:true);
              }
              directWritable = true;
            } catch (_) {}
            if (!directWritable) {
              await _startAndroidScopedDownload(
                item,
                resolvedName: item.filename,
              );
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

  /// Strips a leading ID3v2 tag (if present) from an HLS AAC audio segment
  /// so concatenated segments form a pure, contiguous ADTS `.aac` stream.
  static Uint8List stripId3v2Prefix(Uint8List bytes) {
    if (bytes.length >= 10 &&
        bytes[0] == 0x49 && // 'I'
        bytes[1] == 0x44 && // 'D'
        bytes[2] == 0x33) { // '3'
      final tagSize = ((bytes[6] & 0x7F) << 21) |
          ((bytes[7] & 0x7F) << 14) |
          ((bytes[8] & 0x7F) << 7) |
          (bytes[9] & 0x7F);
      final hasFooter = (bytes[5] & 0x10) != 0;
      final totalHeader = 10 + tagSize + (hasFooter ? 10 : 0);
      if (totalHeader > 0 && totalHeader < bytes.length) {
        return Uint8List.sublistView(bytes, totalHeader);
      }
    }
    return bytes;
  }

  /// Downloads a URL to [outFile] using HTTP `Range` requests so YouTube
  /// `googlevideo.com` CDN endpoints never return HTTP 403 on plain GETs.
  Future<int> _downloadRangeToFile(
    String url,
    File outFile,
    Map<String, String> baseHeaders,
  ) async {
    final client = http.Client();
    IOSink? sink;
    try {
      int? total;
      try {
        final probeRes = await SafeRedirectHttpClient.sendGet(
          client,
          Uri.parse(url),
          headers: {...baseHeaders, 'Range': 'bytes=0-0'},
          timeout: const Duration(seconds: 10),
        );
        await probeRes.stream.drain<void>();
        if (probeRes.statusCode == 206) {
          final cr = probeRes.headers['content-range'] ?? '';
          final slash = cr.lastIndexOf('/');
          if (slash >= 0) {
            total = int.tryParse(cr.substring(slash + 1).trim());
          }
        }
      } catch (_) {}

      sink = outFile.openWrite();
      var written = 0;

      if (total != null && total > 0) {
        const chunkSize = 512 * 1024;
        var offset = 0;
        while (offset < total) {
          final end = (offset + chunkSize - 1).clamp(offset, total - 1);
          final res = await SafeRedirectHttpClient.sendGet(
            client,
            Uri.parse(url),
            headers: {...baseHeaders, 'Range': 'bytes=$offset-$end'},
            timeout: const Duration(seconds: 20),
          );
          if (res.statusCode != 206 && res.statusCode != 200) {
            throw HttpException('Audio HTTP ${res.statusCode}');
          }
          await for (final chunk in res.stream) {
            sink.add(chunk);
            written += chunk.length;
          }
          offset = end + 1;
        }
      } else {
        var res = await SafeRedirectHttpClient.sendGet(
          client,
          Uri.parse(url),
          headers: {...baseHeaders, 'Range': 'bytes=0-'},
          timeout: const Duration(seconds: 20),
        );
        if (res.statusCode == 416 ||
            (res.statusCode >= 400 && !url.contains('googlevideo.com'))) {
          await res.stream.drain<void>();
          res = await SafeRedirectHttpClient.sendGet(
            client,
            Uri.parse(url),
            headers: baseHeaders,
            timeout: const Duration(seconds: 20),
          );
        }
        if (res.statusCode < 200 || res.statusCode >= 300) {
          throw HttpException('Audio HTTP ${res.statusCode}');
        }
        await for (final chunk in res.stream) {
          sink.add(chunk);
          written += chunk.length;
        }
      }

      await sink.flush();
      await sink.close();
      sink = null;
      return written;
    } finally {
      await sink?.close();
      client.close();
    }
  }

  /// Downloads an HLS `.m3u8` VOD segment playlist in 4-way parallel batches.
  Future<int> _downloadHlsStreamToFile(
    DownloadItem item,
    String playlistUrl,
    File outFile,
    Map<String, String> baseHeaders, {
    bool stripId3 = false,
    bool reportProgress = true,
  }) async {
    final generation = item.generation;
    final hlsClient = http.Client();
    _registerDartClient(item.taskUuid, hlsClient);
    IOSink? sink;
    try {
      var targetUri = Uri.parse(playlistUrl);
      var parsed = await HlsDownloadPipeline.fetchAndParse(
        hlsClient,
        targetUri,
        headers: baseHeaders,
      );
      if (parsed.drmState == StreamDrmState.drmProtected ||
          parsed.drmState == StreamDrmState.unsupportedEncryption) {
        throw Exception(
          '${parsed.drmState.code}: ${parsed.drmDetail ?? "Encrypted stream cannot be downloaded."}',
        );
      }
      if (parsed.isMaster && parsed.variants.isNotEmpty) {
        var chosen = parsed.variants.first;
        final label = item.mediaQualityLabel?.trim().toLowerCase();
        if (label != null && label.isNotEmpty) {
          for (final v in parsed.variants) {
            if (v.displayLabel.toLowerCase().contains(label) ||
                (v.resolution != null && label.contains(v.resolution!.toLowerCase()))) {
              chosen = v;
              break;
            }
          }
        }
        targetUri = chosen.uri;
        parsed = await HlsDownloadPipeline.fetchAndParse(
          hlsClient,
          targetUri,
          headers: baseHeaders,
        );
        if (parsed.drmState == StreamDrmState.drmProtected ||
            parsed.drmState == StreamDrmState.unsupportedEncryption) {
          throw Exception(
            '${parsed.drmState.code}: ${parsed.drmDetail ?? "Encrypted stream cannot be downloaded."}',
          );
        }
      }
      if (parsed.segments.isEmpty) {
        throw Exception('HLS playlist contained no media segments.');
      }

      final stage = await DownloadLaunchPolicy.createTaskStageDir(item.taskUuid);
      final workDir = Directory('${stage.path}${Platform.pathSeparator}hls_${reportProgress ? "video" : "audio"}');
      await workDir.create(recursive: true);
      final cpFile = File('${workDir.path}${Platform.pathSeparator}hls_cp.json');
      final manifestId = sha256.convert(utf8.encode(jsonEncode([
        targetUri.toString(), item.mediaFormatId,
        for (final segment in parsed.segments)
          [segment.uri.toString(), segment.initMapUri?.toString(), segment.duration],
      ]))).toString();
      final previous = HlsCheckpointState.load(cpFile);
      if (previous != null && (previous.playlistUrl != manifestId ||
          previous.totalSegments != parsed.segments.length)) {
        throw const _RestartNeeded();
      }
      var lastBytes = item.downloadedBytes;
      var lastTick = DateTime.now();
      if (reportProgress) {
        item.activeConnections = 1;
      }

      final res = await HlsDownloadPipeline.downloadSegments(
        client: hlsClient,
        segments: parsed.segments,
        workDir: workDir,
        checkpointFile: cpFile,
        playlistUrl: manifestId,
        headers: baseHeaders,
        isCancelled: () => generation != item.generation ||
            _dartCancelFlags[item.uiId] == true ||
            _removedTaskUuids.contains(item.taskUuid),
        onProgress: (doneSegs, totalSegs, bytes) {
          if (!reportProgress || generation != item.generation) return;
          item.downloadedBytes = bytes;
          final estTotal = ((bytes * totalSegs) / doneSegs).round();
          if (item.totalBytes == null || estTotal > item.totalBytes!) {
            item.totalBytes = estTotal;
          }
          final now = DateTime.now();
          final ms = now.difference(lastTick).inMilliseconds;
          if (ms >= 250 || doneSegs == totalSegs) {
            if (ms > 0) {
              item.speedBps = (((bytes - lastBytes) * 1000) / ms).round();
            }
            lastBytes = bytes;
            lastTick = now;
            notifyListeners();
          }
        },
      );

      if (res.expired) {
        item.recoveryState = 'needs_refresh';
        throw Exception(res.error ?? 'HLS address expired (HTTP 403/410).');
      }
      if (!res.completed) {
        if (_dartCancelFlags[item.uiId] == true) {
          return res.bytesWritten;
        }
        throw Exception(res.error ?? 'HLS download did not complete.');
      }

      sink = outFile.openWrite();
      var written = 0;
      final initFile = File('${workDir.path}${Platform.pathSeparator}init.mp4');
      if (await initFile.exists()) {
        final ib = await initFile.readAsBytes();
        sink.add(ib);
        written += ib.length;
      }
      for (var i = 0; i < parsed.segments.length; i++) {
        final segFile = File(
          '${workDir.path}${Platform.pathSeparator}seg_${i.toString().padLeft(6, '0')}.ts',
        );
        if (await segFile.exists()) {
          var sb = await segFile.readAsBytes();
          if (stripId3) sb = stripId3v2Prefix(sb);
          sink.add(sb);
          written += sb.length;
        } else {
          throw const _RestartNeeded();
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      return written;
    } finally {
      await sink?.close();
      _unregisterDartClient(item.taskUuid, hlsClient);
      hlsClient.close();
    }
  }

  final _mergeRuns = MediaTaskRuns();

  Future<bool> _muxVideoAndAudioFiles(String video, String audio, String out) async {
    if (!kDebugMode || !const bool.fromEnvironment('PAKDM_SERIAL_MERGE')) {
      return _copyTracks(video, audio, out);
    }
    var result = false;
    await _mergeRuns.serialize('mux', () async {
      result = await _copyTracks(video, audio, out);
    });
    return result;
  }

  Future<bool> _copyTracks(
    String videoPath,
    String audioPath,
    String muxedPath,
  ) async {
    if (Platform.isAndroid) {
      const ch = MethodChannel('com.pakdm/share');
      return await ch.invokeMethod<bool>('muxAudioVideo', {
            'videoPath': videoPath,
            'audioPath': audioPath,
            'outPath': muxedPath,
          }) ??
          false;
    }
    var tools = await MediaService.detectTools();
    if (!tools.hasFfmpeg && Platform.isWindows) {
      await MediaService.installFfmpeg();
      tools = await MediaService.detectTools();
    }
    final ffmpeg = tools.ffmpegPath;
    if (ffmpeg == null) return false;
    final proc = await Process.run(ffmpeg, [
      '-y',
      '-i',
      videoPath,
      '-i',
      audioPath,
      '-c',
      'copy',
      '-map',
      '0:v:0',
      '-map',
      '1:a:0',
      '-movflags',
      '+faststart',
      muxedPath,
    ]);
    return proc.exitCode == 0;
  }

  Future<String> _moveFileToDestination(
    File sourceFile,
    Directory dir,
    String preferredName,
    bool Function() owns,
  ) async {
    var finalName = preferredName;
    var finalOutPath = '${dir.path}${Platform.pathSeparator}$finalName';
    final overwrite = duplicateRule == 'overwrite' && !Platform.isAndroid;
    if (!overwrite && await File(finalOutPath).exists()) {
      finalName = resolveUniqueFilename(dir.path, finalName);
      finalOutPath = '${dir.path}${Platform.pathSeparator}$finalName';
    }
    // Cross-volume publication must never expose an incomplete final file.
    try {
      if (!owns()) throw const _CancelledPublish();
      await sourceFile.rename(finalOutPath);
    } on FileSystemException {
      final stage = await dir.createTemp('.pak-publish-');
      try {
        final copy = await sourceFile.copy('${stage.path}${Platform.pathSeparator}payload');
        if (await copy.length() != await sourceFile.length()) throw const FileSystemException('Incomplete copy');
        if (!owns()) throw const _CancelledPublish();
        if (!overwrite && await File(finalOutPath).exists()) {
          throw const FileSystemException('Destination changed during copy');
        }
        await QueueStore.replace(copy, finalOutPath);
        try { await sourceFile.delete(); } catch (_) {}
      } finally {
        try { await stage.delete(recursive: true); } catch (_) {}
      }
    }
    return finalOutPath;
  }

  Future<void> _startDartDownloadUrl(DownloadItem item, String directUrl) async {
    final startGen = item.generation;
    bool owns() => startGen == item.generation && !_removedTaskUuids.contains(item.taskUuid);
    if (!owns()) return;
    _dartCancelFlags[item.uiId] = false;
    final client = http.Client();
    _registerDartClient(item.taskUuid, client);
    IOSink? sink;
    RandomAccessFile? raf;
    final tempCleanup = <File>[];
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
      Directory tmpDir;
      if (Platform.environment.containsKey('FLUTTER_TEST')) {
        tmpDir = dir;
      } else {
        try {
          tmpDir = await getTemporaryDirectory();
        } catch (_) {
          tmpDir = Directory.systemTemp;
        }
      }

      // --- Path 1: Pure-Dart 4-connection HLS (.m3u8) downloader (Android YouTube 403-proof!) ---
      final isHlsUrl = directUrl.toLowerCase().contains('.m3u8') ||
          directUrl.toLowerCase().contains('hls_playlist') ||
          directUrl.toLowerCase().contains('manifest/hls');
      if (isHlsUrl) {
        final hasAudio = item.audioUrl != null && item.audioUrl!.isNotEmpty;
        final isAudioOnly =
            !hasAudio && item.category == DownloadCategory.music;
        final primaryTmp = File(
          '${tmpDir.path}${Platform.pathSeparator}pak_hls_${item.uiId}.${isAudioOnly ? 'aac' : 'ts'}',
        );
        tempCleanup.add(primaryTmp);

        try {
          await _downloadHlsStreamToFile(
            item,
            directUrl,
            primaryTmp,
            baseHeaders,
            stripId3: isAudioOnly,
            reportProgress: true,
          );
        } catch (hlsErr) {
          final isYt = item.sourcePageUrl != null &&
              (item.sourcePageUrl!.contains('youtube.com') ||
                  item.sourcePageUrl!.contains('youtu.be'));
          if (isYt &&
              (hlsErr.toString().contains('404') ||
                  hlsErr.toString().contains('403'))) {
            final fallback = await MediaService.resolveBestYouTubeStream(
              item.sourcePageUrl!,
            );
            if (fallback != null) {
              directUrl = fallback.directUrl;
              item.url = directUrl;
              item.audioUrl = fallback.audioUrl;
              if (directUrl.toLowerCase().contains('.m3u8') ||
                  directUrl.toLowerCase().contains('hls_playlist')) {
                final hlsParsed = await HlsDownloadPipeline.fetchAndParse(
                  client,
                  Uri.parse(directUrl),
                  headers: baseHeaders,
                );
                if (hlsParsed.drmState == StreamDrmState.drmProtected ||
                    hlsParsed.drmState == StreamDrmState.unsupportedEncryption) {
                  throw Exception(
                    '${hlsParsed.drmState.code}: ${hlsParsed.drmDetail ?? "Encrypted stream cannot be downloaded."}',
                  );
                }
                await _downloadHlsStreamToFile(
                  item,
                  directUrl,
                  primaryTmp,
                  baseHeaders,
                  stripId3: isAudioOnly,
                  reportProgress: true,
                );
              } else {
                await _downloadRangeToFile(directUrl, primaryTmp, baseHeaders);
              }
            } else {
              rethrow;
            }
          } else {
            rethrow;
          }
        }
        if (_dartCancelFlags[item.uiId] == true) {
          item.status = DownloadItemStatus.paused;
          item.speedBps = 0;
          item.activeConnections = 0;
          notifyListeners();
          _saveState();
          return;
        }

        File readyFile = primaryTmp;
        if (hasAudio) {
          final audioTmp = File(
            '${tmpDir.path}${Platform.pathSeparator}pak_hls_aud_${item.uiId}.aac',
          );
          final muxedTmp = File(
            '${tmpDir.path}${Platform.pathSeparator}pak_hls_mux_${item.uiId}.mp4',
          );
          tempCleanup.addAll([audioTmp, muxedTmp]);
          if (item.audioUrl!.toLowerCase().contains('.m3u8')) {
            await _downloadHlsStreamToFile(
              item,
              item.audioUrl!,
              audioTmp,
              baseHeaders,
              stripId3: true,
              reportProgress: false,
            );
          } else {
            await _downloadRangeToFile(item.audioUrl!, audioTmp, baseHeaders);
          }
          final muxOk = await _muxVideoAndAudioFiles(
            primaryTmp.path,
            audioTmp.path,
            muxedTmp.path,
          );
          if (!muxOk || !await muxedTmp.exists()) {
            throw Exception('Failed to merge video and audio tracks.');
          }
          readyFile = muxedTmp;
        } else if (isAudioOnly && Platform.isAndroid) {
          final m4aTmp = File(
            '${tmpDir.path}${Platform.pathSeparator}pak_hls_aud_${item.uiId}.m4a',
          );
          tempCleanup.add(m4aTmp);
          const ch = MethodChannel('com.pakdm/share');
          final remuxOk = await ch.invokeMethod<bool>('muxAudioOnly', {
                'audioPath': primaryTmp.path,
                'outPath': m4aTmp.path,
              }) ??
              false;
          if (remuxOk && await m4aTmp.exists()) {
            readyFile = m4aTmp;
          } else {
            item.filename = item.filename.replaceFirst(RegExp(r'\.[^.]+$'), '.aac');
          }
        } else if (!isAudioOnly) {
          final tools = await MediaService.detectTools();
          final mp4TmpPath =
              '${tmpDir.path}${Platform.pathSeparator}pak_hls_remux_${item.uiId}.mp4';
          final remuxRes = await HlsRemuxService.remuxToMp4OrFallback(
            kind: HlsContainerKind.mpegTs,
            segmentPaths: [primaryTmp.path],
            targetMp4Path: mp4TmpPath,
            fallbackTsPath: primaryTmp.path,
            ffmpegPath: tools.ffmpegPath,
          );
          if (remuxRes.isMp4) {
            final mp4File = File(remuxRes.outputPath);
            tempCleanup.add(mp4File);
            readyFile = mp4File;
            if (item.filename.toLowerCase().endsWith('.ts')) {
              item.filename =
                  '${item.filename.substring(0, item.filename.length - 3)}.mp4';
            } else if (!item.filename.toLowerCase().endsWith('.mp4')) {
              item.filename = '${item.filename}.mp4';
            }
          } else if (remuxRes.usedFallback) {
            item.filename = await HlsRemuxService.fallbackName(
              readyFile,
              item.filename,
            );
          }
        }

        if (_dartCancelFlags[item.uiId] == true || item.generation != startGen) {
          return;
        }
        final finalOutPath =
            await _moveFileToDestination(readyFile, dir, item.filename, owns);
        final finalLen = await File(finalOutPath).length();
        item.filename = finalOutPath.split(Platform.pathSeparator).last;
        // Only the actual resolved output belongs to this completed task.
        item.lockedFilename = item.filename;
        item.finalPath = finalOutPath;
        item.totalBytes = finalLen;
        item.downloadedBytes = finalLen;
        item.audioUrl = null;
        item.status = DownloadItemStatus.completed;
        item.speedBps = 0;
        item.activeConnections = 0;
        _notifyAndroidGallery(finalOutPath);
        notifyListeners();
        _saveState();
        return;
      }

      // --- Path 2: Direct HTTP / 4-connection parallel Range downloader ---
      final needsMux = item.audioUrl != null && item.audioUrl!.isNotEmpty;
      final stage = await DownloadLaunchPolicy.createTaskStageDir(item.taskUuid);
      final partFile = File('${stage.path}${Platform.pathSeparator}transfer.part');
      final validatorFile = File('${partFile.path}.identity');
      String? validator;
      // Probe Range support with a 1-byte request to enable 4-connection acceleration on Android.
      int? probedTotal;
      bool supportsRange = false;
      try {
        final probeRes = await SafeRedirectHttpClient.sendGet(
          client,
          Uri.parse(directUrl),
          headers: {...baseHeaders, 'Range': 'bytes=0-0'},
          timeout: const Duration(seconds: 10),
        );
        // A server ignoring Range might otherwise send the entire file twice.
        if (probeRes.statusCode == 206 && probeRes.contentLength == 1) {
          await probeRes.stream.drain<void>();
        } else {
          await probeRes.stream.listen((_) {}).cancel();
        }
        if (probeRes.statusCode == 206) {
          final etag = probeRes.headers['etag'];
          validator = etag != null && !etag.startsWith('W/') ? etag : null;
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

      if (!owns()) return;
      final committed = await partFile.exists() ? await partFile.length() : 0;
      final fingerprint = sha256.convert(utf8.encode(jsonEncode([
        directUrl, item.mediaFormatId, item.audioUrl, probedTotal, validator, conns,
      ]))).toString();
      if (committed > 0 && (!supportsRange || validator == null ||
          !await validatorFile.exists() || await validatorFile.readAsString() != fingerprint)) {
        throw const _RestartNeeded();
      }
      if (committed == 0) await validatorFile.writeAsString(fingerprint, flush: true);
      if (!owns()) return;
      if (conns > 1 && probedTotal != null) {
        final total = probedTotal;
        item.totalBytes = total;
        item.downloadedBytes = 0;
        item.activeConnections = conns;
        final outRaf = await partFile.open(mode: committed > 0 ? FileMode.append : FileMode.write);
        raf = outRaf;
        if (committed == 0) await outRaf.truncate(total);

        final partSize = (total / conns).ceil();
        final segStarts = List<int>.generate(conns, (i) => i * partSize);
        final segEnds = List<int>.generate(
          conns,
          (i) => ((i + 1) * partSize - 1).clamp(0, total - 1),
        );
        final segPos = List<int>.from(segStarts);
        if (committed != 0) {
          if (committed != total || item.segments.length != conns) throw const _RestartNeeded();
          for (var i = 0; i < conns; i++) {
            final segment = item.segments[i];
            if (segment.start != segStarts[i] || segment.end != segEnds[i] ||
                segment.pos < segment.start || segment.pos > segment.end + 1) {
              throw const _RestartNeeded();
            }
            segPos[i] = segment.pos;
            item.downloadedBytes += segment.pos - segment.start;
          }
        }
        var lastBytes = 0;
        var lastTick = DateTime.now();

        void updateSegProgress() {
          final now = DateTime.now();
          final ms = now.difference(lastTick).inMilliseconds.clamp(1, 1000000);
          if (ms >= 300 || lastBytes == 0 || item.downloadedBytes == total) {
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
            if (!owns()) return;
            await outRaf.setPosition(offset);
            await outRaf.writeFrom(data);
          });
          return writeChain;
        }

        await Future.wait(List.generate(conns, (i) async {
          final start = segPos[i];
          final end = segEnds[i];
          if (start > end) return;
          final wClient = http.Client();
          _registerDartClient(item.taskUuid, wClient);
          try {
            final res = await SafeRedirectHttpClient.sendGet(
              wClient,
              Uri.parse(directUrl),
              headers: {...baseHeaders, 'Range': 'bytes=$start-$end', if (validator != null) 'If-Range': validator},
              timeout: const Duration(seconds: 25),
            );
            if (res.statusCode != 206 ||
                res.headers['content-range'] != 'bytes $start-$end/$total') {
              throw const _RestartNeeded();
            }
            var cursor = start;
            await for (final chunk in res.stream) {
              if (_dartCancelFlags[item.uiId] == true) return;
              final pos = cursor;
              cursor += chunk.length;
              if (!owns()) return;
              if (cursor > end + 1) throw const _RestartNeeded();
              await writeAt(pos, chunk);
              segPos[i] = cursor;
              item.downloadedBytes += chunk.length;
              updateSegProgress();
            }
            if (cursor != end + 1) throw const HttpException('Incomplete range');
          } finally {
            _unregisterDartClient(item.taskUuid, wClient);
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
        // Always include Range header when supported or targeting googlevideo.com
        // (YouTube VISIONOS CDN returns HTTP 403 on plain GETs without Range!).
        final reqHeaders = Map<String, String>.from(baseHeaders);
        if (supportsRange && probedTotal != null) {
          reqHeaders['Range'] = 'bytes=$committed-${probedTotal - 1}';
          if (committed > 0 && validator != null) reqHeaders['If-Range'] = validator;
        } else if (directUrl.contains('googlevideo.com')) {
          reqHeaders['Range'] = 'bytes=0-';
        }
        final streamed = await SafeRedirectHttpClient.sendGet(
          client,
          Uri.parse(directUrl),
          headers: reqHeaders,
          timeout: const Duration(seconds: 25),
        );
        if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
          throw HttpException('HTTP ${streamed.statusCode}');
        }
        if (!owns()) return;
        if (committed > 0 && (streamed.statusCode != 206 ||
            streamed.headers['content-range'] != 'bytes $committed-${probedTotal! - 1}/$probedTotal')) {
          throw const _RestartNeeded();
        }
        item.downloadedBytes = committed;
        item.totalBytes = probedTotal ?? streamed.contentLength ?? item.totalBytes;
        item.activeConnections = 1;
        sink = partFile.openWrite(mode: FileMode.append);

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

      if (!owns()) return;
      if (probedTotal != null && item.downloadedBytes != probedTotal) {
        throw const HttpException('Incomplete transfer');
      }
      if ((item.category == DownloadCategory.video ||
              item.category == DownloadCategory.music) &&
          item.downloadedBytes < 1024) {
        if (await partFile.exists()) await partFile.delete();
        throw Exception(
          'Downloaded media was empty (${item.downloadedBytes} B). Stream may be protected or expired.',
        );
      }

      File readyFile = partFile;
      if (needsMux) {
        final audioTmp = File(
          '${tmpDir.path}${Platform.pathSeparator}pak_aud_${item.uiId}.m4a',
        );
        final muxedTmp = File(
          '${tmpDir.path}${Platform.pathSeparator}pak_mux_${item.uiId}.mp4',
        );
        tempCleanup.addAll([audioTmp, muxedTmp]);
        await _downloadRangeToFile(item.audioUrl!, audioTmp, baseHeaders);
        final muxOk = await _muxVideoAndAudioFiles(
          partFile.path,
          audioTmp.path,
          muxedTmp.path,
        );
        if (!muxOk || !await muxedTmp.exists()) {
          throw Exception(
            'Downloaded video but failed to merge audio track.',
          );
        }
        readyFile = muxedTmp;
      }

      final finalOutPath =
          await _moveFileToDestination(readyFile, dir, item.filename, owns);
      final finalLen = await File(finalOutPath).length();
      item.filename = finalOutPath.split(Platform.pathSeparator).last;
      if (_removedTaskUuids.contains(item.taskUuid) ||
          _dartCancelFlags[item.uiId] == true ||
          item.generation != startGen) {
        return;
      }
      item.finalPath = finalOutPath;
      item.totalBytes = finalLen;
      item.downloadedBytes = finalLen;
      item.audioUrl = null;
      item.status = DownloadItemStatus.completed;
      item.speedBps = 0;
      item.activeConnections = 0;
      _notifyAndroidGallery(finalOutPath);
      notifyListeners();
      _saveState();
    } catch (e) {
      if (_removedTaskUuids.contains(item.taskUuid) ||
          _dartCancelFlags[item.uiId] == true ||
          item.generation != startGen) {
        return;
      }
      item.status = DownloadItemStatus.failed;
      item.speedBps = 0;
      item.activeConnections = 0;
      item.error = e.toString();
      if (e is _RestartNeeded) {
        item.status = DownloadItemStatus.paused;
        item.recoveryState = 'media_restart_confirm';
        item.error = 'Cannot verify partial file. Resume to review a fresh start.';
      }
      notifyListeners();
      _saveState();
    } finally {
      await sink?.close();
      await raf?.close();
      _unregisterDartClient(item.taskUuid, client);
      client.close();
      for (final f in tempCleanup) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      if (owns()) _dartCancelFlags.remove(item.uiId);
    }
  }

  Future<void> _startDartDownload(DownloadItem item) {
    final gen = item.generation;
    final url = item.url;
    return _mediaRuns.serialize(item.taskUuid, () async {
      if (gen != item.generation || _removedTaskUuids.contains(item.taskUuid)) return;
      await _startDartDownloadUrl(item, url);
      if (item.status == DownloadItemStatus.completed && item.generation == gen) {
        await DownloadLaunchPolicy.deleteTaskStageDir(item.taskUuid);
      }
    });
  }

  /// Durably pauses a running HTTP/SAF task before opening Refresh Download
  /// Address, waiting for the native flush/checkpoint and verifying the task
  /// did not already complete in the meantime (P2-A).
  Future<bool> pauseForAddressRefresh(DownloadItem item) async {
    if (item.status == DownloadItemStatus.completed) return false;
    if (item.status == DownloadItemStatus.running) {
      pauseOrCancel(item);
      // Give the native engine up to 1.5s to flush sync_data() & commit SQLite checkpoint.
      for (var i = 0; i < 15; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await _drainEngineEvents();
        if (item.status == DownloadItemStatus.completed) return false;
        if (item.status != DownloadItemStatus.running &&
            item.activeConnections == 0) {
          break;
        }
      }
      await flushStateNow();
    }
    return item.status != DownloadItemStatus.completed;
  }

  /// Toggles the Refresh Download Address feature switch. Turning it off
  /// cleanly invalidates any active recovery session without affecting ordinary
  /// resume or saved partial files.
  void setEnableAddressRefresh(bool enabled) {
    if (enableAddressRefresh == enabled) return;
    enableAddressRefresh = enabled;
    if (!enabled) {
      AddressRefreshCoordinator.shared.onFeatureSwitchDisabled();
    }
    notifyListeners();
    _saveState();
  }

  void _killYtDlpProcessTree(int uiId) {
    final proc = _ytDlpProcs.remove(uiId);
    if (proc == null) return;
    if (Platform.isWindows) {
      unawaited(Process.run('taskkill', ['/F', '/T', '/PID', '${proc.pid}'])
          .catchError((_) => ProcessResult(0, 0, '', '')));
    }
    try {
      proc.kill(ProcessSignal.sigkill);
    } catch (_) {}
  }

  void pauseOrCancel(DownloadItem item, {String policyReason = 'user_paused'}) {
    _dartCancelFlags[item.uiId] = true;
    item.generation += 1;
    _closeDartClientsFor(item.taskUuid);
    releaseRefreshSlot(item.taskUuid);
    if (item.taskKind == TaskKind.bundle) {
      _bundleRunGen[item.uiId] = (_bundleRunGen[item.uiId] ?? 0) + 1;
      _bundleTokens.remove(item.uiId)?.pause();
    } else {
      _bundleTokens.remove(item.uiId)?.pause();
    }
    _killYtDlpProcessTree(item.uiId);
    item.speedBps = 0;
    item.activeConnections = 0;
    item.recoveryState = policyReason;
    if (item.engineId != null &&
        _ffi.isAvailable &&
        item.status == DownloadItemStatus.running) {
      final cancelled = _ffi.cancelDownload(item.engineId!);
      if (cancelled) {
        item.isPausing = true;
        final pauseGen = item.generation;
        notifyListeners();
        Timer(const Duration(milliseconds: 1500), () {
          if (item.generation == pauseGen &&
              item.isPausing &&
              item.status == DownloadItemStatus.running) {
            item.isPausing = false;
            item.status = DownloadItemStatus.paused;
            item.speedBps = 0;
            item.activeConnections = 0;
            notifyListeners();
            _saveState();
          }
        });
        return;
      }
    }
    item.isPausing = false;
    item.status = DownloadItemStatus.paused;
    notifyListeners();
    _saveState();
  }

  void stopItem(DownloadItem item) {
    pauseOrCancel(item, policyReason: 'user_stopped');
    item.isPausing = false;
    item.status = DownloadItemStatus.failed;
    item.interruptionReason = 'Stopped by user';
    item.error = 'Stopped by user';
    notifyListeners();
    _saveState();
  }

  /// Runtime enforcement for Wi-Fi Only & Battery Guard without ever
  /// auto-resuming manually `user_paused` tasks.
  void applyEnvironmentPolicies({
    required bool isWifiConnected,
    required int batteryPercent,
    required bool isCharging,
  }) {
    final wifiBlocks = wifiOnlyMode && !isWifiConnected;
    final batteryBlocks = batteryGuardEnabled && !isCharging && batteryPercent < 15;
    final batteryAllowsResume = !batteryGuardEnabled || isCharging || batteryPercent >= 20;
    final wifiAllowsResume = !wifiOnlyMode || isWifiConnected;

    for (final item in List<DownloadItem>.from(_items)) {
      if (item.status == DownloadItemStatus.running) {
        if (wifiBlocks) {
          pauseOrCancel(item, policyReason: 'wifi_policy_paused');
        } else if (batteryBlocks) {
          pauseOrCancel(item, policyReason: 'battery_policy_paused');
        }
      } else if (item.status == DownloadItemStatus.paused) {
        if (item.recoveryState == 'wifi_policy_paused' &&
            wifiAllowsResume &&
            !batteryBlocks) {
          item.recoveryState = null;
          resumeOrRetry(item);
        } else if (item.recoveryState == 'battery_policy_paused' &&
            batteryAllowsResume &&
            wifiAllowsResume) {
          item.recoveryState = null;
          resumeOrRetry(item);
        }
      }
    }
  }

  /// Safety gate before executing `OnFinishAction` (`exitApp` / `shutdownPc`).
  bool canExecuteFinishAction({bool installerIdle = true}) {
    if (!installerIdle) return false;
    if (activeCount > 0) return false;
    if (_muxingIds.isNotEmpty) return false;
    if (_items.any((i) => i.recoveryState == 'merging')) return false;
    if (_pendingUris.isNotEmpty) return false;
    if (_reservedSlots.isNotEmpty) return false;
    if (_items.any((i) => i.status == DownloadItemStatus.queued)) return false;
    if (_stateCoalesceTimer != null) return false;
    return true;
  }

  Future<String?> executeFinishActionIfReady({
    bool installerIdle = true,
    bool userConfirmedBatch = true,
    bool userConfirmedShutdown = false,
  }) async {
    if (!userConfirmedBatch || onFinishAction == OnFinishAction.none) {
      return null;
    }
    if (!canExecuteFinishAction(installerIdle: installerIdle)) {
      return null;
    }
    final flushed = await flushStateNow();
    if (!flushed) return null;
    final isNonProd = kDebugMode ||
        kProfileMode ||
        AppProfile.isIsolatedTestProfile ||
        Platform.environment.containsKey('FLUTTER_TEST');
    if (onFinishAction == OnFinishAction.exitApp) {
      if (isNonProd) {
        lastMockFinishAction = 'mock_exit_app';
        return lastMockFinishAction;
      }
      exit(0);
    }
    if (onFinishAction == OnFinishAction.shutdownPc) {
      if (isNonProd) {
        lastMockFinishAction = 'mock_shutdown_pc';
        return lastMockFinishAction;
      }
      if (!userConfirmedShutdown) {
        return 'shutdown_requires_confirmation';
      }
      if (Platform.isWindows) {
        await Process.run('shutdown', ['/s', '/t', '30']);
        return 'shutdown_scheduled';
      }
    }
    return null;
  }

  void updateSoundPolicy(SoundPolicy next) {
    soundPolicy = next;
    DesktopWindowService.soundPolicy = next;
    _saveState();
    notifyListeners();
  }

  Future<void> restartConfirmed(DownloadItem item) async {
    if (item.recoveryState != 'media_restart_confirm' || item.isPausing) return;
    final generation = item.generation;
    item.isPausing = true;
    try {
      await _mediaRuns.serialize(item.taskUuid, () async {
        if (item.generation != generation) return;
        await DownloadLaunchPolicy.deleteTaskStageDir(item.taskUuid);
      });
      if (generation != item.generation || !_items.contains(item)) return;
      item.segments = [];
      item.downloadedBytes = 0;
      item.recoveryState = 'needs_refresh';
    } finally {
      item.isPausing = false;
    }
    resumeOrRetry(item);
  }

  // A/B knobs are debug-only. The production defaults stay unchanged until
  // there are controlled measurements for the same playlist and network.
  static const _experimentJobs = int.fromEnvironment('PAKDM_PLAYLIST_JOBS');
  static const _experimentFragments = int.fromEnvironment('PAKDM_FRAGMENTS');
  static const _adaptive = bool.fromEnvironment('PAKDM_ADAPTIVE_JOBS');
  final _slowBatches = <String, int>{};

  bool _batchFull(DownloadItem item) {
    final group = item.playlistBatch;
    if (group == null || item.playlistParallel == null) return false;
    var limit = item.playlistParallel!;
    if (kDebugMode && const {1,2}.contains(_experimentJobs) && _experimentJobs < limit) {
      limit = _experimentJobs;
    }
    if (kDebugMode && _adaptive && (_slowBatches[group] ?? 0) >= 2) limit = 1;
    return _items.where((other) => other.playlistBatch == group &&
        other.status == DownloadItemStatus.running).length >= limit;
  }

  void resumeOrRetry(DownloadItem item, {bool automatic = false}) {
    if (item.recoveryState == 'media_restart_confirm') return;
    if (item.isPausing || item.status == DownloadItemStatus.running ||
        item.status == DownloadItemStatus.completed ||
        _removedTaskUuids.contains(item.taskUuid)) return;
    final playlist = item.playlistId;
    if (playlist != null && item.awaitingAccess && _accessProbes[playlist] != item) {
      if (automatic || _accessProbes.containsKey(playlist)) return;
      _accessProbes[playlist] = item;
    }
    if (_mediaBackoff.waiting(item.sourcePageUrl ?? item.url, DateTime.now())) {
      item.status = DownloadItemStatus.queued;
      item.activity = 'Waiting for server';
      notifyListeners();
      _saveState();
      return;
    }
    item.confirmedUnavailable = false;
    item.activity = null;
    item.error = null;
    item.interruptionReason = null;
    if (activeCount + _reservedSlots.length >= maxParallelDownloads || _batchFull(item)) {
      item.status = DownloadItemStatus.queued;
      notifyListeners();
      _saveState();
      return;
    }
    item.status = DownloadItemStatus.running;
    if (item.recoveryState == 'merge_failed' && item.finalPath != null &&
        item.audioUrl != null && File(item.finalPath!).existsSync()) {
      unawaited(_muxAudioIfNeeded(item));
    } else {
      _dispatchTask(item, explicitFilename: item.filename.isNotEmpty);
    }
  }

  /// Matches a freshly inspected media format against the original task's
  /// requested `mediaFormatId` / `mediaQualityLabel` / `mediaAudioTrack`
  /// without silently picking `formats.first` when the representation changed.
  static MediaFormatOption? selectMatchingMediaFormat(
    DownloadItem item,
    List<MediaFormatOption> formats,
  ) {
    if (formats.isEmpty) return null;
    final reqFormatId = item.mediaFormatId?.trim().toLowerCase();
    if (reqFormatId != null && reqFormatId.isNotEmpty) {
      for (final f in formats) {
        if (f.formatSelector?.trim().toLowerCase() == reqFormatId ||
            f.label.trim().toLowerCase() == reqFormatId) {
          return f;
        }
      }
      return null;
    }
    final reqYtFmt = item.ytDlpFormat?.trim().toLowerCase();
    if (reqYtFmt != null && reqYtFmt.isNotEmpty) {
      for (final f in formats) {
        if (f.formatSelector?.trim().toLowerCase() == reqYtFmt) {
          return f;
        }
      }
      return MediaService.selectForPlan(formats, reqYtFmt, audio: item.convertToMp3);
    }
    final reqQuality = item.mediaQualityLabel?.trim().toLowerCase();
    if (reqQuality != null && reqQuality.isNotEmpty) {
      for (final f in formats) {
        if (f.label.trim().toLowerCase().contains(reqQuality)) {
          return f;
        }
      }
      return null;
    }
    // Only when the original task had no pinned representation metadata at all
    // AND no partial bytes were committed is a default format acceptable.
    if (item.downloadedBytes == 0) {
      return formats.first;
    }
    return null;
  }

  /// P1-C: Scoped strictly to `TaskKind.media`; preserves `videoId`,
  /// `mediaFormatId`, quality, and audio track — NEVER silently falls back to
  /// `formats.first` and NEVER zeroes `downloadedBytes` without explicit consent.
  Future<void> _refreshExpiredMediaAndRetry(DownloadItem item) async {
    if (item.taskKind != TaskKind.media ||
        item.sourcePageUrl == null ||
        item.sourcePageUrl!.trim().isEmpty) {
      item.status = DownloadItemStatus.paused;
      item.recoveryState = 'needs_refresh';
      item.error =
          'Automatic media refresh only applies to media tasks. Use Refresh download address instead.';
      notifyListeners();
      _saveState();
      return;
    }
    if (item.downloadedBytes > 0) {
      // Never silently zero committed bytes or mix byte offsets across remuxed media streams!
      item.status = DownloadItemStatus.paused;
      item.recoveryState = 'media_restart_confirm';
      item.error =
          'Media stream URL expired (${DownloadItem.formatBytes(item.downloadedBytes)} saved). Confirm restart to re-fetch the same quality cleanly.';
      notifyListeners();
      _saveState();
      return;
    }
    final generation = item.generation;
    try {
      final info = await MediaService.inspectUrl(item.sourcePageUrl!,
          forceRefresh: item.url.contains('googlevideo.com') || item.recoveryState == 'needs_refresh');
      if (generation != item.generation) return;
      final chosen = selectMatchingMediaFormat(item, info.formats);
      if (chosen == null) {
        item.status = DownloadItemStatus.paused;
        item.recoveryState = 'media_format_unavailable';
        item.error =
            'Original media quality (${item.mediaQualityLabel ?? item.mediaFormatId ?? item.ytDlpFormat ?? "selected format"}) is unavailable. Please select a format again.';
        notifyListeners();
        _saveState();
        return;
      }
      item.url = chosen.directUrl;
      item.audioUrl = chosen.audioUrl;
      item.userAgent = chosen.userAgent;
      item.referer = chosen.referer;
      item.mediaFormatId ??= chosen.formatSelector;
      item.mediaQualityLabel ??= chosen.label;
      final lower = item.url.toLowerCase();
      final isHls = lower.contains('.m3u8') ||
          lower.contains('.mpd') ||
          lower.contains('hls_playlist') ||
          lower.contains('manifest/hls');
      if (!_ffi.isAvailable || isHls) {
        _startDartDownload(item);
        return;
      }
      item.generation += 1;
      final engineId = _ffi.startDownload(
        taskId: item.uiId,
        taskUuid: item.taskUuid,
        generation: item.generation,
        checkpointRevision: item.checkpointRevision,
        lockedFilename: item.lockedFilename ?? item.filename,
        url: item.url,
        saveDir: item.saveDir,
        filename: item.lockedFilename ?? item.filename,
        maxConnections: item.maxConnections,
        speedLimitBps: item.speedLimitBps,
        userAgent: item.userAgent,
        referer: item.referer,
        cookies: item.cookies,
        expectedSha256: item.expectedSha256,
      );
      if (engineId > 0) {
        item.engineId = engineId;
        notifyListeners();
        _saveState();
        return;
      }
    } catch (e) {
      if (generation != item.generation) return;
      _mediaFailed(item, MediaFailure.parse(e.toString()));
      notifyListeners();
      _saveState();
      return;
    }
    item.status = DownloadItemStatus.failed;
    item.error = 'Could not refresh expired media URL.';
    notifyListeners();
    _saveState();
  }

  /// Explicitly starts a fresh download in a NEW separate file while leaving
  /// the existing task and its partial `.part` file untouched on disk (P1-C/P2-B).
  Future<int> startFreshInSeparateFile(
    DownloadItem original, {
    String? newUrl,
    String? userAgent,
    String? referer,
    String? cookies,
  }) async {
    return addDownloadDurable(
      url: (newUrl != null && newUrl.trim().isNotEmpty)
          ? newUrl.trim()
          : original.url,
      filename: original.filename,
      saveDir: original.saveDir,
      maxConnections: original.maxConnections,
      speedLimitBps: original.speedLimitBps,
      expectedSha256: original.expectedSha256,
      sourcePageUrl: original.sourcePageUrl,
      userAgent: userAgent ?? original.userAgent,
      referer: referer ?? original.referer,
      cookies: cookies ?? original.cookies,
      startPaused: false,
    );
  }

  /// Removes [item] from the Downloads list. When [deleteFileFromDisk] is true,
  /// explicitly deletes the final file, any task-owned `.part` file, or owned
  /// offline bundle assets from disk (never called implicitly on Pause, Cancel,
  /// or list-only removal).
  void removeItem(DownloadItem item, {bool deleteFileFromDisk = false}) {
    _dartCancelFlags[item.uiId] = true;
    _removedTaskUuids.add(item.taskUuid);
    _closeDartClientsFor(item.taskUuid);
    releaseRefreshSlot(item.taskUuid);
    item.generation += 1;
    _bundleRunGen[item.uiId] = (_bundleRunGen[item.uiId] ?? 0) + 1;
    _bundleTokens.remove(item.uiId)?.cancel();
    if (deleteFileFromDisk &&
        item.taskKind == TaskKind.bundle &&
        item.bundleDir != null) {
      final prev = _bundleRunFutures[item.uiId];
      if (prev != null) {
        unawaited(prev.whenComplete(
          () => OfflineBundleRunner.deleteOwnedBundle(item.bundleDir!),
        ));
      } else {
        unawaited(OfflineBundleRunner.deleteOwnedBundle(item.bundleDir!));
      }
    }
    _killYtDlpProcessTree(item.uiId);
    if (item.status == DownloadItemStatus.running && item.engineId != null) {
      _ffi.cancelDownload(item.engineId!);
    }
    if (Platform.isAndroid && item.status != DownloadItemStatus.completed &&
        item.finalPath?.startsWith('content://') == true &&
        !_pendingUris.containsValue(item.finalPath)) {
      unawaited(_finishOutput(item.finalPath!, false));
    }
    _ffi.deleteTask(item.uiId);
    AddressRefreshCoordinator.shared.onTaskDeletedOrCompleted(item.taskUuid);
    if (item.protectedUrlRef != null) {
      unawaited(SecretVaultService.shared.deleteSecret(item.protectedUrlRef));
      item.protectedUrlRef = null;
    }
    unawaited(_mediaRuns.serialize(item.taskUuid,
        () => DownloadLaunchPolicy.deleteTaskStageDir(item.taskUuid)));
    if (deleteFileFromDisk) {
      final ownedRoot = Directory(item.saveDir).absolute.path.toLowerCase();
      final targets = <String>{
        if (item.finalPath != null && item.finalPath!.isNotEmpty)
          item.finalPath!,
        '${item.saveDir}${Platform.pathSeparator}${item.lockedFilename ?? item.filename}',
        '${item.saveDir}${Platform.pathSeparator}${item.lockedFilename ?? item.filename}.pak.${item.uiId}.part',
        '${item.saveDir}${Platform.pathSeparator}${item.lockedFilename ?? item.filename}.pak.part',
      };
      for (final p in targets) {
        try {
          final f = File(p);
          if (!f.existsSync()) continue;
          if (FileSystemEntity.isLinkSync(p)) continue;
          final absParent = f.parent.absolute.path.toLowerCase();
          if (absParent == ownedRoot ||
              absParent.startsWith('$ownedRoot${Platform.pathSeparator}')) {
            f.deleteSync();
          }
        } catch (_) {}
      }
    }
    _speedHistory.remove(item.taskUuid);
    _removedTaskUuids.add(item.taskUuid);
    if (item.engineId != null) _byEngineId.remove(item.engineId);
    _rowNotifiers.remove(item.taskUuid)?.dispose();
    _byUiId.remove(item.uiId);
    _byTaskUuid.remove(item.taskUuid);
    _items.removeWhere((e) => e.uiId == item.uiId);
    notifyListeners();
    _saveState();
  }

  void setCategory(DownloadCategory cat) {
    selectedCategory = cat;
    notifyListeners();
  }

  void setStatusFilter(StatusFilter filter) {
    selectedStatus = filter;
    notifyListeners();
  }

  // An access challenge belongs to one playlist. Time alone cannot solve it.
  // Only a deliberate retry can appoint one probe. A crash clears that grant.
  final Map<String, DownloadItem> _accessProbes = {};
  bool playlistHeld(String id) => id.isNotEmpty &&
      _items.any((i) => i.playlistId == id && i.awaitingAccess);

  void _settleProbes() {
    _accessProbes.removeWhere((id, task) {
      if (_removedTaskUuids.contains(task.taskUuid)) return true;
      if (task.status == DownloadItemStatus.completed) {
        for (final other in _items.where((i) => i.playlistId == id)) {
          other.awaitingAccess = false;
        }
        return true;
      }
      return task.status == DownloadItemStatus.paused ||
          task.status == DownloadItemStatus.failed;
    });
  }

  void _mediaFailed(DownloadItem item, MediaFailure failure, {String? message}) {
    item.status = failure == MediaFailure.storage
        ? DownloadItemStatus.paused : DownloadItemStatus.failed;
    item.speedBps = 0;
    item.activeConnections = 0;
    item.activity = null;
    item.error = message ?? failure.label;
    item.confirmedUnavailable = failure == MediaFailure.unavailable;
    final id = item.playlistId;
    if (id != null && id.isNotEmpty && failure.needsUser) {
      _accessProbes.remove(id);
      for (final other in _items.where((i) => i.playlistId == id &&
          i.status != DownloadItemStatus.completed)) {
        other.awaitingAccess = true;
      }
    }
  }

  void _promoteQueue() {
    var availableSlots = maxParallelDownloads - activeCount;
    if (availableSlots <= 0) return;
    for (final item in _items) {
      if (availableSlots <= 0) break;
      if (item.status == DownloadItemStatus.queued) {
        if (_batchFull(item) || (item.awaitingAccess && _accessProbes[item.playlistId] != item)) continue;
        if (_mediaBackoff.waiting(item.sourcePageUrl ?? item.url, DateTime.now())) continue;
        resumeOrRetry(item, automatic: true);
        if (item.status == DownloadItemStatus.running) {
          availableSlots--;
        }
      }
    }
  }

  void startAll({bool scheduled = false}) {
    var availableSlots = maxParallelDownloads - activeCount;
    for (final item in _items) {
      if (item.recoveryState == 'media_restart_confirm' || item.awaitingAccess || item.confirmedUnavailable ||
          (scheduled && item.recoveryState == 'user_paused')) continue;
      if (item.status == DownloadItemStatus.paused ||
          item.status == DownloadItemStatus.queued ||
          item.status == DownloadItemStatus.failed) {
        if (availableSlots > 0) {
          resumeOrRetry(item);
          if (item.status == DownloadItemStatus.running) {
            availableSlots--;
          }
        } else if (item.status != DownloadItemStatus.queued) {
          item.status = DownloadItemStatus.queued;
        }
      }
    }
    notifyListeners();
    _saveState();
  }

  void stopAll() {
    for (final item in _items.toList()) {
      if (item.status == DownloadItemStatus.running ||
          item.status == DownloadItemStatus.queued) {
        pauseOrCancel(item);
      }
    }
  }

  void deleteAll({bool deleteFiles = false}) {
    for (final item in _items.toList()) {
      removeItem(item, deleteFileFromDisk: deleteFiles);
    }
    // Each removed task queues its own cleanup after the last writer exits.
    // A global asynchronous sweep can race a newly added task.
  }

  /// Retries selected failed downloads (or all failed if [selected] is null),
  /// cancelling any stale worker first and never opening a 2nd popup.
  void retryFailedItems([List<DownloadItem>? selected]) {
    final ids = selected?.map((i) => i.taskUuid).toSet();
    final targets = _items.where((i) => ids == null || ids.contains(i.taskUuid));
    for (final item in targets.toList()) {
      if (item.status != DownloadItemStatus.failed || item.confirmedUnavailable) continue;
      // The explicit button can recheck one item per held playlist.
      resumeOrRetry(item);
    }
    notifyListeners();
    _saveState();
  }

  void deleteCompleted({bool deleteFiles = false}) {
    for (final it in _items.where((i) => i.status == DownloadItemStatus.completed).toList()) {
      removeItem(it, deleteFileFromDisk: deleteFiles);
    }
  }

  void clearCompleted() {
    for (final it in _items) {
      if (it.status == DownloadItemStatus.completed) {
        AddressRefreshCoordinator.shared.onTaskDeletedOrCompleted(it.taskUuid);
        if (it.protectedUrlRef != null) {
          unawaited(SecretVaultService.shared.deleteSecret(it.protectedUrlRef));
          it.protectedUrlRef = null;
        }
        _ffi.deleteTask(it.uiId);
        _removedTaskUuids.add(it.taskUuid);
        _speedHistory.remove(it.taskUuid);
        _rowNotifiers.remove(it.taskUuid)?.dispose();
        _byTaskUuid.remove(it.taskUuid);
      }
    }
    _byUiId.removeWhere((_, i) => i.status == DownloadItemStatus.completed);
    _items.removeWhere((i) => i.status == DownloadItemStatus.completed);
    notifyListeners();
    _saveState();
  }

  String exportUrlsText({bool includeSensitive = false}) => _items
      .where((i) =>
          includeSensitive ||
          (i.protectedUrlRef == null &&
              !UrlSanitizer.isLikelySignedOrSensitive(i.url)))
      .map((i) => i.url)
      .join('\n');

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
    _saveState();
    notifyListeners();
  }

  void setProMode(bool enabled) {
    if (proMode == enabled) return;
    proMode = enabled;
    _saveState();
    notifyListeners();
  }

  void updateCaptureRules(CaptureRules next) {
    captureRules = next;
    browserCaptureExts = next.enabledExtensions.join(',');
    browserExcludePatterns = next.excludedAddressPatterns.join(', ');
    _saveState();
    notifyListeners();
  }

  void togglePausedSite(String hostOrUrl) {
    final host = CaptureRules.normalizeHost(hostOrUrl);
    if (host.isEmpty) return;
    final nextPaused = Set<String>.from(captureRules.pausedSites);
    if (!nextPaused.add(host)) {
      nextPaused.remove(host);
    }
    updateCaptureRules(captureRules.copyWith(pausedSites: nextPaused));
  }

  void excludeSite(String hostOrUrl) {
    final host = CaptureRules.normalizeHost(hostOrUrl);
    if (host.isEmpty) return;
    final nextExcluded = List<String>.from(captureRules.excludedSites);
    if (!nextExcluded.contains(host)) {
      nextExcluded.add(host);
      updateCaptureRules(captureRules.copyWith(excludedSites: nextExcluded));
    }
  }

  void updateSettings({
    required int maxConnections,
    int? maxParallel,
    bool? queueOnly,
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
    bool? capturePopup,
    bool? pixeldrainMirror,
    bool? torrentPublicTrackers,
  }) {
    defaultMaxConnections = maxConnections.clamp(1, 32);
    if (maxParallel != null) {
      maxParallelDownloads = maxParallel.clamp(1, 8);
    }
    if (queueOnly != null) {
      queueOnlyMode = queueOnly;
    }
    globalSpeedLimitKbps = globalLimitKbps.clamp(0, 1000000);
    _ffi.setGlobalSpeedLimit(globalSpeedLimitKbps * 1024);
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
    if (capturePopup != null) {
      showCapturePopup = capturePopup;
    }
    if (pixeldrainMirror != null) {
      pixeldrainFastMirror = pixeldrainMirror;
    }
    if (torrentPublicTrackers != null) {
      torrentPublicTrackersOptIn = torrentPublicTrackers;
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

  final Map<int, String> _pendingUris = {};
  final Map<int, DownloadItem> _byEngineId = {};

  /// O(1) self-healing lookup by active `engineId` (#12).
  /// Verifies the cached item still exists in `_byTaskUuid` and still owns
  /// `engineId` so retries, restores, and deletions never return stale entries.
  DownloadItem? _lookupByEngineId(int engineId) {
    final cached = _byEngineId[engineId];
    if (cached != null &&
        cached.engineId == engineId &&
        _byTaskUuid.containsKey(cached.taskUuid)) {
      return cached;
    }
    _byEngineId.remove(engineId);
    for (final it in _items) {
      if (it.engineId == engineId) {
        _byEngineId[engineId] = it;
        return it;
      }
    }
    return null;
  }

  Future<bool> _finishOutput(String uri,bool publish) async {
    try {
      return await const MethodChannel('com.pakdm/share')
          .invokeMethod<bool>('finishTargetFd',{'uri':uri,'publish':publish}) ?? false;
    } catch (_) { return false; }
  }

  bool _draining = false;
  Future<void> _drainEngineEvents() async {
    if (_draining) return;
    _draining = true;
    try {
      await _processEvents();
    } finally { _draining = false; }
  }

  Future<void> _processEvents() async {
    final events = _ffi.pollEvents();
    if (events.isEmpty) return;

    var changed = false;
    var shouldSave = false;

    for (final ev in events) {
      final id = (ev['id'] as num?)?.toInt();
      if (id == null) continue;
      final item = _lookupByEngineId(id);
      if (const ['cancelled','completed','failed'].contains(ev['type'])) {
        final uri = _pendingUris.remove(id);
        if (uri != null) {
          final eventGeneration = (ev['generation'] as num?)?.toInt();
          final current = item != null && (eventGeneration == null ||
              eventGeneration == 0 || eventGeneration >= item.generation);
          // Pause/error retains the pending MediaStore row for the same task.
          // Remove it only when its owner explicitly removed the record.
          if (item == null) {
            await _finishOutput(uri, false);
          } else if (current && ev['type'] == 'completed' && !await _finishOutput(uri,true)) {
            ev['type']='failed';
            ev['error']='Could not publish the verified file to Downloads.';
          }
        }
      }
      if (item == null) continue;

      // P1-B/P1-C Generation fence: discard stale events from superseded runs.
      final evGen = (ev['generation'] as num?)?.toInt();
      if (evGen != null && evGen > 0 && evGen < item.generation) {
        continue;
      }
      final evRev = (ev['checkpoint_revision'] as num?)?.toInt();
      if (evRev != null && evRev > item.checkpointRevision) {
        item.checkpointRevision = evRev;
      }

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
          final ident = ev['identity'];
          if (ident is Map<String, dynamic>) {
            final et = ident['etag']?.toString();
            final lm = ident['last_modified']?.toString();
            if (et != null && et.isNotEmpty) item.etag = et;
            if (lm != null && lm.isNotEmpty) item.lastModified = lm;
            item.isWeakEtag = ident['is_weak_etag'] as bool? ?? item.isWeakEtag;
            item.lockedFilename ??= item.filename;
            item.originalIdentity ??= ResourceIdentitySnapshot.fromUrlAndHeaders(
              originalUrl: item.url,
              finalUrl: ident['final_url']?.toString(),
              totalSize:
                  (ident['total_size'] as num?)?.toInt() ?? item.totalBytes,
              etag: item.etag,
              isWeakEtag: item.isWeakEtag,
              lastModified: item.lastModified,
              acceptRanges: ident['accept_ranges'] as bool? ?? false,
              lockedFilename: item.lockedFilename ?? item.filename,
              trustedDigest: item.expectedSha256,
              trustedDigestSource:
                  item.expectedSha256 != null ? 'user_or_api' : null,
            );
          }
          _recordSpeedSample(item);
          changed = true;
          break;
        case 'completed':
          item.isPausing = false;
          item.status = DownloadItemStatus.completed;
          item.speedBps = 0;
          item.activeConnections = 0;
          _speedHistory.remove(item.taskUuid);
          item.recoveryState = null;
          if (item.finalPath?.startsWith('content://') != true) {
            item.finalPath = ev['final_path']?.toString() ?? item.finalPath;
          }
          if (item.finalPath != null && !item.finalPath!.startsWith('content://')) {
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
          item.integrityStatus =
              (item.expectedSha256 != null && item.expectedSha256!.trim().isNotEmpty)
                  ? 'verified'
                  : 'unverified';
          if (item.protectedUrlRef != null) {
            unawaited(SecretVaultService.shared.deleteSecret(item.protectedUrlRef));
            item.protectedUrlRef = null;
          }
          if (UrlSanitizer.isLikelySignedOrSensitive(item.url)) {
            item.url = UrlSanitizer.redactForDisplay(item.url);
          }
          AddressRefreshCoordinator.shared.onTaskDeletedOrCompleted(item.taskUuid);
          if (item.audioUrl != null && item.audioUrl!.isNotEmpty) {
            item.status = DownloadItemStatus.running;
            item.recoveryState = 'merging';
            _muxAudioIfNeeded(item);
          } else {
            _notifyAndroidGallery(item.finalPath);
          }
          changed = true;
          shouldSave = true;
          break;
        case 'failed':
          item.isPausing = false;
          item.status = DownloadItemStatus.failed;
          item.speedBps = 0;
          item.activeConnections = 0;
          final reasonObj = ev['reason'];
          final reasonKind =
              reasonObj is Map ? reasonObj['kind']?.toString() : null;
          item.interruptionReason = reasonKind;
          if (reasonKind == 'server_changed_file') {
            // P1-C/P2-B: Preserve existing partial bytes on disk — NEVER auto-clear
            // segments or wipe progress without explicit user consent!
            item.recoveryState = 'identity_changed';
            item.error =
                'Remote file version changed (ETag/size mismatch). Saved progress preserved — choose another link or start fresh separately.';
          } else if (reasonKind == 'local_partial_missing') {
            item.recoveryState = 'partial_missing';
            item.error =
                'Saved partial file is missing or moved. Restore the partial file or start fresh in a separate file.';
          } else if (reasonKind == 'local_partial_changed') {
            item.recoveryState = 'partial_changed';
            item.error =
                'Saved partial file was modified externally. Existing file preserved — choose Start Fresh in a separate file.';
          } else if (reasonKind == 'range_not_supported') {
            item.recoveryState = 'range_not_supported';
            item.error =
                'Server does not support byte ranges to resume saved data. Existing partial preserved — refresh address or start fresh separately.';
          } else if (reasonKind == 'insecure_downgrade') {
            item.recoveryState = 'insecure_downgrade';
            item.error =
                'Blocked insecure HTTPS-to-HTTP redirect to protect credentials.';
          } else if (reasonKind == 'auth_required') {
            item.recoveryState = 'auth_required';
            item.error =
                'Authentication required (HTTP 401). Sign in via Refresh download address to continue.';
          } else if (reasonKind == 'forbidden_or_expired' &&
              item.taskKind != TaskKind.torrent) {
            item.recoveryState = 'needs_refresh';
            item.error = item.downloadedBytes > 0
                ? 'Address may have expired · ${DownloadItem.formatBytes(item.downloadedBytes)} saved. Use Refresh download address.'
                : 'Access denied or temporary link expired (HTTP 403/410).';
          } else if (item.taskKind == TaskKind.torrent) {
            item.recoveryState = null;
            item.error = TorrentStatusFormatter.formatError(
              rawError: UrlSanitizer.redactUrlsInText(
                ev['error']?.toString() ?? 'Waiting for active seeds',
              ),
              peers: (ev['peers'] as num?)?.toInt() ?? 0,
              seeds: (ev['seeds'] as num?)?.toInt(),
              isPrivate: ev['is_private'] as bool? ?? false,
            );
          } else if (reasonKind == 'disk_full') {
            item.status = DownloadItemStatus.paused;
            item.error = 'Disk full — free up storage space and retry.';
          } else if (reasonKind == 'storage_permission_denied') {
            item.error =
                'Storage permission denied — reselect download folder in Settings.';
          } else if (reasonKind == 'checksum_mismatch') {
            item.segments = const [];
            item.downloadedBytes = 0;
            item.integrityStatus = 'quarantined';
            _ffi.deleteTask(item.uiId);
            item.error =
                'Checksum mismatch — corrupted file quarantined. Tap Retry to re-download from official source.';
          } else {
            item.error = UrlSanitizer.redactUrlsInText(
              ev['error']?.toString() ?? 'Download failed',
            );
          }
          changed = true;
          shouldSave = true;
          break;
        case 'cancelled':
          item.isPausing = false;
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

    if (shouldSave) {
      // Status/error/completion transitions always notify immediately.
      notifyListeners();
      _saveState(immediate: true);
    } else if (changed) {
      // Pure byte/speed progress ticks coalesce to ~6 Hz (P3-C).
      _notifyProgressCoalesced();
      _saveState(immediate: false);
    }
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
    if (!Platform.isWindows && !Platform.isAndroid) {
      item.status = DownloadItemStatus.completed;
      item.recoveryState = null;
      notifyListeners();
      _saveState();
      return;
    }

    _muxingIds.add(item.uiId);
    final audioFile = File('$videoPath.audio.m4a');
    final muxedFile = File('$videoPath.muxed.mp4');
    try {
      final generation = item.generation;
      item.activity = 'Fetching audio';
      final headers = <String, String>{
        'User-Agent': item.userAgent ??
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124.0 Safari/537.36',
        if (item.referer != null && item.referer!.isNotEmpty)
          'Referer': item.referer!,
        if (item.cookies != null && item.cookies!.isNotEmpty)
          'Cookie': item.cookies!,
      };
      await _downloadRangeToFile(audioUrl, audioFile, headers);

      if (generation != item.generation) return;
      item.activity = 'Joining tracks';
      final muxOk = await _muxVideoAndAudioFiles(videoPath, audioFile.path, muxedFile.path);
      if (generation != item.generation) return;
      if (muxOk && await muxedFile.exists() && await muxedFile.length() > 0) {
        await QueueStore.replace(muxedFile, videoPath);
        final len = await File(videoPath).length();
        item.totalBytes = len;
        item.downloadedBytes = len;
        item.audioUrl = null;
        item.recoveryState = null;
        item.status = DownloadItemStatus.completed;
        _notifyAndroidGallery(videoPath);
        notifyListeners();
        _saveState();
      } else {
        throw StateError('Audio was not merged');
      }
    } catch (_) {
      if (_removedTaskUuids.contains(item.taskUuid) || item.status == DownloadItemStatus.paused) return;
      item.recoveryState = 'merge_failed';
      item.status = DownloadItemStatus.failed;
      item.error = 'Audio merge failed. Original video kept. Retry to join tracks.';
      notifyListeners();
      _saveState();
    } finally {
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
      DownloadItem item, String pageUrl, String formatSelector) {
    item.activity = 'Preparing download';
    final generation = item.generation;
    return _mediaRuns.serialize(item.taskUuid, () async {
      if (generation != item.generation || _removedTaskUuids.contains(item.taskUuid)) return;
      if (_mediaBackoff.waiting(pageUrl, DateTime.now())) {
        item.status = DownloadItemStatus.queued;
        notifyListeners();
        _saveState();
        return;
      }
      _dartCancelFlags.remove(item.uiId);
      await _runYtDlpAttempt(item, pageUrl, formatSelector);
    });
  }

  Future<void> _runYtDlpAttempt(
    DownloadItem item,
    String pageUrl,
    String formatSelector, {
    int attempt = 0,
    MediaFailure? firstFailure,
  }) async {
    Directory? mediaStage;
    final startGen = item.generation;
    bool isAborted() =>
        _dartCancelFlags[item.uiId] == true ||
        item.status == DownloadItemStatus.paused ||
        item.generation != startGen ||
        _removedTaskUuids.contains(item.taskUuid);
    try {
      if (isAborted()) return;
      var tools = await MediaService.detectTools();
      if (isAborted()) return;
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
        if (isAborted()) return;
        if (item.url == pageUrl) throw StateError('Media tools unavailable');
        // Already inside the per-task staging lock.
        await _startDartDownloadUrl(item, item.url);
        return;
      }

      await Directory(item.saveDir).create(recursive: true);
      final baseName = item.filename.replaceFirst(RegExp(r'\.[^.]+$'), '');
      final outPath = '${item.saveDir}${Platform.pathSeparator}$baseName.mp4';
      final isAudioOnly = item.filename.toLowerCase().endsWith('.m4a') ||
          item.filename.toLowerCase().endsWith('.mp3');
      final requestedTarget = isAudioOnly
          ? '${item.saveDir}${Platform.pathSeparator}${item.filename}'
          : outPath;
      mediaStage = DownloadLaunchPolicy.privateTempStagingEnabled
          ? await DownloadLaunchPolicy.createTaskStageDir(item.taskUuid)
          : await Directory(item.saveDir).createTemp('.pak-media-');
      final preferredName = File(requestedTarget).uri.pathSegments.last;
      final stagedOutput = '${mediaStage.path}${Platform.pathSeparator}$preferredName';

      final isYouTube =
          pageUrl.contains('youtube.com') || pageUrl.contains('youtu.be');
      final jsRuntime =
          isYouTube ? await MediaService.detectJsRuntimeArg() : null;

      // SAFETY: never put raw cookies in arguments or widen their scope.
      final args = <String>[
        '--ignore-config',
        '--no-playlist',
        '--newline',
        '--no-warnings',
        '-N',
        kDebugMode && const {1,2,4,8}.contains(_experimentFragments)
            ? _experimentFragments.toString() : '8',
        if (globalSpeedLimitKbps > 0) ...[
          '--limit-rate',
          '${globalSpeedLimitKbps}K',
        ],
        if (jsRuntime != null) ...['--js-runtimes', jsRuntime],
        if (isYouTube && item.playlistId != null) ...[
          '--retries', '1', '--fragment-retries', '1',
        ],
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
        if (item.convertToMp3) ...[
          '-x',
          '--audio-format',
          'mp3',
          '--audio-quality',
          '0',
        ],
        if (item.embedSubtitles && !isAudioOnly) ...[
          '--write-subs',
          '--write-auto-subs',
          '--embed-subs',
        ],
        if (item.embedAudioTags) ...[
          '--embed-metadata',
          '--embed-thumbnail',
        ],
        if (!isAudioOnly) ...['--merge-output-format', 'mp4'],
        if (tools.ffmpegPath != null) ...['--ffmpeg-location', tools.ffmpegPath!],
        '-o',
        stagedOutput,
        '--',
        pageUrl,
      ];

      if (isAborted()) return;
      final proc = await Process.start(
        ytDlp,
        args,
        environment: {'PYTHONIOENCODING': 'utf-8'},
      );
      _ytDlpProcs[item.uiId] = proc;
      if (isAborted()) {
        _killYtDlpProcessTree(item.uiId);
        await proc.exitCode;
        return;
      }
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
      const utf8Safe = Utf8Decoder(allowMalformed: true);
      final stderrDone =
          proc.stderr.transform(utf8Safe).listen(stderrBuf.write).asFuture<void>();
      final stdoutDone = proc.stdout
          .transform(utf8Safe)
          .transform(const LineSplitter())
          .listen((line) {
        if (isAborted()) return;
        if (line.startsWith('[Merger]') || line.startsWith('[ExtractAudio]')) {
          item.activity = 'Processing audio and video';
          _notifyProgressCoalesced();
        }
        final pm = progressRe.firstMatch(line);
        if (pm != null) {
          item.activity = null;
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
      }).asFuture<void>();

      final code = await proc.exitCode;
      await Future.wait([stderrDone, stdoutDone]);
      _ytDlpProcs.remove(item.uiId);
      if (isAborted()) return;

      if (code == 0 && await File(stagedOutput).exists() &&
          await File(stagedOutput).length() > 0) {
        if (isAborted()) return;
        item.activity = 'Finalizing';
        notifyListeners();
        _mediaBackoff.success(pageUrl);
        final group = item.playlistBatch;
        if (group != null && _slowBatches.containsKey(group)) {
          if (_slowBatches[group]! > 1) {
            _slowBatches[group] = _slowBatches[group]! - 1;
          } else {
            _slowBatches.remove(group);
          }
        }
        final finalTarget = await _moveFileToDestination(File(stagedOutput),
            Directory(item.saveDir), preferredName, () => !isAborted());
        if (isAborted()) return;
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
        final failure = MediaFailure.parse(err);
        _mediaBackoff.failed(pageUrl, failure, err, DateTime.now());
        final group = item.playlistBatch;
        if (kDebugMode && _adaptive && group != null &&
            (failure == MediaFailure.network || failure == MediaFailure.limit)) {
          _slowBatches[group] = ((_slowBatches[group] ?? 0) + 1).clamp(1, 4);
        }
        if (failure.retry(attempt) && !_mediaBackoff.waiting(pageUrl, DateTime.now())) {
          // Re-extract from the original page. Keep the exact selector on
          // every retry, including its height ceiling and audio constraints.
          item.activity = failure == MediaFailure.expired
              ? 'Refreshing expired link' : 'Waiting for internet · retry ${attempt+1}/2';
          notifyListeners();
          for (var tick = 0; tick < 10 * (1 << attempt); tick++) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            if (isAborted()) return;
          }
          if (!_mediaBackoff.waiting(pageUrl, DateTime.now())) {
            return await _runYtDlpAttempt(item, pageUrl, formatSelector,
                attempt: attempt + 1, firstFailure: firstFailure ?? failure);
          }
        }
        _mediaFailed(item, failure, message: failure == MediaFailure.other
            ? '${failure.describe(firstFailure)} (exit $code)'
            : failure.describe(firstFailure));
        notifyListeners();
        _saveState();
      }
    } catch (e) {
      _ytDlpProcs.remove(item.uiId);
      if (isAborted()) return;
      _mediaFailed(item, MediaFailure.parse(e.toString()));
      notifyListeners();
      _saveState();
    } finally {
      // SAFETY: a stopped worker still owns a resumable partial. Explicit
      // removal queues cleanup after this worker has closed its file handles.
      if (mediaStage != null && (item.status == DownloadItemStatus.completed ||
          _removedTaskUuids.contains(item.taskUuid))) {
        try { await mediaStage.delete(recursive: true); } catch (_) {}
      }
    }
  }

  String _normalizeDownloadUrl(
    String rawUrl, {
    bool? useFastMirrorOverride,
  }) {
    if (PixeldrainService.isPixeldrainFileUrl(rawUrl)) {
      final useMirror = useFastMirrorOverride ?? pixeldrainFastMirror;
      return PixeldrainService.resolveDownloadUrl(
        rawUrl,
        useFastMirror: useMirror,
      );
    }
    return rawUrl;
  }

  @override
  void dispose() {
    _pollEnabled = false;
    _pollTimer?.cancel();
    _schedulerTimer?.cancel();
    for (final n in _rowNotifiers.values) {
      n.dispose();
    }
    _rowNotifiers.clear();
    _speedHistory.clear();
    // Immediate writes already own their place in the queue. Only an
    // outstanding progress timer has changes that still need scheduling.
    if (_stateCoalesceTimer != null) unawaited(flushStateNow());
    super.dispose();
  }
}

class _RestartNeeded implements Exception { const _RestartNeeded(); }
class _CancelledPublish implements Exception { const _CancelledPublish(); }
