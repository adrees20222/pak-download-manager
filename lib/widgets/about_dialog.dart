import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class DeveloperAboutDialog extends StatelessWidget {
  const DeveloperAboutDialog({super.key});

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

  static Future<void> show(BuildContext context) {
    return showDialog<void>(
      context: context,
      builder: (_) => const DeveloperAboutDialog(),
    );
  }

  static Future<void> openUrl(BuildContext context, String url) async {
    try {
      if (Platform.isWindows) {
        await Process.run('explorer', [url]);
      } else if (Platform.isMacOS) {
        await Process.run('open', [url]);
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [url]);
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
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Pak Download Manager'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Fast, lightweight, privacy-first download manager powered by Rust & Flutter.',
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Theme.of(context)
                    .colorScheme
                    .surfaceContainerHighest
                    .withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(10),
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
                    onTap: () =>
                        openUrl(context, 'mailto:adrees.saleem20222@gmail.com'),
                    child: const Text(
                      'Email: adrees.saleem20222@gmail.com',
                      style: TextStyle(decoration: TextDecoration.underline),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Developer Credits & Links',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            ..._links.map(
              (item) => ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Text(item.emoji, style: const TextStyle(fontSize: 18)),
                title: Text(item.label),
                subtitle: Text(
                  item.url,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.open_in_new, size: 16),
                onTap: () => openUrl(context, item.url),
              ),
            ),
          ],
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
