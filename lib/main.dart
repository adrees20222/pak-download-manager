import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/ipc_server.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/update_service.dart';
import 'package:pak_download_manager/services/wifi_handoff_service.dart';
import 'package:pak_download_manager/widgets/about_dialog.dart';
import 'package:pak_download_manager/widgets/add_download_dialog.dart';
import 'package:pak_download_manager/widgets/converter_dialog.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/handoff_dialog.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';
import 'package:pak_download_manager/widgets/mini_browser_dialog.dart';
import 'package:pak_download_manager/widgets/remote_zip_dialog.dart';
import 'package:pak_download_manager/widgets/settings_dialog.dart';
import 'package:pak_download_manager/widgets/update_dialog.dart';
import 'package:pak_download_manager/widgets/vault_dialog.dart';

void main() {
  runApp(const PakDownloadManagerApp());
}

class PakDownloadManagerApp extends StatelessWidget {
  const PakDownloadManagerApp({super.key});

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
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  static const _shareChannel = MethodChannel('com.pakdm/share');
  static const _windowChannel = MethodChannel('com.pakdm/window');
  final DownloadController _controller = DownloadController();
  late final LocalIpcServer _ipc;
  late final WifiHandoffService _handoff;
  Timer? _clipboardTimer;
  String _lastClipboardUrl = '';
  bool _checkingUpdate = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller.init();
    _ipc = LocalIpcServer(onCapture: _handleBrowserCapture);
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

  void _initClipboardWatcher() {
    _checkClipboardNow();
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      _clipboardTimer = Timer.periodic(
        const Duration(milliseconds: 1500),
        (_) => _checkClipboardNow(),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkClipboardNow();
    }
  }

  Future<void> _checkClipboardNow() async {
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
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Link detected: $raw',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            action: SnackBarAction(
              label: 'Download',
              onPressed: () => _controller.addDownload(url: raw),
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
    final url = payload['url']?.toString() ?? '';
    if (url.isEmpty || !mounted) return;
    if (Platform.isWindows) {
      try {
        await _windowChannel.invokeMethod('showAndFocus');
      } catch (_) {}
    }
    if (!mounted) return;
    if (payload['kind'] == 'media' || MediaService.isMediaSiteUrl(url)) {
      MediaDownloadDialog.show(
        context,
        controller: _controller,
        initialUrl: url,
      );
    } else {
      final uiId = _controller.addDownload(
        url: url,
        filename: payload['filename']?.toString(),
      );
      if (uiId > 0) {
        DownloadProgressDialog.show(
          context,
          controller: _controller,
          uiId: uiId,
        );
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clipboardTimer?.cancel();
    _ipc.stop();
    _handoff.stopReceiver();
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
    final path = item.finalPath ?? '${item.saveDir}${Platform.pathSeparator}${item.filename}';
    if (await File(path).exists()) {
      await OpenFilex.open(path);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final isWide = MediaQuery.of(context).size.width >= 760;
        final items = _controller.items;

        return Scaffold(
          appBar: AppBar(
            title: const Text('Pak Download Manager'),
            actions: [
              if (_controller.totalSpeedBps > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Chip(
                    avatar: const Icon(Icons.speed, size: 16),
                    label: Text(
                      '${DownloadItem.formatBytes(_controller.totalSpeedBps)}/s',
                    ),
                  ),
                ),
              IconButton(
                tooltip: 'Page Link Sniffer',
                onPressed: () => MiniBrowserDialog.show(context, _controller),
                icon: const Icon(Icons.travel_explore),
              ),
              IconButton(
                tooltip: 'Remote ZIP Preview',
                onPressed: () => RemoteZipDialog.show(
                  context,
                  saveDir: _controller.defaultSaveDir,
                ),
                icon: const Icon(Icons.folder_zip_outlined),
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
                tooltip: 'Media Converter (FFmpeg)',
                onPressed: () => ConverterDialog.show(
                  context,
                  defaultSaveDir: _controller.defaultSaveDir,
                ),
                icon: const Icon(Icons.transform_rounded),
              ),
              IconButton(
                tooltip: 'Wi-Fi Handoff (PC ↔ Phone)',
                onPressed: () => HandoffDialog.show(context, _handoff),
                icon: const Icon(Icons.wifi_tethering),
              ),
              IconButton(
                tooltip: _controller.vaultUnlocked
                    ? 'Lock Privacy Vault'
                    : 'Unlock Privacy Vault',
                onPressed: () async {
                  if (_controller.vaultUnlocked) {
                    _controller.toggleVaultLock(false);
                  } else {
                    final ok = await VaultDialog.prompt(context);
                    if (ok) _controller.toggleVaultLock(true);
                  }
                },
                icon: Icon(
                  _controller.vaultUnlocked
                      ? Icons.lock_open_rounded
                      : Icons.lock_outline_rounded,
                ),
              ),
              IconButton(
                tooltip: _controller.proMode ? 'Switch to Simple Mode' : 'Switch to Pro Mode',
                onPressed: _controller.toggleProMode,
                icon: Icon(
                  _controller.proMode ? Icons.analytics : Icons.analytics_outlined,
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
              IconButton(
                tooltip: 'Settings',
                onPressed: () => SettingsDialog.show(context, _controller),
                icon: const Icon(Icons.settings_outlined),
              ),
              IconButton(
                tooltip: 'About & Developer Credits',
                onPressed: () => DeveloperAboutDialog.show(context),
                icon: const Icon(Icons.info_outline),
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
                NavigationRail(
                  selectedIndex: DownloadCategory.values
                      .indexOf(_controller.selectedCategory),
                  onDestinationSelected: (idx) =>
                      _controller.setCategory(DownloadCategory.values[idx]),
                  labelType: NavigationRailLabelType.all,
                  destinations: DownloadCategory.values
                      .map((c) => NavigationRailDestination(
                            icon: Icon(_categoryIcon(c)),
                            label: Text(c.label),
                          ))
                      .toList(),
                ),
              Expanded(
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                      child: TextField(
                        onChanged: _controller.setSearchQuery,
                        decoration: InputDecoration(
                          hintText: 'Search downloads...',
                          prefixIcon: const Icon(Icons.search),
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                    if (!isWide)
                      SizedBox(
                        height: 44,
                        child: ListView.separated(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          scrollDirection: Axis.horizontal,
                          itemCount: DownloadCategory.values.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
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
                                onDelete: () =>
                                    _controller.removeItem(items[idx]),
                              ),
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

  IconData _categoryIcon(DownloadCategory c) {
    switch (c) {
      case DownloadCategory.all:
        return Icons.folder_copy_outlined;
      case DownloadCategory.video:
        return Icons.movie_outlined;
      case DownloadCategory.music:
        return Icons.music_note_outlined;
      case DownloadCategory.documents:
        return Icons.description_outlined;
      case DownloadCategory.compressed:
        return Icons.archive_outlined;
      case DownloadCategory.programs:
        return Icons.apps_outlined;
      case DownloadCategory.general:
        return Icons.insert_drive_file_outlined;
    }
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
              'No downloads yet',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              engineReady
                  ? 'Multi-segment Rust engine ready. Tap "Add URL" to start.'
                  : 'UI ready. Build pak_ffi to activate native acceleration.',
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
  final VoidCallback onDelete;

  const _DownloadCard({
    required this.item,
    required this.proMode,
    required this.onPause,
    required this.onResume,
    required this.onOpen,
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
            LinearProgressIndicator(value: progress),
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
                else if (item.status == DownloadItemStatus.completed)
                  IconButton(
                    tooltip: 'Open file',
                    onPressed: onOpen,
                    icon: const Icon(Icons.folder_open_rounded),
                  )
                else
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
