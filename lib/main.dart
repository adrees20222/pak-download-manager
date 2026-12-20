import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/ipc_server.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/update_service.dart';
import 'package:pak_download_manager/services/vault_service.dart';
import 'package:pak_download_manager/services/wifi_handoff_service.dart';
import 'package:pak_download_manager/widgets/about_dialog.dart';
import 'package:pak_download_manager/widgets/add_download_dialog.dart';
import 'package:pak_download_manager/widgets/app_sidebar.dart';
import 'package:pak_download_manager/widgets/converter_dialog.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/handoff_dialog.dart';
import 'package:pak_download_manager/widgets/import_export_dialog.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';
import 'package:pak_download_manager/widgets/mini_browser_dialog.dart';
import 'package:pak_download_manager/widgets/popup_window_app.dart';
import 'package:pak_download_manager/widgets/remote_zip_dialog.dart';
import 'package:pak_download_manager/widgets/scheduler_dialog.dart';
import 'package:pak_download_manager/widgets/settings_dialog.dart';
import 'package:pak_download_manager/widgets/update_dialog.dart';
import 'package:pak_download_manager/widgets/vault_dialog.dart';
import 'package:pak_download_manager/widgets/welcome_setup_dialog.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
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
        if (decoded is Map<String, dynamic> && decoded.containsKey('url')) {
          runApp(PopupWindowApp(windowController: controller, payload: decoded));
          return;
        }
      }
    } catch (_) {}
  }
  final startMinimized = args.contains('--minimized');
  runApp(PakDownloadManagerApp(startMinimized: startMinimized));
}

class PakDownloadManagerApp extends StatelessWidget {
  const PakDownloadManagerApp({super.key, this.startMinimized = false});

  final bool startMinimized;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pak Download Manager',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF0E7C5B),
        useMaterial3: true,
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF0E7C5B),
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      home: HomeScreen(startMinimized: startMinimized),
    );
  }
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
  late final WifiHandoffService _handoff;
  Timer? _clipboardTimer;
  String _lastClipboardUrl = '';
  DateTime? _suppressClipboardUntil;
  bool _checkingUpdate = false;
  bool _compactPopupMode = false;
  bool _sidebarCompact = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initControllerAndWelcome();
    _ipc = LocalIpcServer(
      onCapture: _handleBrowserCapture,
      onExtensionPing: () {
        if (!_extensionConnected.value) {
          _extensionConnected.value = true;
        }
      },
      getConfig: () => {
        'captureExts': _controller.browserCaptureExts
            .split(RegExp(r'[\s,;]+'))
            .map((e) => e.trim().replaceFirst('.', '').toLowerCase())
            .where((e) => e.isNotEmpty)
            .toList(),
        'excludePatterns': _controller.browserExcludePatterns
            .split(RegExp(r'[\r\n,;]+'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(),
      },
    );
    _ipc.start();
    _handoff = WifiHandoffService(
      onIncomingLink: (url, kind) => _handleBrowserCapture({
        'url': url,
        'kind': kind ?? 'download',
      }),
    );
    _initAndroidShareListener();
    _initClipboardWatcher();
    _checkUpdatesSilently();
  }

  Future<void> _initControllerAndWelcome() async {
    await _controller.init();
    if (!mounted ||
        widget.startMinimized ||
        _controller.welcomeShown ||
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _controller.welcomeShown) return;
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

  void _initClipboardWatcher() {
    _seedInitialClipboard();
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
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

      if (MediaService.isMediaSiteUrl(raw)) {
        MediaDownloadDialog.show(
          context,
          controller: _controller,
          initialUrl: raw,
        );
      } else {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              behavior: SnackBarBehavior.floating,
              showCloseIcon: true,
              duration: const Duration(seconds: 6),
              content: Text(
                'Link detected: $raw',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              action: SnackBarAction(
                label: 'Download',
                onPressed: () {
                  final id = _controller.addDownload(url: raw);
                  if (id > 0 && mounted) {
                    DownloadProgressDialog.show(
                      context,
                      controller: _controller,
                      uiId: id,
                    );
                  }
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

  void _handleSharedUrl(String text) {
    final match = RegExp(r'https?://\S+').firstMatch(text);
    final url = match?.group(0);
    if (url == null || !mounted) return;
    MediaDownloadDialog.show(
      context,
      controller: _controller,
      initialUrl: url,
    );
  }

  Future<void> _handleBrowserCapture(Map<String, dynamic> payload) async {
    if (payload['kind'] == 'suppress_clipboard') {
      _suppressClipboardUntil =
          DateTime.now().add(const Duration(seconds: 4));
      return;
    }
    final url = payload['url']?.toString() ?? '';
    if (url.isEmpty || !mounted) return;
    _lastClipboardUrl = url;
    _suppressClipboardUntil = DateTime.now().add(const Duration(seconds: 4));

    // Confirmed downloads coming back from the separate popup window.
    // Keep the main window minimized in the system tray if it was hidden so
    // background downloads never interrupt the user's current browser window.
    if (payload['confirmed'] == true) {
      var windowHidden = false;
      if (Platform.isWindows) {
        try {
          windowHidden =
              await _windowChannel.invokeMethod<bool>('isHidden') ?? false;
        } catch (_) {}
      }
      if (payload['kind'] == 'media_playlist' && payload['entries'] is List) {
        final entries = payload['entries'] as List;
        int firstId = 0;
        for (final entry in entries) {
          if (entry is Map) {
            final entryUrl = entry['url']?.toString() ?? '';
            final title = entry['title']?.toString() ?? '';
            if (entryUrl.isNotEmpty) {
              final id = _controller.addDownload(
                url: entryUrl,
                filename: title.isNotEmpty
                    ? '${MediaService.sanitizeTitle(title)}.mp4'
                    : null,
              );
              if (firstId == 0 && id > 0) firstId = id;
            }
          }
        }
        if (firstId > 0 && mounted && !windowHidden) {
          await DownloadProgressDialog.show(
            context,
            controller: _controller,
            uiId: firstId,
          );
        }
        return;
      }

      final uiId = _controller.addDownload(
        url: url,
        filename: payload['filename']?.toString(),
        audioUrl: payload['audioUrl']?.toString(),
        sourcePageUrl: payload['sourcePageUrl']?.toString(),
        ytDlpFormat: payload['ytDlpFormat']?.toString(),
        userAgent: (payload['ua'] ?? payload['userAgent'])?.toString(),
        referer: payload['referer']?.toString(),
        cookies: payload['cookies']?.toString(),
      );
      if (uiId > 0 && mounted && !windowHidden) {
        await DownloadProgressDialog.show(
          context,
          controller: _controller,
          uiId: uiId,
        );
      }
      return;
    }

    // On Desktop, open a true separate OS popup window so the main window stays full-size and usable
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      try {
        final normalized = Map<String, dynamic>.from(payload);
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
          await Process.start(
            Platform.resolvedExecutable,
            ['--popup', b64],
            mode: ProcessStartMode.detached,
          );
          return;
        }
        final popup = await WindowController.create(
          WindowConfiguration(
            arguments: jsonEncode(normalized),
            hiddenAtLaunch: false,
          ),
        );
        await popup.show();
        return;
      } catch (_) {
        // Fall back to in-app dialog if multi-window creation fails
      }
    }

    if (!mounted) return;
    if (payload['kind'] == 'media' || MediaService.isMediaSiteUrl(url)) {
      await MediaDownloadDialog.show(
        context,
        controller: _controller,
        initialUrl: url,
      );
    } else {
      final uiId = _controller.addDownload(
        url: url,
        filename: payload['filename']?.toString(),
        audioUrl: payload['audioUrl']?.toString(),
        sourcePageUrl: payload['sourcePageUrl']?.toString(),
        ytDlpFormat: payload['ytDlpFormat']?.toString(),
        userAgent: (payload['ua'] ?? payload['userAgent'])?.toString(),
        referer: payload['referer']?.toString(),
        cookies: payload['cookies']?.toString(),
      );
      if (uiId > 0 && mounted) {
        await DownloadProgressDialog.show(
          context,
          controller: _controller,
          uiId: uiId,
        );
      }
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
    _ipc.stop();
    _handoff.stopReceiver();
    _extensionConnected.dispose();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _checkUpdatesSilently() async {
    try {
      final update = await UpdateService.checkForUpdate();
      if (update != null && mounted) {
        await UpdateDialog.show(context, update);
      }
    } catch (_) {}
  }

  Future<void> _checkUpdatesManually() async {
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
    if (item.isVaulted && item.finalPath != null) {
      try {
        final previewPath = await VaultService.openPreviewFromVault(
          item.finalPath!,
          item.filename,
        );
        await OpenFilex.open(previewPath);
        return;
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Vault open failed: $e')),
          );
        }
        return;
      }
    }
    if (await File(path).exists()) {
      await OpenFilex.open(path);
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('File not found: $path')),
      );
    }
  }

  Future<void> _toggleItemVault(DownloadItem item) async {
    if (!await VaultService.hasPinConfigured()) {
      if (!mounted) return;
      final ok = await VaultDialog.prompt(context);
      if (!ok) return;
      _controller.toggleVaultLock(true);
    }
    final success = item.isVaulted
        ? await _controller.restoreFromVault(item)
        : await _controller.moveToVault(item);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 3),
        content: Text(
          success
              ? (item.isVaulted
                  ? 'Moved to encrypted Privacy Vault'
                  : 'Restored to ${item.saveDir}')
              : 'Could not update Vault for this file.',
        ),
      ),
    );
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
      } else if (Platform.isMacOS) {
        if (await File(rawPath).exists()) {
          await Process.run('open', ['-R', rawPath]);
        } else {
          await Process.run('open', [item.saveDir]);
        }
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [item.saveDir]);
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
                          onPressed: () => AddDownloadDialog.show(context, _controller),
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

        final isWide = MediaQuery.of(context).size.width >= 760;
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

        Future<void> toggleVault() async {
          if (_controller.vaultUnlocked) {
            _controller.toggleVaultLock(false);
          } else {
            final ok = await VaultDialog.prompt(context);
            if (ok) _controller.toggleVaultLock(true);
          }
        }

        return Scaffold(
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
                      proMode: _controller.proMode,
                      vaultUnlocked: _controller.vaultUnlocked,
                      onOpenMediaDownloader: () {
                        Navigator.of(context).pop();
                        MediaDownloadDialog.show(context, controller: _controller);
                      },
                      onOpenConverter: () {
                        Navigator.of(context).pop();
                        ConverterDialog.show(
                          context,
                          defaultSaveDir: _controller.defaultSaveDir,
                        );
                      },
                      onOpenSniffer: () {
                        Navigator.of(context).pop();
                        MiniBrowserDialog.show(context, _controller);
                      },
                      onOpenRemoteZip: () {
                        Navigator.of(context).pop();
                        RemoteZipDialog.show(
                          context,
                          saveDir: _controller.defaultSaveDir,
                        );
                      },
                      onOpenHandoff: () {
                        Navigator.of(context).pop();
                        HandoffDialog.show(context, _handoff);
                      },
                      onToggleVault: () {
                        Navigator.of(context).pop();
                        toggleVault();
                      },
                      onToggleProMode: () {
                        Navigator.of(context).pop();
                        _controller.toggleProMode();
                      },
                      onOpenSettings: () {
                        Navigator.of(context).pop();
                        SettingsDialog.show(context, _controller);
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
                : null,
            title: const Text('Pak Download Manager'),
            actions: [
              if (_controller.totalSpeedBps > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Chip(
                    avatar: const Icon(Icons.speed, size: 16),
                    label: Text(
                      '${DownloadItem.formatBytes(_controller.totalSpeedBps)}/s',
                    ),
                  ),
                ),
              IconButton(
                tooltip: 'Social & Video Downloader',
                onPressed: () => MediaDownloadDialog.show(
                  context,
                  controller: _controller,
                ),
                icon: const Icon(Icons.video_library_outlined),
              ),
              IconButton(
                tooltip: Platform.isAndroid
                    ? 'Quick Start Guide'
                    : 'Start Guide & Browser Extension Setup',
                onPressed: _openWelcomeGuide,
                icon: Icon(
                  Platform.isAndroid
                      ? Icons.help_outline_rounded
                      : Icons.extension_rounded,
                ),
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
          floatingActionButton: FloatingActionButton.extended(
            onPressed: () => AddDownloadDialog.show(context, _controller),
            icon: const Icon(Icons.add),
            label: const Text('Add URL'),
          ),
          body: Row(
            children: [
              if (isWide)
                AppSidebar(
                  compact: _sidebarCompact,
                  selectedCategory: _controller.selectedCategory,
                  onSelectCategory: _controller.setCategory,
                  categoryCounts: categoryCounts,
                  proMode: _controller.proMode,
                  vaultUnlocked: _controller.vaultUnlocked,
                  onOpenMediaDownloader: () => MediaDownloadDialog.show(
                    context,
                    controller: _controller,
                  ),
                  onOpenConverter: () => ConverterDialog.show(
                    context,
                    defaultSaveDir: _controller.defaultSaveDir,
                  ),
                  onOpenSniffer: () =>
                      MiniBrowserDialog.show(context, _controller),
                  onOpenRemoteZip: () => RemoteZipDialog.show(
                    context,
                    saveDir: _controller.defaultSaveDir,
                  ),
                  onOpenHandoff: () => HandoffDialog.show(context, _handoff),
                  onToggleVault: toggleVault,
                  onToggleProMode: _controller.toggleProMode,
                  onOpenSettings: () =>
                      SettingsDialog.show(context, _controller),
                  onOpenAbout: openAbout,
                ),
              Expanded(
                child: Column(
                  children: [
                    // Action Toolbar
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      child: Row(
                        children: [
                          FilledButton.tonalIcon(
                            onPressed: _controller.startAll,
                            icon: const Icon(Icons.play_arrow_rounded, size: 18),
                            label: const Text('Start All'),
                          ),
                          const SizedBox(width: 6),
                          FilledButton.tonalIcon(
                            onPressed: _controller.stopAll,
                            icon: const Icon(Icons.stop_rounded, size: 18),
                            label: const Text('Stop All'),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            onPressed: _controller.clearCompleted,
                            icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                            label: const Text('Clear Done'),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            onPressed: () =>
                                ImportExportDialog.show(context, _controller),
                            icon: const Icon(Icons.import_export, size: 16),
                            label: const Text('Import / Export'),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            onPressed: () =>
                                SchedulerDialog.show(context, _controller),
                            icon: Icon(
                              _controller.schedulerEnabled
                                  ? Icons.schedule_send
                                  : Icons.schedule,
                              size: 16,
                            ),
                            label: Text(_controller.schedulerEnabled
                                ? 'Scheduler ON'
                                : 'Scheduler'),
                          ),
                          const SizedBox(width: 6),
                          ActionChip(
                            avatar: const Icon(Icons.speed, size: 16),
                            label: Text(limitLabel),
                            onPressed: _cycleSpeedLimit,
                          ),
                        ],
                      ),
                    ),
                    // Search + Status Filter
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                      child: TextField(
                        onChanged: _controller.setSearchQuery,
                        decoration: InputDecoration(
                          hintText: 'Search downloads by name or URL...',
                          prefixIcon: const Icon(Icons.search),
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                    SizedBox(
                      height: 40,
                      child: ListView.separated(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        scrollDirection: Axis.horizontal,
                        itemCount: StatusFilter.values.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 6),
                        itemBuilder: (_, idx) {
                          final f = StatusFilter.values[idx];
                          return FilterChip(
                            label: Text(f.label),
                            selected: _controller.selectedStatus == f,
                            onSelected: (_) => _controller.setStatusFilter(f),
                          );
                        },
                      ),
                    ),
                    if (!isWide)
                      SizedBox(
                        height: 42,
                        child: ListView.separated(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          scrollDirection: Axis.horizontal,
                          itemCount: DownloadCategory.values.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 6),
                          itemBuilder: (_, idx) {
                            final cat = DownloadCategory.values[idx];
                            return ChoiceChip(
                              label: Text(cat.label),
                              selected: _controller.selectedCategory == cat,
                              onSelected: (_) => _controller.setCategory(cat),
                            );
                          },
                        ),
                      ),
                    Expanded(
                      child: items.isEmpty
                          ? _EmptyState(
                              engineReady: _controller.engineReady,
                              onAdd: () =>
                                  AddDownloadDialog.show(context, _controller),
                            )
                          : ListView.builder(
                              padding: const EdgeInsets.fromLTRB(16, 8, 16, 88),
                              itemCount: items.length,
                              itemBuilder: (_, idx) => _DownloadCard(
                                item: items[idx],
                                proMode: _controller.proMode,
                                onPause: () =>
                                    _controller.pauseOrCancel(items[idx]),
                                onResume: () =>
                                    _controller.resumeOrRetry(items[idx]),
                                onOpen: () => _openItem(items[idx]),
                                onOpenFolder: () =>
                                    _openContainingFolder(items[idx]),
                                onToggleVault: () =>
                                    _toggleItemVault(items[idx]),
                                onDelete: () =>
                                    _controller.removeItem(items[idx]),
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
                ),
              ),
            ],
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
      child: Padding(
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

class _DownloadCard extends StatelessWidget {
  final DownloadItem item;
  final bool proMode;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onOpen;
  final VoidCallback onOpenFolder;
  final VoidCallback onToggleVault;
  final VoidCallback onDelete;

  const _DownloadCard({
    required this.item,
    required this.proMode,
    required this.onPause,
    required this.onResume,
    required this.onOpen,
    required this.onOpenFolder,
    required this.onToggleVault,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final progress = item.progress;
    final totalText = item.totalBytes != null
        ? DownloadItem.formatBytes(item.totalBytes!)
        : 'Unknown size';
    final doneText = DownloadItem.formatBytes(item.downloadedBytes);

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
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
            if (proMode) ...[
              Text(
                item.url,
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
                  ? Theme.of(context).colorScheme.error
                  : null,
            ),
            if (proMode && item.segments.isNotEmpty) ...[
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
                    proMode
                        ? (item.status == DownloadItemStatus.running
                            ? '$doneText / $totalText  •  ${DownloadItem.formatBytes(item.speedBps)}/s  •  ETA ${item.etaText}  •  ${item.activeConnections} conns'
                            : item.error != null
                                ? item.error!
                                : '$doneText / $totalText  •  ${item.category.label}')
                        : (item.error != null
                            ? item.error!
                            : '$doneText / $totalText${progress != null ? ' (${(progress * 100).toStringAsFixed(0)}%)' : ''}'),
                    style: Theme.of(context).textTheme.bodySmall,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (item.status == DownloadItemStatus.running)
                  IconButton(
                    tooltip: 'Pause',
                    onPressed: onPause,
                    icon: const Icon(Icons.pause_rounded),
                  )
                else if (item.status == DownloadItemStatus.completed) ...[
                  IconButton(
                    tooltip: 'Open file',
                    onPressed: onOpen,
                    icon: const Icon(Icons.play_circle_outline_rounded),
                  ),
                  if (!item.isVaulted)
                    IconButton(
                      tooltip: 'Open folder',
                      onPressed: onOpenFolder,
                      icon: const Icon(Icons.folder_open_rounded),
                    ),
                  IconButton(
                    tooltip:
                        item.isVaulted ? 'Restore from Vault' : 'Move to Vault',
                    onPressed: onToggleVault,
                    icon: Icon(
                      item.isVaulted
                          ? Icons.lock_open_rounded
                          : Icons.lock_outline_rounded,
                    ),
                  ),
                ] else
                  IconButton(
                    tooltip: 'Resume / Retry',
                    onPressed: onResume,
                    icon: const Icon(Icons.play_arrow_rounded),
                  ),
                IconButton(
                  tooltip: 'Remove',
                  onPressed: onDelete,
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  final DownloadItemStatus status;
  const _StatusBadge({required this.status});

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (status) {
      DownloadItemStatus.running => ('Running', Colors.green),
      DownloadItemStatus.paused => ('Paused', Colors.orange),
      DownloadItemStatus.completed => ('Done', Colors.teal),
      DownloadItemStatus.failed => ('Failed', Colors.red),
      DownloadItemStatus.queued => ('Queued', Colors.blueGrey),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 12, color: color, fontWeight: FontWeight.w600),
      ),
    );
  }
}
