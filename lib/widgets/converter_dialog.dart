import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/media_service.dart';

/// Built-in offline FFmpeg Media Converter (MP3, M4A, WAV, MP4, MKV, WEBM, GIF).
class ConverterDialog extends StatefulWidget {
  final String defaultSaveDir;

  const ConverterDialog({super.key, required this.defaultSaveDir});

  static Future<void> show(
    BuildContext context, {
    required String defaultSaveDir,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ConverterDialog(defaultSaveDir: defaultSaveDir),
    );
  }

  @override
  State<ConverterDialog> createState() => _ConverterDialogState();
}

class _ConverterDialogState extends State<ConverterDialog> {
  final _inputCtrl = TextEditingController();
  String _targetExt = 'mp3';
  String _status = '';
  bool _busy = false;
  MediaToolStatus _tools = const MediaToolStatus();

  static const _formats = ['mp3', 'm4a', 'wav', 'mp4', 'mkv', 'webm', 'gif'];

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final t = await MediaService.detectTools();
    if (mounted) setState(() => _tools = t);
  }

  Future<void> _installFfmpeg() async {
    setState(() {
      _busy = true;
      _status = 'Downloading FFmpeg...';
    });
    try {
      await MediaService.installFfmpeg(
        onStatus: (msg) {
          if (mounted) setState(() => _status = msg);
        },
      );
      await _refresh();
      if (mounted) {
        setState(() {
          _busy = false;
          _status = 'FFmpeg installed & ready!';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = 'FFmpeg install failed: $e';
        });
      }
    }
  }

  Future<void> _convert() async {
    final inputPath = _inputCtrl.text.trim().replaceAll('"', '');
    if (inputPath.isEmpty || !await File(inputPath).exists()) {
      setState(() => _status = 'Please enter a valid existing file path.');
      return;
    }
    if (!_tools.hasFfmpeg) return;

    final file = File(inputPath);
    final baseName = file.uri.pathSegments.last.split('.').first;
    final outPath =
        '${file.parent.path}${Platform.pathSeparator}${baseName}_converted.$_targetExt';

    setState(() {
      _busy = true;
      _status = 'Converting to $_targetExt...';
    });

    final args = <String>['-y', '-i', inputPath];
    if (_targetExt == 'mp3') {
      args.addAll(['-vn', '-codec:a', 'libmp3lame', '-b:a', '320k']);
    } else if (_targetExt == 'm4a') {
      args.addAll(['-vn', '-codec:a', 'aac', '-b:a', '256k']);
    } else if (_targetExt == 'wav') {
      args.addAll(['-vn']);
    }
    args.add(outPath);

    final proc = await Process.start(_tools.ffmpegPath!, args);
    proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (mounted && line.trim().isNotEmpty) {
        setState(() => _status = line.trim());
      }
    });

    final code = await proc.exitCode;
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = code == 0 ? 'Saved: $outPath' : 'FFmpeg exited with code $code';
    });
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Media Converter'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) ...[
              const Text(
                'Local file conversion uses FFmpeg on Desktop (Windows, macOS, Linux).\n\nOn Android, use the Social & Video Downloader to download Audio (MP3 / M4A) directly!',
              ),
            ] else ...[
              TextField(
              controller: _inputCtrl,
              enabled: !_busy,
              decoration: const InputDecoration(
                labelText: 'Source file path (video or audio)',
                hintText: r'C:\Users\...\video.mp4',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: _targetExt,
              decoration: const InputDecoration(
                labelText: 'Convert to format',
                border: OutlineInputBorder(),
              ),
              items: _formats
                  .map((f) => DropdownMenuItem(
                        value: f,
                        child: Text(f.toUpperCase()),
                      ))
                  .toList(),
              onChanged: _busy
                  ? null
                  : (v) {
                      if (v != null) setState(() => _targetExt = v);
                    },
            ),
            if (!_tools.hasFfmpeg) ...[
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: _busy ? null : _installFfmpeg,
                icon: const Icon(Icons.download_for_offline_outlined),
                label: const Text('Install FFmpeg Helper (1-click)'),
              ),
            ],
              if (_status.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  _status,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        if (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
          FilledButton.icon(
            onPressed: (_busy || !_tools.hasFfmpeg) ? null : _convert,
            icon: const Icon(Icons.transform_rounded),
            label: const Text('Convert'),
          ),
      ],
    );
  }
}
