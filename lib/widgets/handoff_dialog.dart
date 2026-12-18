import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/wifi_handoff_service.dart';

class HandoffDialog extends StatefulWidget {
  final WifiHandoffService handoff;

  const HandoffDialog({super.key, required this.handoff});

  static Future<void> show(BuildContext context, WifiHandoffService handoff) {
    return showDialog<void>(
      context: context,
      builder: (_) => HandoffDialog(handoff: handoff),
    );
  }

  @override
  State<HandoffDialog> createState() => _HandoffDialogState();
}

class _HandoffDialogState extends State<HandoffDialog> {
  final _ipCtrl = TextEditingController();
  final _pinCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  List<String> _ips = const [];
  String _status = '';
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _loadIps();
  }

  Future<void> _loadIps() async {
    final ips = await widget.handoff.localIpAddresses();
    if (mounted) setState(() => _ips = ips);
  }

  Future<void> _toggleReceiver(bool enable) async {
    if (enable) {
      await widget.handoff.startReceiver();
    } else {
      await widget.handoff.stopReceiver();
    }
    if (mounted) setState(() {});
  }

  Future<void> _sendLink() async {
    if (_ipCtrl.text.trim().isEmpty ||
        _pinCtrl.text.trim().isEmpty ||
        _urlCtrl.text.trim().isEmpty) {
      return;
    }
    setState(() {
      _sending = true;
      _status = 'Sending over Wi-Fi...';
    });
    try {
      final ok = await WifiHandoffService.sendToDevice(
        targetIp: _ipCtrl.text,
        pin: _pinCtrl.text,
        url: _urlCtrl.text,
      );
      if (mounted) {
        setState(() {
          _sending = false;
          _status = ok ? 'Sent! Download started on target device.' : 'Rejected (check PIN).';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _sending = false;
          _status = 'Failed: $e';
        });
      }
    }
  }

  @override
  void dispose() {
    _ipCtrl.dispose();
    _pinCtrl.dispose();
    _urlCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final listening = widget.handoff.isListening;
    return AlertDialog(
      title: const Text('Offline Wi-Fi Handoff (PC ↔ Phone)'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Receive links on this device'),
                subtitle: Text(
                  listening
                      ? 'Listening on ${_ips.isEmpty ? "LAN" : _ips.join(", ")}  •  PIN: ${widget.handoff.pin}'
                      : 'Turn on to accept links from your phone or PC',
                ),
                value: listening,
                onChanged: _toggleReceiver,
              ),
              const Divider(height: 24),
              const Text(
                'Send Link to Another Device',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _ipCtrl,
                decoration: const InputDecoration(
                  labelText: 'Target Device IP (e.g. 192.168.1.10)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _pinCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '6-Digit Pairing PIN',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _urlCtrl,
                decoration: const InputDecoration(
                  labelText: 'Download URL',
                  border: OutlineInputBorder(),
                ),
              ),
              if (_status.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(_status, style: Theme.of(context).textTheme.bodySmall),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        FilledButton.icon(
          onPressed: _sending ? null : _sendLink,
          icon: const Icon(Icons.send_rounded),
          label: const Text('Send via Wi-Fi'),
        ),
      ],
    );
  }
}
