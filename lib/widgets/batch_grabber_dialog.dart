import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/phase4_tools_service.dart';

/// Out-of-the-Box #2: Smart Batch Wildcard Grabber (`https://site.com/file_[001-020].mp4`).
class BatchGrabberDialog extends StatefulWidget {
  const BatchGrabberDialog({super.key, required this.controller});
  final DownloadController controller;

  static Future<void> show(BuildContext context, DownloadController controller) {
    return showDialog(
      context: context,
      builder: (_) => BatchGrabberDialog(controller: controller),
    );
  }

  @override
  State<BatchGrabberDialog> createState() => _BatchGrabberDialogState();
}

class _BatchGrabberDialogState extends State<BatchGrabberDialog> {
  final _patternCtrl = TextEditingController(
    text: 'https://example.com/lecture_[01-10].mp4',
  );
  List<String> _preview = const [];

  @override
  void initState() {
    super.initState();
    _recompute();
  }

  @override
  void dispose() {
    _patternCtrl.dispose();
    super.dispose();
  }

  void _recompute() {
    setState(() {
      _preview = Phase4ToolsService.expandWildcardPattern(_patternCtrl.text);
    });
  }

  void _queueAll() {
    for (final u in _preview) {
      widget.controller.addDownload(url: u);
    }
    Navigator.of(context).pop();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Queued ${_preview.length} batch downloads.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Smart Batch Wildcard Grabber'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Use [001-100] for padded numbers or [a-z] for letters (max 500 URLs).',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _patternCtrl,
              onChanged: (_) => _recompute(),
              decoration: const InputDecoration(
                labelText: 'URL Pattern',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              'Preview (${_preview.length} URLs):',
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
            ),
            const SizedBox(height: 6),
            SizedBox(
              height: 160,
              child: ListView.builder(
                itemCount: _preview.length,
                itemBuilder: (_, i) => Text(
                  _preview[i],
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontFamily: 'Consolas', fontSize: 12),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: _preview.isEmpty ? null : _queueAll,
          icon: const Icon(Icons.playlist_add_check_rounded),
          label: Text('Queue ${_preview.length} Files'),
        ),
      ],
    );
  }
}
