import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/download_controller.dart';

class SchedulerDialog extends StatefulWidget {
  final DownloadController controller;

  const SchedulerDialog({super.key, required this.controller});

  static Future<void> show(
      BuildContext context, DownloadController controller) {
    return showDialog<void>(
      context: context,
      builder: (_) => SchedulerDialog(controller: controller),
    );
  }

  @override
  State<SchedulerDialog> createState() => _SchedulerDialogState();
}

class _SchedulerDialogState extends State<SchedulerDialog> {
  late bool _enabled;
  late TimeOfDay _start;
  late TimeOfDay _stop;
  late OnFinishAction _onFinish;

  @override
  void initState() {
    super.initState();
    _enabled = widget.controller.schedulerEnabled;
    _start = TimeOfDay(
      hour: widget.controller.scheduleStartHour,
      minute: widget.controller.scheduleStartMinute,
    );
    _stop = TimeOfDay(
      hour: widget.controller.scheduleStopHour,
      minute: widget.controller.scheduleStopMinute,
    );
    _onFinish = widget.controller.onFinishAction;
  }

  Future<void> _pickTime(bool isStart) async {
    final picked = await showTimePicker(
      context: context,
      initialTime: isStart ? _start : _stop,
    );
    if (picked != null && mounted) {
      setState(() {
        if (isStart) {
          _start = picked;
        } else {
          _stop = picked;
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Download Scheduler'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Enable Queue Scheduler'),
              subtitle: const Text('Automatically start & stop queued downloads'),
              value: _enabled,
              onChanged: (v) => setState(() => _enabled = v),
            ),
            const SizedBox(height: 8),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Start downloads at'),
              trailing: FilledButton.tonal(
                onPressed: _enabled ? () => _pickTime(true) : null,
                child: Text(_start.format(context)),
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Stop downloads at'),
              trailing: FilledButton.tonal(
                onPressed: _enabled ? () => _pickTime(false) : null,
                child: Text(_stop.format(context)),
              ),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<OnFinishAction>(
              initialValue: _onFinish,
              decoration: const InputDecoration(
                labelText: 'When all downloads complete',
                border: OutlineInputBorder(),
              ),
              items: OnFinishAction.values
                  .map((a) => DropdownMenuItem(value: a, child: Text(a.label)))
                  .toList(),
              onChanged: (v) {
                if (v != null) setState(() => _onFinish = v);
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            widget.controller.updateScheduler(
              enabled: _enabled,
              startHour: _start.hour,
              startMinute: _start.minute,
              stopHour: _stop.hour,
              stopMinute: _stop.minute,
              onFinish: _onFinish,
            );
            Navigator.of(context).pop();
          },
          child: const Text('Save'),
        ),
      ],
    );
  }
}
