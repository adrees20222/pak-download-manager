import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_profile.dart';
import '../services/ipc_server.dart';
import '../services/pak_engine_ffi.dart';
import 'package:package_info_plus/package_info_plus.dart';

class DeveloperAboutDialog extends StatefulWidget {
  const DeveloperAboutDialog({
    super.key,
    this.nativeEngineLoaded = false,
    this.onCheckUpdates,
    this.onOpenSetupGuide,
  });

  final bool nativeEngineLoaded;
  final VoidCallback? onCheckUpdates;
  final VoidCallback? onOpenSetupGuide;

  static const _platformChannel = MethodChannel('com.pakdm/share');

  static const _links = [
    (
      icon: Icons.work_outline,
      emoji: '💼',
      label: 'Portfolio',
      url: 'https://madreesdigipro.blogspot.com/',
    ),
    (
      icon: Icons.support_agent_outlined,
      emoji: '🤝',
      label: 'Support',
      url: 'https://madreesdigipro.blogspot.com/p/support.html',
    ),
    (
      icon: Icons.coffee_outlined,
      emoji: '☕',
      label: 'Donate',
      url: 'https://madreesdigipro.blogspot.com/p/donate.html',
    ),
    (
      icon: Icons.code_rounded,
      emoji: '💻',
      label: 'GitHub',
      url: 'https://github.com/adrees20222/pak-download-manager',
    ),
    (
      icon: Icons.description_outlined,
      emoji: '📜',
      label: 'Terms of Services',
      url: 'https://madreesdigipro.blogspot.com/p/terms-of-service.html',
    ),
    (
      icon: Icons.lock_outline,
      emoji: '🔒',
      label: 'Privacy Policy',
      url: 'https://madreesdigipro.blogspot.com/p/privacy-policy.html',
    ),
  ];

  static Future<void> show(
    BuildContext context, {
    bool nativeEngineLoaded = false,
    VoidCallback? onCheckUpdates,
    VoidCallback? onOpenSetupGuide,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => DeveloperAboutDialog(
        nativeEngineLoaded: nativeEngineLoaded,
        onCheckUpdates: onCheckUpdates,
        onOpenSetupGuide: onOpenSetupGuide,
      ),
    );
  }

  static Future<void> openUrl(BuildContext context, String url) async {
    try {
      if (Platform.isWindows) {
        await Process.run('explorer', [url]);
      } else if (Platform.isAndroid) {
        await _platformChannel.invokeMethod('openUrl', url);
      }
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: url));
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Copied link: $url')),
        );
      }
    }
  }

  @override
  State<DeveloperAboutDialog> createState() => _DeveloperAboutDialogState();
}

class _DeveloperAboutDialogState extends State<DeveloperAboutDialog> {
  String _version = '1.6.3';
  String? _engineSha;

  @override
  void initState() {
    super.initState();
    PackageInfo.fromPlatform().then((info) {
      if (mounted && info.version.isNotEmpty) {
        setState(() => _version = '${info.version}+${info.buildNumber}');
      }
    }).catchError((_) {});
    PakEngineFfi.shared.loadedModuleSha256().then((sha) {
      if (mounted && sha != null) {
        setState(() => _engineSha = sha);
      }
    }).catchError((_) {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
      title: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              Icons.downloading_rounded,
              color: cs.onPrimaryContainer,
              size: 26,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Pak Download Manager',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
                Text(
                  'Version $_version${AppProfile.debugLabel} • ${Platform.operatingSystem.toUpperCase()}',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Fast, lightweight, privacy-first download manager powered by Rust & Flutter.',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  Chip(
                    avatar: Icon(
                      widget.nativeEngineLoaded
                          ? (PakEngineFfi.shared.hasAllExpectedExports
                              ? Icons.bolt_rounded
                              : Icons.warning_amber_rounded)
                          : Icons.sync_alt_rounded,
                      size: 16,
                      color: widget.nativeEngineLoaded
                          ? (PakEngineFfi.shared.hasAllExpectedExports
                              ? cs.primary
                              : cs.error)
                          : cs.onSurfaceVariant,
                    ),
                    label: Text(
                      widget.nativeEngineLoaded
                          ? (PakEngineFfi.shared.hasAllExpectedExports
                              ? 'Native Engine (pak_ffi): Active'
                              : 'Native Engine: Missing ${PakEngineFfi.shared.missingExports.length} exports')
                          : 'Engine: Pure-Dart Fallback',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  if (_engineSha != null)
                    Chip(
                      avatar: const Icon(Icons.fingerprint_rounded, size: 16),
                      label: Text(
                        'Engine SHA: ${_engineSha!.substring(0, 12)} (${AppProfile.profileTag})',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                  if (Platform.isWindows)
                    Chip(
                      avatar: const Icon(Icons.extension_outlined, size: 16),
                      label: Text(
                        'Browser IPC: 127.0.0.1:${LocalIpcServer.port}${AppProfile.isDebugProfile ? ' (DEBUG)' : ''}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Developer: Muhammad Adrees',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    InkWell(
                      onTap: () => DeveloperAboutDialog.openUrl(
                        context,
                        'mailto:adrees.saleem20222@gmail.com',
                      ),
                      child: Text(
                        'adrees.saleem20222@gmail.com',
                        style: TextStyle(
                          color: cs.primary,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'Developer Credits & Links',
                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
              ),
              const SizedBox(height: 4),
              ...DeveloperAboutDialog._links.map(
                (item) => ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Text(item.emoji, style: const TextStyle(fontSize: 18)),
                  title: Text(item.label),
                  subtitle: Text(
                    item.url,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11),
                  ),
                  trailing: const Icon(Icons.open_in_new, size: 16),
                  onTap: () => DeveloperAboutDialog.openUrl(context, item.url),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
