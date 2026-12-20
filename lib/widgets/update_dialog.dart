import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pak_download_manager/services/update_service.dart';

/// Displays an update prompt and streams the APK download with % and MB progress.
class UpdateDialog extends StatefulWidget {
  final AppUpdateInfo info;

  const UpdateDialog({super.key, required this.info});

  static Future<void> show(BuildContext context, AppUpdateInfo info) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => UpdateDialog(info: info),
    );
  }

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  bool _downloading = false;
  int _received = 0;
  int _total = 0;
  String? _error;

  String _formatMb(int bytes) {
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  Future<void> _startUpdate() async {
    if (Platform.isAndroid && widget.info.downloadUrl.isNotEmpty) {
      try {
        const ch = MethodChannel('com.pakdm/share');
        await ch.invokeMethod('openUrl', widget.info.downloadUrl);
        if (mounted) Navigator.of(context).pop();
        return;
      } catch (e) {
        if (mounted) {
          setState(() => _error = 'Could not open update URL: $e');
        }
        return;
      }
    }

    setState(() {
      _downloading = true;
      _error = null;
      _received = 0;
      _total = widget.info.assetSize;
    });

    try {
      await UpdateService.downloadAndInstall(
        widget.info,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _received = received;
            _total = total > 0 ? total : widget.info.assetSize;
          });
        },
      );
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = 'Update failed: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final progress = _total > 0 ? (_received / _total).clamp(0.0, 1.0) : null;
    final percentText = progress != null
        ? '${(progress * 100).toStringAsFixed(0)}%'
        : 'Downloading...';

    return AlertDialog(
      title: Text(
        widget.info.name.isNotEmpty
            ? widget.info.name
            : 'Update ${widget.info.tagName} Available',
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!_downloading) ...[
            Text(
              widget.info.body.isNotEmpty
                  ? widget.info.body
                  : 'A new version (${widget.info.tagName}) is ready to install.',
            ),
            if (widget.info.assetSize > 0) ...[
              const SizedBox(height: 8),
              Text(
                'Size: ${_formatMb(widget.info.assetSize)}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ] else ...[
            LinearProgressIndicator(value: progress),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(percentText),
                Text(
                  _total > 0
                      ? '${_formatMb(_received)} / ${_formatMb(_total)}'
                      : _formatMb(_received),
                ),
              ],
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        if (!_downloading)
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Later'),
          ),
        if (!_downloading)
          FilledButton(
            onPressed: _startUpdate,
            child: const Text('Update Now'),
          ),
      ],
    );
  }
}
