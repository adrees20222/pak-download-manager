import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pak_download_manager/services/native_host_service.dart';
import 'package:pak_download_manager/widgets/about_dialog.dart';

/// First-launch Welcome & Thank You dialog with a 1-click Browser Extension
/// Setup Guide (and live connection badge) on Desktop, or quickstart tips on Android.
class WelcomeSetupDialog extends StatefulWidget {
  const WelcomeSetupDialog({
    super.key,
    required this.defaultSaveDir,
    this.extensionConnected,
    this.onDontShowAgain,
  });

  final String defaultSaveDir;
  final ValueListenable<bool>? extensionConnected;
  final VoidCallback? onDontShowAgain;

  static Future<void> show(
    BuildContext context, {
    required String defaultSaveDir,
    ValueListenable<bool>? extensionConnected,
    VoidCallback? onDontShowAgain,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (_) => WelcomeSetupDialog(
        defaultSaveDir: defaultSaveDir,
        extensionConnected: extensionConnected,
        onDontShowAgain: onDontShowAgain,
      ),
    );
  }

  static String? resolveBundledExtensionDir() {
    if (!Platform.isWindows) {
      return null;
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      '$exeDir${Platform.pathSeparator}extension',
      '${Directory.current.path}${Platform.pathSeparator}extension',
    ];
    for (final p in candidates) {
      if (Directory(p).existsSync()) return p;
    }
    return candidates.first;
  }

  @override
  State<WelcomeSetupDialog> createState() => _WelcomeSetupDialogState();
}

class _WelcomeSetupDialogState extends State<WelcomeSetupDialog> {
  String? _statusMsg;
  final TextEditingController _extIdCtrl = TextEditingController();
  bool _pairing = false;

  @override
  void dispose() {
    _extIdCtrl.dispose();
    super.dispose();
  }

  Future<void> _pairExtensionId() async {
    final id = _extIdCtrl.text.trim();
    if (id.isEmpty) return;
    setState(() => _pairing = true);
    final res = await NativeHostService.syncManifestsAndRegistry(
      addChromiumExtensionId: id,
    );
    if (!mounted) return;
    setState(() {
      _pairing = false;
      _statusMsg = res.message;
      if (res.ok) _extIdCtrl.clear();
    });
  }

  Future<String?> _findWindowsBrowserExe(String exeName) async {
    final pf = Platform.environment['ProgramFiles'] ?? r'C:\Program Files';
    final pf86 =
        Platform.environment['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)';
    final local = Platform.environment['LOCALAPPDATA'] ?? '';

    final candidates = <String>[
      if (exeName == 'chrome.exe') ...[
        '$pf\\Google\\Chrome\\Application\\chrome.exe',
        '$pf86\\Google\\Chrome\\Application\\chrome.exe',
        if (local.isNotEmpty) '$local\\Google\\Chrome\\Application\\chrome.exe',
      ] else if (exeName == 'msedge.exe') ...[
        '$pf86\\Microsoft\\Edge\\Application\\msedge.exe',
        '$pf\\Microsoft\\Edge\\Application\\msedge.exe',
      ] else if (exeName == 'brave.exe') ...[
        '$pf\\BraveSoftware\\Brave-Browser\\Application\\brave.exe',
        '$pf86\\BraveSoftware\\Brave-Browser\\Application\\brave.exe',
        if (local.isNotEmpty)
          '$local\\BraveSoftware\\Brave-Browser\\Application\\brave.exe',
      ] else if (exeName == 'firefox.exe') ...[
        '$pf\\Mozilla Firefox\\firefox.exe',
        '$pf86\\Mozilla Firefox\\firefox.exe',
      ],
    ];
    for (final p in candidates) {
      if (File(p).existsSync()) return p;
    }
    for (final root in ['HKLM', 'HKCU']) {
      try {
        final res = await Process.run('reg', [
          'query',
          '$root\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\$exeName',
          '/ve',
        ]);
        if (res.exitCode == 0) {
          final out = res.stdout.toString();
          final m = RegExp(r'REG_SZ\s+(.+\.exe)', caseSensitive: false)
              .firstMatch(out);
          final found = m?.group(1)?.trim().replaceAll('"', '');
          if (found != null && File(found).existsSync()) return found;
        }
      } catch (_) {}
    }
    return null;
  }

  Future<void> _openBrowserExtensions(
    String exeName,
    String browserUrl,
    String label,
  ) async {
    var extDir = WelcomeSetupDialog.resolveBundledExtensionDir();
    if (exeName == 'firefox.exe') {
      final ffDir =
          '${Directory.current.path}${Platform.pathSeparator}build${Platform.pathSeparator}pakdm-extension-firefox';
      if (Directory(ffDir).existsSync()) {
        extDir = ffDir;
      }
    }
    if (extDir != null) {
      await Clipboard.setData(ClipboardData(text: extDir));
      if (Platform.isWindows && Directory(extDir).existsSync()) {
        await Process.run('explorer', [extDir]).catchError(
          (_) => ProcessResult(0, 1, '', ''),
        );
      }
    }
    var launched = false;
    if (Platform.isWindows) {
      final exePath = await _findWindowsBrowserExe(exeName);
      if (exePath != null) {
        final args = <String>[browserUrl];
        if (extDir != null) {
          final guideFile = File('$extDir${Platform.pathSeparator}guide.html');
          if (guideFile.existsSync()) {
            args.add(Uri.file(guideFile.path).toString());
          }
        }
        await Process.start(exePath, args, mode: ProcessStartMode.detached)
            .catchError((_) => throw StateError('launch failed'));
        launched = true;
      }
    }
    if (!mounted) return;
    setState(() {
      _statusMsg = launched
          ? 'Opened $label + Visual Guide & copied extension path. Follow the 3 steps (Ctrl+V → Select Folder).'
          : '$label browser executable not found — copied extension folder path to clipboard.';
    });
  }

  Future<void> _copyPathOnly() async {
    final extDir = WelcomeSetupDialog.resolveBundledExtensionDir();
    if (extDir == null) return;
    await Clipboard.setData(ClipboardData(text: extDir));
    if (!mounted) return;
    setState(() => _statusMsg = 'Copied extension folder path: $extDir');
  }

  void _dismissForNow() {
    Navigator.of(context).pop();
  }

  void _dontShowAgain() {
    widget.onDontShowAgain?.call();
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDesktop = Platform.isWindows;
    final extDir = WelcomeSetupDialog.resolveBundledExtensionDir();

    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(22, 20, 22, 8),
      title: Row(
        children: [
          Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(
              Icons.downloading_rounded,
              color: cs.onPrimaryContainer,
              size: 28,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Welcome to Pak Download Manager!',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
                Text(
                  'Thank you for installing — built by Muhammad Adrees (madreesdigipro)',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 540,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Fast, offline-first downloads for YouTube, TikTok (no watermark), Instagram Reels, Facebook, X, Torrents & direct files.',
                      style: TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Default save folder: ${widget.defaultSaveDir} (changeable anytime in Settings)',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              if (isDesktop) ...[
                Row(
                  children: [
                    const Icon(Icons.extension_rounded, size: 20),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        'Enable Browser Extension (30-second setup)',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    if (widget.extensionConnected != null)
                      ValueListenableBuilder<bool>(
                        valueListenable: widget.extensionConnected!,
                        builder: (_, connected, _) => Chip(
                          visualDensity: VisualDensity.compact,
                          backgroundColor: connected
                              ? Colors.green.withValues(alpha: 0.16)
                              : cs.secondaryContainer,
                          avatar: Icon(
                            connected
                                ? Icons.check_circle_rounded
                                : Icons.hourglass_top_rounded,
                            size: 16,
                            color: connected ? Colors.green : cs.primary,
                          ),
                          label: Text(
                            connected ? 'Connected!' : 'Waiting...',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: connected
                                  ? Colors.green.shade800
                                  : cs.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                _stepRow(
                  cs,
                  '1',
                  'Recommended: Install PakDM Companion directly from Chrome Web Store or Firefox Add-ons (auto-connects with zero manual setup).',
                ),
                const SizedBox(height: 6),
                _stepRow(
                  cs,
                  '2',
                  'For the Full Power bundled extension in Chrome / Edge / Brave, click a browser button below — PakDM opens the extensions page and copies the folder path.',
                ),
                const SizedBox(height: 6),
                _stepRow(
                  cs,
                  '3',
                  'Enable "Developer mode" → "Load unpacked" → press Ctrl + V → Select Folder. Both Store and bundled builds auto-connect via Native Messaging!',
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: () => DeveloperAboutDialog.openUrl(
                        context,
                        NativeHostService.chromeStoreUrl,
                      ),
                      icon: const Icon(Icons.storefront_rounded, size: 18),
                      label: const Text('Chrome Web Store'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: () => DeveloperAboutDialog.openUrl(
                        context,
                        NativeHostService.firefoxAddonUrl,
                      ),
                      icon: const Icon(Icons.local_fire_department_outlined,
                          size: 18),
                      label: const Text('Firefox Add-on'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _openBrowserExtensions(
                        'chrome.exe',
                        'chrome://extensions/',
                        'Chrome Extensions',
                      ),
                      icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                      label: const Text('Chrome (Full)'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _openBrowserExtensions(
                        'msedge.exe',
                        'edge://extensions/',
                        'Microsoft Edge Extensions',
                      ),
                      icon: const Icon(Icons.public_rounded, size: 18),
                      label: const Text('Edge (Full)'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _openBrowserExtensions(
                        'brave.exe',
                        'brave://extensions/',
                        'Brave Extensions',
                      ),
                      icon: const Icon(Icons.shield_outlined, size: 18),
                      label: const Text('Brave (Full)'),
                    ),
                    if (extDir != null)
                      OutlinedButton.icon(
                        onPressed: _copyPathOnly,
                        icon: const Icon(Icons.copy_rounded, size: 16),
                        label: const Text('Copy Folder Path'),
                      ),
                  ],
                ),
                if (Platform.isWindows) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _extIdCtrl,
                          enabled: !_pairing,
                          decoration: const InputDecoration(
                            labelText: 'Pair Unpacked Chrome / Edge Extension ID',
                            hintText: '32-char ID copied from PakDM Companion popup',
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                          onSubmitted: (_) => _pairExtensionId(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed: _pairing ? null : _pairExtensionId,
                        child: const Text('Pair'),
                      ),
                    ],
                  ),
                ],
                if (_statusMsg != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _statusMsg!,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.primary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Text(
                  'Chrome Web Store (bcpicljackaecniooofmfemkpndmodkb), bundled Chrome/Edge/Brave (fixed ID), and Firefox Add-ons (pakdm@madreesdigipro.com) are pre-authorized and auto-connect automatically. Use Pair above only for custom dev builds.',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ] else ...[
                const Text(
                  'Quick Start on Android',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
                const SizedBox(height: 8),
                _stepRow(
                  cs,
                  '1',
                  'Tap Share in YouTube, TikTok, Instagram, or Facebook → select Pak Download Manager (or copy any link).',
                ),
                const SizedBox(height: 6),
                _stepRow(
                  cs,
                  '2',
                  'Pick your video quality or MP3 audio and download at 4x parallel speed — even in the background.',
                ),
                const SizedBox(height: 6),
                _stepRow(
                  cs,
                  '3',
                  'Saved videos appear inside Downloads/PakDM and directly in your phone Gallery.',
                ),
              ],
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ActionChip(
                    avatar: const Text('💼'),
                    label: const Text('Portfolio'),
                    onPressed: () => DeveloperAboutDialog.openUrl(
                      context,
                      'https://madreesdigipro.blogspot.com/',
                    ),
                  ),
                  ActionChip(
                    avatar: const Text('🤝'),
                    label: const Text('Support'),
                    onPressed: () => DeveloperAboutDialog.openUrl(
                      context,
                      'https://madreesdigipro.blogspot.com/p/support.html',
                    ),
                  ),
                  ActionChip(
                    avatar: const Text('☕'),
                    label: const Text('Donate'),
                    onPressed: () => DeveloperAboutDialog.openUrl(
                      context,
                      'https://madreesdigipro.blogspot.com/p/donate.html',
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _dismissForNow,
          child: const Text('Dismiss'),
        ),
        FilledButton(
          onPressed: _dontShowAgain,
          child: const Text("Don't Show Again"),
        ),
      ],
    );
  }

  Widget _stepRow(ColorScheme cs, String num, String text) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: cs.primary,
            shape: BoxShape.circle,
          ),
          child: Text(
            num,
            style: TextStyle(
              color: cs.onPrimary,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(text, style: const TextStyle(fontSize: 13)),
        ),
      ],
    );
  }
}
