import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/pixeldrain_service.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';
import 'package:pak_download_manager/widgets/torrent_picker_dialog.dart';

class AddDownloadDialog extends StatefulWidget {
  final DownloadController controller;
  final ValueChanged<int>? onOpenMainWindow;
  final void Function(String url)? onOpenPlaylistDownloader;
  final String? initialUrl;
  final String? initialFilename;

  const AddDownloadDialog({
    super.key,
    required this.controller,
    this.onOpenMainWindow,
    this.onOpenPlaylistDownloader,
    this.initialUrl,
    this.initialFilename,
  });

  static Future<void> show(
    BuildContext context,
    DownloadController controller, {
    ValueChanged<int>? onOpenMainWindow,
    void Function(String url)? onOpenPlaylistDownloader,
    String? initialUrl,
    String? initialFilename,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => AddDownloadDialog(
        controller: controller,
        onOpenMainWindow: onOpenMainWindow,
        onOpenPlaylistDownloader: onOpenPlaylistDownloader,
        initialUrl: initialUrl,
        initialFilename: initialFilename,
      ),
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
  bool _submitting = false;
  String? _submitError;
  bool _inspectingPixeldrain = false;
  bool _usePixeldrainFastMirror = false;
  bool _userEditedName = false;
  bool _userEditedSha = false;
  String _lastAutoName = '';
  String _lastAutoSha = '';
  int _inspectSeq = 0;
  String? _lastInspectedPixeldrainId;
  PixeldrainFileInfo? _pixeldrainInfo;

  @override
  void initState() {
    super.initState();
    _dirCtrl = TextEditingController(text: widget.controller.defaultSaveDir);
    _connections = widget.controller.defaultMaxConnections;
    _limitKbps = widget.controller.globalSpeedLimitKbps;
    _usePixeldrainFastMirror = widget.controller.pixeldrainFastMirror;
    _urlCtrl.addListener(_onUrlChanged);
    if (widget.initialFilename != null &&
        widget.initialFilename!.trim().isNotEmpty) {
      _nameCtrl.text = widget.initialFilename!.trim();
    }
    if (widget.initialUrl != null && widget.initialUrl!.trim().isNotEmpty) {
      _urlCtrl.text = widget.initialUrl!.trim();
    } else {
      _prefillFromClipboard();
    }
  }

  void _clearAutoFilledMetadata() {
    if (!_userEditedName &&
        (_lastAutoName.isNotEmpty && _nameCtrl.text == _lastAutoName)) {
      _nameCtrl.clear();
    }
    if (!_userEditedSha &&
        (_lastAutoSha.isNotEmpty && _shaCtrl.text == _lastAutoSha)) {
      _shaCtrl.clear();
    }
    _lastAutoName = '';
    _lastAutoSha = '';
  }

  void _onUrlChanged() {
    final url = _urlCtrl.text.trim();
    final id = PixeldrainService.extractFileId(url);
    if (id == null) {
      if (_pixeldrainInfo != null ||
          _inspectingPixeldrain ||
          _lastInspectedPixeldrainId != null ||
          _lastAutoName.isNotEmpty ||
          _lastAutoSha.isNotEmpty) {
        _inspectSeq++;
        _clearAutoFilledMetadata();
        setState(() {
          _pixeldrainInfo = null;
          _inspectingPixeldrain = false;
          _lastInspectedPixeldrainId = null;
        });
      }
      return;
    }
    if (id != _lastInspectedPixeldrainId) {
      _lastInspectedPixeldrainId = id;
      _clearAutoFilledMetadata();
      _inspectPixeldrain(url, id);
    }
  }

  Future<void> _inspectPixeldrain(String url, String id) async {
    final seq = ++_inspectSeq;
    setState(() {
      _inspectingPixeldrain = true;
      _pixeldrainInfo = null;
    });
    final info = await PixeldrainService.inspect(
      url,
      apiBaseUrlOverride: PixeldrainService.apiBaseUrlOverrideForTest,
    );
    if (!mounted || seq != _inspectSeq || _lastInspectedPixeldrainId != id) {
      return;
    }
    setState(() {
      _inspectingPixeldrain = false;
      _pixeldrainInfo = info;
      if (info != null) {
        if (!_userEditedName && info.name.isNotEmpty) {
          _nameCtrl.text = info.name;
          _lastAutoName = info.name;
        }
        if (!_userEditedSha) {
          if (info.hasSha256) {
            _shaCtrl.text = info.sha256!;
            _lastAutoSha = info.sha256!;
          } else {
            _shaCtrl.clear();
            _lastAutoSha = '';
          }
        }
      }
    });
  }

  Future<void> _prefillFromClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if ((text.startsWith('http://') ||
              text.startsWith('https://') ||
              text.startsWith('magnet:')) &&
          _urlCtrl.text.isEmpty &&
          mounted) {
        setState(() => _urlCtrl.text = text);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _urlCtrl.removeListener(_onUrlChanged);
    _urlCtrl.dispose();
    _nameCtrl.dispose();
    _dirCtrl.dispose();
    _shaCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    if (url.startsWith('magnet:') || url.toLowerCase().endsWith('.torrent')) {
      Navigator.of(context).pop();
      TorrentPickerDialog.show(
        context,
        controller: widget.controller,
        source: url,
        onOpenMainWindow: widget.onOpenMainWindow,
      );
      return;
    }
    final feedGuidance = MediaService.bareSocialFeedGuidance(url);
    if (feedGuidance != null) {
      setState(() {
        _submitting = false;
        _submitError = feedGuidance;
      });
      return;
    }
    if (MediaService.isMediaSiteUrl(url)) {
      Navigator.of(context).pop();
      MediaDownloadDialog.show(
        context,
        controller: widget.controller,
        initialUrl: url,
        onOpenMainWindow: widget.onOpenMainWindow,
        onOpenPlaylistDownloader: widget.onOpenPlaylistDownloader,
      );
      return;
    }
    final nav = Navigator.of(context);
    final rootCtx = nav.context;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final isPd = PixeldrainService.isPixeldrainFileUrl(url);
    // SAFETY (#16): Confirm durable queue persistence BEFORE closing Details.
    // On storage/write error, stay open so the user can retry without losing input.
    int uiId = -1;
    try {
      uiId = await widget.controller.addDownloadDurable(
        url: url,
        filename: _nameCtrl.text,
        saveDir: _dirCtrl.text,
        maxConnections: _connections,
        speedLimitBps: _limitKbps > 0 ? _limitKbps * 1024 : 0,
        expectedSha256: _shaCtrl.text,
        usePixeldrainFastMirror: isPd ? _usePixeldrainFastMirror : null,
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _submitError = 'Failed to save download: $e';
        });
      }
      return;
    }
    if (uiId <= 0) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _submitError =
              'Could not save download to queue. Check URL and storage space, then retry.';
        });
      }
      return;
    }
    if (mounted) nav.pop();
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('Download started — tap Downloads icon to view'),
        duration: Duration(seconds: 3),
      ),
    );
    if (DownloadLaunchPolicy.shouldShowProgressDialogAfterStart &&
        rootCtx.mounted) {
      DownloadProgressDialog.show(
        rootCtx,
        controller: widget.controller,
        uiId: uiId,
        onOpenMainWindow: widget.onOpenMainWindow,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isPd = PixeldrainService.isPixeldrainFileUrl(_urlCtrl.text.trim());
    return AlertDialog(
      title: const Text('New Download'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _urlCtrl,
                // INVARIANT (#09): Never auto-open the soft keyboard when a URL
                // is already prefilled (e.g. Android Share or clipboard handoff).
                autofocus: widget.initialUrl == null ||
                    widget.initialUrl!.trim().isEmpty,
                decoration: const InputDecoration(
                  labelText: 'Download URL, Magnet, or .torrent path',
                  hintText: 'https://... or magnet:?xt=urn:btih:...',
                  border: OutlineInputBorder(),
                ),
              ),
              if (_inspectingPixeldrain) ...[
                const SizedBox(height: 8),
                const LinearProgressIndicator(),
                const SizedBox(height: 4),
                const Text(
                  'Inspecting Pixeldrain metadata (file name, type, size & SHA-256)...',
                  style: TextStyle(fontSize: 12),
                ),
              ] else if (_pixeldrainInfo != null) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    Chip(
                      visualDensity: VisualDensity.compact,
                      label: Text(_pixeldrainInfo!.fileTypeLabel),
                    ),
                    Chip(
                      visualDensity: VisualDensity.compact,
                      label: Text(
                        _pixeldrainInfo!.sizeBytes != null
                            ? DownloadItem.formatBytes(
                                _pixeldrainInfo!.sizeBytes!,
                              )
                            : 'Size: Unknown',
                      ),
                    ),
                    Chip(
                      visualDensity: VisualDensity.compact,
                      label: Text(
                        _pixeldrainInfo!.hasSha256
                            ? 'SHA-256 Ready'
                            : 'Unverified',
                      ),
                    ),
                  ],
                ),
              ],
              if (isPd)
                CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  value: _usePixeldrainFastMirror,
                  onChanged: (v) =>
                      setState(() => _usePixeldrainFastMirror = v ?? false),
                  title: const Text(
                    'Use optional third-party fast mirror (official is default)',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              const SizedBox(height: 12),
              TextField(
                controller: _nameCtrl,
                onChanged: (v) {
                  _userEditedName =
                      v.trim().isNotEmpty && v != _lastAutoName;
                },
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
              const SizedBox(height: 8),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 6),
                title: const Text(
                  'Advanced options (Connections, SHA-256)',
                  style: TextStyle(fontSize: 13),
                ),
                children: [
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
                    onChanged: (v) {
                      _userEditedSha =
                          v.trim().isNotEmpty && v != _lastAutoSha;
                    },
                    decoration: const InputDecoration(
                      labelText: 'Expected SHA-256 (optional)',
                      hintText: 'Verify integrity automatically on finish',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
              if (_submitError != null) ...[
                const SizedBox(height: 10),
                Text(
                  _submitError!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 12,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: (_submitting || _inspectingPixeldrain) ? null : _submit,
          icon: const Icon(Icons.download_rounded),
          label: const Text('Start Download'),
        ),
      ],
    );
  }
}
