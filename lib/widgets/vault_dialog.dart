import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/vault_service.dart';

class VaultDialog extends StatefulWidget {
  const VaultDialog({super.key});

  /// Prompts the user to verify their existing Vault PIN. Returns `true` if unlocked.
  /// Never creates or resets a PIN during the v1.6.2 transition.
  static Future<bool> prompt(BuildContext context) async {
    final res = await showDialog<bool>(
      context: context,
      builder: (_) => const VaultDialog(),
    );
    return res ?? false;
  }

  /// Opens the explicit authenticated non-destructive Vault Safe Exporter.
  static Future<void> showTransitionExporter(
    BuildContext context,
    DownloadController controller,
  ) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _VaultTransitionExportDialog(controller: controller),
    );
  }

  @override
  State<VaultDialog> createState() => _VaultDialogState();
}

class _VaultDialogState extends State<VaultDialog> {
  final _pinCtrl = TextEditingController();
  bool _hasPin = false;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    final has = await VaultService.hasPinConfigured();
    if (mounted) {
      setState(() {
        _hasPin = has;
        _loading = false;
      });
    }
  }

  Future<void> _submit() async {
    final pin = _pinCtrl.text.trim();
    if (pin.length < 4) {
      setState(() => _error = 'Enter at least 4 characters.');
      return;
    }
    if (!_hasPin) {
      setState(
        () => _error =
            'New Privacy Vault creation is disabled (feature retiring in v1.6.3).',
      );
      return;
    }
    final ok = await VaultService.verifyPin(pin);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() => _error = 'Incorrect PIN.');
    }
  }

  @override
  void dispose() {
    _pinCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Unlock Legacy Privacy Vault'),
      content: _loading
          ? const SizedBox(
              height: 48,
              child: Center(child: CircularProgressIndicator()),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _hasPin
                      ? 'Privacy Vault is retiring in v1.6.3. Unlock to safely export your vaulted files (original .pakv files remain preserved).'
                      : 'No Privacy Vault PIN exists. Creating a new vault is disabled as this feature is retiring.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (_hasPin) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: _pinCtrl,
                    obscureText: true,
                    autofocus: true,
                    onSubmitted: (_) => _submit(),
                    decoration: InputDecoration(
                      labelText: 'Enter Vault PIN',
                      errorText: _error,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ],
              ],
            ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Close'),
        ),
        if (_hasPin)
          FilledButton(
            onPressed: _loading ? null : _submit,
            child: const Text('Unlock'),
          ),
      ],
    );
  }
}

class _VaultTransitionExportDialog extends StatefulWidget {
  final DownloadController controller;
  const _VaultTransitionExportDialog({required this.controller});

  @override
  State<_VaultTransitionExportDialog> createState() =>
      _VaultTransitionExportDialogState();
}

class _VaultTransitionExportDialogState
    extends State<_VaultTransitionExportDialog> {
  final _pinCtrl = TextEditingController();
  late final TextEditingController _destCtrl;
  bool _authenticated = false;
  bool _busy = false;
  String? _pinError;
  VaultExportPlan? _plan;
  String _summary = '';

  @override
  void initState() {
    super.initState();
    final sep = Platform.pathSeparator;
    final base = widget.controller.defaultSaveDir.isNotEmpty
        ? widget.controller.defaultSaveDir
        : Directory.current.path;
    _destCtrl = TextEditingController(text: '$base${sep}VaultExport');
    _authenticated = widget.controller.vaultUnlocked;
    if (_authenticated) {
      _refreshPlan();
    }
  }

  Future<void> _refreshPlan() async {
    final plan = await VaultService.planSafeExport(
      vaultedItems: widget.controller.vaultedItems,
      destDir: _destCtrl.text.trim(),
    );
    if (mounted) {
      setState(() => _plan = plan);
    }
  }

  Future<void> _verifyPin() async {
    final pin = _pinCtrl.text.trim();
    if (pin.length < 4) {
      setState(() => _pinError = 'Enter your Vault PIN (min 4 chars).');
      return;
    }
    final ok = await VaultService.verifyPin(pin);
    if (!mounted) return;
    if (!ok) {
      setState(() => _pinError = 'Incorrect PIN.');
      return;
    }
    widget.controller.toggleVaultLock(true);
    setState(() {
      _authenticated = true;
      _pinError = null;
    });
    await _refreshPlan();
  }

  Future<void> _runExport() async {
    final dest = _destCtrl.text.trim();
    if (dest.isEmpty) return;
    setState(() {
      _busy = true;
      _summary = 'Exporting & verifying files (non-destructive)...';
    });
    final report = await widget.controller.exportAllVaultedItems(destDir: dest);
    if (!mounted) return;
    await _refreshPlan();
    setState(() {
      _busy = false;
      _summary =
          'Exported ${report.exportedCount} file(s) with read-back SHA-256 verification. '
          '${report.verifiedOriginalCount} matched original recorded checksums; '
          '${report.legacyNoChecksumCount} legacy file(s) had no prior checksum recorded. '
          '${report.failedCount > 0 ? '${report.failedCount} failed (retryable). ' : ''}'
          'Original .pakv backups remain preserved untouched.';
    });
  }

  @override
  void dispose() {
    _pinCtrl.dispose();
    _destCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.controller.vaultedItems;
    return AlertDialog(
      title: const Text('Safe Privacy Vault Export'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Privacy Vault will be removed in v1.6.3. This tool safely copies '
              'and verifies your vaulted files to a folder you choose without '
              'overwriting existing files or deleting your original .pakv backups.',
              style: TextStyle(fontSize: 12.5),
            ),
            const SizedBox(height: 12),
            if (!_authenticated) ...[
              TextField(
                controller: _pinCtrl,
                obscureText: true,
                onSubmitted: (_) => _verifyPin(),
                decoration: InputDecoration(
                  labelText: 'Verify Vault PIN',
                  errorText: _pinError,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              FilledButton(
                onPressed: _verifyPin,
                child: const Text('Authenticate'),
              ),
            ] else ...[
              TextField(
                controller: _destCtrl,
                enabled: !_busy,
                onChanged: (_) => _refreshPlan(),
                decoration: const InputDecoration(
                  labelText: 'Export Destination Folder',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              if (_plan != null) ...[
                Text(
                  'Files to export: ${_plan!.fileCount}  •  '
                  'Required space: ${DownloadItem.formatBytes(_plan!.totalBytes)}',
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                ),
                if (_plan!.conflictFilenames.isNotEmpty)
                  Text(
                    'Conflicts (${_plan!.conflictFilenames.length}): unique names will be created — no files overwritten.',
                    style: const TextStyle(fontSize: 12),
                  ),
                if (_plan!.missingSourceNames.isNotEmpty)
                  Text(
                    'Missing source files (${_plan!.missingSourceNames.length}): ${_plan!.missingSourceNames.take(3).join(', ')}',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
              if (items.isEmpty && _summary.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('No vaulted items remaining in download list.'),
                ),
              if (_busy) ...[
                const SizedBox(height: 10),
                const LinearProgressIndicator(),
              ],
              if (_summary.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(_summary, style: const TextStyle(fontSize: 12.5)),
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
        if (_authenticated && (_plan?.fileCount ?? 0) > 0)
          FilledButton.icon(
            onPressed: _busy ? null : _runExport,
            icon: const Icon(Icons.file_download_done_rounded, size: 18),
            label: const Text('Export & Verify Safely'),
          ),
      ],
    );
  }
}
