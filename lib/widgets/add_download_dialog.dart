import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';
import 'package:pak_download_manager/widgets/torrent_picker_dialog.dart';

class AddDownloadDialog extends StatefulWidget {
  final DownloadController controller;

  const AddDownloadDialog({super.key, required this.controller});

  static Future<void> show(
      BuildContext context, DownloadController controller) {
    return showDialog<void>(
      context: context,
      builder: (_) => AddDownloadDialog(controller: controller),
    );
  }

  @override
  State<AddDownloadDialog> createState() => _AddDownloadDialogState();
}

class _AddDownloadDialogState extends State<AddDownloadDialog> {
  final _urlCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  late final TextEditingController _dirCtrl;
  final _shaCtrl = TextEditingController();
  late int _connections;
  int _limitKbps = 0;

  @override
  void initState() {
    super.initState();
    _dirCtrl = TextEditingController(text: widget.controller.defaultSaveDir);
    _connections = widget.controller.defaultMaxConnections;
    _limitKbps = widget.controller.globalSpeedLimitKbps;
    _prefillFromClipboard();
  }

  Future<void> _prefillFromClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if ((text.startsWith('http://') || text.startsWith('https://')) &&
          _urlCtrl.text.isEmpty &&
          mounted) {
        setState(() => _urlCtrl.text = text);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _nameCtrl.dispose();
    _dirCtrl.dispose();
    _shaCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    if (url.startsWith('magnet:') || url.toLowerCase().endsWith('.torrent')) {
      Navigator.of(context).pop();
      TorrentPickerDialog.show(
        context,
        controller: widget.controller,
        source: url,
      );
      return;
    }
    if (MediaService.isMediaSiteUrl(url)) {
      Navigator.of(context).pop();
      MediaDownloadDialog.show(
        context,
        controller: widget.controller,
        initialUrl: url,
      );
      return;
    }
    final nav = Navigator.of(context);
    final rootCtx = nav.context;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final uiId = widget.controller.addDownload(
      url: url,
      filename: _nameCtrl.text,
      saveDir: _dirCtrl.text,
      maxConnections: _connections,
      speedLimitKbps: _limitKbps,
      expectedSha256: _shaCtrl.text,
    );
    nav.pop();
    if (uiId > 0) {
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('Download started — tap Downloads icon to view'),
          duration: Duration(seconds: 3),
        ),
      );
      if (rootCtx.mounted) {
        DownloadProgressDialog.show(
          rootCtx,
          controller: widget.controller,
          uiId: uiId,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('New Download'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _urlCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Download URL, Magnet, or .torrent path',
                  hintText: 'https://... or magnet:?xt=urn:btih:...',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _nameCtrl,
                decoration: const InputDecoration(
                  labelText: 'File name (optional)',
                  hintText: 'Auto-detect from server',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _dirCtrl,
                decoration: const InputDecoration(
                  labelText: 'Save folder',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Connections: $_connections'),
                        Slider(
                          value: _connections.toDouble(),
                          min: 1,
                          max: 32,
                          divisions: 31,
                          onChanged: (v) =>
                              setState(() => _connections = v.round()),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              TextField(
                controller: _shaCtrl,
                decoration: const InputDecoration(
                  labelText: 'Expected SHA-256 (optional)',
                  hintText: 'Verify integrity automatically on finish',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: _submit,
          icon: const Icon(Icons.download_rounded),
          label: const Text('Start Download'),
        ),
      ],
    );
  }
}
