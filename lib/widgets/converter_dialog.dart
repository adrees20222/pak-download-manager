import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/media_service.dart';

/// Built-in FFmpeg Media Converter supporting single files AND complete folders,
/// with audio bitrate and video resolution presets.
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
  bool _isFolderMode = false;
  String _targetExt = 'mp3';
  String _audioBitrate = '320k';
  String _videoScale = 'Original';
  String _status = '';
  bool _busy = false;
  MediaToolStatus _tools = const MediaToolStatus();

  static const _formats = ['mp3', 'm4a', 'wav', 'flac', 'mp4', 'mkv', 'webm', 'gif'];
  static const _bitrates = ['320k', '192k', '128k'];
  static const _scales = ['Original', '1080p', '720p', '480p'];
  static const _mediaExts = {'mp4', 'mkv', 'webm', 'avi', 'mov', 'flv', 'mp3', 'm4a', 'wav', 'aac', 'flac'};

  bool get _isAudioTarget =>
      _targetExt == 'mp3' || _targetExt == 'm4a' || _targetExt == 'wav' || _targetExt == 'flac';

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final t = await MediaService.detectTools();
    if (mounted) setState(() => _tools = t);
  }

  Future<void> _pickFileOrFolder() async {
    if (!Platform.isWindows) return;
    final script = _isFolderMode
        ? r"Add-Type -AssemblyName System.Windows.Forms; $d = New-Object System.Windows.Forms.FolderBrowserDialog; if ($d.ShowDialog() -eq 'OK') { $d.SelectedPath }"
        : r"Add-Type -AssemblyName System.Windows.Forms; $d = New-Object System.Windows.Forms.OpenFileDialog; $d.Filter = 'Media Files|*.mp4;*.mkv;*.webm;*.avi;*.mov;*.mp3;*.m4a;*.wav;*.flac|All Files|*.*'; if ($d.ShowDialog() -eq 'OK') { $d.FileName }";
    final res = await Process.run('powershell', ['-NoProfile', '-Command', script]);
    final picked = res.stdout.toString().trim();
    if (picked.isNotEmpty && mounted) {
      setState(() => _inputCtrl.text = picked);
    }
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
    final raw = _inputCtrl.text.trim().replaceAll('"', '');
    if (raw.isEmpty || !_tools.hasFfmpeg) return;

    final files = <File>[];
    if (_isFolderMode) {
      final dir = Directory(raw);
      if (!await dir.exists()) {
        setState(() => _status = 'Folder does not exist.');
        return;
      }
      await for (final entity in dir.list()) {
        if (entity is File) {
          final ext = entity.path.split('.').last.toLowerCase();
          if (_mediaExts.contains(ext)) files.add(entity);
        }
      }
      if (files.isEmpty) {
        setState(() => _status = 'No media files found in folder.');
        return;
      }
    } else {
      final f = File(raw);
      if (!await f.exists()) {
        setState(() => _status = 'File does not exist.');
        return;
      }
      files.add(f);
    }

    setState(() => _busy = true);
    var successCount = 0;

    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      final sep = Platform.pathSeparator;
      final baseName = file.path.split(sep).last.split('.').first;
      final outDir = _isFolderMode
          ? '${file.parent.path}${sep}converted_$_targetExt'
          : file.parent.path;
      await Directory(outDir).create(recursive: true);
      final outPath = '$outDir$sep${baseName}_converted.$_targetExt';

      if (mounted) {
        setState(() => _status = 'Converting ${i + 1}/${files.length}: $baseName');
      }

      final args = <String>['-y', '-i', file.path];
      if (_targetExt == 'mp3') {
        args.addAll(['-vn', '-codec:a', 'libmp3lame', '-b:a', _audioBitrate]);
      } else if (_targetExt == 'm4a') {
        args.addAll(['-vn', '-codec:a', 'aac', '-b:a', _audioBitrate]);
      } else if (_targetExt == 'wav' || _targetExt == 'flac') {
        args.addAll(['-vn']);
      } else if (_videoScale != 'Original' && _targetExt != 'gif') {
        final h = _videoScale.replaceAll('p', '');
        args.addAll(['-vf', 'scale=-2:$h']);
      }
      args.add(outPath);

      final proc = await Process.start(_tools.ffmpegPath!, args);
      final code = await proc.exitCode;
      if (code == 0) successCount++;
    }

    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = 'Done! Converted $successCount / ${files.length} file(s).';
    });
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    return AlertDialog(
      title: const Text('Media Converter'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!isDesktop) ...[
              const Text(
                'Batch file/folder conversion uses FFmpeg on Desktop (Windows, macOS, Linux).\n\nOn Android, use the Social & Video Downloader to download Audio (MP3 / M4A) directly!',
              ),
            ] else ...[
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Single File'), icon: Icon(Icons.insert_drive_file_outlined)),
                  ButtonSegment(value: true, label: Text('Complete Folder'), icon: Icon(Icons.folder_outlined)),
                ],
                selected: {_isFolderMode},
                onSelectionChanged: _busy
                    ? null
                    : (s) => setState(() => _isFolderMode = s.first),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _inputCtrl,
                      enabled: !_busy,
                      decoration: InputDecoration(
                        labelText: _isFolderMode ? 'Source folder path' : 'Source file path',
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: _busy ? null : _pickFileOrFolder,
                    child: const Text('Browse'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      initialValue: _targetExt,
                      decoration: const InputDecoration(
                        labelText: 'Output format',
                        border: OutlineInputBorder(),
                      ),
                      items: _formats
                          .map((f) => DropdownMenuItem(value: f, child: Text(f.toUpperCase())))
                          .toList(),
                      onChanged: _busy
                          ? null
                          : (v) {
                              if (v != null) setState(() => _targetExt = v);
                            },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _isAudioTarget
                        ? DropdownButtonFormField<String>(
                            initialValue: _audioBitrate,
                            decoration: const InputDecoration(
                              labelText: 'Bitrate',
                              border: OutlineInputBorder(),
                            ),
                            items: _bitrates
                                .map((b) => DropdownMenuItem(value: b, child: Text(b)))
                                .toList(),
                            onChanged: _busy
                                ? null
                                : (v) {
                                    if (v != null) setState(() => _audioBitrate = v);
                                  },
                          )
                        : DropdownButtonFormField<String>(
                            initialValue: _videoScale,
                            decoration: const InputDecoration(
                              labelText: 'Resolution',
                              border: OutlineInputBorder(),
                            ),
                            items: _scales
                                .map((s) => DropdownMenuItem(value: s, child: Text(s)))
                                .toList(),
                            onChanged: _busy
                                ? null
                                : (v) {
                                    if (v != null) setState(() => _videoScale = v);
                                  },
                          ),
                  ),
                ],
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
        if (isDesktop)
          FilledButton.icon(
            onPressed: (_busy || !_tools.hasFfmpeg) ? null : _convert,
            icon: const Icon(Icons.transform_rounded),
            label: Text(_isFolderMode ? 'Convert Folder' : 'Convert'),
          ),
      ],
    );
  }
}
