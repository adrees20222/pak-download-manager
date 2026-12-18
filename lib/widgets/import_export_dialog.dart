import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pak_download_manager/services/download_controller.dart';

class ImportExportDialog extends StatefulWidget {
  final DownloadController controller;

  const ImportExportDialog({super.key, required this.controller});

  static Future<void> show(
      BuildContext context, DownloadController controller) {
    return showDialog<void>(
      context: context,
      builder: (_) => ImportExportDialog(controller: controller),
    );
  }

  @override
  State<ImportExportDialog> createState() => _ImportExportDialogState();
}

class _ImportExportDialogState extends State<ImportExportDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Import / Export Links'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Paste multiple URLs (one per line) to batch import:'),
            const SizedBox(height: 8),
            TextField(
              controller: _ctrl,
              maxLines: 6,
              decoration: const InputDecoration(
                hintText: 'https://example.com/file1.zip\nhttps://example.com/file2.mp4',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: () async {
                    final text = widget.controller.exportUrlsText();
                    await Clipboard.setData(ClipboardData(text: text));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                            content: Text('Copied all download URLs to clipboard.')),
                      );
                    }
                  },
                  icon: const Icon(Icons.copy_all_outlined),
                  label: const Text('Export All URLs'),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        FilledButton.icon(
          onPressed: () {
            final count = widget.controller.importUrlsText(_ctrl.text);
            Navigator.of(context).pop();
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Imported $count download link(s).')),
            );
          },
          icon: const Icon(Icons.playlist_add),
          label: const Text('Import Links'),
        ),
      ],
    );
  }
}
