import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/autostart_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';

class SettingsDialog extends StatefulWidget {
  final DownloadController controller;

  const SettingsDialog({super.key, required this.controller});

  static Future<void> show(
      BuildContext context, DownloadController controller) {
    return showDialog<void>(
      context: context,
      builder: (_) => SettingsDialog(controller: controller),
    );
  }

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  late int _conns;
  late TextEditingController _limitCtrl;
  late TextEditingController _dirCtrl;
  bool _autostart = false;
  late bool _wifiOnly;
  late bool _batteryGuard;

  @override
  void initState() {
    super.initState();
    _conns = widget.controller.defaultMaxConnections;
    _wifiOnly = widget.controller.wifiOnlyMode;
    _batteryGuard = widget.controller.batteryGuardEnabled;
    _limitCtrl = TextEditingController(
        text: widget.controller.globalSpeedLimitKbps.toString());
    _dirCtrl = TextEditingController(text: widget.controller.defaultSaveDir);
    _loadAutostart();
  }

  Future<void> _loadAutostart() async {
    final on = await AutostartService.isEnabled();
    if (mounted) setState(() => _autostart = on);
  }

  @override
  void dispose() {
    _limitCtrl.dispose();
    _dirCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    widget.controller.updateSettings(
      maxConnections: _conns,
      globalLimitKbps: int.tryParse(_limitCtrl.text.trim()) ?? 0,
      saveDir: _dirCtrl.text,
      wifiOnly: _wifiOnly,
      batteryGuard: _batteryGuard,
    );
    if (Platform.isWindows) {
      await AutostartService.setEnabled(_autostart);
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Settings'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _dirCtrl,
              decoration: const InputDecoration(
                labelText: 'Default download folder',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _limitCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Speed limit (KB/s, 0 = unlimited)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Text('Default connections: $_conns'),
                Expanded(
                  child: Slider(
                    value: _conns.toDouble(),
                    min: 1,
                    max: 32,
                    divisions: 31,
                    onChanged: (v) => setState(() => _conns = v.round()),
                  ),
                ),
              ],
            ),
            if (Platform.isWindows) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Start Pak Download Manager on Windows boot'),
                subtitle: const Text(
                    'Runs silently in background to catch download links'),
                value: _autostart,
                onChanged: (v) => setState(() => _autostart = v),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () async {
                  final exeDir = File(Platform.resolvedExecutable).parent.path;
                  final extDir = '$exeDir\\extension';
                  if (await Directory(extDir).exists()) {
                    await Process.run('explorer', [extDir]);
                  }
                  await Process.run('cmd', ['/c', 'start', 'chrome://extensions']);
                },
                icon: const Icon(Icons.extension_outlined),
                label: const Text('Setup Browser Extension (Chrome / Edge)'),
              ),
            ],
            if (Platform.isAndroid) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Wi-Fi Only Downloads'),
                subtitle: const Text('Pause heavy downloads on mobile data'),
                value: _wifiOnly,
                onChanged: (v) => setState(() => _wifiOnly = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Battery Guard (<15%)'),
                subtitle: const Text('Auto-pause when battery is critically low'),
                value: _batteryGuard,
                onChanged: (v) => setState(() => _batteryGuard = v),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
