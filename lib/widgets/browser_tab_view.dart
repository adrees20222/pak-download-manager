import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/models/capture_rules.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/address_refresh_session.dart';
import 'package:pak_download_manager/services/adblock_diagnostics.dart';
import 'package:pak_download_manager/services/adblock_filter_updater.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/bookmarks_service.dart';
import 'package:pak_download_manager/services/browser_sniffer_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/services/element_rules_service.dart';
import 'package:pak_download_manager/services/hls_pipeline_service.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/media_stream_ranker.dart';
import 'package:pak_download_manager/services/offline_bundle_runner.dart';
import 'package:pak_download_manager/services/pixeldrain_service.dart';
import 'package:pak_download_manager/widgets/about_dialog.dart';
import 'package:pak_download_manager/widgets/blocked_elements_dialog.dart';
import 'package:pak_download_manager/widgets/bookmarks_manager_dialog.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';
import 'package:pak_download_manager/widgets/torrent_picker_dialog.dart';

class _BrowserTabState {
  final int id;
  String url; // empty = Browser Home / Speed-Dial Page
  String title;
  bool isOfflineBundle;
  bool isPrivate;
  InAppWebViewController? webCtrl;
  final List<SniffedMedia> detected = [];
  final RecoveryPageSlots recoverySlots = RecoveryPageSlots();
  final AdblockTabDiagnostics diagnostics = AdblockTabDiagnostics();
  bool loading = false;
  String? pendingTarget;
  String? loadProblem;
  Timer? startupTimer;
  int viewRevision = 0;
  String? firstTarget;

  double progress = 0;
  Future<void> scriptWork = Future.value();

  _BrowserTabState({
    required this.id,
    this.url = '',
    this.title = 'Home',
    this.isOfflineBundle = false,
    this.isPrivate = false,
  }) {
    if (url.isNotEmpty && !isOfflineBundle) {
      recoverySlots.recordTopLevelNavigation(url);
    }
  }
}

/// Real Multi-Tab Built-In Chromium Browser with a clean Browser Home / Speed-Dial Page.
class BrowserTabView extends StatefulWidget {
  const BrowserTabView({
    super.key,
    required this.controller,
    this.initialUrl,
    this.onViewDownload,
    this.onRecoveryCandidateCaptured,
    this.onPasteRecoveryUrl,
  });

  /// Test-only override so responsive toolbar layout tests run on Linux CI runners.
  @visibleForTesting
  static bool? platformSupportedOverrideForTest;

  final DownloadController controller;
  final String? initialUrl;
  final void Function(int uiId)? onViewDownload;
  final Future<void> Function(
    AddressRefreshSession session,
    CandidateCapture candidate,
  )? onRecoveryCandidateCaptured;
  final Future<void> Function(AddressRefreshSession session)? onPasteRecoveryUrl;

  @override
  State<BrowserTabView> createState() => _BrowserTabViewState();
}

class _BrowserTabViewState extends State<BrowserTabView> with WidgetsBindingObserver {
  final List<_BrowserTabState> _tabs = [];
  int _activeIndex = 0;
  int _nextTabId = 1;
  final TextEditingController _urlCtrl = TextEditingController();
  final ElementRulesService _shieldService = ElementRulesService.shared;
  ({int id, int generation})? _reloadTarget;
  bool _mayReload(_BrowserTabState tab) =>
      _reloadTarget == (id: tab.id, generation: tab.diagnostics.navGeneration) &&
      _tabs.contains(tab) && !tab.loading && !tab.isOfflineBundle;

  Future<void> _bindDocument(_BrowserTabState tab) async {
    if (!mounted || !_tabs.contains(tab) || !_isShieldActiveFor(tab.url)) return;
    final generation = tab.diagnostics.navGeneration;
    await tab.webCtrl?.evaluateJavascript(
      source: 'window.__pakdmBindShield?.($generation);',
    );
  }
  int _blockedAdsCount = 0;
  int _blockedTrackersCount = 0;
  int _blockedPopupsCount = 0;
  int _pendingAdsDelta = 0;
  int _pendingTrackersDelta = 0;
  int _pendingPopupsDelta = 0;
  Timer? _counterFlushTimer;
  bool _webView2Missing = false;
  static WebViewEnvironment? _isolatedWebViewEnv;
  static bool _androidSwInitialized = false;
  static String _androidSwStatus = 'unavailable';
  bool _webViewEnvReady = true;

  BrowserShieldMode get _shieldMode => _shieldService.globalMode;

  bool _isShieldActiveFor(String pageUrl) =>
      BrowserSnifferService.effectiveShieldMode(pageUrl, _shieldMode) !=
      BrowserShieldMode.off;

  /// Batches blocked-counter UI rebuilds (max ~4 Hz) to prevent per-request
  /// `setState()` storms and Android frame jank during heavy page loads.
  void _recordBlockedHit({int ads = 0, int trackers = 0, int popups = 0}) {
    _pendingAdsDelta += ads;
    _pendingTrackersDelta += trackers;
    _pendingPopupsDelta += popups;
    if (_counterFlushTimer != null) return;
    _counterFlushTimer = Timer(const Duration(milliseconds: 250), () {
      _counterFlushTimer = null;
      if (!mounted) return;
      if (_pendingAdsDelta == 0 &&
          _pendingTrackersDelta == 0 &&
          _pendingPopupsDelta == 0) {
        return;
      }
      setState(() {
        _blockedAdsCount += _pendingAdsDelta;
        _blockedTrackersCount += _pendingTrackersDelta;
        _blockedPopupsCount += _pendingPopupsDelta;
        _pendingAdsDelta = 0;
        _pendingTrackersDelta = 0;
        _pendingPopupsDelta = 0;
      });
    });
  }

  /// Synchronizes registered document-start user scripts on an existing WebView
  /// controller so turning Shield Off (globally or per-site) genuinely removes
  /// previously registered `AT_DOCUMENT_START` scripts before reload.
  Future<void> _syncTabShieldScripts(
    _BrowserTabState tab,
    String targetUrl,
  ) => tab.scriptWork = tab.scriptWork.then((_) async {
    if (!mounted || !_tabs.contains(tab) || tab.url != targetUrl) return;
    final ctrl = tab.webCtrl;
    if (ctrl == null) return;
    try {
      await ctrl.removeUserScriptsByGroupName(groupName: 'pakdm-shield');
    } catch (_) {}
    if (!tab.isOfflineBundle && _isShieldActiveFor(targetUrl)) {
      try {
        await ctrl.addUserScript(
          userScript: UserScript(
            groupName: 'pakdm-shield',
            source: BrowserSnifferService.buildDocumentStartShieldJs(
              pageUrl: targetUrl,
              earlyCss: BrowserSnifferService.cosmeticCss(targetUrl),
              scriptlets: BrowserSnifferService.scriptletJs(targetUrl),
            ),
            injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
            forMainFrameOnly: false,
          ),
        );
      } catch (_) {}
    }
  });

  Future<void> _applyShieldChange({String? host}) async {
    for (final tab in List.of(_tabs)) {
      final url = tab.url;
      if (tab.isOfflineBundle || tab.webCtrl == null ||
          (host != null && Uri.tryParse(url)?.host != host)) { continue; }
      await _syncTabShieldScripts(tab, url);
      if (!mounted || tab.url != url || !_tabs.contains(tab)) continue;
      try {
        await tab.webCtrl?.evaluateJavascript(source:
          'window.__pakdmShieldCleanup?.();');
        if (_isShieldActiveFor(url)) {
          await tab.webCtrl?.evaluateJavascript(source:
              BrowserSnifferService.buildDocumentStartShieldJs(
                pageUrl: url,
                earlyCss: BrowserSnifferService.cosmeticCss(url),
                scriptlets: BrowserSnifferService.scriptletJs(url),
              ));
          await _bindDocument(tab);
        }
      } catch (_) {
        // Navigation may have replaced the document. The registered script
        // handles the next load without discarding form input.
      }
    }
  }

  /// Switches active tab while pausing background Android WebViews to cut
  /// idle CPU/GPU frame work and memory pressure.
  void _switchActiveTab(int index) {
    if (index < 0 || index >= _tabs.length || index == _activeIndex) return;
    final prev = _tabs[_activeIndex];
    final next = _tabs[index];
    if (Platform.isAndroid) {
      prev.webCtrl?.pause().catchError((_) {});

    }
    setState(() {
      _activeIndex = index;
      _urlCtrl.text = next.url;
    });
    _resumeVisibleTab();
  }

  Future<void> _showFilterUpdaterDialog() async {
    final updater = AdblockFilterUpdater.shared;
    await updater.loadSavedStatus();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => ListenableBuilder(
        listenable: updater,
        builder: (_, _) {
          final st = updater.status;
          final datKb = (st.datBytes / 1024).toStringAsFixed(1);
          return AlertDialog(
            scrollable: true,
            title: const Row(
              children: [
                Icon(Icons.shield_rounded, size: 22),
                SizedBox(width: 8),
                Text('Adblock Filter Lists'),
              ],
            ),
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Allowlisted static HTTPS sources:',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                  ),
                  const SizedBox(height: 4),
                  for (final src in AdblockFilterUpdater.allowlistedSources)
                    if (!src.optional)
                      Text(
                        '• ${src.name} (${src.license})',
                        style: const TextStyle(fontSize: 12),
                      ),
                  const SizedBox(height: 6),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    value: updater.abpindoEnabled,
                    onChanged: updater.updating
                        ? null
                        : (v) => updater.setAbpindoEnabled(v),
                    title: const Text(
                      'Include ABPindo (Indonesian Regional)',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                    ),
                    subtitle: const Text(
                      'Optional regional inline-ad list (GPLv3 / CC BY-SA).',
                      style: TextStyle(fontSize: 11),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Accepted filter lines: ${st.ruleCount}'
                    '${st.duplicateCount > 0 ? ' (${st.duplicateCount} deduped' : ''}'
                    '${st.rejectedCount > 0 ? '${st.duplicateCount > 0 ? ', ' : ' ('}${st.rejectedCount} rejected)' : (st.duplicateCount > 0 ? ')' : '')}\n'
                    'Cache .dat size: $datKb KB'
                    '${st.compileMs > 0 ? ' • Compile: ${st.compileMs} ms' : ''}\n'
                    'Last updated: ${st.lastUpdated != null ? st.lastUpdated!.toLocal().toString().split('.').first : 'Never (Built-in rules active)'}',
                    style: const TextStyle(fontSize: 12),
                  ),
                  Text(
                    'Engine: ${_shieldService.lastSyncState} • ABPindo: '
                    '${st.nativeActive && st.abpindoApplied ? "active" : "inactive"}'
                    '${st.abpindoEnabled != st.abpindoApplied ? " (update pending)" : ""}',
                    style: const TextStyle(fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Privacy: Contacts only the static filter URLs above with zero cookies, zero Referer, and zero telemetry.',
                    style: TextStyle(fontSize: 11.5),
                  ),
                  if (updater.updating) ...[
                    const SizedBox(height: 10),
                    const LinearProgressIndicator(),
                    const SizedBox(height: 4),
                    Text(
                      updater.progressText,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ] else if (updater.progressText.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      updater.progressText,
                      style: TextStyle(
                        fontSize: 12,
                        color: st.error != null ? Colors.red : Colors.green,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              if (updater.updating)
                TextButton(
                  onPressed: updater.committing ? null : updater.cancelUpdate,
                  child: const Text('Cancel Update'),
                )
              else
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('Close'),
                ),
              FilledButton.icon(
                onPressed: updater.updating
                    ? null
                    : () async {
                        final origin = _activeTab;
                        final generation = origin.diagnostics.navGeneration;
                        final result = await updater.updateFilters();
                        if (!mounted || result.error != null || !result.nativeActive) return;
                        if (_tabs.contains(origin) && generation == origin.diagnostics.navGeneration) {
                          setState(() => _reloadTarget = (id: origin.id, generation: generation));
                        }
                        await _applyShieldChange();
                      },
                icon: const Icon(Icons.cloud_download_outlined, size: 18),
                label: const Text('Update Filters Now'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _launchElementPicker() async {
    final ctrl = _activeTab.webCtrl;
    if (ctrl == null || _activeTab.url.isEmpty || _activeTab.isOfflineBundle) {
      return;
    }
    try {
      await ctrl.evaluateJavascript(
        source: BrowserSnifferService.elementPickerJs,
      );
    } catch (_) {}
  }

  static WebResourceResponse _blockedResponseFor(String reqType) {
    switch (reqType) {
      case 'script':
        return WebResourceResponse(
          contentType: 'application/javascript',
          statusCode: 200,
          reasonPhrase: 'OK',
          data: Uint8List(0),
        );
      case 'stylesheet':
        return WebResourceResponse(
          contentType: 'text/css',
          statusCode: 200,
          reasonPhrase: 'OK',
          data: Uint8List(0),
        );
      default:
        return WebResourceResponse(
          contentType: 'text/plain',
          statusCode: 204,
          reasonPhrase: 'Blocked',
          data: Uint8List(0),
        );
    }
  }

  Future<void> _zapBlockingOverlay() async {
    final ctrl = _activeTab.webCtrl;
    if (ctrl == null || _activeTab.url.isEmpty) return;
    try {
      final res = await ctrl.evaluateJavascript(
        source: BrowserSnifferService.overlayZapperJs,
      );
      final count = (res is num) ? res.toInt() : int.tryParse('$res') ?? 0;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            count > 0
                ? 'Hid $count blocking overlay(s) on this page.'
                : 'No blocking full-screen overlay detected.',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (_) {}
  }

  Future<bool> _confirmDangerousDownload(String pageUrl, String nameOrUrl) async {
    final host = Uri.tryParse(pageUrl)?.host ?? pageUrl;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 32),
        title: const Text('Executable File Warning'),
        content: Text(
          'The page "$host" triggered an executable download:\n\n'
          '$nameOrUrl\n\n'
          'Executable files from untrusted sites or ad redirects can harm your device. '
          'Only continue if you trust this download source.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Download Anyway'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }
  bool _showFilterGuide = false;
  bool _guideFailed = false;

  Future<void> _offerFilters() async {
    final updater = AdblockFilterUpdater.shared;
    await updater.maybeAutoRefresh();
    final cache = await AdblockFilterUpdater.remoteRulesFile();
    final needed = !await cache.exists() || await cache.length() == 0;
    if (mounted && needed && !updater.updating) {
      setState(() => _showFilterGuide = true);
    }
  }

  Future<void> _activateFilters() async {
    final updater = AdblockFilterUpdater.shared;
    setState(() => _guideFailed = false);
    try { await updater.updateFilters(); } catch (_) {}
    if (!mounted) return;
    setState(() {
      _showFilterGuide = !updater.pendingReloadPrompt && !updater.hasActivatedOnce;
      _guideFailed = _showFilterGuide;
    });
  }

  final BookmarksService _bookmarksService = BookmarksService.shared;
  final AddressRefreshCoordinator _refreshCoordinator =
      AddressRefreshCoordinator.shared;

  void _onRefreshCoordinatorChanged() {
    if (!mounted) return;
    final session = _refreshCoordinator.activeSession;
    if (session != null && session.recoveryTabId == null) {
      final target = session.currentTargetPage ?? '';
      final tabId = _openInNewTab(target);
      _refreshCoordinator.bindRecoveryTab(session.sessionToken, tabId);
      return;
    }
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.readOpenPlaylist = _readOpenPlaylist;
    _bookmarksService.init();
    unawaited(_shieldService.init().then((_) async {
      if (!mounted) return;
      try { await _offerFilters(); } catch (_) { /* keep offline Shield */ }
    }));
    _refreshCoordinator.addListener(_onRefreshCoordinatorChanged);
    final startUrl = (widget.initialUrl ?? '').trim();
    final isOffline = startUrl.toLowerCase().startsWith('file://');
    _tabs.add(_BrowserTabState(
      id: _nextTabId++,
      url: startUrl,
      title: startUrl.isEmpty ? 'PakDM Browser' : (isOffline ? 'Offline Study Bundle' : 'Loading...'),
      isOfflineBundle: isOffline,
    ));
    _urlCtrl.text = startUrl;
    final pendingSession = _refreshCoordinator.activeSession;
    if (pendingSession != null && pendingSession.recoveryTabId == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _onRefreshCoordinatorChanged();
      });
    }
    if (!kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        PlatformInAppWebViewController.debugLoggingSettings.enabled = false;
        PlatformWebViewEnvironment.debugLoggingSettings.enabled = false;
      } catch (_) {}
    }
    if (!kIsWeb &&
        Platform.isAndroid &&
        !Platform.environment.containsKey('FLUTTER_TEST') &&
        !_androidSwInitialized) {
      _androidSwInitialized = true;
      unawaited(_initAndroidServiceWorkerGuard());
    }
    if (!kIsWeb &&
        Platform.isWindows &&
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      _webViewEnvReady = _isolatedWebViewEnv != null;
      if (!_webViewEnvReady) unawaited(_prepareWindowsBrowser());
    }
  }

  String? _startupProblem;
  static Future<WebViewEnvironment>? _creatingEnvironment;

  static Future<WebViewEnvironment> _newEnvironment() async {
    final dir = await AppProfile.webViewUserDataDirectory();
    if (dir == null) throw const FileSystemException();
    return WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(
        userDataFolder: dir.path,
        enableTrackingPrevention: true,
      ),
    );
  }

  Future<void> _prepareWindowsBrowser() async {
    if (!mounted) return;
    _startupProblem = null;
    _webView2Missing = false;
    _webViewEnvReady = false;
    try {
      final version = await WebViewEnvironment.getAvailableVersion()
          .timeout(const Duration(seconds: 6));
      if (!mounted) return;
      if (version == null || version.trim().isEmpty) {
        _webView2Missing = true;
        return;
      }
      final pending = _creatingEnvironment ??= _newEnvironment();
      try {
        final environment = await pending.timeout(const Duration(seconds: 15));
        if (mounted) _isolatedWebViewEnv = environment;
      } finally {
        if (identical(pending, _creatingEnvironment)) _creatingEnvironment = null;
      }
      _webViewEnvReady = _isolatedWebViewEnv != null;
    } on FileSystemException {
      _startupProblem = 'Cannot open the browser data folder. Check storage and permissions.';
    } on TimeoutException {
      _startupProblem = 'Browser startup timed out.';
    } catch (_) {
      _startupProblem = 'Could not start WebView2. Check the runtime and browser data folder.';
    } finally {
      if (mounted) setState(() {});
    }
  }

  Widget _browserProblem(_BrowserTabState tab, String problem) {
    return Center(child: SingleChildScrollView(child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(problem, textAlign: TextAlign.center),
        TextButton.icon(icon: const Icon(Icons.refresh), label: const Text('Retry'),
          onPressed: () {
            tab.startupTimer?.cancel();
            setState(() {
              tab.loadProblem = null;
              tab.webCtrl = null;
              tab.firstTarget = null;
              tab.pendingTarget = null;
              tab.viewRevision++;
            });
            if (_startupProblem != null) {
              unawaited(_prepareWindowsBrowser());
              setState(() {});
            }
          }),
      ],
    )));
  }

  Future<void> _loadTarget(_BrowserTabState tab, String target) async {
    final ctrl = tab.webCtrl;
    if (ctrl == null) {
      tab.pendingTarget = target;
      return;
    }
    try {
      await ctrl.loadUrl(urlRequest: URLRequest(url: WebUri(target)));
    } catch (_) {
      if (mounted && _tabs.contains(tab) && identical(tab.webCtrl, ctrl) &&
          tab.url == target) {
        setState(() => tab.loadProblem = 'Navigation failed. Check your connection.');
      }
    }
  }

  static Future<void> _initAndroidServiceWorkerGuard() async {
    try {
      final basic = await WebViewFeature.isFeatureSupported(
        WebViewFeature.SERVICE_WORKER_BASIC_USAGE,
      );
      final intercept = await WebViewFeature.isFeatureSupported(
        WebViewFeature.SERVICE_WORKER_SHOULD_INTERCEPT_REQUEST,
      );
      if (!basic || !intercept) {
        _androidSwStatus = 'unavailable';
        return;
      }
      await ServiceWorkerController.instance().setServiceWorkerClient(
        ServiceWorkerClient(
          shouldInterceptRequest: (req) async {
            if (ElementRulesService.shared.globalMode == BrowserShieldMode.off) {
              return null;
            }
            final u = req.url.toString();
            final reqType = BrowserSnifferService.classifyRequestType(
              u,
              headers: req.headers,
            );
            final src =
                req.headers?['Referer'] ?? req.headers?['referer'] ?? '';
            if (src.isEmpty && ElementRulesService.shared.disabledHosts.isNotEmpty) {
              // An unassigned worker may belong to a site with Shield disabled.
              return null;
            }
            final kind = BrowserSnifferService.classifyBlockKind(
              u,
              sourceUrl: src,
              requestType: reqType,
            );
            if (kind != 0) {
              return _blockedResponseFor(reqType);
            }
            return null;
          },
        ),
      );
      _androidSwStatus = 'active (shared)';
    } catch (_) {
      _androidSwStatus = 'error';
    }
  }

  @override
  void didUpdateWidget(covariant BrowserTabView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final incoming = (widget.initialUrl ?? '').trim();
    if (incoming.isNotEmpty && incoming != (oldWidget.initialUrl ?? '').trim()) {
      _openInNewTab(incoming);
    }
  }

  @override
  void dispose() {
    for (final tab in _tabs) {
      tab.startupTimer?.cancel();
    }
    if (widget.controller.readOpenPlaylist == _readOpenPlaylist) {
      widget.controller.readOpenPlaylist = null;
    }
    _refreshCoordinator.removeListener(_onRefreshCoordinatorChanged);
    _counterFlushTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _urlCtrl.dispose();
    super.dispose();
  }

  _BrowserTabState get _activeTab => _tabs[_activeIndex];

  int _openInNewTab([String url = '', bool isPrivate = false]) {
    final isOffline = url.trim().toLowerCase().startsWith('file://');
    if (Platform.isAndroid && _tabs.isNotEmpty) {
      _activeTab.webCtrl?.pause().catchError((_) {});
    }
    final newTab = _BrowserTabState(
      id: _nextTabId++,
      url: url,
      title: isPrivate
          ? (url.isEmpty ? 'Private Tab' : 'Private · Loading...')
          : (url.isEmpty
              ? 'PakDM Browser'
              : (isOffline ? 'Offline Study Bundle' : 'Loading...')),
      isOfflineBundle: isOffline,
      isPrivate: isPrivate,
    );
    setState(() {
      _tabs.add(newTab);
      _activeIndex = _tabs.length - 1;
      _urlCtrl.text = url;
    });
    return newTab.id;
  }

  void _closeTab(int index) {
    final previous = _activeTab;
    final victim = _tabs[index];
    victim.startupTimer?.cancel();
    victim.webCtrl = null;
    victim.firstTarget = victim.pendingTarget = victim.loadProblem = null;
    victim.viewRevision++;
    _refreshCoordinator.onTabClosed(victim.id);
    victim.webCtrl?.stopLoading().catchError((_) {});
    victim.webCtrl = null;
    victim.detected.clear();
    victim.diagnostics.dispose();
    if (_tabs.length <= 1) {
      setState(() {
        _tabs[0].url = '';
        _tabs[0].title = 'PakDM Browser';
        _tabs[0].isOfflineBundle = false;
        _tabs[0].detected.clear();
        _tabs[0].diagnostics.resetForNavigation();
        _urlCtrl.text = '';
      });
      return;
    }
    setState(() {
      _tabs.removeAt(index);
      _activeIndex = previous == victim
          ? index.clamp(0, _tabs.length - 1)
          : _tabs.indexOf(previous);
      _urlCtrl.text = _activeTab.url;
    });
    if (previous == victim) _resumeVisibleTab();
  }

  void _resumeVisibleTab() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (Platform.isAndroid &&
        mounted &&
        _tabs.isNotEmpty &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed)) {
      _activeTab.webCtrl?.resume().catchError((_) {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _resumeVisibleTab();
  }

  String? _lastHandledTorrent;
  DateTime? _lastHandledTorrentAt;

  void _handleTorrentOrMagnet(String url) {
    final clean = url.trim();
    if (clean.isEmpty) return;
    final now = DateTime.now();
    if (_lastHandledTorrent == clean &&
        _lastHandledTorrentAt != null &&
        now.difference(_lastHandledTorrentAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastHandledTorrent = clean;
    _lastHandledTorrentAt = now;
    TorrentPickerDialog.show(
      context,
      controller: widget.controller,
      source: clean,
    );
  }

  Future<void> _showAdblockDiagnosticsDialog(_BrowserTabState tab) async {
    final d = tab.diagnostics;
    final health = AdblockTabDiagnostics.currentHealth(
      serviceWorkerStatus: _androidSwStatus,
    );
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Adblock Diagnostics (Per-Tab)'),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Network: ${health.network}  •  Cache: ${health.cache}\n'
                  'Cosmetic: ${health.cosmetic}  •  Scriptlets: ${health.scriptlets}\n'
                  'Generic CSS: ${health.genericCss}  •  SW: ${health.serviceWorkerStatus}',
                  style: const TextStyle(fontSize: 12),
                ),
                const Divider(),
                Text(
                  'Observed: ${d.observed}  •  Unknown: ${d.unknownType}\n'
                  'Blocked Network: ${d.blockedNetwork}  •  Allowed Media: ${d.allowedMedia}\n'
                  'Hidden DOM: ${d.hiddenDom}  •  Removed Script/Iframe: ${d.removedIframeScript}\n'
                  'Prevented insertions: ${d.prevented}  •  CSS batches applied: ${d.genericApplied}\n'
                  'Popups/Redirects Blocked: ${d.popupRedirectBlocked}',
                  style: const TextStyle(fontSize: 12),
                ),
                const Divider(),
                const Text(
                  'Last 20 Hosts (privacy-safe: host + type + action)',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
                ),
                const SizedBox(height: 6),
                if (d.lastHosts.isEmpty)
                  const Text('No network requests recorded on this tab yet.',
                      style: TextStyle(fontSize: 12))
                else
                  ...d.lastHosts.reversed.map(
                    (h) => Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        '${h.action.toUpperCase()}  [${h.requestType}]  ${h.hostname}',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontFamily: 'monospace',
                          color: h.action == 'blocked'
                              ? Colors.redAccent
                              : null,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  void _navigateActive(String raw) {
    var target = raw.trim();
    if (target.isEmpty) return;
    if (BrowserSnifferService.isTorrentOrMagnet(target)) {
      _handleTorrentOrMagnet(target);
      return;
    }
    if (!target.startsWith('http://') && !target.startsWith('https://')) {
      final looksLikeHost = !target.contains(' ') &&
          (RegExp(r'^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}(/.*)?$').hasMatch(target) ||
              target.startsWith('localhost') ||
              RegExp(r'^\d{1,3}(\.\d{1,3}){3}(:\d+)?(/.*)?$').hasMatch(target));
      target = looksLikeHost
          ? 'https://$target'
          : 'https://www.google.com/search?q=${Uri.encodeComponent(target)}';
    }
    final tab = _activeTab;
    final wasHome = tab.url.isEmpty || tab.loadProblem != null;
    if (wasHome) {
      tab.loadProblem = tab.firstTarget = tab.pendingTarget = null;
      tab.webCtrl = null;
      tab.viewRevision++;
    }
    setState(() {
      tab.url = target;
      tab.title = target;
      tab.detected.clear();
      _urlCtrl.text = target;
    });
    if (!wasHome) {
      unawaited(_loadTarget(tab, target));
    }
  }

  void _goHome() {
    _activeTab.startupTimer?.cancel();
    _activeTab.webCtrl = null;
    _activeTab.firstTarget = _activeTab.pendingTarget = _activeTab.loadProblem = null;
    _activeTab.viewRevision++;
    setState(() {
      _activeTab.url = '';
      _activeTab.title = 'Browser Home';
      _activeTab.detected.clear();
      _urlCtrl.text = '';
    });
  }

  bool _isTikTokOrInstagram(String url) {
    final h = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    return h == 'tiktok.com' ||
        h.endsWith('.tiktok.com') ||
        h == 'instagram.com' ||
        h.endsWith('.instagram.com');
  }

  Future<void> _handleFabDownload(_BrowserTabState t) async {
    if (PixeldrainService.isPixeldrainFileUrl(t.url)) {
      await _promptPixeldrainInspectDownload(t.url);
      return;
    }
    if (_isTikTokOrInstagram(t.url) && t.webCtrl != null) {
      try {
        final raw = await t.webCtrl!.evaluateJavascript(
          source: BrowserSnifferService.activeMediaSnapshotJs,
        );
        if (!mounted) return;
        if (raw is Map) {
          final snap = Map<String, dynamic>.from(raw);
          if (snap['ok'] == true &&
              snap['url'] != null &&
              snap['url'].toString().isNotEmpty) {
            final resolvedUrl = snap['url'].toString();
            final kind = (snap['kind'] ?? 'media').toString();
            if (kind == 'download') {
              await _downloadMedia(SniffedMedia(
                url: resolvedUrl,
                title: t.title.isNotEmpty ? t.title : 'video',
                kind: 'mp4',
                referer: t.url,
              ));
            } else {
              await MediaDownloadDialog.show(
                context,
                controller: widget.controller,
                initialUrl: resolvedUrl,
              );
            }
            return;
          }
          if (snap['ambiguous'] == true) {
            final reason = (snap['reason'] ??
                    'Could not confirm the exact video URL. Use Share -> Copy Link on the video.')
                .toString();
            await _showManualShareFallbackDialog(reason);
            return;
          }
        }
      } catch (_) {}
    }

    if (t.detected.isNotEmpty && !MediaService.isMediaSiteUrl(t.url)) {
      _showDetectedSheet();
    } else {
      await MediaDownloadDialog.show(
        context,
        controller: widget.controller,
        initialUrl: t.url,
      );
    }
  }

  Future<void> _showManualShareFallbackDialog(String reason) async {
    var shareLink = '';
    final submitted = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Confirm Current Video Link'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(reason, style: const TextStyle(fontSize: 13)),
            const SizedBox(height: 12),
            TextFormField(
              onChanged: (v) => shareLink = v,
              decoration: const InputDecoration(
                labelText: 'Paste copied Share link (optional)',
                hintText: 'https://www.tiktok.com/... or https://www.instagram.com/reel/...',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, shareLink.trim()),
            child: const Text('Inspect Link'),
          ),
        ],
      ),
    );

    if (submitted != null && submitted.isNotEmpty && mounted) {
      await MediaDownloadDialog.show(
        context,
        controller: widget.controller,
        initialUrl: submitted,
      );
    }
  }

  Future<void> _promptPixeldrainInspectDownload(String rawUrl) async {
    final info = await PixeldrainService.inspect(rawUrl);
    if (!mounted) return;
    var name = info?.name ?? PixeldrainService.extractFileId(rawUrl) ?? 'pixeldrain_file';
    var useFastMirror = widget.controller.pixeldrainFastMirror;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          title: const Text('Pixeldrain File Inspection'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextFormField(
                initialValue: name,
                onChanged: (v) => name = v,
                decoration: const InputDecoration(
                  labelText: 'File Name',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              Text('Type: ${info?.fileTypeLabel ?? 'File'}'),
              Text(
                'Size: ${info?.sizeBytes != null ? '${(info!.sizeBytes! / (1024 * 1024)).toStringAsFixed(2)} MB' : 'Unknown'}',
              ),
              Text(
                'Integrity: ${info?.hasSha256 == true ? 'Official SHA-256 Verified' : 'Unverified (No Hash)'}',
              ),
              const SizedBox(height: 6),
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: useFastMirror,
                onChanged: (v) => setModal(() => useFastMirror = v ?? false),
                title: const Text(
                  'Use optional third-party fast mirror (official is default)',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, true),
              icon: const Icon(Icons.download_rounded),
              label: const Text('Start Download'),
            ),
          ],
        ),
      ),
    );
    final chosenName = name.trim();
    if (confirmed == true && mounted) {
      final uiId = await _capturePixeldrain(rawUrl,
        filename: chosenName.isNotEmpty ? chosenName : info?.name,
        expectedSha256: info?.sha256,
        mirror: useFastMirror,
      );
      if (DownloadLaunchPolicy.shouldShowProgressDialogAfterStart &&
          mounted &&
          uiId > 0) {
        await DownloadProgressDialog.show(
          context,
          controller: widget.controller,
          uiId: uiId,
        );
      }
    }
  }

  void _addDetected(
    _BrowserTabState tab,
    SniffedMedia media, {
    bool isIframe = false,
    bool isMuted = false,
    bool isHidden = false,
    bool isAutoplay = false,
    bool isPlayerVisible = true,
    bool hasAnchorOverlay = false,
    double? durationSeconds,
  }) {
    // Suppress background preloaded Instagram/TikTok streams so FAB only targets
    // the single visible active reel/video via ActiveMediaSnapshot.
    if (_isTikTokOrInstagram(tab.url)) return;
    final rankRes = MediaStreamRanker.scoreCandidate(
      DetectedMediaCandidate(
        url: media.url,
        pageUrl: tab.url,
        referer: media.referer,
        title: media.title,
        mediaKind: media.kind,
        isIframe: isIframe,
        isMuted: isMuted,
        isHidden: isHidden,
        isAutoplay: isAutoplay,
        isPlayerVisible: isPlayerVisible,
        hasAnchorOverlay: hasAnchorOverlay,
        durationSeconds: durationSeconds,
      ),
    );
    if (rankRes.isLikelyAd) return;
    if (tab.detected.any((m) => m.url == media.url)) return;
    if (!mounted) return;
    setState(() {
      tab.detected.insert(0, media);
      if (tab.detected.length > 30) tab.detected.removeLast();
    });
  }

  Future<MediaInspectionResult?> _readOpenPlaylist(String url) async {
    final tab = _activeTab;
    final ctrl = tab.webCtrl;
    final id = MediaService.classifyYouTubeUrl(url).playlistId;
    if (id == null || id.isEmpty || tab.isPrivate || ctrl == null) return null;
    final before = await ctrl.getUrl();
    if (before == null || before.scheme != 'https' ||
        !const {'www.youtube.com','m.youtube.com','youtube.com'}.contains(before.host) ||
        before.path != '/playlist' || before.queryParameters['list'] != id) return null;
    final revision = MediaService.sessionRevision;
    final raw = await ctrl.evaluateJavascript(source: r'''
      (() => JSON.stringify(Array.from(document.querySelectorAll(
        'ytd-playlist-video-renderer,ytm-playlist-video-renderer'
      )).slice(0,2000).map(row => {
        const a = row.querySelector('a[href*="watch?"]');
        if (!a) return null;
        const u = new URL(a.href,location.href);
        return [u.searchParams.get('v'),(a.title || a.textContent || '').trim().slice(0,300),
          u.searchParams.get('index')];
      })))()
    ''');
    if (!mounted || _activeTab != tab || raw is! String || raw.length > 1200000 ||
        before.toString() != (await ctrl.getUrl()).toString() ||
        revision != MediaService.sessionRevision) return null;
    final entries = <PlaylistEntry>[];
    for (final row in jsonDecode(raw) as List) {
      if (row is! List || row.length != 3) continue;
      final vid = row.first?.toString() ?? '';
      if (!RegExp(r'^[\w-]{11}$').hasMatch(vid)) continue;
      entries.add(PlaylistEntry(index: int.tryParse('${row[2]}') ?? entries.length+1,
          title: row[1].toString(), videoId: vid,
          url: 'https://www.youtube.com/watch?v=$vid'));
    }
    if (entries.isEmpty) return null;
    return MediaInspectionResult(title: tab.title, playlistId: id,
        isPlaylist: true, playlistEntries: entries);
  }

  Future<void> _forgetSite(_BrowserTabState tab) async {
    final ctrl = tab.webCtrl;
    final uri = Uri.tryParse(tab.url);
    if (ctrl == null || uri == null || uri.scheme != 'https') return;
    final allowed = await showDialog<bool>(context: context, builder: (ctx) =>
      AlertDialog(title: Text('Clear site data for ${uri.host}?'),
        content: const Text('Clear local storage and accessible site cookies. '
          'You may need to sign in again. Shared domain cookies are kept.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx,false),child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx,true),child: const Text('Clear')),
        ]));
    if (!mounted || allowed != true || (await ctrl.getUrl())?.origin != uri.origin) return;
    MediaService.invalidateSite(uri.host);
    var complete = true;
    try {
      final cm = CookieManager.instance(webViewEnvironment: _isolatedWebViewEnv);
      final address = WebUri(uri.toString());
      for (final c in await cm.getCookies(url: address)) {
        if (c.domain != uri.host || c.path == null) {
          complete = false;
          continue;
        }
        if (!await cm.deleteCookie(url: address, name: c.name,
            domain: c.domain, path: c.path!)) complete = false;
      }
      final cleared = await ctrl.evaluateJavascript(source:
        '(() => { if (location.origin !== ${jsonEncode(uri.origin)}) return false; '
        'localStorage.clear(); sessionStorage.clear(); return true; })()');
      if (cleared != true) complete = false;
      if ((await ctrl.getUrl())?.origin == uri.origin) await ctrl.reload();
    } catch (_) {
      complete = false;
    }
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:
      Text(complete ? 'Site storage cleared.' : 'Some data remains. Use the site’s Sign out option.')));
  }

  Future<String?> _readCookiesForUrl(String url) async {
    try {
      final cm = CookieManager.instance(webViewEnvironment: _isolatedWebViewEnv);
      final list = await cm.getCookies(url: WebUri(url));
      if (list.isEmpty) return null;
      return list.map((c) => '${c.name}=${c.value}').join('; ');
    } catch (_) {
      return null;
    }
  }

  final _activeCaptures = <String, Future<int>>{};

  Future<int> _capturePixeldrain(String url, {String? filename, String? referer,
      String? userAgent, String? cookies, String? expectedSha256, bool? mirror}) {
    final id = PixeldrainService.extractFileId(url) ?? url;
    final key = 'web-${DateTime.now().microsecondsSinceEpoch}';
    final controller = widget.controller;
    final messages = ScaffoldMessenger.of(context);
    return _activeCaptures.putIfAbsent(id, () async {
      try {
        while (mounted) {
          var outcome = CaptureOutcome.failed;
          var uiId = -1;
          try {
            uiId = await controller.addDownloadDurable(url: url,
              captureKey: key, filename: filename, referer: referer,
              userAgent: userAgent, cookies: cookies, expectedSha256: expectedSha256,
              usePixeldrainFastMirror: mirror, onOutcome: (v) => outcome = v);
          } catch (_) {
            uiId = controller.acceptedTask(key) ?? -1;
          }
          if (uiId > 0) return uiId;
          if (outcome == CaptureOutcome.duplicateSkipped) {
            if (messages.mounted) {
              messages.showSnackBar(const SnackBar(content: Text('Duplicate skipped by download settings.')));
            }
            break;
          }
          if (!mounted) {
            if (messages.mounted) {
              messages.showSnackBar(const SnackBar(content: Text('Download not saved. Retry from Add Download.')));
            }
            break;
          }
          final retry = await showDialog<bool>(
            context: context, barrierDismissible: false,
            builder: (ctx) => AlertDialog(
              title: const Text('Download not saved'),
              content: const Text('Check the destination and available storage, then retry.'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Retry')),
              ],
            ));
          if (retry != true) break;
        }
        return -1;
      } finally {
        _activeCaptures.remove(id);
      }
    });
  }

  Future<void> _downloadMedia(SniffedMedia media) async {
    final pageUrl = _activeTab.url;
    final mediaUri = Uri.tryParse(media.url);
    final pageUri = Uri.tryParse(pageUrl);
    final sameOriginPage = mediaUri != null &&
        pageUri != null &&
        OfflineBundleRunner.isSameOrigin(mediaUri, pageUri);
    final cookies = await _readCookiesForUrl(media.url) ??
        (sameOriginPage ? await _readCookiesForUrl(pageUrl) : null);
    if (PixeldrainService.isPixeldrainFileUrl(media.url)) {
      final uiId = await _capturePixeldrain(media.url,
        referer: media.referer ?? (pageUrl.isNotEmpty ? pageUrl : null),
        cookies: cookies,
      );
      if (mounted && uiId > 0) {
        final item = widget.controller.items
            .where((i) => i.uiId == uiId)
            .firstOrNull;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Pixeldrain inspected & queued: ${item?.filename ?? media.title}',
            ),
          ),
        );
      }
      return;
    }
    var targetUrl = media.url;
    String? chosenLabel;
    if (media.kind == 'hls') {
      final client = http.Client();
      try {
        final parsed = await HlsDownloadPipeline.fetchAndParse(
          client,
          Uri.parse(media.url),
          headers: {
            if (media.referer != null && media.referer!.isNotEmpty)
              'Referer': media.referer!,
            if (cookies != null && cookies.isNotEmpty) 'Cookie': cookies,
          },
        );
        if (parsed.drmState == StreamDrmState.drmProtected ||
            parsed.drmState == StreamDrmState.unsupportedEncryption) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  '${parsed.drmState.code}: ${parsed.drmDetail ?? "Encrypted stream cannot be downloaded."}',
                ),
              ),
            );
          }
          return;
        }
        if (parsed.isMaster && parsed.variants.isNotEmpty && mounted) {
          final picked = await showDialog<HlsVariant>(
            context: context,
            builder: (ctx) => SimpleDialog(
              title: const Text('Select HLS Quality'),
              children: [
                for (final v in parsed.variants)
                  SimpleDialogOption(
                    onPressed: () => Navigator.of(ctx).pop(v),
                    child: Text(v.displayLabel),
                  ),
              ],
            ),
          );
          if (picked == null) return;
          targetUrl = picked.uri.toString();
          chosenLabel = picked.displayLabel;
        }
      } catch (_) {
        // Fall through to controller if probe fails transiently
      } finally {
        client.close();
      }
    }

    final ext = media.kind == 'audio'
        ? 'm4a'
        : (media.kind == 'hls' || media.kind == 'dash' || media.kind == 'mp4')
            ? 'mp4'
            : null;
    final safeName = media.title
        .replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_')
        .trim();
    final filename = (ext != null && !safeName.toLowerCase().endsWith('.$ext'))
        ? '$safeName.$ext'
        : (safeName.isNotEmpty ? safeName : null);

    final uiId = widget.controller.addDownload(
      url: targetUrl,
      filename: filename,
      sourcePageUrl: pageUrl.isNotEmpty ? pageUrl : null,
      referer: media.referer ?? (pageUrl.isNotEmpty ? pageUrl : null),
      cookies: cookies,
    );
    if (chosenLabel != null) {
      widget.controller.findByUiId(uiId)?.mediaQualityLabel = chosenLabel;
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Queued: ${filename ?? targetUrl}')),
      );
    }
  }

  Future<void> _saveOfflineBundle() async {
    final tab = _activeTab;
    final ctrl = tab.webCtrl;
    if (ctrl == null || tab.url.isEmpty || tab.isOfflineBundle) return;
    final html = (await ctrl.getHtml()) ?? '';
    final collected = await ctrl.evaluateJavascript(
      source: r'''
(() => {
  const out = new Set();
  document.querySelectorAll('img[src],video[src],audio[src],source[src]').forEach(e => {
    const v = e.getAttribute('src');
    if (v) out.add(v);
  });
  document.querySelectorAll('link[rel="stylesheet"][href],link[rel*="icon"][href]').forEach(e => {
    const v = e.getAttribute('href');
    if (v) out.add(v);
  });
  return Array.from(out);
})();
''',
    );
    final assetUrls =
        (collected is List) ? collected.whereType<String>().toList() : <String>[];
    final cookies = await _readCookiesForUrl(tab.url);
    final uiId = await widget.controller.addOfflineBundle(
      pageUrl: tab.url,
      pageTitle: tab.title,
      htmlContent: html,
      assetUrls: assetUrls,
      cookies: cookies,
    );
    if (!mounted) return;
    if (uiId > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Offline Study Bundle added to Downloads — Pause, Resume, or Stop anytime.'),
          duration: Duration(seconds: 3),
        ),
      );
      if (DownloadLaunchPolicy.shouldShowProgressDialogAfterStart) {
        DownloadProgressDialog.show(
          context,
          controller: widget.controller,
          uiId: uiId,
        );
      }
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not start Offline Study Bundle.')),
      );
    }
  }

  Future<void> _toggleCurrentBookmark() async {
    final tab = _activeTab;
    if (tab.url.isEmpty || tab.isOfflineBundle) return;
    final existing = _bookmarksService.findByUrl(tab.url);
    if (existing != null) {
      await _bookmarksService.remove(existing.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Removed bookmark: ${existing.title}')),
      );
      return;
    }
    final bm = await _bookmarksService.addOrUpdate(
      url: tab.url,
      title: tab.title.isNotEmpty ? tab.title : tab.url,
    );
    if (!mounted || bm == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Bookmarked: ${bm.title}')),
    );
  }

  void _showDetectedSheet() {
    final items = _activeTab.detected;
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: items.length,
        itemBuilder: (ctx, i) {
          final m = items[i];
          return ListTile(
            leading: Icon(
              m.kind == 'audio'
                  ? Icons.audiotrack
                  : m.kind == 'file'
                      ? Icons.insert_drive_file
                      : Icons.video_file,
            ),
            title: Text(m.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              '${m.kind.toUpperCase()} • ${m.url}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                _downloadMedia(m);
              },
              child: const Text('Download'),
            ),
          );
        },
      ),
    );
  }

  static const List<(String, String)> _quickAccessSites = [
    ('YouTube', 'https://m.youtube.com'),
    ('Instagram', 'https://www.instagram.com'),
    ('TikTok', 'https://www.tiktok.com'),
    ('Facebook', 'https://m.facebook.com'),
    ('X', 'https://x.com'),
    ('Archive.org', 'https://archive.org'),
    ('PakDM GitHub', 'https://github.com/adrees20222/pak-download-manager'),
  ];

  Widget _buildBrowserHome() {
    return ListenableBuilder(
      listenable: _bookmarksService,
      builder: (context, _) {
        final bms = _bookmarksService.bookmarks;
        return ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const SizedBox(height: 12),
            const Icon(Icons.public_rounded, size: 52, color: Color(0xFF0E7C5B)),
            const SizedBox(height: 10),
            const Text(
              'PakDM Browser',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              Platform.isWindows
                  ? 'Chromium-based WebView2 • Aggressive Shield, Bookmarks & Smart Media Capture'
                  : 'Android WebView • Aggressive Shield, Bookmarks & Smart Media Capture',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 18),
            TextField(
              textInputAction: TextInputAction.search,
              onSubmitted: _navigateActive,
              decoration: InputDecoration(
                hintText: 'Search Google or enter website URL...',
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(28),
                ),
              ),
            ),
            const SizedBox(height: 22),
            const Text(
              'Quick Access',
              textAlign: TextAlign.center,
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
            ),
            const SizedBox(height: 10),
            Wrap(
              alignment: WrapAlignment.center,
              runAlignment: WrapAlignment.center,
              spacing: 10,
              runSpacing: 10,
              children: _quickAccessSites.map((q) {
                final (label, url) = q;
                return ActionChip(
                  avatar: Icon(
                    label == 'PakDM GitHub'
                        ? Icons.code_rounded
                        : Icons.language_rounded,
                    size: 16,
                  ),
                  label: Text(label),
                  onPressed: () => _navigateActive(url),
                );
              }).toList(),
            ),
            const SizedBox(height: 22),
            Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                const Text(
                  'Bookmarks',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                ),
                TextButton.icon(
                  onPressed: () => BookmarksManagerDialog.show(
                    context,
                    service: _bookmarksService,
                    defaultExportDir: widget.controller.defaultSaveDir,
                    onOpenUrl: _navigateActive,
                  ),
                  icon: const Icon(Icons.bookmarks_outlined, size: 16),
                  label: const Text('Manage'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (bms.isEmpty)
              Text(
                'No custom bookmarks yet — open any site and tap Add Bookmark.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              )
            else
              Wrap(
                alignment: WrapAlignment.center,
                runAlignment: WrapAlignment.center,
                spacing: 10,
                runSpacing: 10,
                children: bms.map((b) {
                  return GestureDetector(
                    onLongPress: () => BookmarksManagerDialog.show(
                      context,
                      service: _bookmarksService,
                      defaultExportDir: widget.controller.defaultSaveDir,
                      onOpenUrl: _navigateActive,
                    ),
                    child: ActionChip(
                      avatar: const Icon(Icons.star_rounded, size: 16),
                      label: Text(b.title),
                      onPressed: () => _navigateActive(b.url),
                    ),
                  );
                }).toList(),
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final supported = BrowserTabView.platformSupportedOverrideForTest ??
        (!kIsWeb && (Platform.isAndroid || Platform.isWindows));
    if (!supported) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Built-in Chromium Browser is supported on Windows and Android.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    if (_webView2Missing) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.web_asset_off_rounded, size: 48),
                const SizedBox(height: 12),
                const Text(
                  'Microsoft Edge WebView2 Runtime Required',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                const Text(
                  'PakDM Built-in Browser uses Microsoft Edge WebView2 on Windows. '
                  'Install the free official runtime and restart PakDM.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () => DeveloperAboutDialog.openUrl(
                    context,
                    'https://go.microsoft.com/fwlink/p/?LinkId=2124703',
                  ),
                  icon: const Icon(Icons.open_in_new),
                  label: const Text('Download WebView2 Runtime'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final tab = _activeTab;
    return Column(
      children: [
        // Multi-Tab Strip
        SizedBox(
          height: 38,
          child: Row(
            children: [
              Expanded(
                child: ListView.builder(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  itemCount: _tabs.length,
                  itemBuilder: (_, i) {
                    final t = _tabs[i];
                    final selected = i == _activeIndex;
                    return Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: InputChip(
                        selected: selected,
                        label: SizedBox(
                          width: 96,
                          child: Text(
                            t.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        onPressed: () => _switchActiveTab(i),
                        onDeleted: () => _closeTab(i),
                      ),
                    );
                  },
                ),
              ),
              IconButton(
                tooltip: 'New Tab',
                icon: const Icon(Icons.add_box_outlined, size: 20),
                onPressed: () => _openInNewTab(),
              ),
              IconButton(
                tooltip: 'New Private Tab (No Recovery History)',
                icon: const Icon(Icons.visibility_off_outlined, size: 18),
                onPressed: () => _openInNewTab('', true),
              ),
            ],
          ),
        ),
        // Navigation Bar (responsive: compact single-row on Android/narrow screens to prevent overflow)
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 2, 6, 4),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final compact = Platform.isAndroid || constraints.maxWidth < 640;
              final compactBtnConstraints = const BoxConstraints(
                minWidth: 36,
                minHeight: 36,
              );
              final compactBtnPadding = const EdgeInsets.all(6);

              Widget buildShieldButton() {
                return ListenableBuilder(
                  listenable: _shieldService,
                  builder: (context, _) {
                    final totalBlocked = _blockedAdsCount +
                        _blockedTrackersCount +
                        _blockedPopupsCount;
                    final host =
                        Uri.tryParse(tab.url)?.host.toLowerCase() ?? '';
                    final siteOff = _shieldService.isHostDisabled(host);
                    final active =
                        _shieldMode == BrowserShieldMode.aggressive && !siteOff;
                    final siteRulesCount =
                        _shieldService.allRulesForHost(host).length;
                    return PopupMenuButton<String>(
                      padding: compact ? compactBtnPadding : const EdgeInsets.all(8),
                      constraints: compact ? compactBtnConstraints : null,
                      tooltip:
                          'PakDM Shield: ${active ? 'Aggressive' : 'Off'} ($totalBlocked blocked)',
                      icon: Icon(
                        active
                            ? Icons.verified_user_rounded
                            : Icons.shield_outlined,
                        size: 20,
                        color: active ? const Color(0xFF0E7C5B) : null,
                      ),
                      onSelected: (choice) async {
                        if (choice == 'forget_site') {
                          await _forgetSite(tab);
                        } else if (choice == 'mode_aggressive') {
                          await _shieldService
                              .setGlobalMode(BrowserShieldMode.aggressive);
                          await _applyShieldChange();
                        } else if (choice == 'mode_off') {
                          await _shieldService
                              .setGlobalMode(BrowserShieldMode.off);
                          await _applyShieldChange();
                        } else if (choice == 'toggle_site' && host.isNotEmpty) {
                          await _shieldService.toggleHostDisabled(host);
                          await _applyShieldChange(host: host);
                        } else if (choice == 'block_element') {
                          await _launchElementPicker();
                        } else if (choice == 'manage_rules') {
                          if (!mounted) return;
                          await BlockedElementsDialog.show(
                            this.context,
                            service: _shieldService,
                            currentHost: host,
                            onRulesChanged: () async {
                              await _applyShieldChange(host: host);
                            },
                          );
                        } else if (choice == 'update_filters') {
                          if (!mounted) return;
                          await _showFilterUpdaterDialog();
                        } else if (choice == 'adblock_diagnostics') {
                          if (!mounted) return;
                          await _showAdblockDiagnosticsDialog(tab);
                        }
                      },
                      itemBuilder: (_) => [
                        CheckedPopupMenuItem(
                          value: 'mode_aggressive',
                          checked: _shieldMode == BrowserShieldMode.aggressive,
                          child: const Text('PakDM Shield: Aggressive'),
                        ),
                        CheckedPopupMenuItem(
                          value: 'mode_off',
                          checked: _shieldMode == BrowserShieldMode.off,
                          child: const Text('PakDM Shield: Off'),
                        ),
                        const PopupMenuDivider(),
                        PopupMenuItem(
                          enabled: false,
                          child: Text(
                            'Ads: $_blockedAdsCount  •  Trackers: $_blockedTrackersCount  •  Popups: $_blockedPopupsCount',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        const PopupMenuDivider(),
                        if (tab.url.isNotEmpty && !tab.isOfflineBundle)
                          const PopupMenuItem(
                            value: 'block_element',
                            child: Row(
                              children: [
                                Icon(Icons.ads_click_rounded, size: 18),
                                SizedBox(width: 8),
                                Text('Block Element...'),
                              ],
                            ),
                          ),
                        PopupMenuItem(
                          value: 'manage_rules',
                          child: Row(
                            children: [
                              const Icon(Icons.rule_rounded, size: 18),
                              const SizedBox(width: 8),
                              Text(
                                'Manage Rules${siteRulesCount > 0 ? ' ($siteRulesCount)' : ''}',
                              ),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'update_filters',
                          child: Row(
                            children: [
                              const Icon(Icons.cloud_download_outlined, size: 18),
                              const SizedBox(width: 8),
                              Text(
                                AdblockFilterUpdater.shared.hasActivatedOnce
                                    ? 'Update Adblock Filters...'
                                    : 'Enable Updated Filters...',
                              ),
                            ],
                          ),
                        ),
                        if (tab.url.startsWith('https://'))
                          const PopupMenuItem(value: 'forget_site',
                            child: Text('Clear this site’s data…')),
                        const PopupMenuItem(
                          value: 'adblock_diagnostics',
                          child: Row(
                            children: [
                              Icon(Icons.analytics_outlined, size: 18),
                              SizedBox(width: 8),
                              Text('Adblock Diagnostics...'),
                            ],
                          ),
                        ),
                        if (host.isNotEmpty)
                          PopupMenuItem(
                            value: 'toggle_site',
                            child: Text(
                              siteOff
                                  ? 'Enable Shield on $host'
                                  : 'Turn Shield Off for $host',
                            ),
                          ),
                      ],
                    );
                  },
                );
              }

              if (compact) {
                return Row(
                  children: [
                    IconButton(
                      tooltip: 'Back',
                      padding: compactBtnPadding,
                      constraints: compactBtnConstraints,
                      icon: const Icon(Icons.arrow_back, size: 20),
                      onPressed: () => tab.webCtrl?.goBack(),
                    ),
                    IconButton(
                      tooltip: 'Reload',
                      padding: compactBtnPadding,
                      constraints: compactBtnConstraints,
                      icon: const Icon(Icons.refresh, size: 20),
                      onPressed: () => tab.webCtrl?.reload(),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: TextField(
                        controller: _urlCtrl,
                        textInputAction: TextInputAction.search,
                        style: const TextStyle(fontSize: 13.5),
                        decoration: InputDecoration(
                          hintText: 'Search or enter URL...',
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(24),
                          ),
                        ),
                        onSubmitted: _navigateActive,
                      ),
                    ),
                    const SizedBox(width: 2),
                    buildShieldButton(),
                    PopupMenuButton<String>(
                      tooltip: 'More browser actions',
                      padding: compactBtnPadding,
                      constraints: compactBtnConstraints,
                      icon: const Icon(Icons.more_vert_rounded, size: 20),
                      onSelected: (choice) async {
                        switch (choice) {
                          case 'home':
                            _goHome();
                            break;
                          case 'forward':
                            await tab.webCtrl?.goForward();
                            break;
                          case 'bookmark_toggle':
                            await _toggleCurrentBookmark();
                            break;
                          case 'bookmarks_manager':
                            if (!mounted) return;
                            await BookmarksManagerDialog.show(
                              this.context,
                              service: _bookmarksService,
                              defaultExportDir: widget.controller.defaultSaveDir,
                              onOpenUrl: _navigateActive,
                            );
                            break;
                          case 'block_element':
                            await _launchElementPicker();
                            break;
                          case 'zap_overlay':
                            await _zapBlockingOverlay();
                            break;
                          case 'offline_bundle':
                            await _saveOfflineBundle();
                            break;
                        }
                      },
                      itemBuilder: (_) {
                        final hasLivePage =
                            tab.url.isNotEmpty && !tab.isOfflineBundle;
                        final saved = hasLivePage &&
                            _bookmarksService.isBookmarked(tab.url);
                        return [
                          const PopupMenuItem(
                            value: 'home',
                            child: Row(
                              children: [
                                Icon(Icons.home_outlined, size: 18),
                                SizedBox(width: 10),
                                Text('Home'),
                              ],
                            ),
                          ),
                          const PopupMenuItem(
                            value: 'forward',
                            child: Row(
                              children: [
                                Icon(Icons.arrow_forward, size: 18),
                                SizedBox(width: 10),
                                Text('Forward'),
                              ],
                            ),
                          ),
                          const PopupMenuDivider(),
                          if (hasLivePage)
                            PopupMenuItem(
                              value: 'bookmark_toggle',
                              child: Row(
                                children: [
                                  Icon(
                                    saved
                                        ? Icons.star_rounded
                                        : Icons.star_border_rounded,
                                    size: 18,
                                    color: saved ? Colors.amber.shade700 : null,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(saved
                                      ? 'Remove Bookmark'
                                      : 'Add Bookmark'),
                                ],
                              ),
                            ),
                          const PopupMenuItem(
                            value: 'bookmarks_manager',
                            child: Row(
                              children: [
                                Icon(Icons.bookmarks_outlined, size: 18),
                                SizedBox(width: 10),
                                Text('Manage Bookmarks'),
                              ],
                            ),
                          ),
                          if (hasLivePage) ...[
                            const PopupMenuDivider(),
                            const PopupMenuItem(
                              value: 'block_element',
                              child: Row(
                                children: [
                                  Icon(Icons.ads_click_rounded, size: 18),
                                  SizedBox(width: 10),
                                  Text('Block Element'),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'zap_overlay',
                              child: Row(
                                children: [
                                  Icon(Icons.layers_clear_outlined, size: 18),
                                  SizedBox(width: 10),
                                  Text('Remove Overlay'),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'offline_bundle',
                              child: Row(
                                children: [
                                  Icon(Icons.save_alt_rounded, size: 18),
                                  SizedBox(width: 10),
                                  Text('Save Offline Study Bundle'),
                                ],
                              ),
                            ),
                          ],
                        ];
                      },
                    ),
                  ],
                );
              }

              return Row(
                children: [
                  IconButton(
                    tooltip: 'Browser Home',
                    icon: const Icon(Icons.home_outlined, size: 20),
                    onPressed: _goHome,
                  ),
                  IconButton(
                    tooltip: 'Back',
                    icon: const Icon(Icons.arrow_back, size: 20),
                    onPressed: () => tab.webCtrl?.goBack(),
                  ),
                  IconButton(
                    tooltip: 'Reload',
                    icon: const Icon(Icons.refresh, size: 20),
                    onPressed: () => tab.webCtrl?.reload(),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _urlCtrl,
                      textInputAction: TextInputAction.search,
                      decoration: InputDecoration(
                        hintText: 'Search or enter URL...',
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                        ),
                      ),
                      onSubmitted: _navigateActive,
                    ),
                  ),
                  if (tab.url.isNotEmpty && !tab.isOfflineBundle)
                    ListenableBuilder(
                      listenable: _bookmarksService,
                      builder: (context, _) {
                        final saved = _bookmarksService.isBookmarked(tab.url);
                        return IconButton(
                          tooltip: saved
                              ? 'Remove Bookmark'
                              : 'Bookmark This Page',
                          icon: Icon(
                            saved
                                ? Icons.star_rounded
                                : Icons.star_border_rounded,
                            size: 20,
                            color: saved ? Colors.amber.shade700 : null,
                          ),
                          onPressed: _toggleCurrentBookmark,
                        );
                      },
                    ),
                  IconButton(
                    tooltip: 'Bookmarks Manager',
                    icon: const Icon(Icons.bookmarks_outlined, size: 20),
                    onPressed: () => BookmarksManagerDialog.show(
                      context,
                      service: _bookmarksService,
                      defaultExportDir: widget.controller.defaultSaveDir,
                      onOpenUrl: _navigateActive,
                    ),
                  ),
                  buildShieldButton(),
                  if (tab.url.isNotEmpty && !tab.isOfflineBundle)
                    IconButton(
                      tooltip: 'Block Element (Picker)',
                      icon: const Icon(Icons.ads_click_rounded, size: 20),
                      onPressed: _launchElementPicker,
                    ),
                  if (tab.url.isNotEmpty && !tab.isOfflineBundle)
                    IconButton(
                      tooltip: 'Hide Blocking Overlay (Zapper)',
                      icon: const Icon(Icons.layers_clear_outlined, size: 20),
                      onPressed: _zapBlockingOverlay,
                    ),
                  if (tab.url.isNotEmpty && !tab.isOfflineBundle)
                    IconButton(
                      tooltip: 'Save Offline Study Bundle',
                      icon: const Icon(Icons.save_alt_rounded, size: 20),
                      onPressed: _saveOfflineBundle,
                    ),
                ],
              );
            },
          ),
        ),
        ListenableBuilder(
          listenable: _bookmarksService,
          builder: (context, _) {
            if (!_bookmarksService.showBookmarksBar ||
                _bookmarksService.bookmarks.isEmpty) {
              return const SizedBox.shrink();
            }
            return SizedBox(
              height: 34,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                children: [
                  ..._bookmarksService.bookmarks.take(12).map((bm) => Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ActionChip(
                          visualDensity: VisualDensity.compact,
                          avatar: const Icon(Icons.star_rounded, size: 14),
                          label: Text(
                            bm.title,
                            style: const TextStyle(fontSize: 11.5),
                          ),
                          onPressed: () => _navigateActive(bm.url),
                        ),
                      )),
                ],
              ),
            );
          },
        ),
        if (tab.loading)
          LinearProgressIndicator(value: tab.progress > 0 ? tab.progress : null),
        Builder(
          builder: (context) {
            final rec = _refreshCoordinator.activeSession;
            if (rec == null || !rec.matchesTab(tab.id)) {
              return const SizedBox.shrink();
            }
            final savedText = DownloadItem.formatBytes(rec.savedBytes);
            final cs = Theme.of(context).colorScheme;
            return Material(
              color: cs.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Icon(
                      rec.phase == AddressRefreshPhase.verifying
                          ? Icons.sync_rounded
                          : Icons.refresh_rounded,
                      size: 18,
                      color: cs.onPrimaryContainer,
                    ),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 340),
                      child: Text(
                        rec.phase == AddressRefreshPhase.verifying
                            ? 'Verifying new address for ${rec.filename}...'
                            : 'Refresh address: ${rec.filename} · $savedText saved',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: cs.onPrimaryContainer,
                        ),
                      ),
                    ),
                    if (rec.hasUnusedFallback)
                      TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        onPressed: () {
                          final nextUrl = _refreshCoordinator
                              .switchToFallbackPage(rec.sessionToken);
                          if (nextUrl != null && nextUrl.isNotEmpty) {
                            _navigateActive(nextUrl);
                          }
                        },
                        child: const Text('Try earlier page'),
                      ),
                    if (widget.onPasteRecoveryUrl != null)
                      TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        onPressed: () =>
                            widget.onPasteRecoveryUrl?.call(rec),
                        child: const Text('Paste address'),
                      ),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: () =>
                          _refreshCoordinator.cancelSession('Cancelled by user'),
                      child: const Text('Cancel'),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
        ListenableBuilder(
          listenable: AdblockFilterUpdater.shared,
          builder: (context, _) {
            final updater = AdblockFilterUpdater.shared;
            if (_showFilterGuide && !updater.pendingReloadPrompt && !_activeTab.isOfflineBundle) {
              return Material(
                color: Theme.of(context).colorScheme.secondaryContainer,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Row(children: [
                    Expanded(child: Text(updater.updating ? updater.progressText :
                      _guideFailed ? 'Update failed. Built-in filters are still on.' :
                      'Update free filters for fewer ads and pop-ups.',
                      style: Theme.of(context).textTheme.bodySmall)),
                    if (updater.updating)
                      const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    else TextButton(onPressed: _activateFilters, child: const Text('Update Now')),
                    TextButton(onPressed: () => setState(() => _showFilterGuide = false),
                        child: const Text('Later')),
                  ]),
                ),
              );
            }
            if (!AdblockFilterUpdater.shared.pendingReloadPrompt ||
                !_mayReload(_activeTab) ||
                _activeTab.url.isEmpty ||
                _activeTab.isOfflineBundle) {
              return const SizedBox.shrink();
            }
            final colorScheme = Theme.of(context).colorScheme;
            return Material(
              color: colorScheme.secondaryContainer,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(
                  children: [
                    Icon(Icons.shield_rounded,
                        size: 18, color: colorScheme.onSecondaryContainer),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Filters updated — Reload this page to apply.',
                        style: TextStyle(
                            fontSize: 12.5,
                            color: colorScheme.onSecondaryContainer),
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        final tab = _activeTab;
                        if (!_mayReload(tab)) return;
                        AdblockFilterUpdater.shared.dismissReloadPrompt();
                        tab.webCtrl?.reload();
                      },
                      child: const Text('Reload'),
                    ),
                    TextButton(
                      onPressed: AdblockFilterUpdater.shared.dismissReloadPrompt,
                      child: const Text('Later'),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
        Expanded(
          child: IndexedStack(
            index: _activeIndex,
            children: _tabs.map((t) {
              if (t.url.isEmpty) {
                return _buildBrowserHome();
              }
              final issue = _startupProblem ?? t.loadProblem;
              if (issue != null) return _browserProblem(t, issue);
              if (!_webViewEnvReady) {
                return const Center(child: CircularProgressIndicator());
              }
              final revision = t.viewRevision;
              if (t.firstTarget == null) {
                t.firstTarget = t.url;
                t.startupTimer = Timer(const Duration(seconds: 20), () {
                  if (mounted && _tabs.contains(t) && revision == t.viewRevision &&
                      t.webCtrl == null && t.url.isNotEmpty) {
                    setState(() => t.loadProblem = 'Browser tab could not start.');
                  }
                });
              }
              return Stack(
                key: ValueKey('tab_${t.id}_$revision'),
                children: [
                  InAppWebView(
                    webViewEnvironment: _isolatedWebViewEnv,
                    initialUrlRequest: URLRequest(url: WebUri(t.firstTarget!)),
                    initialUserScripts: !t.isOfflineBundle
                        ? UnmodifiableListView<UserScript>([
                            UserScript(
                              groupName: 'pakdm-media-sniffer',
                              source: BrowserSnifferService
                                  .documentStartMediaSnifferJs,
                              injectionTime:
                                  UserScriptInjectionTime.AT_DOCUMENT_START,
                              forMainFrameOnly: false,
                            ),
                            if (_isShieldActiveFor(t.url))
                              UserScript(
                                groupName: 'pakdm-shield',
                                source: BrowserSnifferService
                                    .buildDocumentStartShieldJs(
                                  pageUrl: t.url,
                                  earlyCss:
                                      BrowserSnifferService.cosmeticCss(t.url),
                                  scriptlets:
                                      BrowserSnifferService.scriptletJs(t.url),
                                ),
                                injectionTime:
                                    UserScriptInjectionTime.AT_DOCUMENT_START,
                                forMainFrameOnly: false,
                              ),
                          ])
                        : UnmodifiableListView<UserScript>(const []),
                    initialSettings: InAppWebViewSettings(
                      javaScriptEnabled: !t.isOfflineBundle,
                      mediaPlaybackRequiresUserGesture: false,
                      useOnDownloadStart: true,
                      useShouldInterceptRequest: true,
                      useShouldOverrideUrlLoading: true,
                      supportMultipleWindows: !t.isOfflineBundle,
                      javaScriptCanOpenWindowsAutomatically: false,
                    ),
                    onWebViewCreated: (ctrl) {
                      if (!mounted || !_tabs.contains(t) || revision != t.viewRevision ||
                          t.loadProblem != null) return;
                      t.startupTimer?.cancel();
                      t.webCtrl = ctrl;
                      final next = t.pendingTarget;
                      t.pendingTarget = null;
                      if (next != null && next != t.firstTarget) {
                        unawaited(_loadTarget(t, next));
                      }
                      ctrl.addJavaScriptHandler(
                        handlerName: 'pakdmMagnet',
                        callback: (args) {
                          if (args.isNotEmpty) {
                            final u = args.first?.toString() ?? '';
                            if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                              _handleTorrentOrMagnet(u);
                            }
                          }
                        },
                      );
                      ctrl.addJavaScriptHandler(
                        handlerName: 'pakdmMediaSniff',
                        callback: (args) {
                          if (!mounted || args.isEmpty || args.first is! Map) {
                            return;
                          }
                          final m = Map<String, dynamic>.from(args.first as Map);
                          final u = (m['url'] ?? '').toString().trim();
                          if (u.isEmpty) return;
                          final ref = (m['referer'] ?? t.url).toString();
                          final title = (m['title'] ?? t.title).toString();
                          final mimeType = (m['mimeType'] ?? '').toString();
                          final classified = BrowserSnifferService.classifyUrl(
                            u,
                            mimeType: mimeType.isNotEmpty ? mimeType : null,
                            pageTitle: title.isNotEmpty ? title : t.title,
                            referer: ref.isNotEmpty ? ref : t.url,
                          );
                          if (classified != null) _addDetected(t, classified);
                        },
                      );
                      ctrl.addJavaScriptHandler(
                        handlerName: 'pakdmShieldEvent',
                        callback: (args) {
                          if (!mounted || !_tabs.contains(t) || !_isShieldActiveFor(t.url) ||
                              args.isEmpty || args.first is! Map) { return; }
                          final event = args.first as Map;
                          if (t.diagnostics.acceptEvent(event) && event['kind'] == 'popup') {
                            _recordBlockedHit(popups: event['delta'] as int);
                          }
                        },
                      );
                      ctrl.addJavaScriptHandler(
                        handlerName: 'pakdmCosmeticProbe',
                        callback: (args) {
                          if (!mounted || !_tabs.contains(t) || !_isShieldActiveFor(t.url) ||
                              args.isEmpty || args.first is! Map || t.diagnostics.probeCount >= 48) { return ''; }
                          final data = args.first as Map;
                          if (data['generation'] != t.diagnostics.navGeneration) return '';
                          final host = data['host'];
                          if (host is! String || host.length > 253 ||
                              !RegExp(r'^[a-zA-Z0-9.-]+$') .hasMatch(host)) { return ''; }
                          final url = host == Uri.tryParse(t.url)?.host ? t.url : 'https://$host/';
                          if (!_isShieldActiveFor(url)) return '';
                          List<String> safeNames(dynamic values, int max) {
                            if (values is! List || values.length > max) return [];
                            final safe = RegExp(r'^[a-zA-Z_-][a-zA-Z0-9_-]{0,39}$');
                            return values.whereType<String>().where(safe.hasMatch).toSet().toList();
                          }
                          final classes = safeNames(data['classes'],120);
                          final ids = safeNames(data['ids'],80);
                          if (classes.isEmpty && ids.isEmpty) return '';
                          t.diagnostics.probeCount++;
                          return BrowserSnifferService.hiddenClassIdCss(url, classes:classes, ids:ids);
                        },
                      );
                      ctrl.addJavaScriptHandler(
                        handlerName: 'pakdmElementPicked',
                        callback: (args) async {
                          if (args.isEmpty || args.first is! Map) return false;
                          final m = Map<String, dynamic>.from(args.first as Map);
                          final host = (m['host'] ?? '').toString().toLowerCase();
                          final tabHost = Uri.tryParse(t.url)?.host.toLowerCase() ?? '';
                          if (host.isEmpty || (tabHost.isNotEmpty && host != tabHost)) {
                            return false;
                          }
                          final selector = (m['selector'] ?? '').toString();
                          final netUrl = (m['networkSourceUrl'] ?? '').toString();
                          final temporary = m['temporary'] == true;
                          final rule = await _shieldService.addElementRule(
                            host: host,
                            selector: selector,
                            networkSourceUrl: netUrl.isNotEmpty ? netUrl : null,
                            temporary: temporary,
                          );
                          if (!mounted || rule == null) return false;
                          ScaffoldMessenger.of(this.context).showSnackBar(
                            SnackBar(
                              content: Text(
                                temporary
                                    ? 'Hidden for this session: ${rule.selector}'
                                    : 'Blocked permanently on ${rule.host}: ${rule.selector}',
                              ),
                              action: SnackBarAction(
                                label: 'Undo',
                                onPressed: () async {
                                  await _shieldService.removeRule(rule.id);
                                  t.webCtrl?.reload();
                                },
                              ),
                            ),
                          );
                          return true;
                        },
                      );
                      ctrl.addJavaScriptHandler(
                        handlerName: 'pakdmMedia',
                        callback: (args) {
                          if (args.isNotEmpty && args.first is Map) {
                            final m = args.first as Map;
                            final u = m['url']?.toString() ?? '';
                            final classified = BrowserSnifferService.classifyUrl(
                              u,
                              pageTitle: m['title']?.toString() ?? t.title,
                              referer: m['referer']?.toString() ?? t.url,
                            );
                            if (classified != null) {
                              _addDetected(
                                t,
                                classified,
                                isIframe: m['isIframe'] == true,
                                isMuted: m['isMuted'] == true,
                                isHidden: m['isHidden'] == true,
                                isAutoplay: m['isAutoplay'] == true,
                                isPlayerVisible: m['isPlayerVisible'] != false,
                                hasAnchorOverlay: m['hasAnchorOverlay'] == true,
                                durationSeconds: (m['duration'] as num?)?.toDouble(),
                              );
                            }
                          }
                        },
                      );
                    },
                    onReceivedError: (ctrl, request, error) {
                      if (!mounted || !_tabs.contains(t) || revision != t.viewRevision ||
                          request.isForMainFrame != true ||
                          error.description.toLowerCase().contains('abort') ||
                          error.description.toLowerCase().contains('cancel')) return;
                      setState(() {
                        t.loading = false;
                        t.loadProblem = 'Page failed to load. Check the address or connection.';
                      });
                    },
                    onLoadStart: (ctrl, url) async {
                      if (!mounted || !_tabs.contains(t) || t.viewRevision != revision) return;
                      setState(() {
                        t.loading = true;
                        t.detected.clear();
                        t.diagnostics.resetForNavigation();
                        if (url != null) {
                          t.url = url.toString();
                          if (!t.isOfflineBundle) {
                            t.recoverySlots.recordTopLevelNavigation(t.url);
                          }
                          if (t == _activeTab) _urlCtrl.text = t.url;
                        }
                      });
                      if (url != null && !t.isOfflineBundle) {
                        final pageUrl = url.toString();
                        await _syncTabShieldScripts(t, pageUrl);
                        if (!mounted || !_tabs.contains(t) || t.url != pageUrl) return;
                        if (_isShieldActiveFor(pageUrl)) {
                          await ctrl
                              .evaluateJavascript(
                                source: BrowserSnifferService.buildDocumentStartShieldJs(
                                  pageUrl: pageUrl,
                                  earlyCss: BrowserSnifferService.cosmeticCss(pageUrl),
                                  scriptlets: BrowserSnifferService.scriptletJs(pageUrl),
                                ),
                              )
                              .catchError((_) => null);
                        }
                      }
                    },
                    onLaunchingExternalUriScheme: (_, request) async {
                      final u = request.uri.toString();
                      if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                        _handleTorrentOrMagnet(u);
                        return LaunchingExternalUriSchemeResponse(
                          cancel: true,
                        );
                      }
                      return null;
                    },
                    onUpdateVisitedHistory: (ctrl, url, androidIsReload) async {
                      final next = url?.toString() ?? '';
                      if (next.isNotEmpty && next != t.url) {
                        setState(() {
                          t.url = next;
                          if (!t.isOfflineBundle) {
                            t.recoverySlots.recordTopLevelNavigation(next);
                          }
                          t.detected.clear();
                          if (t == _activeTab) _urlCtrl.text = next;
                        });
                        await ctrl.evaluateJavascript(
                          source: BrowserSnifferService.snifferJs,
                        );
                      }
                    },
                    onProgressChanged: (_, p) =>
                        setState(() => t.progress = p / 100.0),
                    onTitleChanged: (_, title) {
                      if (title != null && title.isNotEmpty) {
                        setState(() => t.title = title);
                      }
                    },
                    onLoadStop: (ctrl, url) async {
                      if (!mounted || revision != t.viewRevision || !_tabs.contains(t)) return;
                      setState(() => t.loading = false);
                      if (url != null && !t.isOfflineBundle) {
                        final pageUrl = url.toString();
                        if (_isShieldActiveFor(pageUrl)) {
                          final css = BrowserSnifferService.cosmeticCss(pageUrl);

                          await ctrl.evaluateJavascript(
                            source: BrowserSnifferService.buildDocumentStartShieldJs(
                              pageUrl: pageUrl,
                              earlyCss: css,
                              scriptlets: BrowserSnifferService.scriptletJs(pageUrl),
                            ),
                          );
                          await _bindDocument(t);
                        } else {
                          await ctrl.evaluateJavascript(source: 'window.__pakdmShieldCleanup?.();');
                        }
                      }
                      if (t.isOfflineBundle) return;
                      await ctrl.evaluateJavascript(
                        source: BrowserSnifferService.snifferJs,
                      );
                    },
                    onCreateWindow: (_, createWindowAction) async {
                      final u = createWindowAction.request.url?.toString() ?? '';
                      if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                        _handleTorrentOrMagnet(u);
                        return false;
                      }
                      final pageHost = Uri.tryParse(t.url)?.host.toLowerCase() ?? '';
                      final targetHost = Uri.tryParse(u)?.host.toLowerCase() ?? '';
                      final isOAuthPopup =
                          BrowserSnifferService.isApprovedOAuthOrAuthUrl(u);
                      if (_isShieldActiveFor(t.url) && !isOAuthPopup) {
                        final isThirdParty = targetHost.isNotEmpty &&
                            pageHost.isNotEmpty &&
                            targetHost != pageHost &&
                            !targetHost.endsWith('.$pageHost');
                        if (u.isEmpty ||
                            isThirdParty ||
                            BrowserSnifferService.shouldBlockUrl(
                              u,
                              sourceUrl: t.url,
                              requestType: 'popup',
                            )) {
                          t.diagnostics.recordPopupRedirectBlocked();
                          _recordBlockedHit(popups: 1);
                          return false;
                        }
                      }
                      if (u.isNotEmpty) {
                        final rec = _refreshCoordinator.activeSession;
                        if (rec != null && rec.matchesTab(t.id)) {
                          final childId = _openInNewTab(u);
                          _refreshCoordinator.approveChildTab(
                            rec.sessionToken,
                            childId,
                          );
                        } else {
                          _navigateActive(u);
                        }
                      }
                      return false;
                    },
                    shouldOverrideUrlLoading: (_, navAction) async {
                      final u = navAction.request.url?.toString() ?? '';
                      if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                        _handleTorrentOrMagnet(u);
                        return NavigationActionPolicy.CANCEL;
                      }
                      if (_isShieldActiveFor(t.url) &&
                          !BrowserSnifferService.isApprovedOAuthOrAuthUrl(u)) {
                        // Ordinary redirects and embedded players often have no user gesture.
                        // Only an actual rule match can cancel an in-tab navigation.
                        if (BrowserSnifferService.shouldBlockUrl(
                              u,
                              sourceUrl: t.url,
                              requestType: navAction.isForMainFrame ? 'document' : 'subdocument',
                            )) {
                          t.diagnostics.recordPopupRedirectBlocked();
                          _recordBlockedHit(ads: 1);
                          return NavigationActionPolicy.CANCEL;
                        }
                      }
                      return NavigationActionPolicy.ALLOW;
                    },
                    shouldInterceptRequest: (_, req) async {
                      final u = req.url.toString();
                      if (t.isOfflineBundle) {
                        // Offline bundle viewer blocks ALL external network requests.
                        if (u.startsWith('http://') || u.startsWith('https://')) {
                          return WebResourceResponse(
                            contentType: 'text/plain',
                            statusCode: 204,
                            reasonPhrase: 'Offline Blocked',
                            data: Uint8List(0),
                          );
                        }
                        return null;
                      }
                      final reqType = BrowserSnifferService.classifyRequestType(
                        u,
                        headers: req.headers,
                      );
                      final reqSource = req.headers?['Referer'] ??
                          req.headers?['referer'] ??
                          t.url;
                      if (_isShieldActiveFor(t.url)) {
                        final kind = BrowserSnifferService.classifyBlockKind(
                          u,
                          sourceUrl: reqSource,
                          requestType: reqType,
                        );
                        if (kind != 0) {
                          t.diagnostics.recordRequest(
                            rawUrl: u,
                            requestType: reqType,
                            blocked: true,
                          );
                          if (kind == 2) {
                            _recordBlockedHit(trackers: 1);
                          } else {
                            _recordBlockedHit(ads: 1);
                          }
                          return _blockedResponseFor(reqType);
                        }
                      }
                      t.diagnostics.recordRequest(
                        rawUrl: u,
                        requestType: reqType,
                        blocked: false,
                        isMediaAllowed: reqType == 'media',
                      );
                      final classified = BrowserSnifferService.classifyUrl(
                        u,
                        pageTitle: t.title,
                        referer: t.url,
                      );
                      if (classified != null) _addDetected(t, classified);
                      return null;
                    },
                    onDownloadStarting: (_, req) async {
                      // Synchronously capture 2-slot recovery pages before any
                      // await or post-click redirect mutates the tab state.
                      final capturedSlots = t.recoverySlots
                          .captureSynchronously(isPrivate: t.isPrivate);
                      final pageUrlAtClick = t.url;
                      final u = req.url.toString();
                      if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                        _handleTorrentOrMagnet(u);
                        return DownloadStartResponse(
                          handled: true,
                          action: DownloadStartResponseAction.CANCEL,
                        );
                      }
                      String? fname = req.suggestedFilename;
                      if (fname != null &&
                          fname.toLowerCase().contains('filename=')) {
                        final m = RegExp(
                          r'''filename\*?=(?:UTF-8'')?["']?([^"';]+)["']?''',
                          caseSensitive: false,
                        ).firstMatch(fname);
                        if (m != null) {
                          fname = Uri.decodeComponent(m.group(1)!.trim());
                        }
                      }
                      final displayTarget =
                          (fname != null && fname.trim().isNotEmpty) ? fname : u;
                      final stage1 = widget.controller.captureRules.evaluateStage1(
                        u,
                        filename: fname,
                      );
                      final stage2Ok = widget.controller.captureRules
                          .evaluateStage2Metadata(
                        contentLengthBytes:
                            req.contentLength > 0 ? req.contentLength : null,
                      );
                      if (stage1 != CaptureStage1Decision.capture || !stage2Ok) {
                        return null;
                      }
                      if (BrowserSnifferService.isDangerousExecutable(displayTarget) ||
                          BrowserSnifferService.isDangerousExecutable(u)) {
                        if (!mounted) {
                          return DownloadStartResponse(
                            handled: true,
                            action: DownloadStartResponseAction.CANCEL,
                          );
                        }
                        final allowed =
                            await _confirmDangerousDownload(pageUrlAtClick, displayTarget);
                        if (!allowed) {
                          return DownloadStartResponse(
                            handled: true,
                            action: DownloadStartResponseAction.CANCEL,
                          );
                        }
                      }
                      final cookies = await _readCookiesForUrl(u);

                      // P2-A: Intercept ONCE before normal addDownload ONLY for
                      // an active AddressRefreshSession matching this tab.
                      final recSession = _refreshCoordinator.activeSession;
                      if (recSession != null && recSession.matchesTab(t.id)) {
                        final candidate = CandidateCapture(
                          sessionToken: recSession.sessionToken,
                          tabId: t.id,
                          url: u,
                          suggestedFilename: fname,
                          cookies: cookies,
                          userAgent: req.userAgent,
                          scopedReferer:
                              AddressRefreshCoordinator.scopeRefererForCandidate(
                            pageUrlAtClick,
                            u,
                          ),
                        );
                        if (_refreshCoordinator.beginVerifyingCandidate(candidate)) {
                          unawaited(
                            widget.onRecoveryCandidateCaptured
                                ?.call(recSession, candidate),
                          );
                        }
                        return DownloadStartResponse(
                          handled: true,
                          action: DownloadStartResponseAction.CANCEL,
                        );
                      }

                      if (PixeldrainService.isPixeldrainFileUrl(u)) {
                        final uiId = await _capturePixeldrain(u,
                          filename: fname,
                          referer: pageUrlAtClick,
                          cookies: cookies,
                          userAgent: req.userAgent,
                        );
                        if (mounted && uiId > 0) {
                          final item = widget.controller.items
                              .where((i) => i.uiId == uiId)
                              .firstOrNull;
                          ScaffoldMessenger.of(this.context).showSnackBar(
                            SnackBar(
                              content: Text(
                                'Pixeldrain inspected & captured: ${item?.filename ?? fname ?? u}',
                              ),
                            ),
                          );
                        }
                        return DownloadStartResponse(
                          handled: true,
                          action: DownloadStartResponseAction.CANCEL,
                        );
                      }
                      widget.controller.addDownload(
                        url: u,
                        filename: fname,
                        sourcePageUrl: capturedSlots.slot1,
                        fallbackPageUrl: capturedSlots.slot2,
                        referer: pageUrlAtClick,
                        cookies: cookies,
                        userAgent: req.userAgent,
                      );
                      if (mounted) {
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          SnackBar(
                            content: Text(
                              'Captured download: ${fname ?? u}',
                            ),
                          ),
                        );
                      }
                      return DownloadStartResponse(
                        handled: true,
                        action: DownloadStartResponseAction.CANCEL,
                      );
                    },
                  ),
                  if (t.detected.isNotEmpty ||
                      MediaService.isMediaSiteUrl(t.url) ||
                      PixeldrainService.isPixeldrainFileUrl(t.url))
                    Positioned(
                      right: 16,
                      bottom: 16,
                      child: FloatingActionButton(
                        heroTag: 'pakdm_dl_fab_${t.id}',
                        tooltip: PixeldrainService.isPixeldrainFileUrl(t.url)
                            ? 'Inspect & Download Pixeldrain File'
                            : (_isTikTokOrInstagram(t.url)
                                ? 'Download Current Video / Reel'
                                : (t.detected.isNotEmpty
                                    ? '${t.detected.length} Media Detected'
                                    : 'Download Media')),
                        onPressed: () => _handleFabDownload(t),
                        child: Badge(
                          isLabelVisible:
                              t.detected.isNotEmpty && !_isTikTokOrInstagram(t.url),
                          label: Text('${t.detected.length}'),
                          child: const Icon(Icons.download_rounded),
                        ),
                      ),
                    ),
                ],
              );
            }).toList(),
          ),
        ),
      ],
    );
  }
}
