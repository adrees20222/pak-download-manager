import 'services/capture_lease.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'dart:async';
import 'services/capture_reservation.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pak_download_manager/models/capture_rules.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/address_refresh_session.dart';
import 'package:pak_download_manager/services/appearance_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/services/filename_resolver.dart';
import 'package:pak_download_manager/services/ipc_server.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/native_host_service.dart';
import 'package:pak_download_manager/services/update_service.dart';
import 'package:pak_download_manager/services/url_router.dart';
import 'package:pak_download_manager/services/url_sanitizer.dart';
import 'package:pak_download_manager/services/win_lifecycle_tracer.dart';
import 'package:pak_download_manager/theme/pakdm_theme.dart';
import 'package:pak_download_manager/widgets/about_dialog.dart';
import 'package:pak_download_manager/widgets/add_download_dialog.dart';
import 'package:pak_download_manager/widgets/address_refresh_dialog.dart';
import 'package:pak_download_manager/widgets/app_sidebar.dart';
import 'package:pak_download_manager/widgets/batch_grabber_dialog.dart';
import 'package:pak_download_manager/widgets/browser_tab_view.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/import_export_dialog.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';
import 'package:pak_download_manager/widgets/mini_browser_dialog.dart';
import 'package:pak_download_manager/widgets/playlist_downloader_page.dart';
import 'package:pak_download_manager/widgets/popup_window_app.dart';
import 'package:pak_download_manager/widgets/scheduler_dialog.dart';
import 'package:pak_download_manager/widgets/settings_page.dart';
import 'package:pak_download_manager/widgets/torrent_downloader_page.dart';
import 'package:pak_download_manager/widgets/torrent_picker_dialog.dart';
import 'package:pak_download_manager/widgets/update_dialog.dart';
import 'package:pak_download_manager/widgets/welcome_setup_dialog.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!Platform.environment.containsKey('FLUTTER_TEST')) {
    await AppProfile.assertIsolationBoundaries();
  }
  if (Platform.isWindows) {
    final popupIdx = args.indexOf('--popup');
    if (popupIdx >= 0 && popupIdx + 1 < args.length) {
      try {
        final rawJson = utf8.decode(base64Url.decode(args[popupIdx + 1]));
        final decoded = jsonDecode(rawJson);
        if (decoded is Map<String, dynamic> && decoded.containsKey('url')) {
          runApp(PopupWindowApp(payload: decoded));
          return;
        }
      } catch (_) {}
    }
    try {
      final controller = await WindowController.fromCurrentEngine();
      if (controller.arguments.trim().isNotEmpty) {
        final decoded = jsonDecode(controller.arguments);
        if (decoded is Map<String, dynamic>) {
          final tool = decoded['tool'] as String?;
          // Safely ignore obsolete removed secondary window requests.
          if (tool != null && tool.isNotEmpty) {
            await controller.hide();
            return;
          }
          if (decoded.containsKey('url')) {
            runApp(PopupWindowApp(windowController: controller, payload: decoded));
            return;
          }
        }
      }
    } catch (_) {}
  }
  final startMinimized = args.contains('--minimized');
  runApp(PakDownloadManagerApp(startMinimized: startMinimized));
}

class PakDownloadManagerApp extends StatefulWidget {
  const PakDownloadManagerApp({super.key, this.startMinimized = false});

  final bool startMinimized;

  @override
  State<PakDownloadManagerApp> createState() => _PakDownloadManagerAppState();
}

class _PakDownloadManagerAppState extends State<PakDownloadManagerApp> {
  final AppearanceService _appearance = AppearanceService.shared;

  @override
  void initState() {
    super.initState();
    _appearance.load();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _appearance,
        builder: (context, _) => MaterialApp(
          title: 'Pak Download Manager${AppProfile.debugLabel}',
          debugShowCheckedModeBanner: false,
          theme: PakDmTheme.lightTheme(),
          darkTheme: PakDmTheme.darkTheme(),
          themeMode: _appearance.themeMode,
          home: HomeScreen(startMinimized: widget.startMinimized),
        ),
      );
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.startMinimized = false});

  final bool startMinimized;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  static const _shareChannel = MethodChannel('com.pakdm/share');
  static const _windowChannel = MethodChannel('com.pakdm/window');
  final DownloadController _controller = DownloadController();
  final ValueNotifier<bool> _extensionConnected = ValueNotifier<bool>(false);
  late final LocalIpcServer _ipc;
  Timer? _clipboardTimer;
  String _lastClipboardUrl = '';
  DateTime? _suppressClipboardUntil;
  bool _checkingUpdate = false;
  bool _compactPopupMode = false;
  bool _sidebarCompact = false;
  int _mobileTabIndex = 0; // 0 = Home, 1 = Browser, 2 = Settings
  bool _browserEverOpened = false;
  bool _showMobileDownloads = false;
  bool _shareOverlayMode = false;
  int _shareSeq = 0;
  String? _activeShareUrl;
  bool _openedPlaylistFromShare = false;
  VoidCallback? _playlistShareFinishCallback;
  int? _highlightedUiId;
  Timer? _highlightTimer;
  String _appVersion = '...${AppProfile.debugLabel}';
  String? _browserUrl;
  String? _pendingPlaylistUrl;
  int _playlistInspectNonce = 0;
  final TextEditingController _homeQuickUrlCtrl = TextEditingController();
  final FocusNode _desktopSearchFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isWindows) {
      _windowChannel.setMethodCallHandler((call) async {
        WinLifecycleTracer.shared.record('windowChannel', call.method);
        if (call.method == 'trayPauseAll') {
          _controller.stopAll();
        } else if (call.method == 'trayResumeAll') {
          _controller.startAll();
        }
      });
    }
    PackageInfo.fromPlatform().then((info) {
      if (mounted) {
        final bn = info.buildNumber.trim();
        final ver = bn.isNotEmpty ? '${info.version}+$bn' : info.version;
        setState(() => _appVersion = '$ver${AppProfile.debugLabel}');
      }
    }).catchError((_) {});
    _ipc = LocalIpcServer(
      onCapture: _handleBrowserCapture,
      onRpc: _handleProtocolV3Rpc,
      onExtensionPing: () {
        if (!_extensionConnected.value) {
          _extensionConnected.value = true;
        }
      },
      getConfig: () => _controller.captureRules.toExtensionConfigPayload(),
      getProgress: _controller.taskProgress,
      getTasks: () => _controller.items
          .map((it) => {
                'uiId': it.uiId,
                'taskUuid': it.taskUuid,
                'filename': it.filename,
                'url': it.safeDisplayUrl,
                'status': it.status.name,
                'downloadedBytes': it.downloadedBytes,
                'totalBytes': it.totalBytes,
                'speedBps': it.speedBps,
                'activeConnections': it.activeConnections,
                'maxConnections': it.maxConnections,
                'expectedSha256': it.expectedSha256,
                'taskKind': it.taskKind.name,
                'bundleAssetsDone': it.bundleAssetsDone,
                'bundleAssetsTotal': it.bundleAssetsTotal,
                'bundleAssetsFailed': it.bundleAssetsFailed,
                'error': it.error == null
                    ? null
                    : UrlSanitizer.redactUrlsInText(it.error!),
              })
          .toList(),
      onWindowAction: _handleRemoteWindowAction,
      onPlaylistAction: _acceptPlaylistAction,
    );
    unawaited(_bootIsolatedAndInit());
  }

  Future<void> _bootIsolatedAndInit() async {
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      await AppProfile.assertIsolationBoundaries();
    }
    await _initControllerAndWelcome();
    // INVARIANT (#09): Check Android Share intent BEFORE starting non-critical
    // background work (clipboard watcher, OTA check) so shared links open fast.
    if (Platform.isAndroid) {
      await _initAndroidShareListener();
    }
    await _ipc.start();
    if (Platform.isWindows && !Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(NativeHostService.syncManifestsAndRegistry());
    }
    _initClipboardWatcher();
    if (AppProfile.allowLiveOtaUpdates) {
      _checkUpdatesSilently();
    }
  }

  Future<void> _initControllerAndWelcome() async {
    await _controller.init();
    if (!mounted ||
        widget.startMinimized ||
        _shareOverlayMode ||
        _controller.welcomeShown ||
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _shareOverlayMode || _controller.welcomeShown) return;
      _openWelcomeGuide();
    });
  }

  void _openWelcomeGuide() {
    WelcomeSetupDialog.show(
      context,
      defaultSaveDir: _controller.defaultSaveDir,
      extensionConnected: _extensionConnected,
      onDontShowAgain: _controller.markWelcomeShown,
    );
  }

  final Map<String, Map<String, dynamic>> _pendingCaptures = {};

  void _closePendingPopup(Map<String, dynamic>? entry) {
    final proc = entry?.remove('proc');
    if (proc is Process) {
      try {
        proc.kill();
      } catch (_) {}
    }
  }

  bool _beginConfirmation(String? id) {
    if (id == null || id.isEmpty) return true;
    final entry = _pendingCaptures[id];
    if (entry == null) return false;
    final started = CaptureLease.begin(entry, DateTime.now().millisecondsSinceEpoch);
    if (entry['status'] == 'EXPIRED') _closePendingPopup(entry);
    return started;
  }

  void _prunePendingCaptures() {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final entry in _pendingCaptures.values) {
      if (entry['status'] == 'PENDING_CAPTURE' &&
          now >= ((entry['expiresAt'] as int?) ?? 0)) {
        entry['status'] = 'EXPIRED';
        _closePendingPopup(entry);
      }
    }
    _pendingCaptures.removeWhere(
      (_, v) {
        if (v['status'] == 'COMMITTING') return false;
        final expired = (now - ((v['createdAt'] as int?) ?? 0)) > 5 * 60 * 1000;
        if (expired) _closePendingPopup(v);
        return expired;
      },
    );
    while (_pendingCaptures.length > 128) {
      final oldestKey = _pendingCaptures.keys.firstWhere(
        (k) => _pendingCaptures[k]?['status'] != 'COMMITTING',
        orElse: () => '',
      );
      if (oldestKey.isEmpty) break;
      _closePendingPopup(_pendingCaptures.remove(oldestKey));
    }
  }

  void _markPendingCapture(
    String? captureId,
    String status, {
    String? taskId,
    String? errorCode,
  }) {
    if (captureId == null || captureId.isEmpty) return;
    final entry = _pendingCaptures[captureId];
    if (entry == null) return;
    if (status == 'ERROR' && errorCode == 'STORAGE_ERROR') {
      CaptureLease.saveFailed(entry, DateTime.now().millisecondsSinceEpoch);
      return;
    }
    if (status == 'COMMITTED' || status == 'DISMISSED') {
      unawaited(CaptureReservation.discard(entry['requestId']?.toString() ?? ''));
    }
    entry['status'] = status;
    if (taskId != null) entry['taskId'] = taskId;
    if (errorCode != null) entry['errorCode'] = errorCode;
  }

  Future<Map<String, dynamic>> _handleProtocolV3Rpc(
    Map<String, dynamic> rpc,
  ) async {
    final action = (rpc['action'] ?? '').toString();
    final payload = rpc['payload'] is Map
        ? Map<String, dynamic>.from(rpc['payload'] as Map)
        : <String, dynamic>{};

    Map<String, dynamic> okResp(
      String status, {
      String? taskId,
      String? captureId,
      String? message,
      Map<String, dynamic>? config,
    }) =>
        {
          'ok': true,
          'protocolVersion': LocalIpcServer.protocolVersion,
          'appVersion': _appVersion,
          'status': status,
          'taskId': ?taskId,
          'captureId': ?captureId,
          if (captureId != null && _pendingCaptures.containsKey(captureId))
            'expiresAt': _pendingCaptures[captureId]?['expiresAt'],
          'message': ?message,
          'config': ?config,
        };

    Map<String, dynamic> errResp(String code, String message) => {
          'ok': false,
          'protocolVersion': LocalIpcServer.protocolVersion,
          'appVersion': _appVersion,
          'status': 'ERROR',
          'errorCode': code,
          'message': message,
        };

    switch (action) {
      case 'status':
        return okResp('APP_RUNNING', message: 'Connected to PakDM v$_appVersion');

      case 'getConfig':
        // COMPATIBILITY (Protocol v3): Use the same unified CaptureRules payload
        // as LocalIpcServer.getConfig so `/config` and `/v3/rpc` never drift.
        return okResp(
          'OK',
          config: _controller.captureRules.toExtensionConfigPayload(),
        );

      case 'openMain':
        if (Platform.isWindows) {
          _windowChannel.invokeMethod('showFullWindow').catchError((_) {});
        }
        return okResp('APP_RUNNING', message: 'PakDM window focused');

      case 'prepareCapture':
        final key = rpc['requestId']?.toString() ?? '';
        try {
          if (await CaptureReservation.prepare(key, payload)) {
            return okResp('RESERVED', captureId: key);
          }
        } catch (_) {}
        return errResp('NOT_RESERVED', 'Browser retains this transfer.');

      case 'claimCapture':
        final key = rpc['requestId']?.toString() ?? '';
        try {
          final record = await CaptureReservation.read(key);
          if (record == null) return okResp('EXPIRED');
          final result = await _handleProtocolV3Rpc({...rpc,
            'action': 'enqueueDownload', 'payload': record});
          if (result['status'] == 'TASK_ACCEPTED') await CaptureReservation.discard(key);
          return result;
        } catch (_) {
          return errResp('CLAIM_FAILED', 'Could not reopen saved request.');
        }

      case 'cancelCapture':
      case 'getCaptureStatus':
        _prunePendingCaptures();
        final cid = (payload['captureId'] ?? '').toString().trim();
        final requestKey = payload['requestKey']?.toString() ?? cid;
        if (action == 'cancelCapture') await CaptureReservation.discard(requestKey);
        final committed = _controller.acceptedTask(requestKey);
        if (committed != null) return okResp('COMMITTED', captureId:cid, taskId:'$committed');
        final rec = _pendingCaptures[cid] ?? _pendingCaptures.values
            .where((e) => e['requestId'] == requestKey).firstOrNull;
        if (rec == null) {
          return okResp(
            'UNKNOWN_CAPTURE',
            captureId: cid,
            message: 'Capture session unknown or expired.',
          );
        }
        if (rec['status'] == 'PENDING_CAPTURE' &&
            (action == 'cancelCapture' || DateTime.now().millisecondsSinceEpoch >= (rec['expiresAt'] as int))) {
          rec['status'] = 'EXPIRED';
          _closePendingPopup(rec);
        }
        final st = (rec['status'] ?? 'DISMISSED').toString();
        final tid = rec['taskId']?.toString();
        return okResp(
          st,
          captureId: cid,
          taskId: tid,
          message: st == 'COMMITTED'
              ? 'Task persisted in PakDM.'
              : 'Capture status: $st',
        );

      case 'enqueueDownload':
        final rid = rpc['requestId']?.toString() ?? '';
        final prior = _controller.acceptedTask(rid);
        if (prior != null) return okResp('TASK_ACCEPTED', taskId:'$prior');
        _prunePendingCaptures();
        if (rid.isNotEmpty) {
          for (final kv in _pendingCaptures.entries) {
            if (kv.value['requestId'] == rid &&
                kv.value['status'] == 'PENDING_CAPTURE') {
              return okResp(
                'PENDING_CAPTURE',
                captureId: kv.key,
                message: 'Capture popup already open for this request.',
              );
            }
          }
        }
        final url = (payload['url'] ?? '').toString().trim();
        final lower = url.toLowerCase();
        if (!(lower.startsWith('http://') ||
            lower.startsWith('https://') ||
            lower.startsWith('magnet:'))) {
          return errResp(
            'UNSUPPORTED_URL',
            'Only http://, https://, and magnet: URLs are supported.',
          );
        }
        final source = (payload['source'] ?? 'toolbar').toString();
        final filename = (payload['filename'] ?? '').toString().trim();
        final pageTitle =
            (payload['pageTitle'] ?? payload['title'] ?? '').toString().trim();
        final referer = (payload['referer'] ?? '').toString().trim();
        final ua = (payload['userAgent'] ?? '').toString().trim();
        final cookies = (payload['cookies'] ?? '').toString().trim();
        final kind = (payload['kind'] ?? '').toString().trim();
        final fileSize = payload['fileSize'] is num
            ? (payload['fileSize'] as num).toInt()
            : null;

        // If the user disabled the IDM Capture Popup in Settings, durably
        // persist the task BEFORE returning TASK_ACCEPTED with a real taskId.
        if (source == 'auto_capture' && !_controller.showCapturePopup) {
          final uiId = await _controller.addDownloadDurable(
            captureKey: rid.isEmpty ? null : rid,
            url: url,
            filename: filename.isNotEmpty ? filename : null,
            referer: referer.isNotEmpty ? referer : null,
            userAgent: ua.isNotEmpty ? ua : null,
            cookies: cookies.isNotEmpty ? cookies : null,
          );
          if (uiId <= 0) {
            return errResp(
              'STORAGE_ERROR',
              _controller.lastStorageError ??
                  'PakDM could not durably save this download.',
            );
          }
          return okResp(
            'TASK_ACCEPTED',
            taskId: '$uiId',
            message: 'Persisted in PakDM download queue',
          );
        }

        // Default IDM-style behavior: open Capture Popup in PENDING_CAPTURE
        // state. Extension pauses the browser download and only cancels after
        // the user confirms AND PakDM persists a real numeric taskId.
        _prunePendingCaptures();
        final captureId =
            'cap_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(99999)}';
        _pendingCaptures[captureId] = {
          'requestId': rid,
          'expiresAt': min(DateTime.now().millisecondsSinceEpoch + 90000,
              int.tryParse('${payload['expiresAt']}') ?? DateTime.now().millisecondsSinceEpoch + 90000),
          'status': 'PENDING_CAPTURE',
          'createdAt': DateTime.now().millisecondsSinceEpoch,
        };
        final launchRes = await _handleBrowserCapture({
          'url': url,
          'captureId': captureId,
          'saveDir': _controller.defaultSaveDir,
          if (kind.isNotEmpty) 'kind': kind,
          if (filename.isNotEmpty) 'filename': filename,
          if (pageTitle.isNotEmpty) 'pageTitle': pageTitle,
          if (fileSize != null && fileSize > 0) 'fileSize': fileSize,
          if (referer.isNotEmpty) 'referer': referer,
          if (ua.isNotEmpty) 'ua': ua,
          if (cookies.isNotEmpty) 'cookies': cookies,
        });
        if (launchRes != null && launchRes['ok'] == false) {
          _markPendingCapture(captureId, 'ERROR', errorCode: 'POPUP_FAILED');
          return errResp(
            'POPUP_FAILED',
            'Could not open PakDM Capture Popup.',
          );
        }
        return okResp(
          'PENDING_CAPTURE',
          captureId: captureId,
          message: 'Awaiting user confirmation in PakDM Capture Popup',
        );

      default:
        return errResp('INVALID_REQUEST', 'Unknown action: $action');
    }
  }

  void _openPlaylistDownloaderWithUrl(
    String url, {
    bool fromShare = false,
    VoidCallback? onFlowFinished,
  }) {
    if (!mounted) return;
    setState(() {
      _shareOverlayMode = false;
      _showMobileDownloads = false;
      _openedPlaylistFromShare = fromShare;
      _playlistShareFinishCallback = onFlowFinished;
      _pendingPlaylistUrl = url.trim();
      _playlistInspectNonce++;
      _mobileTabIndex = 3;
    });
  }

  void _openMainWindowForTask(int uiId) {
    if (!mounted) return;
    if (Platform.isWindows) {
      _windowChannel.invokeMethod('showFullWindow').catchError((_) {});
    }
    if (_controller.selectedStatus != StatusFilter.all ||
        _controller.selectedCategory != DownloadCategory.all ||
        _controller.searchQuery.isNotEmpty) {
      _controller.setStatusFilter(StatusFilter.all);
      _controller.setCategory(DownloadCategory.all);
      _controller.setSearchQuery('');
    }
    _highlightTimer?.cancel();
    setState(() {
      _shareOverlayMode = false;
      _mobileTabIndex = 0;
      _showMobileDownloads = true;
      _highlightedUiId = uiId > 0 ? uiId : null;
    });
    if (uiId > 0) {
      _highlightTimer = Timer(const Duration(seconds: 5), () {
        if (mounted && _highlightedUiId == uiId) {
          setState(() => _highlightedUiId = null);
        }
      });
    }
  }

  void _scheduleProgressDialog(int uiId, {bool fromShare = false}) {
    if (!DownloadLaunchPolicy.shouldShowProgressDialogAfterStart) return;
    if (uiId <= 0 || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        DownloadProgressDialog.show(
          context,
          controller: _controller,
          uiId: uiId,
          fromShare: fromShare,
          onOpenMainWindow: _openMainWindowForTask,
        ),
      );
    });
  }

  final _playlistActions = <String, Future<bool>>{};

  Future<bool> _acceptPlaylistAction(Map<String, dynamic> payload) {
    final id = payload['requestId']?.toString() ?? '';
    final url = payload['url']?.toString().trim() ?? '';
    if (!mounted || url.isEmpty || id.length > 128) return Future.value(false);
    if (id.isEmpty) {
      _handleRemoteWindowAction(payload);
      return Future.value(true);
    }
    final prior = _playlistActions[id];
    if (prior != null) return prior;
    if (_playlistActions.length >= 64) _playlistActions.remove(_playlistActions.keys.first);
    final result = () async {
      try {
        if (Platform.isWindows) {
          await _windowChannel.invokeMethod('showFullWindow').timeout(const Duration(seconds: 2));
        }
        if (!mounted) return false;
        _openPlaylistDownloaderWithUrl(url);
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || _mobileTabIndex != 3 || _pendingPlaylistUrl != url) return false;
        final cid = payload['captureId']?.toString();
        if (cid != null && _pendingCaptures[cid]?['status'] == 'PENDING_CAPTURE') {
          _markPendingCapture(cid, 'DISMISSED');
        }
        return true;
      } catch (_) {
        return false;
      }
    }();
    _playlistActions[id] = result;
    result.then((ok) {
      if (!ok && identical(_playlistActions[id], result)) _playlistActions.remove(id);
    });
    return result;
  }

  void _handleRemoteWindowAction(Map<String, dynamic> payload) {
    final action = payload['action'] as String? ?? '';
    final uiId = (payload['uiId'] as num?)?.toInt() ?? 0;
    if (!mounted) return;
    if (action == 'capture_dismissed') {
      final cid = payload['captureId']?.toString();
      if (cid != null &&
          _pendingCaptures[cid]?['status'] == 'PENDING_CAPTURE') {
        _markPendingCapture(cid, 'DISMISSED');
      }
      return;
    }
    if (action == 'open_browser') {
      final url = (payload['url'] as String? ?? '').trim();
      if (Platform.isWindows) {
        _windowChannel.invokeMethod('showFullWindow').catchError((_) {});
      }
      if (url.isNotEmpty) {
        setState(() {
          _browserUrl = url;
          _mobileTabIndex = 1;
        });
      }
      return;
    }
    if (action == 'open_playlist') {
      final url = (payload['url'] as String? ?? '').trim();
      final captureId = (payload['captureId'] as String? ?? '').trim();
      if (captureId.isNotEmpty &&
          _pendingCaptures[captureId]?['status'] == 'PENDING_CAPTURE') {
        _markPendingCapture(captureId, 'DISMISSED');
      }
      if (Platform.isWindows) {
        _windowChannel.invokeMethod('showFullWindow').catchError((_) {});
      }
      if (url.isNotEmpty) {
        _openPlaylistDownloaderWithUrl(url);
      }
      return;
    }
    if (action == 'showMain') {
      _openMainWindowForTask(uiId);
      return;
    }
    if ((action == 'pause' || action == 'resume' || action == 'cancel') &&
        uiId > 0) {
      final idx = _controller.items.indexWhere((e) => e.uiId == uiId);
      if (idx >= 0) {
        final item = _controller.items[idx];
        if (action == 'pause') {
          _controller.pauseOrCancel(item);
        } else if (action == 'resume') {
          _controller.resumeOrRetry(item);
        } else {
          _controller.removeItem(item);
        }
      }
    } else if (action == 'addUrl') {
      final url = (payload['url'] as String? ?? '').trim();
      final name = (payload['filename'] as String? ?? '').trim();
      if (url.isNotEmpty) {
        unawaited(_controller.addDownloadDurable(
          url: url,
          filename: name.isNotEmpty ? name : null,
        ));
      }
    }
  }

  void _initClipboardWatcher() {
    _seedInitialClipboard();
    if (Platform.isWindows) {
      _clipboardTimer = Timer.periodic(
        const Duration(milliseconds: 1500),
        (_) => _checkClipboardNow(),
      );
    }
  }

  Future<void> _seedInitialClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = data?.text?.trim() ?? '';
      if (raw.isNotEmpty) {
        _lastClipboardUrl = raw;
      }
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkClipboardNow();
    }
  }

  Future<void> _checkClipboardNow() async {
    if (!_controller.clipboardAutoDetect) return;
    if (_suppressClipboardUntil != null &&
        DateTime.now().isBefore(_suppressClipboardUntil!)) {
      return;
    }
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = data?.text?.trim() ?? '';
      if (raw.isEmpty || raw == _lastClipboardUrl) return;
      final isLink = raw.startsWith('http://') ||
          raw.startsWith('https://') ||
          raw.startsWith('magnet:');
      if (!isLink || raw.contains('\n') || raw.contains(' ')) return;

      _lastClipboardUrl = raw;
      if (!mounted) return;

      final localDecision = UrlRouter.classifyLocal(raw);
      if (localDecision.kind == UrlRouteKind.socialMedia) {
        MediaDownloadDialog.show(
          context,
          controller: _controller,
          initialUrl: raw,
          onOpenPlaylistDownloader: _openPlaylistDownloaderWithUrl,
        );
      } else if (localDecision.kind == UrlRouteKind.magnetOrTorrent) {
        TorrentPickerDialog.show(
          context,
          controller: _controller,
          source: raw,
          onOpenMainWindow: _openMainWindowForTask,
        );
      } else if (localDecision.kind != UrlRouteKind.invalidInput) {
        final safeDisplay = UrlSanitizer.redactForDisplay(raw);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              behavior: SnackBarBehavior.floating,
              showCloseIcon: true,
              duration: const Duration(seconds: 6),
              content: Text(
                'Link detected: $safeDisplay',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              action: SnackBarAction(
                label: 'Download',
                onPressed: () {
                  unawaited(_routeUserInput(raw));
                },
              ),
            ),
          );
      }
    } catch (_) {}
  }

  Future<void> _initAndroidShareListener() async {
    if (!Platform.isAndroid) return;
    _shareChannel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedText' && call.arguments is String) {
        _handleSharedUrl(call.arguments as String);
      } else if (call.method == 'pauseAllDownloads') {
        _controller.stopAll();
      }
    });
    try {
      final initial =
          await _shareChannel.invokeMethod<String>('getInitialSharedText');
      if (initial != null && initial.isNotEmpty) {
        _handleSharedUrl(initial);
      }
    } catch (_) {}
  }

  Future<void> _routeUserInput(
    String rawInput, {
    bool fromShare = false,
    bool Function()? isCurrentShare,
    VoidCallback? onFlowFinished,
  }) async {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty || !mounted) {
      onFlowFinished?.call();
      return;
    }

    final decision = await UrlRouter.resolveOnSubmit(trimmed);
    // INVARIANT (#07): Re-verify this Share is still the latest after async
    // network resolution so a slow Link A never opens on top of a newer Link B.
    if (!mounted || (isCurrentShare != null && !isCurrentShare())) {
      return;
    }

    switch (decision.kind) {
      case UrlRouteKind.magnetOrTorrent:
        await TorrentPickerDialog.show(
          context,
          controller: _controller,
          source: decision.normalizedInput,
          onOpenMainWindow: _openMainWindowForTask,
        );
        onFlowFinished?.call();
      case UrlRouteKind.pixeldrain:
      case UrlRouteKind.directFile:
        await AddDownloadDialog.show(
          context,
          _controller,
          onOpenMainWindow: _openMainWindowForTask,
          onOpenPlaylistDownloader: _openPlaylistDownloaderWithUrl,
          initialUrl: decision.normalizedInput,
          initialFilename: decision.suggestedFilename,
        );
        onFlowFinished?.call();
      case UrlRouteKind.socialMedia:
      case UrlRouteKind.adaptiveStream:
        // INVARIANT (#06): Single completion path — whether the user taps
        // Cancel, presses Android Back, taps outside the dialog, or starts a
        // download, always finish the share session cleanly UNLESS the user
        // intentionally navigated into Playlist Downloader.
        var navigatedIntoApp = false;
        var flowFinished = false;
        void finishOnce() {
          if (flowFinished) return;
          flowFinished = true;
          onFlowFinished?.call();
        }
        await MediaDownloadDialog.show(
          context,
          controller: _controller,
          initialUrl: decision.resolvedUrl ?? decision.normalizedInput,
          fromShare: fromShare,
          onOpenMainWindow: (uiId) {
            navigatedIntoApp = true;
            _openMainWindowForTask(uiId);
          },
          onFlowFinished: finishOnce,
          onOpenPlaylistDownloader: (u) {
            navigatedIntoApp = true;
            _openPlaylistDownloaderWithUrl(
              u,
              fromShare: fromShare,
              onFlowFinished: finishOnce,
            );
          },
        );
        if (!navigatedIntoApp) {
          finishOnce();
        }
      case UrlRouteKind.webPage:
      case UrlRouteKind.webSearch:
        setState(() {
          _browserUrl = decision.resolvedUrl ?? decision.normalizedInput;
          _mobileTabIndex = 1;
          _showMobileDownloads = false;
          _shareOverlayMode = false;
        });
        // Intentional navigation to Built-in Browser keeps the app visible.
      case UrlRouteKind.ambiguousUrl:
        final msg = decision.errorMessage ??
            'Could not determine file type automatically.';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            action: SnackBarAction(
              label: decision.httpStatus == 405 ? 'Open Browser' : 'Add URL',
              onPressed: () {
                if (!mounted) return;
                if (decision.httpStatus == 405) {
                  setState(() {
                    _browserUrl = decision.normalizedInput;
                    _mobileTabIndex = 1;
                  });
                } else {
                  AddDownloadDialog.show(
                    context,
                    _controller,
                    onOpenMainWindow: _openMainWindowForTask,
                    onOpenPlaylistDownloader: _openPlaylistDownloaderWithUrl,
                    initialUrl: decision.normalizedInput,
                  );
                }
              },
            ),
          ),
        );
        onFlowFinished?.call();
      case UrlRouteKind.invalidInput:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(decision.errorMessage ?? 'Invalid input.'),
          ),
        );
        onFlowFinished?.call();
    }
  }

  void _handleSharedUrl(String text) {
    final match = RegExp(r'(?:https?://\S+|magnet:\?[^\s]+)').firstMatch(text);
    final url = match?.group(0);
    if (url == null || !mounted) return;
    // INVARIANT (#07): Deduplicate identical open share URLs; when a different
    // link arrives, bump `_shareSeq` and dismiss any stale dialog so the old
    // share can never overwrite or minimize the new one.
    if (_shareOverlayMode && _activeShareUrl == url) return;
    if (_shareOverlayMode && Navigator.of(context, rootNavigator: true).canPop()) {
      Navigator.of(context, rootNavigator: true).pop();
    }
    final seq = ++_shareSeq;
    _activeShareUrl = url;
    _shareOverlayMode = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || seq != _shareSeq) return;
      unawaited(_routeUserInput(
        url,
        fromShare: true,
        isCurrentShare: () => seq == _shareSeq,
        onFlowFinished: () {
          if (!mounted || seq != _shareSeq) return;
          _shareOverlayMode = false;
          _activeShareUrl = null;
          if (Platform.isAndroid) {
            _shareChannel.invokeMethod('moveTaskToBack').catchError((_) {});
          }
        },
      ));
    });
  }

  Future<Map<String, dynamic>?> _handleBrowserCapture(
      Map<String, dynamic> payload) async {
    if (payload['kind'] == 'suppress_clipboard') {
      _suppressClipboardUntil =
          DateTime.now().add(const Duration(seconds: 4));
      return {'ok': true};
    }
    final url = payload['url']?.toString() ?? '';
    final captureId = payload['captureId']?.toString();
    if (url.isEmpty || !mounted) {
      _markPendingCapture(captureId, 'DISMISSED');
      return {'ok': false, 'error': 'Empty URL or unmounted state.'};
    }
    _lastClipboardUrl = url;
    _suppressClipboardUntil = DateTime.now().add(const Duration(seconds: 4));

    if (payload['confirmed'] != true &&
        payload['kind'] == 'browser_download') {
      final fname = payload['filename']?.toString();
      final stage1 = _controller.captureRules.evaluateStage1(
        url,
        filename: fname,
      );
      final sizeBytes = (payload['totalBytes'] as num?)?.toInt();
      final stage2Ok = _controller.captureRules
          .evaluateStage2Metadata(contentLengthBytes: sizeBytes);
      if (stage1 != CaptureStage1Decision.capture || !stage2Ok) {
        _markPendingCapture(captureId, 'DISMISSED');
        return {
          'ok': false,
          'skipped': true,
          'reason': !stage2Ok ? 'below_min_size' : stage1.name,
        };
      }
    }

    // Confirmed downloads coming back from the separate popup window.
    // Persist durably BEFORE returning ok & transitioning captureId -> COMMITTED.
    if (payload['confirmed'] == true) {
      // A dropped HTTP success response must not create another task on retry.
      final prior = _pendingCaptures[captureId];
      if (prior?['status'] == 'COMMITTED' && prior?['taskId'] != null) {
        return {'ok': true, 'taskId': prior!['taskId']};
      }
      if (!_beginConfirmation(captureId)) {
        return {'ok':false,'error':'CAPTURE_EXPIRED'};
      }
      var windowHidden = false;
      if (Platform.isWindows) {
        try {
          windowHidden =
              await _windowChannel.invokeMethod<bool>('isHidden') ?? false;
        } catch (_) {}
      }
      final queueOnly = payload['queueOnly'] == true;
      final customSaveDir = payload['saveDir']?.toString();
      if (payload['kind'] == 'media_playlist' && payload['entries'] is List) {
        final rawEntries = (payload['entries'] as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        final batchKey = _pendingCaptures[captureId]?['requestId'] as String?;
        final batchRes = await _controller.addDownloadsBatchDurable(
          batchKey: batchKey,
          entries: rawEntries,
          saveDir: customSaveDir,
          startPaused: queueOnly,
        );
        if (!batchRes.ok || batchRes.acceptedIds.isEmpty) {
          _markPendingCapture(captureId, 'ERROR', errorCode: 'STORAGE_ERROR');
          return {
            'ok': false,
            'error': batchRes.error ?? 'Failed to save playlist tasks.',
          };
        }
        final firstId = batchRes.acceptedIds.first;
        _markPendingCapture(captureId, 'COMMITTED', taskId: '$firstId');
        // Never block the HTTP 200 response on the modal progress dialog so
        // the capture popup dismisses immediately (~100ms).
        if (mounted && !windowHidden && !queueOnly) {
          _scheduleProgressDialog(firstId);
        }
        return {
          'ok': true,
          'taskId': '$firstId',
          'mainWindowHidden': windowHidden,
          'acceptedCount': batchRes.acceptedIds.length,
          'failedCount': batchRes.failedIndices.length,
        };
      }

      final uiId = await _controller.addDownloadDurable(
        url: url,
        filename: payload['filename']?.toString(),
        saveDir: customSaveDir,
        captureKey: _pendingCaptures[captureId]?['requestId'] as String?,
        expectedSha256: payload['expectedSha256']?.toString(),
        usePixeldrainFastMirror: payload['usePixeldrainFastMirror'] is bool
            ? payload['usePixeldrainFastMirror'] as bool
            : null,
        audioUrl: payload['audioUrl']?.toString(),
        sourcePageUrl: payload['sourcePageUrl']?.toString(),
        ytDlpFormat: payload['ytDlpFormat']?.toString(),
        userAgent: (payload['ua'] ?? payload['userAgent'])?.toString(),
        referer: payload['referer']?.toString(),
        cookies: payload['cookies']?.toString(),
        startPaused: queueOnly,
      );
      if (uiId <= 0) {
        _markPendingCapture(captureId, 'ERROR', errorCode: 'STORAGE_ERROR');
        return {
          'ok': false,
          'error': _controller.lastStorageError ??
              'Could not persist download task.',
        };
      }
      _markPendingCapture(captureId, 'COMMITTED', taskId: '$uiId');
      // Return HTTP 200 immediately after durable commit; show progress dialog
      // asynchronously when main window is visible, or let PopupWindowApp
      // transition into its standalone progress view when hidden in tray.
      if (mounted && !windowHidden && !queueOnly) {
        _scheduleProgressDialog(uiId);
      }
      return {
        'ok': true,
        'taskId': '$uiId',
        'mainWindowHidden': windowHidden,
      };
    }

    // On Windows Desktop, open a true separate OS popup window so the main window stays full-size and usable
    if (Platform.isWindows) {
      try {
        final normalized = Map<String, dynamic>.from(payload);
        final currentFname = normalized['filename']?.toString() ?? '';
        if (currentFname.isEmpty ||
            FilenameResolver.isHashLikeWithoutExtension(currentFname)) {
          final resolved = await FilenameResolver.resolveRemoteFilename(
            url,
            currentName: currentFname.isNotEmpty ? currentFname : null,
            headers: {
              if (payload['referer']?.toString().isNotEmpty == true)
                'Referer': payload['referer'].toString(),
              if (payload['cookies']?.toString().isNotEmpty == true)
                'Cookie': payload['cookies'].toString(),
            },
          );
          if (resolved != null && resolved.isNotEmpty) {
            normalized['filename'] = resolved;
          }
        }
        normalized['saveDir'] ??= _controller.defaultSaveDir;
        if (!normalized.containsKey('kind')) {
          if (url.startsWith('magnet:') || url.toLowerCase().contains('.torrent')) {
            normalized['kind'] = 'torrent';
          } else if (MediaService.isMediaSiteUrl(url)) {
            normalized['kind'] = 'media';
          } else {
            normalized['kind'] = 'download';
          }
        }
        if (Platform.isWindows) {
          final b64 = base64UrlEncode(utf8.encode(jsonEncode(normalized)));
          final proc = await Process.start(
            Platform.resolvedExecutable,
            ['--popup', b64],
            mode: ProcessStartMode.normal,
          );
          if (captureId != null && captureId.isNotEmpty) {
            _pendingCaptures[captureId]?['proc'] = proc;
            unawaited(proc.exitCode.then((_) {
              final rec = _pendingCaptures[captureId];
              if (rec != null && identical(rec['proc'], proc)) {
                rec.remove('proc');
              }
              if (rec?['status'] == 'PENDING_CAPTURE') {
                _markPendingCapture(captureId, 'DISMISSED');
              }
            }));
          }
          return {'ok': true, 'captureId': captureId};
        }
        final popup = await WindowController.create(
          WindowConfiguration(
            arguments: jsonEncode(normalized),
            hiddenAtLaunch: false,
          ),
        );
        await popup.show();
        return {'ok': true, 'captureId': captureId};
      } catch (_) {
        // Fall back to in-app dialog if multi-window creation fails
      }
    }

    if (!mounted) {
      _markPendingCapture(captureId, 'DISMISSED');
      return {'ok': false};
    }
    if (payload['kind'] == 'media' || MediaService.isMediaSiteUrl(url)) {
      await MediaDownloadDialog.show(
        context,
        controller: _controller,
        initialUrl: url,
        onOpenPlaylistDownloader: _openPlaylistDownloaderWithUrl,
      );
      if (_pendingCaptures[captureId]?['status'] == 'PENDING_CAPTURE') {
        _markPendingCapture(captureId, 'DISMISSED');
      }
      return {'ok': true};
    } else {
      if (!_beginConfirmation(captureId)) return {'ok':false,'error':'CAPTURE_EXPIRED'};
      final uiId = await _controller.addDownloadDurable(
        captureKey: _pendingCaptures[captureId]?['requestId'] as String?,
        url: url,
        filename: payload['filename']?.toString(),
        audioUrl: payload['audioUrl']?.toString(),
        sourcePageUrl: payload['sourcePageUrl']?.toString(),
        ytDlpFormat: payload['ytDlpFormat']?.toString(),
        userAgent: (payload['ua'] ?? payload['userAgent'])?.toString(),
        referer: payload['referer']?.toString(),
        cookies: payload['cookies']?.toString(),
      );
      if (uiId > 0) {
        _markPendingCapture(captureId, 'COMMITTED', taskId: '$uiId');
        if (mounted) {
          _scheduleProgressDialog(uiId);
        }
        return {'ok': true, 'taskId': '$uiId'};
      }
      _markPendingCapture(captureId, 'ERROR', errorCode: 'STORAGE_ERROR');
      return {'ok': false, 'error': 'Could not persist download.'};
    }
  }

  Future<void> _expandToFullWindow() async {
    setState(() => _compactPopupMode = false);
    if (Platform.isWindows) {
      try {
        await _windowChannel.invokeMethod('showFullWindow');
      } catch (_) {}
    }
  }

  Future<void> _hideBackToTray() async {
    setState(() => _compactPopupMode = false);
    if (Platform.isWindows) {
      try {
        await _windowChannel.invokeMethod('hideToTray');
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clipboardTimer?.cancel();
    _highlightTimer?.cancel();
    _homeQuickUrlCtrl.dispose();
    _ipc.stop();
    _extensionConnected.dispose();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _checkUpdatesSilently() async {
    if (!AppProfile.allowLiveOtaUpdates) return;
    try {
      final update = await UpdateService.checkForUpdate();
      if (update != null && mounted) {
        await UpdateDialog.show(context, update);
      }
    } catch (_) {}
  }

  Future<void> _checkUpdatesManually() async {
    if (!AppProfile.allowLiveOtaUpdates) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Live OTA updates are disabled in isolated ${AppProfile.profileTag} mode.',
            ),
          ),
        );
      }
      return;
    }
    setState(() => _checkingUpdate = true);
    try {
      final update = await UpdateService.checkForUpdate();
      if (!mounted) return;
      if (update != null) {
        await UpdateDialog.show(context, update);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('You are on the latest version.')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not check for updates: $e')),
      );
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  Future<void> _openItem(DownloadItem item) async {
    final path =
        item.finalPath ?? '${item.saveDir}${Platform.pathSeparator}${item.filename}';
    if (await File(path).exists()) {
      if (item.taskKind == TaskKind.bundle) {
        setState(() {
          _browserUrl = Uri.file(path).toString();
          _mobileTabIndex = 1;
        });
        return;
      }
      await OpenFilex.open(path);
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('File not found: $path')),
      );
    }
  }

  Future<void> _openContainingFolder(DownloadItem item) async {
    final rawPath =
        item.finalPath ?? '${item.saveDir}${Platform.pathSeparator}${item.filename}';
    try {
      if (Platform.isWindows) {
        final winPath = rawPath.replaceAll('/', '\\');
        final winDir = item.saveDir.replaceAll('/', '\\');
        if (await File(winPath).exists()) {
          await Process.run('explorer.exe', ['/select,', winPath]);
        } else {
          await Process.run('explorer.exe', [winDir]);
        }
      } else {
        await OpenFilex.open(item.saveDir);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Saved in: ${item.saveDir}')),
        );
      }
    }
  }

  void _cycleSpeedLimit() {
    final next = switch (_controller.globalSpeedLimitKbps) {
      0 => 1024,
      1024 => 512,
      512 => 256,
      _ => 0,
    };
    _controller.updateSettings(
      maxConnections: _controller.defaultMaxConnections,
      globalLimitKbps: next,
      saveDir: _controller.defaultSaveDir,
    );
  }

  void _viewAndHighlightDownload(int uiId) {
    if (!mounted) return;
    _highlightTimer?.cancel();
    setState(() {
      _mobileTabIndex = 0;
      _showMobileDownloads = true;
      _highlightedUiId = uiId;
    });
    _highlightTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _highlightedUiId = null);
    });
  }

  Future<void> _startAddressRefreshFor(DownloadItem item) async {
    if (!AddressRefreshCoordinator.isEligibleForRefresh(
      item,
      featureEnabled: _controller.enableAddressRefresh,
    )) {
      return;
    }
    final coord = AddressRefreshCoordinator.shared;
    if (coord.hasActiveSession && coord.activeSession?.taskUuid != item.taskUuid) {
      final replace = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Replace Active Address Refresh?'),
          content: Text(
            'An address refresh is already active for "${coord.activeSession?.filename}". '
            'Cancel it and start refreshing "${item.filename}" instead?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Keep Current'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Switch'),
            ),
          ],
        ),
      );
      if (replace != true || !mounted) return;
    }

    if (item.status == DownloadItemStatus.running) {
      final pauseOk = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Pause Download to Refresh Address?'),
          content: Text(
            '"${item.filename}" is currently running. Pause cleanly and preserve saved bytes before opening Refresh download address?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Keep Running'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Pause & Refresh'),
            ),
          ],
        ),
      );
      if (pauseOk != true || !mounted) return;
      final stillNeedsRefresh = await _controller.pauseForAddressRefresh(item);
      if (!mounted) return;
      if (!stillNeedsRefresh) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('"${item.filename}" already completed!')),
        );
        return;
      }
    }

    final session = coord.startSession(item);
    if (session.currentTargetPage != null && session.currentTargetPage!.isNotEmpty) {
      setState(() {
        _mobileTabIndex = 1;
      });
    } else {
      await _showAddressRefreshSheet(session: session, item: item);
    }
  }

  Future<void> _handleRecoveryCandidate(
    AddressRefreshSession session,
    CandidateCapture candidate,
  ) async {
    final item = _controller.findByTaskUuid(session.taskUuid);
    final coord = AddressRefreshCoordinator.shared;
    if (item == null || !coord.isSessionValid(session.sessionToken, currentItem: item)) {
      coord.cancelSession();
      return;
    }

    final suspectedSingleUse =
        UrlRouter.classifyLocal(candidate.url).isSuspectedSingleUse;
    final res = await _controller.probeRefreshCandidate(
      item: item,
      candidateUrl: candidate.url,
      userAgent: candidate.userAgent,
      referer: candidate.scopedReferer,
      cookies: candidate.cookies,
      suspectedSingleUse: suspectedSingleUse,
    );
    if (!mounted) {
      final hid = (res['decision'] as Map?)?['held_stream_id'] as int?;
      _controller.dropHeldCandidateStream(hid);
      return;
    }

    final decision = res['decision'] as Map<String, dynamic>?;
    final kind = decision?['decision']?.toString();
    final hid = (decision?['held_stream_id'] as num?)?.toInt();

    if (res['ok'] == true && kind == 'safe_auto_resume') {
      final committed = await _controller.commitVerifiedRefreshAddress(
        sessionToken: session.sessionToken,
        item: item,
        newUrl: candidate.url,
        userAgent: candidate.userAgent,
        referer: candidate.scopedReferer,
        cookies: candidate.cookies,
        newValidator: decision?['validator']?.toString(),
        heldStreamId: hid,
      );
      if (!mounted) return;
      if (committed) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 6),
            content: Text(
              'Address refreshed! Resuming "${item.filename}" from ${DownloadItem.formatBytes(item.downloadedBytes)}.',
            ),
            action: SnackBarAction(
              label: 'View download',
              onPressed: () => _viewAndHighlightDownload(item.uiId),
            ),
          ),
        );
        return;
      }
    }

    _controller.dropHeldCandidateStream(hid);
    coord.markNeedsDecision(
      session.sessionToken,
      (decision?['reason'] ?? res['error'] ?? 'Could not verify replacement link.')
          .toString(),
    );
    await _showAddressRefreshSheet(
      session: session,
      item: item,
      candidate: candidate,
      probeResult: res,
    );
  }

  Future<void> _showAddressRefreshSheet({
    required AddressRefreshSession session,
    required DownloadItem item,
    CandidateCapture? candidate,
    Map<String, dynamic>? probeResult,
  }) async {
    await AddressRefreshDialog.show(
      context,
      controller: _controller,
      item: item,
      session: session,
      candidate: candidate,
      probeResult: probeResult,
      onChooseAnotherLink: () {
        AddressRefreshCoordinator.shared.returnToBrowsing(session.sessionToken);
        if (mounted) {
          setState(() => _mobileTabIndex = 1);
        }
      },
      onSubmitPastedUrl: (pastedUrl) async {
        final manualCand = CandidateCapture(
          sessionToken: session.sessionToken,
          tabId: session.recoveryTabId ?? -1,
          url: pastedUrl,
          userAgent: item.userAgent,
        );
        AddressRefreshCoordinator.shared.returnToBrowsing(session.sessionToken);
        if (AddressRefreshCoordinator.shared.beginVerifyingCandidate(manualCand)) {
          await _handleRecoveryCandidate(session, manualCand);
        }
      },
      onResumed: _viewAndHighlightDownload,
    );
  }

  Future<void> _resumeRow(DownloadItem item) async {
    if (item.recoveryState != 'media_restart_confirm') {
      _controller.resumeOrRetry(item);
      return;
    }
    final restart = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Restart this download?'),
        content: const Text('The saved part cannot be safely continued. Restart discards this partial download only.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep paused')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Restart')),
        ],
      ),
    );
    if (restart == true && mounted) await _controller.restartConfirmed(item);
  }

  Future<void> _promptRemoveItem(DownloadItem item) async {
    if (!_controller.confirmDelete && item.downloadedBytes == 0) {
      _controller.removeItem(item);
      return;
    }
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove Download'),
        content: Text(
          'Choose how to remove "${item.filename}" '
          '(${DownloadItem.formatBytes(item.downloadedBytes)} saved).',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          OutlinedButton(
            onPressed: () => Navigator.of(ctx).pop('list'),
            child: const Text('Remove from list'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop('disk'),
            child: const Text('Delete file from disk'),
          ),
        ],
      ),
    );
    if (choice == 'list') {
      _controller.removeItem(item, deleteFileFromDisk: false);
    } else if (choice == 'disk') {
      _controller.removeItem(item, deleteFileFromDisk: true);
    }
  }

  Future<void> _promptConfirmDeleteFile(DownloadItem item) async {
    final targetPath = item.taskKind == TaskKind.bundle
        ? (item.bundleDir ?? item.finalPath ?? item.saveDir)
        : (item.finalPath ??
            '${item.saveDir}${Platform.pathSeparator}${item.lockedFilename ?? item.filename}');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete File From Disk?'),
        content: Text(
          'This will permanently remove "${item.filename}" '
          '(${DownloadItem.formatBytes(item.downloadedBytes)}) from:\n$targetPath',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete from disk'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      _controller.removeItem(item, deleteFileFromDisk: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        if (_compactPopupMode) {
          return Scaffold(
            appBar: AppBar(
              title: const Text('Pak Download Popup', style: TextStyle(fontSize: 15)),
              actions: [
                TextButton.icon(
                  onPressed: _expandToFullWindow,
                  icon: const Icon(Icons.open_in_full, size: 16),
                  label: const Text('Full Window'),
                ),
                IconButton(
                  tooltip: 'Hide to Tray',
                  onPressed: _hideBackToTray,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.downloading_rounded, size: 48),
                    const SizedBox(height: 12),
                    Text(
                      'Active: ${_controller.activeCount}  •  Completed: ${_controller.completedCount}',
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      children: [
                        FilledButton.icon(
                          onPressed: () => AddDownloadDialog.show(
                            context,
                            _controller,
                            onOpenMainWindow: _openMainWindowForTask,
                            onOpenPlaylistDownloader:
                                _openPlaylistDownloaderWithUrl,
                          ),
                          icon: const Icon(Icons.add),
                          label: const Text('Add URL'),
                        ),
                        OutlinedButton(
                          onPressed: _expandToFullWindow,
                          child: const Text('Open Main App'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        final screenWidth = MediaQuery.of(context).size.width;
        final isWide = screenWidth >= 760;
        final showFullTitle = screenWidth >= 1120;
        final showNavLabels = screenWidth >= 960;
        final showInlineTools = screenWidth >= 1200;
        // INVARIANT (#08 & #09): Never replace the root Scaffold/IndexedStack
        // with a black "Preparing download..." screen on Android Share — keeping
        // the live widget tree preserves open Built-in Browser tabs & state.
        final items = _controller.items;
        final limitLabel = _controller.globalSpeedLimitKbps == 0
            ? 'Speed: Max'
            : 'Limit: ${_controller.globalSpeedLimitKbps} KB/s';
        final categoryCounts = {
          for (final c in DownloadCategory.values)
            c: _controller.countForCategory(c),
        };

        void openAbout() {
          DeveloperAboutDialog.show(
            context,
            nativeEngineLoaded: _controller.engineReady,
            onCheckUpdates: _checkUpdatesManually,
            onOpenSetupGuide: _openWelcomeGuide,
          );
        }

        return CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            const SingleActivator(LogicalKeyboardKey.keyN, control: true): () =>
                AddDownloadDialog.show(
                  context,
                  _controller,
                  onOpenMainWindow: _openMainWindowForTask,
                  onOpenPlaylistDownloader: _openPlaylistDownloaderWithUrl,
                ),
            const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
                _desktopSearchFocus.requestFocus(),
          },
          child: Scaffold(
          drawer: isWide
              ? null
              : Drawer(
                  child: SafeArea(
                    child: AppSidebar(
                      selectedCategory: _controller.selectedCategory,
                      onSelectCategory: (c) {
                        _controller.setCategory(c);
                        Navigator.of(context).pop();
                      },
                      categoryCounts: categoryCounts,
                      onOpenMediaDownloader: () {
                        Navigator.of(context).pop();
                        setState(() => _mobileTabIndex = 3);
                      },
                      onOpenTorrentDownloader: () {
                        Navigator.of(context).pop();
                        setState(() => _mobileTabIndex = 4);
                      },
                      onOpenBrowser: () {
                        Navigator.of(context).pop();
                        setState(() => _mobileTabIndex = 1);
                      },
                      onOpenImportExport: () {
                        Navigator.of(context).pop();
                        ImportExportDialog.show(context, _controller);
                      },
                      onOpenBatchWildcard: () {
                        Navigator.of(context).pop();
                        BatchGrabberDialog.show(context, _controller);
                      },
                      onOpenScheduler: () {
                        Navigator.of(context).pop();
                        SchedulerDialog.show(context, _controller);
                      },
                      onCycleSpeed: _cycleSpeedLimit,
                      speedLabel: limitLabel,
                      schedulerEnabled: _controller.schedulerEnabled,
                      isBrowserSelected: _mobileTabIndex == 1,
                      isPlaylistSelected: _mobileTabIndex == 3,
                      isTorrentSelected: _mobileTabIndex == 4,
                      onOpenSniffer: () {
                        Navigator.of(context).pop();
                        MiniBrowserDialog.show(context, _controller);
                      },
                      onOpenSettings: () {
                        Navigator.of(context).pop();
                        setState(() => _mobileTabIndex = 2);
                      },
                      onOpenAbout: () {
                        Navigator.of(context).pop();
                        openAbout();
                      },
                    ),
                  ),
                ),
          appBar: AppBar(
            leading: isWide
                ? IconButton(
                    tooltip: _sidebarCompact
                        ? 'Expand Sidebar'
                        : 'Collapse Sidebar',
                    onPressed: () =>
                        setState(() => _sidebarCompact = !_sidebarCompact),
                    icon: Icon(
                      _sidebarCompact ? Icons.menu_open : Icons.menu_rounded,
                    ),
                  )
                : (_mobileTabIndex == 0 && _showMobileDownloads)
                    ? IconButton(
                        tooltip: 'Back to Home',
                        onPressed: () =>
                            setState(() => _showMobileDownloads = false),
                        icon: const Icon(Icons.arrow_back_rounded),
                      )
                    : null,
            title: Text(
              isWide
                  ? (showFullTitle ? 'PakDM - Pak Download Manager' : 'PakDM')
                  : (_mobileTabIndex == 0 && _showMobileDownloads)
                      ? 'Downloads'
                      : const [
                          'Home',
                          'Browser',
                          'Settings',
                          'Playlist Downloader',
                          'Torrent Downloader',
                        ][_mobileTabIndex.clamp(0, 4)],
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            actions: [
              if (_controller.totalSpeedBps > 0)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 136),
                    child: Chip(
                      visualDensity: VisualDensity.compact,
                      avatar: const Icon(Icons.speed, size: 16),
                      label: Text(
                        '${DownloadItem.formatBytes(_controller.totalSpeedBps)}/s',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ),
              if (isWide) ...[
                if (showNavLabels) ...[
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: FilledButton.tonalIcon(
                      onPressed: () => setState(() {
                        _mobileTabIndex = 0;
                        _showMobileDownloads = false;
                      }),
                      icon: const Icon(Icons.home_rounded, size: 18),
                      label: const Text('Home'),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: FilledButton.tonalIcon(
                      onPressed: () => setState(() {
                        _mobileTabIndex = 0;
                        _showMobileDownloads = true;
                      }),
                      icon: Badge(
                        isLabelVisible: _controller.activeCount > 0,
                        label: Text('${_controller.activeCount}'),
                        child: const Icon(Icons.download_rounded, size: 18),
                      ),
                      label: Text('Downloads (${_controller.items.length})'),
                    ),
                  ),
                ] else ...[
                  IconButton(
                    tooltip: 'Home',
                    onPressed: () => setState(() {
                      _mobileTabIndex = 0;
                      _showMobileDownloads = false;
                    }),
                    icon: const Icon(Icons.home_rounded),
                  ),
                  IconButton(
                    tooltip: 'Downloads (${_controller.items.length})',
                    onPressed: () => setState(() {
                      _mobileTabIndex = 0;
                      _showMobileDownloads = true;
                    }),
                    icon: Badge(
                      isLabelVisible: _controller.activeCount > 0,
                      label: Text('${_controller.activeCount}'),
                      child: const Icon(Icons.download_rounded),
                    ),
                  ),
                ],
              ],
              if (!isWide)
                IconButton(
                  tooltip: 'Downloads',
                  onPressed: () => setState(() {
                    if (_mobileTabIndex == 0) {
                      _showMobileDownloads = !_showMobileDownloads;
                    } else {
                      _mobileTabIndex = 0;
                      _showMobileDownloads = true;
                    }
                  }),
                  icon: Badge(
                    isLabelVisible: _controller.activeCount > 0,
                    label: Text('${_controller.activeCount}'),
                    child: Icon(
                      (_mobileTabIndex == 0 && _showMobileDownloads)
                          ? Icons.download_done_rounded
                          : Icons.download_rounded,
                    ),
                  ),
                ),
              if (isWide && showInlineTools) ...[
                IconButton(
                  tooltip: 'Start Guide & Browser Extension Setup',
                  onPressed: _openWelcomeGuide,
                  icon: const Icon(Icons.extension_rounded),
                ),
                IconButton(
                  tooltip: 'Check for updates',
                  onPressed: _checkingUpdate ? null : _checkUpdatesManually,
                  icon: _checkingUpdate
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.system_update_alt),
                ),
              ] else if (isWide) ...[
                PopupMenuButton<String>(
                  tooltip: 'Tools & More',
                  icon: const Icon(Icons.apps_rounded),
                  onSelected: (choice) {
                    switch (choice) {
                      case 'guide':
                        _openWelcomeGuide();
                      case 'updates':
                        if (!_checkingUpdate) _checkUpdatesManually();
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: 'guide',
                      child: Text('Start Guide & Browser Extension'),
                    ),
                    const PopupMenuItem(
                      value: 'updates',
                      child: Text('Check for Updates'),
                    ),
                  ],
                ),
              ],
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: IconButton.filledTonal(
                  tooltip: 'App Info & Developer Credits',
                  onPressed: openAbout,
                  icon: const Icon(Icons.info_outline_rounded),
                ),
              ),
            ],
          ),
          body: Row(
            children: [
              if (isWide)
                AppSidebar(
                  compact: _sidebarCompact,
                  selectedCategory: _controller.selectedCategory,
                  onSelectCategory: (cat) {
                    _controller.setCategory(cat);
                    setState(() {
                      _mobileTabIndex = 0;
                      _showMobileDownloads = true;
                    });
                  },
                  categoryCounts: categoryCounts,
                  onOpenMediaDownloader: () => setState(() => _mobileTabIndex = 3),
                  onOpenTorrentDownloader: () =>
                      setState(() => _mobileTabIndex = 4),
                  onOpenBrowser: () => setState(() => _mobileTabIndex = 1),
                  onOpenImportExport: () =>
                      ImportExportDialog.show(context, _controller),
                  onOpenBatchWildcard: () =>
                      BatchGrabberDialog.show(context, _controller),
                  onOpenScheduler: () =>
                      SchedulerDialog.show(context, _controller),
                  onCycleSpeed: _cycleSpeedLimit,
                  speedLabel: limitLabel,
                  schedulerEnabled: _controller.schedulerEnabled,
                  isBrowserSelected: _mobileTabIndex == 1,
                  isPlaylistSelected: _mobileTabIndex == 3,
                  isTorrentSelected: _mobileTabIndex == 4,
                  onOpenSniffer: () =>
                      MiniBrowserDialog.show(context, _controller),
                  onOpenSettings: () => setState(() => _mobileTabIndex = 2),
                  onOpenAbout: openAbout,
                ),
              Expanded(
                child: IndexedStack(
                  index: _mobileTabIndex.clamp(0, 4),
                  children: [
                    Column(
                      children: [
                        if (!_showMobileDownloads)
                          Expanded(
                            child: Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 560),
                                child: SingleChildScrollView(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 20, vertical: 24),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.all(16),
                                      decoration: BoxDecoration(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primaryContainer,
                                        shape: BoxShape.circle,
                                      ),
                                      child: Icon(
                                        Icons.download_for_offline_rounded,
                                        size: 48,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .onPrimaryContainer,
                                      ),
                                    ),
                                    const SizedBox(height: 14),
                                    Text(
                                      'Pak Download Manager',
                                      style: Theme.of(context)
                                          .textTheme
                                          .headlineSmall
                                          ?.copyWith(
                                              fontWeight: FontWeight.bold),
                                      textAlign: TextAlign.center,
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      'Paste any video or file link, or search the web',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyMedium
                                          ?.copyWith(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .onSurfaceVariant,
                                          ),
                                      textAlign: TextAlign.center,
                                    ),
                                    const SizedBox(height: 22),
                                    TextField(
                                      controller: _homeQuickUrlCtrl,
                                      decoration: InputDecoration(
                                        hintText:
                                            'Search or paste URL to download...',
                                        prefixIcon: const Icon(Icons.search),
                                        suffixIcon: IconButton(
                                          tooltip: 'Paste & Check',
                                          icon: const Icon(
                                              Icons.content_paste_rounded),
                                          onPressed: () async {
                                            final data = await Clipboard.getData(
                                                Clipboard.kTextPlain);
                                            final text =
                                                data?.text?.trim() ?? '';
                                            if (text.isNotEmpty) {
                                              _homeQuickUrlCtrl.text = text;
                                            }
                                          },
                                        ),
                                        border: OutlineInputBorder(
                                          borderRadius:
                                              BorderRadius.circular(28),
                                        ),
                                      ),
                                      onSubmitted: (v) {
                                        final t = v.trim();
                                        if (t.isEmpty) return;
                                        unawaited(_routeUserInput(t));
                                      },
                                    ),
                                    ValueListenableBuilder<TextEditingValue>(
                                      valueListenable: _homeQuickUrlCtrl,
                                      builder: (context, val, _) {
                                        final txt = val.text.trim();
                                        if (txt.isEmpty) {
                                          return const SizedBox.shrink();
                                        }
                                        final routed = UrlRouter.classifyLocal(txt);
                                        final icon = switch (routed.kind) {
                                          UrlRouteKind.directFile ||
                                          UrlRouteKind.pixeldrain =>
                                            Icons.file_download_outlined,
                                          UrlRouteKind.magnetOrTorrent =>
                                            Icons.hub_outlined,
                                          UrlRouteKind.socialMedia ||
                                          UrlRouteKind.adaptiveStream =>
                                            routed.isPlaylist
                                                ? Icons.playlist_play_rounded
                                                : Icons.smart_display_outlined,
                                          UrlRouteKind.webPage ||
                                          UrlRouteKind.ambiguousUrl =>
                                            Icons.public_rounded,
                                          UrlRouteKind.webSearch =>
                                            Icons.search_rounded,
                                          UrlRouteKind.invalidInput =>
                                            Icons.block_rounded,
                                        };
                                        return Padding(
                                          padding: const EdgeInsets.only(top: 8),
                                          child: Chip(
                                            visualDensity: VisualDensity.compact,
                                            avatar: Icon(icon, size: 16),
                                            label: Text(
                                              routed.hintLabel,
                                              style: const TextStyle(fontSize: 12),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                    const SizedBox(height: 12),
                                    Wrap(
                                      spacing: 10,
                                      runSpacing: 10,
                                      alignment: WrapAlignment.center,
                                      children: [
                                        FilledButton.icon(
                                          onPressed: () =>
                                              AddDownloadDialog.show(
                                            context,
                                            _controller,
                                            onOpenMainWindow:
                                                _openMainWindowForTask,
                                            onOpenPlaylistDownloader:
                                                _openPlaylistDownloaderWithUrl,
                                          ),
                                          icon: const Icon(Icons.add, size: 18),
                                          label: const Text('Add URL'),
                                        ),
                                        FilledButton.tonalIcon(
                                          onPressed: () => setState(() {
                                            _showMobileDownloads = true;
                                          }),
                                          icon: const Icon(
                                              Icons.download_rounded,
                                              size: 18),
                                          label: Text(
                                            'Downloads (${_controller.items.length})',
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 22),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      alignment: WrapAlignment.center,
                                      children: [
                                        for (final (name, url) in const [
                                          ('YouTube', 'https://m.youtube.com'),
                                          (
                                            'Instagram',
                                            'https://www.instagram.com'
                                          ),
                                          ('TikTok', 'https://www.tiktok.com'),
                                          (
                                            'Facebook',
                                            'https://m.facebook.com'
                                          ),
                                          ('X', 'https://x.com'),
                                        ])
                                          ActionChip(
                                            avatar: const Icon(
                                                Icons.public_rounded,
                                                size: 16),
                                            label: Text(name),
                                            onPressed: () => setState(() {
                                              _browserUrl = url;
                                              _mobileTabIndex = 1;
                                            }),
                                          ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        )
                        else ...[
                    // Action Toolbar
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      child: Row(
                        children: [
                          FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 8),
                            ),
                            onPressed: _controller.startAll,
                            icon: const Icon(Icons.play_arrow_rounded, size: 16),
                            label: const Text('Resume All',
                                style: TextStyle(fontSize: 12.5)),
                          ),
                          const SizedBox(width: 6),
                          FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 8),
                            ),
                            onPressed: _controller.stopAll,
                            icon: const Icon(Icons.pause_rounded, size: 16),
                            label: const Text('Pause All',
                                style: TextStyle(fontSize: 12.5)),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 8),
                            ),
                            onPressed: _controller.failedCount == 0
                                ? null
                                : () async {
                                    final failed = _controller.items
                                        .where((i) =>
                                            i.status ==
                                            DownloadItemStatus.failed)
                                        .toList();
                                    final selectedIds =
                                        failed.map((e) => e.uiId).toSet();
                                    final choice = await showDialog<String>(
                                      context: context,
                                      builder: (ctx) => StatefulBuilder(
                                        builder: (ctx, setDlg) => AlertDialog(
                                          title: Text(
                                            'Retry Failed (${failed.length})',
                                          ),
                                          content: SizedBox(
                                            width: 480,
                                            height: 300,
                                            child: Column(
                                              children: [
                                                Row(
                                                  children: [
                                                    TextButton(
                                                      onPressed: () => setDlg(
                                                        () => selectedIds.addAll(
                                                          failed.map(
                                                            (e) => e.uiId,
                                                          ),
                                                        ),
                                                      ),
                                                      child: const Text(
                                                        'Select All',
                                                      ),
                                                    ),
                                                    TextButton(
                                                      onPressed: () => setDlg(
                                                        selectedIds.clear,
                                                      ),
                                                      child: const Text(
                                                        'Deselect All',
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                                Expanded(
                                                  child: ListView.builder(
                                                    itemCount: failed.length,
                                                    itemBuilder: (_, idx) {
                                                      final f = failed[idx];
                                                      final checked =
                                                          selectedIds.contains(
                                                        f.uiId,
                                                      );
                                                      return CheckboxListTile(
                                                        dense: true,
                                                        value: checked,
                                                        title: Text(
                                                          f.filename,
                                                          maxLines: 1,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                        ),
                                                        subtitle: Text(
                                                          f.error ?? 'Failed',
                                                          maxLines: 1,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                        ),
                                                        onChanged: (v) =>
                                                            setDlg(() {
                                                          if (v == true) {
                                                            selectedIds
                                                                .add(f.uiId);
                                                          } else {
                                                            selectedIds
                                                                .remove(f.uiId);
                                                          }
                                                        }),
                                                      );
                                                    },
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.of(ctx).pop(),
                                              child: const Text('Cancel'),
                                            ),
                                            OutlinedButton(
                                              onPressed: selectedIds.isEmpty
                                                  ? null
                                                  : () => Navigator.of(ctx)
                                                      .pop('selected'),
                                              child: Text(
                                                'Retry Selected (${selectedIds.length})',
                                              ),
                                            ),
                                            FilledButton(
                                              onPressed: () =>
                                                  Navigator.of(ctx).pop('all'),
                                              child: const Text('Retry All'),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                    if (choice == 'all') {
                                      _controller.retryFailedItems();
                                    } else if (choice == 'selected') {
                                      final chosen = failed
                                          .where(
                                            (e) => selectedIds.contains(e.uiId),
                                          )
                                          .toList();
                                      _controller.retryFailedItems(chosen);
                                    }
                                  },
                            icon: const Icon(Icons.refresh_rounded, size: 15),
                            label: Text(
                              'Retry Failed (${_controller.failedCount})',
                              style: const TextStyle(fontSize: 12.5),
                            ),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 8),
                            ),
                            onPressed: () async {
                              final completedCount = _controller.items
                                  .where((i) =>
                                      i.status == DownloadItemStatus.completed)
                                  .length;
                              if (completedCount == 0) return;
                              var deleteFiles = false;
                              final ok = await showDialog<bool>(
                                context: context,
                                builder: (ctx) => StatefulBuilder(
                                  builder: (ctx, setDlg) => AlertDialog(
                                    title: const Text('Delete Completed?'),
                                    content: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Clear $completedCount completed item(s) from history?',
                                        ),
                                        const SizedBox(height: 8),
                                        CheckboxListTile(
                                          contentPadding: EdgeInsets.zero,
                                          dense: true,
                                          value: deleteFiles,
                                          title: const Text(
                                            'Also delete completed files from disk',
                                          ),
                                          onChanged: (v) => setDlg(
                                            () => deleteFiles = v == true,
                                          ),
                                        ),
                                      ],
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(ctx).pop(false),
                                        child: const Text('Cancel'),
                                      ),
                                      FilledButton(
                                        onPressed: () =>
                                            Navigator.of(ctx).pop(true),
                                        child: const Text('Clear'),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                              if (ok == true) {
                                if (deleteFiles) {
                                  _controller.deleteCompleted(deleteFiles: true);
                                } else {
                                  _controller.clearCompleted();
                                }
                              }
                            },
                            icon: const Icon(Icons.cleaning_services_outlined,
                                size: 15),
                            label: const Text('Delete Completed',
                                style: TextStyle(fontSize: 12.5)),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 8),
                            ),
                            onPressed: _controller.items.isEmpty
                                ? null
                                : () async {
                                    final count = _controller.items.length;
                                    var deleteFiles = false;
                                    final ok = await showDialog<bool>(
                                      context: context,
                                      builder: (ctx) => StatefulBuilder(
                                        builder: (ctx, setDlg) => AlertDialog(
                                          title: const Text('Delete All Downloads?'),
                                          content: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                'Remove all $count task(s) from the list?',
                                              ),
                                              const SizedBox(height: 8),
                                              CheckboxListTile(
                                                contentPadding: EdgeInsets.zero,
                                                dense: true,
                                                value: deleteFiles,
                                                title: const Text(
                                                  'Also delete files from disk',
                                                ),
                                                onChanged: (v) => setDlg(
                                                  () => deleteFiles = v == true,
                                                ),
                                              ),
                                            ],
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.of(ctx).pop(false),
                                              child: const Text('Cancel'),
                                            ),
                                            FilledButton(
                                              onPressed: () =>
                                                  Navigator.of(ctx).pop(true),
                                              child: const Text('Delete All'),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                    if (ok == true) {
                                      _controller.deleteAll(
                                        deleteFiles: deleteFiles,
                                      );
                                    }
                                  },
                            icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                            label: const Text('Delete All'),
                          ),
                        ],
                      ),
                    ),
                    // Compact Search + Status & Category Filters
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: TextField(
                              focusNode: _desktopSearchFocus,
                              onChanged: _controller.setSearchQuery,
                              decoration: InputDecoration(
                                hintText: 'Filter downloads...',
                                prefixIcon: const Icon(Icons.filter_list, size: 18),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          PopupMenuButton<StatusFilter>(
                            tooltip: 'Filter by Status',
                            initialValue: _controller.selectedStatus,
                            onSelected: _controller.setStatusFilter,
                            itemBuilder: (_) => StatusFilter.values
                                .map((f) => PopupMenuItem(
                                      value: f,
                                      child: Text(f.label),
                                    ))
                                .toList(),
                            child: Chip(
                              avatar: const Icon(Icons.tune, size: 16),
                              label: Text(_controller.selectedStatus.label),
                            ),
                          ),
                          if (!isWide) ...[
                            const SizedBox(width: 4),
                            PopupMenuButton<DownloadCategory>(
                              tooltip: 'Filter by Category',
                              initialValue: _controller.selectedCategory,
                              onSelected: _controller.setCategory,
                              itemBuilder: (_) => DownloadCategory.values
                                  .map((c) => PopupMenuItem(
                                        value: c,
                                        child: Text(c.label),
                                      ))
                                  .toList(),
                              child: Chip(
                                avatar: const Icon(Icons.category_outlined, size: 16),
                                label: Text(_controller.selectedCategory.label),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    Expanded(
                      child: items.isEmpty
                          ? _EmptyState(
                              engineReady: _controller.engineReady,
                              onAdd: () => AddDownloadDialog.show(
                                context,
                                _controller,
                                onOpenMainWindow: _openMainWindowForTask,
                                onOpenPlaylistDownloader:
                                    _openPlaylistDownloaderWithUrl,
                              ),
                            )
                          : isWide
                              ? _DesktopDownloadTable(
                                  items: items,
                                              highlightedUiId: _highlightedUiId,
                                  onPause: _controller.pauseOrCancel,
                                  onResume: (item) {
                                    final mediaPage = item.sourcePageUrl ??
                                        ((item.referer != null &&
                                                MediaService.isMediaSiteUrl(
                                                    item.referer!))
                                            ? item.referer
                                            : (MediaService.isMediaSiteUrl(
                                                    item.url)
                                                ? item.url
                                                : null));
                                    if (item.status ==
                                            DownloadItemStatus.failed &&
                                        mediaPage != null &&
                                        mediaPage.isNotEmpty) {
                                      MediaDownloadDialog.show(
                                        context,
                                        controller: _controller,
                                        initialUrl: mediaPage,
                                        replaceItem: item,
                                        onOpenMainWindow: _openMainWindowForTask,
                                        onOpenPlaylistDownloader:
                                            _openPlaylistDownloaderWithUrl,
                                      );
                                    } else {
                                      unawaited(_resumeRow(item));
                                    }
                                  },
                                  onOpen: _openItem,
                                  onOpenFolder: _openContainingFolder,
                                  onRetryFailed: (item) =>
                                      unawaited(_controller.retryFailedBundleAssets(item)),
                                  onDelete: _promptRemoveItem,
                                  enableAddressRefresh:
                                      _controller.enableAddressRefresh,
                                  onRefreshAddress: _startAddressRefreshFor,
                                  onOpenInBrowser: (item) {
                                    final targetUrl = item.sourcePageUrl ??
                                        item.referer ??
                                        item.url;
                                    setState(() {
                                      _browserUrl = targetUrl;
                                      _mobileTabIndex = 1;
                                    });
                                  },
                                )
                              : ListView.builder(
                              padding: const EdgeInsets.fromLTRB(16, 8, 16, 88),
                              itemCount: items.length,
                              itemBuilder: (_, idx) => _DownloadCard(
                                key: ValueKey(items[idx].taskUuid),
                                item: items[idx],
                                          highlighted: items[idx].uiId == _highlightedUiId,
                                enableAddressRefresh:
                                    _controller.enableAddressRefresh,
                                speedHistory: _controller
                                    .speedHistoryFor(items[idx].taskUuid),
                                onPause: () =>
                                    _controller.pauseOrCancel(items[idx]),
                                onResume: () {
                                  final item = items[idx];
                                  final mediaPage = item.sourcePageUrl ??
                                      ((item.referer != null &&
                                              MediaService.isMediaSiteUrl(
                                                  item.referer!))
                                          ? item.referer
                                          : (MediaService.isMediaSiteUrl(
                                                  item.url)
                                              ? item.url
                                              : null));
                                  if (item.status == DownloadItemStatus.failed &&
                                      mediaPage != null &&
                                      mediaPage.isNotEmpty) {
                                    MediaDownloadDialog.show(
                                      context,
                                      controller: _controller,
                                      initialUrl: mediaPage,
                                      replaceItem: item,
                                      onOpenMainWindow: _openMainWindowForTask,
                                      onOpenPlaylistDownloader:
                                          _openPlaylistDownloaderWithUrl,
                                    );
                                  } else {
                                    unawaited(_resumeRow(item));
                                  }
                                },
                                onOpen: () => _openItem(items[idx]),
                                onOpenFolder: () =>
                                    _openContainingFolder(items[idx]),
                                onRetryFailed: () => unawaited(
                                  _controller.retryFailedBundleAssets(items[idx]),
                                ),
                                onRefreshLink: () {
                                  if (AddressRefreshCoordinator.isEligibleForRefresh(
                                    items[idx],
                                    featureEnabled:
                                        _controller.enableAddressRefresh,
                                  )) {
                                    unawaited(_startAddressRefreshFor(items[idx]));
                                  } else {
                                    final target = items[idx].sourcePageUrl ??
                                        items[idx].referer ??
                                        items[idx].url;
                                    setState(() {
                                      _browserUrl = target;
                                      _mobileTabIndex = 1;
                                    });
                                  }
                                },
                                onDelete: () =>
                                    unawaited(_promptRemoveItem(items[idx])),
                                onDeleteWithFile: () => unawaited(
                                  _promptConfirmDeleteFile(items[idx]),
                                ),
                              ),
                            ),
                    ),
                    // Summary Footer Bar
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 8),
                      decoration: BoxDecoration(
                        border: Border(
                          top: BorderSide(
                            color: Theme.of(context).dividerColor,
                          ),
                        ),
                      ),
                      child: Text(
                        'Active: ${_controller.activeCount}  •  Queued: ${_controller.queuedCount}  •  Paused: ${_controller.pausedCount}  •  Completed: ${_controller.completedCount}  •  Failed: ${_controller.failedCount}',
                        style: Theme.of(context).textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                        ],
                  ],
                ),
                    // INVARIANT (#13): Lazy-mount BrowserTabView on first Browser
                    // visit so cold Share / Downloads launches skip WebView &
                    // 5 MB Adblock `.dat` startup cost, while keeping warm tabs
                    // alive in IndexedStack once opened.
                    if (_browserEverOpened || _mobileTabIndex == 1)
                      Builder(
                        builder: (context) {
                          _browserEverOpened = true;
                          return BrowserTabView(
                            controller: _controller,
                            initialUrl: _browserUrl,
                            onViewDownload: _viewAndHighlightDownload,
                            onRecoveryCandidateCaptured: _handleRecoveryCandidate,
                            onPasteRecoveryUrl: (session) async {
                              final item =
                                  _controller.findByTaskUuid(session.taskUuid);
                              if (item != null && mounted) {
                                await _showAddressRefreshSheet(
                                  session: session,
                                  item: item,
                                );
                              }
                            },
                          );
                        },
                      )
                    else
                      const SizedBox.shrink(),
                    if (_mobileTabIndex == 2)
                      SettingsPage(
                        controller: _controller,
                        active: true,
                        onOpenBatch: () =>
                            BatchGrabberDialog.show(context, _controller),
                        onOpenScheduler: () =>
                            SchedulerDialog.show(context, _controller),
                        onCheckUpdates: _checkingUpdate
                            ? () {}
                            : () => _checkUpdatesManually(),
                        onOpenGuide: _openWelcomeGuide,
                        onOpenAbout: openAbout,
                      )
                    else
                      const SizedBox.shrink(),
                    PlaylistDownloaderPage(
                      controller: _controller,
                      embedded: true,
                      initialUrl: _pendingPlaylistUrl,
                      inspectNonce: _playlistInspectNonce,
                      onOpenMainWindow: _openMainWindowForTask,
                      onViewDownloads: () => setState(() {
                        _mobileTabIndex = 0;
                        _showMobileDownloads = true;
                      }),
                      onFlowFinished: () {
                        if (_openedPlaylistFromShare && Platform.isAndroid) {
                          final cb = _playlistShareFinishCallback;
                          _openedPlaylistFromShare = false;
                          _playlistShareFinishCallback = null;
                          if (cb != null) {
                            cb();
                          } else {
                            _windowChannel
                                .invokeMethod('moveTaskToBack')
                                .catchError((_) {});
                          }
                        }
                      },
                    ),
                    TorrentDownloaderPage(
                      controller: _controller,
                      embedded: true,
                      onViewDownloads: () => setState(() {
                        _mobileTabIndex = 0;
                        _showMobileDownloads = true;
                      }),
                    ),
                  ],
                ),
              ),
            ],
          ),
          bottomNavigationBar: isWide
              ? null
              : NavigationBar(
                  selectedIndex: _mobileTabIndex.clamp(0, 2),
                  onDestinationSelected: (i) => setState(() {
                    _mobileTabIndex = i;
                    if (i == 0) _showMobileDownloads = false;
                  }),
                  destinations: const [
                    NavigationDestination(
                      icon: Icon(Icons.home_outlined),
                      selectedIcon: Icon(Icons.home_rounded),
                      label: 'Home',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.public_outlined),
                      selectedIcon: Icon(Icons.public_rounded),
                      label: 'Browser',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.settings_outlined),
                      selectedIcon: Icon(Icons.settings_rounded),
                      label: 'Settings',
                    ),
                  ],
                ),
          ),
        );
      },
    );
  }
}

class _EmptyState extends StatelessWidget {
  final bool engineReady;
  final VoidCallback onAdd;

  const _EmptyState({required this.engineReady, required this.onAdd});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.downloading_rounded,
              size: 64,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: 16),
            const Text(
              'No downloads match',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              engineReady
                  ? 'Multi-segment Rust engine ready. Tap "Add URL" to start.'
                  : 'Download engine ready. Tap "Add URL" to start.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onAdd,
              icon: const Icon(Icons.add),
              label: const Text('Add Download URL'),
            ),
          ],
        ),
      ),
    );
  }
}

class _DownloadCard extends StatefulWidget {
  final DownloadItem item;
  final bool highlighted;
  final bool enableAddressRefresh;
  final List<int> speedHistory;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onOpen;
  final VoidCallback onOpenFolder;
  final VoidCallback? onRetryFailed;
  final VoidCallback onRefreshLink;
  final VoidCallback onDelete;
  final VoidCallback? onDeleteWithFile;

  const _DownloadCard({
    super.key,
    required this.item,
    this.highlighted = false,
    this.enableAddressRefresh = true,
    this.speedHistory = const [],
    required this.onPause,
    required this.onResume,
    required this.onOpen,
    required this.onOpenFolder,
    this.onRetryFailed,
    required this.onRefreshLink,
    required this.onDelete,
    this.onDeleteWithFile,
  });

  @override
  State<_DownloadCard> createState() => _DownloadCardState();
}

class _DownloadCardState extends State<_DownloadCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final progress = item.progress;
    final totalText = item.totalBytes != null
        ? DownloadItem.formatBytes(item.totalBytes!)
        : 'Unknown size';
    final doneText = DownloadItem.formatBytes(item.downloadedBytes);
    final cs = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final canRefresh = AddressRefreshCoordinator.isEligibleForRefresh(
      item,
      featureEnabled: widget.enableAddressRefresh,
    );

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: widget.highlighted ? cs.primaryContainer.withValues(alpha: 0.45) : null,
      shape: widget.highlighted
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(PakDmTheme.radiusMd),
              side: BorderSide(color: cs.primary, width: 1.5),
            )
          : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(PakDmTheme.radiusMd),
        onTap: () => setState(() => _expanded = !_expanded),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      item.filename,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _StatusBadge(status: item.status),
                ],
              ),
              const SizedBox(height: 4),
              ...[
                Text(
                  item.safeDisplayUrl,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
              ],
              LinearProgressIndicator(
                value: item.status == DownloadItemStatus.running
                    ? progress
                    : (progress ?? 0.0),
                color: item.status == DownloadItemStatus.failed
                    ? cs.error
                    : null,
                borderRadius: BorderRadius.circular(4),
              ),
              if (item.segments.isNotEmpty) ...[
                const SizedBox(height: 6),
                SizedBox(
                  height: 6,
                  child: Row(
                    children: item.segments.map((seg) {
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 1),
                          child: LinearProgressIndicator(
                            value: seg.fraction,
                            minHeight: 6,
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      item.displayActivity ?? (item.taskKind == TaskKind.bundle
                          ? '${item.bundleAssetsDone} / ${item.bundleAssetsTotal} resources  •  $doneText${item.status == DownloadItemStatus.running ? '  •  ${DownloadItem.formatBytes(item.speedBps)}/s' : ''}'
                          : (item.status == DownloadItemStatus.running
                              ? '$doneText / $totalText  •  ${DownloadItem.formatBytes(item.speedBps)}/s  •  ETA ${item.etaText}  •  ${item.activeConnections} conns'
                              : item.error != null
                                  ? item.error!
                                  : '$doneText / $totalText  •  ${item.category.label}')),
                      style: Theme.of(context).textTheme.bodySmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (item.status == DownloadItemStatus.running)
                    IconButton(
                      tooltip: 'Pause',
                      onPressed: widget.onPause,
                      icon: const Icon(Icons.pause_rounded),
                    )
                  else if (item.status == DownloadItemStatus.completed) ...[
                    if (item.taskKind == TaskKind.bundle &&
                        item.bundleAssetsFailed > 0 &&
                        widget.onRetryFailed != null)
                      IconButton(
                        tooltip: 'Retry Failed Resources (${item.bundleAssetsFailed})',
                        onPressed: widget.onRetryFailed,
                        icon: const Icon(Icons.refresh_rounded),
                      ),
                    IconButton(
                      tooltip: item.taskKind == TaskKind.bundle
                          ? 'Open Offline Bundle'
                          : 'Open file',
                      onPressed: widget.onOpen,
                      icon: const Icon(Icons.play_circle_outline_rounded),
                    ),
                    IconButton(
                      tooltip: 'Open folder',
                      onPressed: widget.onOpenFolder,
                      icon: const Icon(Icons.folder_open_rounded),
                    ),
                  ] else ...[
                    if (canRefresh || item.status == DownloadItemStatus.failed)
                      IconButton(
                        tooltip: canRefresh
                            ? 'Refresh download address'
                            : 'Open in Built-in Browser',
                        onPressed: widget.onRefreshLink,
                        icon: Icon(
                          canRefresh
                              ? Icons.refresh_rounded
                              : Icons.travel_explore_rounded,
                        ),
                      ),
                    IconButton(
                      tooltip: 'Resume / Retry',
                      onPressed: widget.onResume,
                      icon: const Icon(Icons.play_arrow_rounded),
                    ),
                  ],
                  IconButton(
                    tooltip: 'Remove',
                    onPressed: widget.onDelete,
                    icon: const Icon(Icons.delete_outline),
                  ),
                ],
              ),
              AnimatedCrossFade(
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                crossFadeState: _expanded
                    ? CrossFadeState.showSecond
                    : CrossFadeState.showFirst,
                firstChild: const SizedBox.shrink(),
                secondChild: Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Divider(height: 12),
                      Wrap(
                        spacing: 12,
                        runSpacing: 6,
                        children: [
                          Text(
                            'Host: ${item.safeHost.isEmpty ? 'Local' : item.safeHost}',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          Text(
                            'Connections: ${item.activeConnections}/${item.maxConnections}',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          Text(
                            'Integrity: ${switch (item.integrityStatus) {
                              'verified' => 'SHA-256 Verified',
                              'quarantined' => 'Quarantined',
                              _ => 'Unverified',
                            }}',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          if (item.recoveryState != null)
                            Text(
                              'Recovery: ${item.recoveryState}',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: cs.primary),
                            ),
                        ],
                      ),
                      if (widget.speedHistory.length >= 2) ...[
                        const SizedBox(height: 8),
                        SizedBox(
                          height: 36,
                          width: double.infinity,
                          child: CustomPaint(
                            painter: _SpeedSparklinePainter(
                              samples: widget.speedHistory,
                              color: cs.primary,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          if (canRefresh)
                            OutlinedButton.icon(
                              onPressed: widget.onRefreshLink,
                              icon: const Icon(Icons.refresh_rounded, size: 16),
                              label: const Text('Refresh download address'),
                            ),
                          OutlinedButton.icon(
                            onPressed: widget.onDelete,
                            icon: const Icon(Icons.remove_circle_outline, size: 16),
                            label: const Text('Remove from list'),
                          ),
                          if (widget.onDeleteWithFile != null)
                            TextButton.icon(
                              onPressed: widget.onDeleteWithFile,
                              icon: Icon(Icons.delete_forever_outlined,
                                  size: 16, color: cs.error),
                              label: Text('Delete file',
                                  style: TextStyle(color: cs.error)),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SpeedSparklinePainter extends CustomPainter {
  final List<int> samples;
  final Color color;
  const _SpeedSparklinePainter({required this.samples, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    if (samples.length < 2 || size.width <= 0 || size.height <= 0) return;
    final maxVal = samples.reduce((a, b) => a > b ? a : b).clamp(1, 1 << 60);
    final path = Path();
    for (var i = 0; i < samples.length; i++) {
      final x = (i / (samples.length - 1)) * size.width;
      final y = size.height - ((samples[i] / maxVal) * (size.height - 4)) - 2;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.8
      ..style = PaintingStyle.stroke;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _SpeedSparklinePainter oldDelegate) =>
      oldDelegate.samples != samples || oldDelegate.color != color;
}

class _StatusBadge extends StatelessWidget {
  final DownloadItemStatus status;
  const _StatusBadge({required this.status});

  @override
  Widget build(BuildContext context) {
    final vis = PakDmTheme.statusVisual(status, Theme.of(context).colorScheme);
    return Semantics(
      label: 'Status ${vis.label}',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: vis.color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(vis.icon, size: 13, color: vis.color),
            const SizedBox(width: 4),
            Text(
              vis.label,
              style: TextStyle(
                fontSize: 12,
                color: vis.color,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DesktopDownloadTable extends StatelessWidget {
  final List<DownloadItem> items;
  final int? highlightedUiId;
  final bool enableAddressRefresh;
  final ValueChanged<DownloadItem> onPause;
  final ValueChanged<DownloadItem> onResume;
  final ValueChanged<DownloadItem> onOpen;
  final ValueChanged<DownloadItem> onOpenFolder;
  final ValueChanged<DownloadItem>? onRetryFailed;
  final ValueChanged<DownloadItem> onDelete;
  final ValueChanged<DownloadItem>? onRefreshAddress;
  final ValueChanged<DownloadItem>? onOpenInBrowser;

  const _DesktopDownloadTable({
    required this.items,
    this.highlightedUiId,
    this.enableAddressRefresh = true,
    required this.onPause,
    required this.onResume,
    required this.onOpen,
    required this.onOpenFolder,
    this.onRetryFailed,
    required this.onDelete,
    this.onRefreshAddress,
    this.onOpenInBrowser,
  });

  String _formatEta(DownloadItem item) {
    if (item.status != DownloadItemStatus.running ||
        item.speedBps <= 0 ||
        item.totalBytes == null ||
        item.totalBytes! <= item.downloadedBytes) {
      return '--';
    }
    final secs =
        ((item.totalBytes! - item.downloadedBytes) / item.speedBps).round();
    if (secs < 60) return '${secs}s';
    final mins = secs ~/ 60;
    final rem = secs % 60;
    if (mins < 60) return '${mins}m ${rem}s';
    return '${mins ~/ 60}h ${mins % 60}m';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final showSize = w >= 660;
        final showSpeed = w >= 780;
        final showEta = w >= 900;

        return Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                border: Border(
                  bottom: BorderSide(color: Theme.of(context).dividerColor),
                ),
              ),
              child: Row(
                children: [
                  const Expanded(
                    flex: 4,
                    child: Text(
                      'File Name',
                      style:
                          TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
                    ),
                  ),
                  if (showSize)
                    const SizedBox(
                      width: 110,
                      child: Text(
                        'Size',
                        style: TextStyle(
                            fontWeight: FontWeight.w600, fontSize: 12),
                      ),
                    ),
                  const SizedBox(
                    width: 170,
                    child: Text(
                      'Status / Progress',
                      style:
                          TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
                    ),
                  ),
                  if (showSpeed)
                    const SizedBox(
                      width: 96,
                      child: Text(
                        'Speed',
                        style: TextStyle(
                            fontWeight: FontWeight.w600, fontSize: 12),
                      ),
                    ),
                  if (showEta)
                    const SizedBox(
                      width: 72,
                      child: Text(
                        'ETA',
                        style: TextStyle(
                            fontWeight: FontWeight.w600, fontSize: 12),
                      ),
                    ),
                  const SizedBox(
                    width: 168,
                    child: Text(
                      'Actions',
                      textAlign: TextAlign.right,
                      style:
                          TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.only(bottom: 72),
                itemCount: items.length,
                separatorBuilder: (_, _) => Divider(
                  height: 1,
                  color: Theme.of(context).dividerColor.withValues(alpha: 0.45),
                ),
                itemBuilder: (_, idx) {
                  final item = items[idx];
                  final isRunning = item.status == DownloadItemStatus.running;
                  final isDone = item.status == DownloadItemStatus.completed;
                  final canRefresh =
                      AddressRefreshCoordinator.isEligibleForRefresh(
                    item,
                    featureEnabled: enableAddressRefresh,
                  );
                  final totalStr = item.totalBytes != null
                      ? DownloadItem.formatBytes(item.totalBytes!)
                      : 'Unknown';
                  final pct = ((item.progress ?? 0) * 100).toStringAsFixed(0);
                  final isHighlighted = item.uiId == highlightedUiId;
                  return InkWell(
                    key: ValueKey(item.taskUuid),
                    onDoubleTap: isDone ? () => onOpen(item) : null,
                    child: Container(
                      color: isHighlighted
                          ? cs.primaryContainer.withValues(alpha: 0.45)
                          : null,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 8),
                      child: Row(
                        children: [
                          Expanded(
                            flex: 4,
                            child: Row(
                              children: [
                                Icon(
                                  isDone
                                      ? Icons.task_alt_rounded
                                      : Icons.insert_drive_file_outlined,
                                  size: 18,
                                  color: isDone ? cs.primary : cs.onSurfaceVariant,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item.filename,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.w500,
                                            fontSize: 13),
                                      ),
                                      Text(
                                        item.displayActivity ?? item.error ?? item.safeDisplayUrl,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: item.error != null
                                              ? cs.error
                                              : cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (showSize)
                            SizedBox(
                              width: 110,
                              child: Text(
                                item.taskKind == TaskKind.bundle
                                    ? '${item.bundleAssetsDone}/${item.bundleAssetsTotal} (${DownloadItem.formatBytes(item.downloadedBytes)})'
                                    : '${DownloadItem.formatBytes(item.downloadedBytes)} / $totalStr',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                          SizedBox(
                            width: 170,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    _StatusBadge(status: item.status),
                                    Text(
                                      '$pct%',
                                      style: const TextStyle(fontSize: 11),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                LinearProgressIndicator(
                                  value: item.totalBytes != null
                                      ? item.progress
                                      : (isRunning ? null : 0),
                                  minHeight: 5,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ],
                            ),
                          ),
                          if (showSpeed)
                            SizedBox(
                              width: 96,
                              child: Text(
                                isRunning && item.speedBps > 0
                                    ? '${DownloadItem.formatBytes(item.speedBps)}/s'
                                    : '--',
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                          if (showEta)
                            SizedBox(
                              width: 72,
                              child: Text(
                                _formatEta(item),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                          SizedBox(
                            width: 168,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                if (isRunning) ...[
                                  IconButton(
                                    tooltip: 'Pause',
                                    iconSize: 18,
                                    visualDensity: VisualDensity.compact,
                                    onPressed: () => onPause(item),
                                    icon: const Icon(Icons.pause_rounded),
                                  ),
                                  if (canRefresh && onRefreshAddress != null)
                                    IconButton(
                                      tooltip: 'Refresh download address',
                                      iconSize: 18,
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () => onRefreshAddress!(item),
                                      icon: const Icon(Icons.refresh_rounded),
                                    ),
                                ] else if (isDone) ...[
                                  if (item.taskKind == TaskKind.bundle &&
                                      item.bundleAssetsFailed > 0 &&
                                      onRetryFailed != null)
                                    IconButton(
                                      tooltip:
                                          'Retry Failed Resources (${item.bundleAssetsFailed})',
                                      iconSize: 18,
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () => onRetryFailed!(item),
                                      icon: const Icon(Icons.refresh_rounded),
                                    ),
                                  IconButton(
                                    tooltip: item.taskKind == TaskKind.bundle
                                        ? 'Open Offline'
                                        : 'Open File',
                                    iconSize: 18,
                                    visualDensity: VisualDensity.compact,
                                    onPressed: () => onOpen(item),
                                    icon: const Icon(Icons.play_circle_outline),
                                  ),
                                ] else ...[
                                  if (canRefresh && onRefreshAddress != null)
                                    IconButton(
                                      tooltip: 'Refresh download address',
                                      iconSize: 18,
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () => onRefreshAddress!(item),
                                      icon: const Icon(Icons.refresh_rounded),
                                    )
                                  else if (item.status == DownloadItemStatus.failed &&
                                      onOpenInBrowser != null)
                                    IconButton(
                                      tooltip: 'Open in Built-in Browser',
                                      iconSize: 18,
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () => onOpenInBrowser!(item),
                                      icon: const Icon(Icons.travel_explore_rounded),
                                    ),
                                  IconButton(
                                    tooltip: 'Resume / Retry',
                                    iconSize: 18,
                                    visualDensity: VisualDensity.compact,
                                    onPressed: () => onResume(item),
                                    icon: const Icon(Icons.play_arrow_rounded),
                                  ),
                                ],
                                IconButton(
                                  tooltip: 'Open Folder',
                                  iconSize: 18,
                                  visualDensity: VisualDensity.compact,
                                  onPressed: () => onOpenFolder(item),
                                  icon: const Icon(Icons.folder_open_outlined),
                                ),
                                IconButton(
                                  tooltip: 'Remove',
                                  iconSize: 18,
                                  visualDensity: VisualDensity.compact,
                                  onPressed: () => onDelete(item),
                                  icon: const Icon(Icons.delete_outline),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}
