import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';

/// IDM-style live download progress window box with Pause, Cancel,
/// Download in Background, and Open Main Window controls.
class DownloadProgressDialog extends StatefulWidget {
  final DownloadController controller;
  final int uiId;
  final bool fromShare;
  final ValueChanged<int>? onOpenMainWindow;

  const DownloadProgressDialog({
    super.key,
    required this.controller,
    required this.uiId,
    this.fromShare = false,
    this.onOpenMainWindow,
  });

  static Future<void> show(
    BuildContext context, {
    required DownloadController controller,
    required int uiId,
    bool fromShare = false,
    ValueChanged<int>? onOpenMainWindow,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (_) => DownloadProgressDialog(
        controller: controller,
        uiId: uiId,
        fromShare: fromShare,
        onOpenMainWindow: onOpenMainWindow,
      ),
    );
  }

  @override
  State<DownloadProgressDialog> createState() => _DownloadProgressDialogState();
}

class _DownloadProgressDialogState extends State<DownloadProgressDialog> {
  DateTime _lastActionAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool _allowDebouncedTap() {
    final now = DateTime.now();
    if (now.difference(_lastActionAt).inMilliseconds < 350) return false;
    _lastActionAt = now;
    return true;
  }

  Future<void> _confirmCancel(BuildContext context, DownloadItem item) async {
    if (!_allowDebouncedTap()) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cancel Download?'),
        content: Text(
          'Stop and remove "${item.filename}" from active downloads?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep Downloading'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Cancel Download'),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      widget.controller.pauseOrCancel(item);
      widget.controller.removeItem(item);
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final item = widget.controller.findByUiId(widget.uiId);
        if (item == null) {
          return AlertDialog(
            title: const Text('Download'),
            content: const Text('Download removed.'),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Close'),
              ),
            ],
          );
        }

        final progress = item.progress;
        final pct = progress != null
            ? '${(progress * 100).toStringAsFixed(1)}%'
            : 'Downloading...';
        final totalText = item.totalBytes != null
            ? DownloadItem.formatBytes(item.totalBytes!)
            : 'Unknown';
        final doneText = DownloadItem.formatBytes(item.downloadedBytes);
        final isDone = item.status == DownloadItemStatus.completed;
        final isRunning = item.status == DownloadItemStatus.running;
        final isFailed = item.status == DownloadItemStatus.failed;

        return AlertDialog(
          title: Row(
            children: [
              Icon(
                isDone
                    ? Icons.check_circle_outline
                    : isFailed
                        ? Icons.error_outline
                        : Icons.downloading_rounded,
                color: isFailed
                    ? Theme.of(context).colorScheme.error
                    : Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.filename,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16),
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _InfoRow(
                  label: 'Status',
                  value: item.error ?? item.status.name.toUpperCase(),
                ),
                _InfoRow(label: 'File size', value: totalText),
                _InfoRow(label: 'Downloaded', value: '$doneText ($pct)'),
                _InfoRow(
                  label: 'Transfer rate',
                  value: isRunning
                      ? '${DownloadItem.formatBytes(item.speedBps)}/s'
                      : '--',
                ),
                _InfoRow(label: 'Time left', value: item.etaText),
                _InfoRow(
                  label: 'Connections',
                  value: '${item.activeConnections} / ${item.maxConnections}',
                ),
                if (item.integrityStatus != null)
                  _InfoRow(
                    label: 'Integrity',
                    value: switch (item.integrityStatus) {
                      'verified' => 'SHA-256 Verified',
                      'quarantined' => 'Quarantined (Hash Mismatch)',
                      _ => 'Unverified (No Hash)',
                    },
                  ),
                const SizedBox(height: 12),
                LinearProgressIndicator(
                  value: isRunning ? progress : (progress ?? 0.0),
                  color: isFailed ? Theme.of(context).colorScheme.error : null,
                  minHeight: 8,
                ),
                if (item.segments.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 6,
                    child: Row(
                      children: item.segments
                          .map((s) => Expanded(
                                child: Padding(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 1),
                                  child: LinearProgressIndicator(
                                    value: s.fraction,
                                    minHeight: 6,
                                  ),
                                ),
                              ))
                          .toList(),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (isRunning)
                      FilledButton.tonalIcon(
                        onPressed: () {
                          if (!_allowDebouncedTap()) return;
                          widget.controller.pauseOrCancel(item);
                        },
                        icon: const Icon(Icons.pause_rounded, size: 18),
                        label: const Text('Pause'),
                      )
                    else if (isDone)
                      FilledButton.icon(
                        onPressed: () async {
                          if (!_allowDebouncedTap()) return;
                          final path = item.finalPath ??
                              '${item.saveDir}${Platform.pathSeparator}${item.filename}';
                          if (await File(path).exists()) {
                            await OpenFilex.open(path);
                          }
                        },
                        icon: const Icon(Icons.play_circle_outline, size: 18),
                        label: const Text('Open File'),
                      )
                    else
                      FilledButton.icon(
                        onPressed: () {
                          if (!_allowDebouncedTap()) return;
                          widget.controller.resumeOrRetry(item);
                        },
                        icon: const Icon(Icons.play_arrow_rounded, size: 18),
                        label: const Text('Resume'),
                      ),
                    if (!isDone)
                      OutlinedButton.icon(
                        onPressed: () => _confirmCancel(context, item),
                        icon: const Icon(Icons.cancel_outlined, size: 18),
                        label: const Text('Cancel'),
                      ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                if (!_allowDebouncedTap()) return;
                Navigator.of(context).pop();
                if (widget.fromShare && !isDone && Platform.isAndroid) {
                  const MethodChannel('com.pakdm/share')
                      .invokeMethod('moveTaskToBack')
                      .catchError((_) {});
                }
              },
              child: Text(isDone ? 'Close' : 'Download in Background'),
            ),
            if (widget.onOpenMainWindow != null)
              FilledButton.tonalIcon(
                onPressed: () {
                  if (!_allowDebouncedTap()) return;
                  Navigator.of(context).pop();
                  widget.onOpenMainWindow!(widget.uiId);
                },
                icon: const Icon(Icons.open_in_new_rounded, size: 18),
                label: Text(
                  Platform.isAndroid ? 'View Downloads' : 'Open Main Window',
                ),
              ),
          ],
        );
      },
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
