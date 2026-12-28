import 'dart:io';
import '../services/legacy_recovery.dart';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/autostart_service.dart';
import 'package:pak_download_manager/services/appearance_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/file_types_manager_dialog.dart';
import 'package:pak_download_manager/widgets/welcome_setup_dialog.dart';

class SettingsPage extends StatefulWidget {
  final DownloadController controller;
  final bool active;
  final VoidCallback onOpenBatch;
  final VoidCallback onOpenScheduler;
  final VoidCallback onCheckUpdates;
  final VoidCallback onOpenGuide;
  final VoidCallback onOpenAbout;

  const SettingsPage({
    super.key,
    required this.controller,
    required this.active,
    required this.onOpenBatch,
    required this.onOpenScheduler,
    required this.onCheckUpdates,
    required this.onOpenGuide,
    required this.onOpenAbout,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  late int _conns;
  late int _maxParallel;
  late bool _queueOnly;
  late bool _showCapturePopup;
  late TextEditingController _limitCtrl;
  late TextEditingController _dirCtrl;
  late TextEditingController _proxyHostCtrl;
  late TextEditingController _proxyPortCtrl;
  late TextEditingController _captureExtsCtrl;
  late TextEditingController _excludePatternsCtrl;

  bool _autostart = false;
  late final _legacyFiles = LegacyRecovery.sources();
  bool _exporting = false;

  Future<void> _recover(int count) async {
    final root = widget.controller.defaultSaveDir;
    if (root.isEmpty || _exporting) return;
    final destination = Directory('$root${Platform.pathSeparator}Vault_Export');
    final pin = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Recover legacy files'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Export $count unencrypted copies to ${destination.path} in a new folder? Original files will be kept.',
            ),
            TextField(
              controller: pin,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              decoration: const InputDecoration(labelText: 'Existing PIN'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Export copies'),
          ),
        ],
      ),
    );
    final value = pin.text;
    pin.clear();
    if (!mounted || ok != true) return;
    setState(() => _exporting = true);
    String message;
    try {
      final n = await LegacyRecovery.export(
        value,
        destination,
        legacyItems: widget.controller.legacyVaultItemsSnapshot,
      );
      message = 'Verified $n copies in ${destination.path}';
    } catch (_) {
      message =
          'Recovery failed. Check your PIN, storage and legacy files. Originals were kept.';
    }
    if (mounted) {
      setState(() => _exporting = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  MediaToolStatus? _toolStatus;
  String? _denoInstallStatus;
  late bool _wifiOnly;
  late bool _batteryGuard;
  late bool _clipboardDetect;
  late bool _minimizeToTray;
  late bool _confirmDelete;
  late bool _useDoh;
  late bool _pixeldrainMirror;
  late bool _torrentPublicTrackers;
  late String _duplicateRule;
  late String _proxyMode;
  late ThemeMode _themeMode;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 5, vsync: this);
    final c = widget.controller;
    _conns = c.defaultMaxConnections;
    _maxParallel = c.maxParallelDownloads;
    _queueOnly = c.queueOnlyMode;
    _showCapturePopup = c.showCapturePopup;
    _wifiOnly = c.wifiOnlyMode;
    _batteryGuard = c.batteryGuardEnabled;
    _clipboardDetect = c.clipboardAutoDetect;
    _minimizeToTray = c.minimizeToTray;
    _confirmDelete = c.confirmDelete;
    _useDoh = c.useDoh;
    _pixeldrainMirror = c.pixeldrainFastMirror;
    _torrentPublicTrackers = c.torrentPublicTrackersOptIn;
    _duplicateRule = c.duplicateRule;
    _proxyMode = c.proxyMode;
    _themeMode = AppearanceService.shared.themeMode;
    _limitCtrl = TextEditingController(text: c.globalSpeedLimitKbps.toString());
    _dirCtrl = TextEditingController(text: c.defaultSaveDir);
    _proxyHostCtrl = TextEditingController(text: c.proxyHost);
    _proxyPortCtrl = TextEditingController(text: c.proxyPort.toString());
    _captureExtsCtrl = TextEditingController(text: c.browserCaptureExts);
    _excludePatternsCtrl = TextEditingController(
      text: c.browserExcludePatterns,
    );
    if (widget.active) _loadPlatformSettings();
  }

  @override
  void didUpdateWidget(covariant SettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) _loadPlatformSettings();
  }

  void _loadPlatformSettings() {
    _loadAutostart();
    if (Platform.isWindows) {
      MediaService.detectTools()
          .then((s) {
            if (mounted) setState(() => _toolStatus = s);
          })
          .catchError((_) {});
    }
  }

  Future<void> _loadAutostart() async {
    final on = await AutostartService.isEnabled();
    if (mounted) setState(() => _autostart = on);
  }

  @override
  void dispose() {
    _tabs.dispose();
    _limitCtrl.dispose();
    _dirCtrl.dispose();
    _proxyHostCtrl.dispose();
    _proxyPortCtrl.dispose();
    _captureExtsCtrl.dispose();
    _excludePatternsCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    widget.controller.updateSettings(
      maxConnections: _conns,
      maxParallel: _maxParallel,
      queueOnly: _queueOnly,
      globalLimitKbps: int.tryParse(_limitCtrl.text.trim()) ?? 0,
      saveDir: _dirCtrl.text,
      wifiOnly: _wifiOnly,
      batteryGuard: _batteryGuard,
      clipboardDetect: _clipboardDetect,
      trayMinimize: _minimizeToTray,
      confirmDel: _confirmDelete,
      doh: _useDoh,
      dupRule: _duplicateRule,
      pMode: _proxyMode,
      pHost: _proxyHostCtrl.text.trim(),
      pPort: int.tryParse(_proxyPortCtrl.text.trim()) ?? 8080,
      captureExts: _captureExtsCtrl.text.trim(),
      excludePatterns: _excludePatternsCtrl.text.trim(),
      capturePopup: _showCapturePopup,
      pixeldrainMirror: _pixeldrainMirror,
      torrentPublicTrackers: _torrentPublicTrackers,
    );
    await AppearanceService.shared.setThemeMode(_themeMode);
    if (Platform.isWindows) {
      await AutostartService.setEnabled(_autostart);
    }
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Settings saved')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TabBar(
            controller: _tabs,
            isScrollable: true,
            tabs: const [
              Tab(text: 'General'),
              Tab(text: 'Connection'),
              Tab(text: 'Save & Browser'),
              Tab(text: 'Mobile'),
              Tab(text: 'App & Tools'),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                // 1. General
                ListView(
                  children: [
                    const ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.palette_outlined),
                      title: Text('Appearance'),
                      subtitle: Text('System, light, or dark theme'),
                    ),
                    DropdownButtonFormField<ThemeMode>(
                      initialValue: _themeMode,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'Theme'),
                      onChanged: (value) {
                        if (value != null) {
                          setState(() => _themeMode = value);
                          AppearanceService.shared.setThemeMode(value);
                        }
                      },
                      items: const [
                        DropdownMenuItem(
                          value: ThemeMode.system,
                          child: Text('System'),
                        ),
                        DropdownMenuItem(
                          value: ThemeMode.light,
                          child: Text('Light'),
                        ),
                        DropdownMenuItem(
                          value: ThemeMode.dark,
                          child: Text('Dark'),
                        ),
                      ],
                    ),
                    if (widget.controller.lastRecoveryNotice != null ||
                        widget.controller.lastStorageError != null)
                      Text(
                        widget.controller.lastStorageError ??
                            widget.controller.lastRecoveryNotice!,
                      ),
                    FutureBuilder<List<File>>(
                      future: _legacyFiles,
                      builder: (context, snapshot) {
                        final count = snapshot.data?.length ?? 0;
                        if (count == 0 &&
                            widget.controller.legacyVaultItemCount == 0) {
                          return const SizedBox.shrink();
                        }
                        return ListTile(
                          title: const Text('Recover legacy files'),
                          subtitle: Text(
                            count == 0
                                ? 'Legacy records exist but original files are unavailable.'
                                : '$count files available',
                          ),
                          onTap: count == 0 || _exporting
                              ? null
                              : () => _recover(count),
                        );
                      },
                    ),
                    if (Platform.isWindows)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Start on Windows boot'),
                        subtitle: const Text(
                          'Run in background to catch links',
                        ),
                        value: _autostart,
                        onChanged: (v) => setState(() => _autostart = v),
                      ),
                    if (Platform.isWindows)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Minimize to System Tray on close'),
                        value: _minimizeToTray,
                        onChanged: (v) => setState(() => _minimizeToTray = v),
                      ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Pixeldrain Optional Fast Mirror'),
                      subtitle: const Text(
                        'OFF = Official Pixeldrain (default). Third-party mirror receives no cookies and is verified via official SHA-256 when available.',
                      ),
                      value: _pixeldrainMirror,
                      onChanged: (v) => setState(() => _pixeldrainMirror = v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        'Torrent Public Tracker Boost (Opt-In)',
                      ),
                      subtitle: const Text(
                        'Assist public magnets with extra public trackers. Automatically disabled for BEP-27 private torrents.',
                      ),
                      value: _torrentPublicTrackers,
                      onChanged: (v) =>
                          setState(() => _torrentPublicTrackers = v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Auto-detect links from Clipboard'),
                      value: _clipboardDetect,
                      onChanged: (v) => setState(() => _clipboardDetect = v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Confirm before deleting downloads'),
                      value: _confirmDelete,
                      onChanged: (v) => setState(() => _confirmDelete = v),
                    ),
                    const Divider(height: 16),
                    Row(
                      children: [
                        Text('Max Parallel Downloads: $_maxParallel'),
                        Expanded(
                          child: Slider(
                            value: _maxParallel.toDouble(),
                            min: 1,
                            max: 8,
                            divisions: 7,
                            onChanged: (v) =>
                                setState(() => _maxParallel = v.round()),
                          ),
                        ),
                      ],
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        'Add downloads to Queue (manual start)',
                      ),
                      subtitle: const Text(
                        'New downloads wait in list until Start All or Play',
                      ),
                      value: _queueOnly,
                      onChanged: (v) => setState(() => _queueOnly = v),
                    ),
                  ],
                ),
                // 2. Connection & Proxy
                ListView(
                  children: [
                    Row(
                      children: [
                        Text('Connections: $_conns'),
                        Expanded(
                          child: Slider(
                            value: _conns.toDouble(),
                            min: 1,
                            max: 32,
                            divisions: 31,
                            onChanged: (v) =>
                                setState(() => _conns = v.round()),
                          ),
                        ),
                      ],
                    ),
                    TextField(
                      controller: _limitCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Global speed limit (KB/s, 0 = unlimited)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: _proxyMode,
                      decoration: const InputDecoration(
                        labelText: 'Proxy Mode',
                        border: OutlineInputBorder(),
                      ),
                      items: const [
                        DropdownMenuItem(
                          value: 'system',
                          child: Text('Use System Proxy'),
                        ),
                        DropdownMenuItem(
                          value: 'manual',
                          child: Text('Manual HTTP / SOCKS5'),
                        ),
                        DropdownMenuItem(
                          value: 'none',
                          child: Text('No Proxy'),
                        ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _proxyMode = v);
                      },
                    ),
                    if (_proxyMode == 'manual') ...[
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: _proxyHostCtrl,
                              decoration: const InputDecoration(
                                labelText: 'Proxy Host',
                                border: OutlineInputBorder(),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              controller: _proxyPortCtrl,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: 'Port',
                                border: OutlineInputBorder(),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Encrypted DNS (DNS-over-HTTPS)'),
                      value: _useDoh,
                      onChanged: (v) => setState(() => _useDoh = v),
                    ),
                  ],
                ),
                // 3. Save & Browser
                ListView(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _dirCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Default download folder',
                              helperText: 'Default: Downloads/PakDM',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Tooltip(
                          message: 'Reset to Downloads/PakDM',
                          child: OutlinedButton(
                            onPressed: () {
                              setState(() {
                                _dirCtrl.text =
                                    widget.controller.pakDmDefaultDir;
                              });
                            },
                            child: const Text('PakDM'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: _duplicateRule,
                      decoration: const InputDecoration(
                        labelText: 'When file already exists',
                        border: OutlineInputBorder(),
                      ),
                      items: const [
                        DropdownMenuItem(
                          value: 'rename',
                          child: Text('Auto-rename (e.g. file (1).zip)'),
                        ),
                        DropdownMenuItem(
                          value: 'overwrite',
                          child: Text('Overwrite existing file'),
                        ),
                        DropdownMenuItem(
                          value: 'skip',
                          child: Text('Skip download'),
                        ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _duplicateRule = v);
                      },
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Pro Mode (Advanced Controls)'),
                      subtitle: Text(
                        widget.controller.proMode
                            ? 'Showing advanced rules, scheduler & diagnostics'
                            : 'Standard mode: clean interface with smart defaults',
                      ),
                      value: widget.controller.proMode,
                      onChanged: (v) {
                        widget.controller.setProMode(v);
                        setState(() {});
                      },
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Show Completion Notifications'),
                      value: widget.controller.soundPolicy.showNotifications,
                      onChanged: (v) {
                        widget.controller.updateSoundPolicy(
                          widget.controller.soundPolicy
                              .copyWith(showNotifications: v),
                        );
                        setState(() {});
                      },
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Play Completion Sound'),
                      subtitle: const Text('Off by default'),
                      value: widget.controller.soundPolicy.completionSound,
                      onChanged: (v) {
                        widget.controller.updateSoundPolicy(
                          widget.controller.soundPolicy
                              .copyWith(completionSound: v),
                        );
                        setState(() {});
                      },
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Play Error Sound'),
                      value: widget.controller.soundPolicy.errorSound,
                      onChanged: (v) {
                        widget.controller.updateSoundPolicy(
                          widget.controller.soundPolicy.copyWith(errorSound: v),
                        );
                        setState(() {});
                      },
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        'Show IDM Capture Popup on browser downloads',
                      ),
                      subtitle: const Text(
                        'Ask Start Download / Download Later before starting',
                      ),
                      value: _showCapturePopup,
                      onChanged: (v) => setState(() => _showCapturePopup = v),
                    ),
                    const SizedBox(height: 8),
                    FilledButton.tonalIcon(
                      onPressed: () {
                        FileTypesManagerDialog.show(
                          context,
                          initialRules: widget.controller.captureRules,
                          onSave: (next) {
                            widget.controller.updateCaptureRules(next);
                            setState(() {
                              _captureExtsCtrl.text =
                                  widget.controller.browserCaptureExts;
                              _excludePatternsCtrl.text =
                                  widget.controller.browserExcludePatterns;
                            });
                          },
                        );
                      },
                      icon: const Icon(Icons.rule_folder_outlined),
                      label: Text(
                        'Manage File Types & Exclusions (${widget.controller.captureRules.enabledExtensions.length} active)',
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _captureExtsCtrl,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        labelText:
                            'Browser Auto-Capture File Extensions (IDM-style)',
                        helperText:
                            'Comma-separated (e.g. mp4, mkv, zip, rar, apk, pdf)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _excludePatternsCtrl,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        labelText: 'Excluded URLs / Sites (Never Intercept)',
                        helperText:
                            'Wildcard patterns (e.g. *gstatic.com/*/sounds/*)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (Platform.isWindows) ...[
                      const SizedBox(height: 14),
                      OutlinedButton.icon(
                        onPressed: () {
                          WelcomeSetupDialog.show(
                            context,
                            defaultSaveDir: widget.controller.defaultSaveDir,
                          );
                        },
                        icon: const Icon(Icons.extension_outlined),
                        label: const Text(
                          'Browser Extension Setup Guide (Chrome / Edge / Brave)',
                        ),
                      ),
                      const SizedBox(height: 10),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        leading: Icon(
                          _toolStatus?.hasDeno == true
                              ? Icons.check_circle_outline
                              : Icons.javascript_rounded,
                          color: _toolStatus?.hasDeno == true
                              ? Colors.green
                              : null,
                        ),
                        title: Text(
                          _toolStatus?.hasDeno == true
                              ? 'Deno JS Runtime: Installed'
                              : 'Optional: Portable Deno JS Runtime',
                        ),
                        subtitle: Text(
                          _denoInstallStatus ??
                              'Assists yt-dlp with YouTube JS challenges (optional).',
                        ),
                        trailing: _toolStatus?.hasDeno == true
                            ? null
                            : OutlinedButton(
                                onPressed: _denoInstallStatus != null
                                    ? null
                                    : () async {
                                        setState(
                                          () => _denoInstallStatus =
                                              'Starting download...',
                                        );
                                        try {
                                          await MediaService.installDeno(
                                            onStatus: (s) {
                                              if (mounted) {
                                                setState(
                                                  () => _denoInstallStatus = s,
                                                );
                                              }
                                            },
                                          );
                                          final updated =
                                              await MediaService.detectTools();
                                          if (mounted) {
                                            setState(() {
                                              _toolStatus = updated;
                                              _denoInstallStatus = null;
                                            });
                                          }
                                        } catch (e) {
                                          if (mounted) {
                                            setState(
                                              () => _denoInstallStatus =
                                                  'Install failed: $e',
                                            );
                                          }
                                        }
                                      },
                                child: const Text('Install'),
                              ),
                      ),
                    ],
                  ],
                ),
                // 4. Mobile
                ListView(
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Wi-Fi Only Downloads'),
                      subtitle: const Text(
                        'Pause heavy downloads on mobile data',
                      ),
                      value: _wifiOnly,
                      onChanged: (v) => setState(() => _wifiOnly = v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Battery Guard (<15%)'),
                      subtitle: const Text(
                        'Auto-pause when battery is critically low',
                      ),
                      value: _batteryGuard,
                      onChanged: (v) => setState(() => _batteryGuard = v),
                    ),
                  ],
                ),
                ListView(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.dynamic_feed_rounded),
                      title: const Text('Batch Wildcard Grabber'),
                      onTap: widget.onOpenBatch,
                    ),
                    ListTile(
                      leading: const Icon(Icons.schedule_rounded),
                      title: const Text('Scheduler'),
                      onTap: widget.onOpenScheduler,
                    ),
                    ListTile(
                      leading: const Icon(Icons.system_update_alt),
                      title: const Text('Check for Updates'),
                      onTap: widget.onCheckUpdates,
                    ),
                    ListTile(
                      leading: const Icon(Icons.help_outline_rounded),
                      title: const Text('Quick Start Guide'),
                      onTap: widget.onOpenGuide,
                    ),
                    ListTile(
                      leading: const Icon(Icons.info_outline_rounded),
                      title: const Text('About Pak Download Manager'),
                      onTap: widget.onOpenAbout,
                    ),
                  ],
                ),
              ],
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              onPressed: _save,
              child: const Text('Save settings'),
            ),
          ),
        ],
      ),
    );
  }
}
