import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/vault_service.dart';

class VaultDialog extends StatefulWidget {
  const VaultDialog({super.key});

  /// Prompts the user to set or verify their Vault PIN. Returns `true` if unlocked.
  static Future<bool> prompt(BuildContext context) async {
    final res = await showDialog<bool>(
      context: context,
      builder: (_) => const VaultDialog(),
    );
    return res ?? false;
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
      await VaultService.setPin(pin);
      if (mounted) Navigator.of(context).pop(true);
    } else {
      final ok = await VaultService.verifyPin(pin);
      if (!mounted) return;
      if (ok) {
        Navigator.of(context).pop(true);
      } else {
        setState(() => _error = 'Incorrect PIN.');
      }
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
      title: Text(_hasPin ? 'Unlock Privacy Vault' : 'Set Privacy Vault PIN'),
      content: _loading
          ? const SizedBox(
              height: 48,
              child: Center(child: CircularProgressIndicator()),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: _pinCtrl,
                  obscureText: true,
                  autofocus: true,
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    labelText: _hasPin ? 'Enter Vault PIN' : 'Create PIN (min 4 chars)',
                    errorText: _error,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _loading ? null : _submit,
          child: Text(_hasPin ? 'Unlock' : 'Save PIN'),
        ),
      ],
    );
  }
}
