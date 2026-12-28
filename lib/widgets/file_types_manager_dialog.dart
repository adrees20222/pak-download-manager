import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/capture_rules.dart';

/// Visual IDM + Mister style File Types, Size Threshold & Exclusions manager.
class FileTypesManagerDialog extends StatefulWidget {
  final CaptureRules initialRules;
  final ValueChanged<CaptureRules> onSave;

  const FileTypesManagerDialog({
    super.key,
    required this.initialRules,
    required this.onSave,
  });

  static Future<void> show(
    BuildContext context, {
    required CaptureRules initialRules,
    required ValueChanged<CaptureRules> onSave,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => FileTypesManagerDialog(
        initialRules: initialRules,
        onSave: onSave,
      ),
    );
  }

  @override
  State<FileTypesManagerDialog> createState() => _FileTypesManagerDialogState();
}

class _FileTypesManagerDialogState extends State<FileTypesManagerDialog>
    with SingleTickerProviderStateMixin {
  late CaptureRules _rules;
  CaptureRules? _undoSnapshot;
  late TabController _tabs;
  final _searchCtrl = TextEditingController();
  final _customExtCtrl = TextEditingController();
  final _siteCtrl = TextEditingController();
  final _patternCtrl = TextEditingController();
  final _minKbCtrl = TextEditingController();
  String _search = '';

  @override
  void initState() {
    super.initState();
    _rules = widget.initialRules;
    _tabs = TabController(length: 3, vsync: this);
    _minKbCtrl.text = _rules.minSizeKb.toString();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _searchCtrl.dispose();
    _customExtCtrl.dispose();
    _siteCtrl.dispose();
    _patternCtrl.dispose();
    _minKbCtrl.dispose();
    super.dispose();
  }

  void _mutate(CaptureRules next) {
    setState(() {
      _undoSnapshot = _rules;
      _rules = next;
    });
  }

  @override
  Widget build(BuildContext context) {
    final allExts = <String>{
      ..._rules.enabledExtensions,
      ..._rules.disabledExtensions,
    }.where((e) => _search.isEmpty || e.contains(_search)).toList()
      ..sort();

    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.rule_folder_outlined),
          const SizedBox(width: 8),
          const Expanded(child: Text('File Types & Exclusions')),
          if (_undoSnapshot != null)
            TextButton.icon(
              onPressed: () => setState(() {
                _rules = _undoSnapshot!;
                _undoSnapshot = null;
                _minKbCtrl.text = _rules.minSizeKb.toString();
              }),
              icon: const Icon(Icons.undo, size: 18),
              label: const Text('Undo'),
            ),
        ],
      ),
      content: SizedBox(
        width: 620,
        height: 460,
        child: Column(
          children: [
            TabBar(
              controller: _tabs,
              tabs: [
                Tab(text: 'Extensions (${_rules.enabledExtensions.length})'),
                Tab(text: 'Excluded Sites (${_rules.excludedSites.length})'),
                Tab(
                    text:
                        'URL Patterns (${_rules.excludedAddressPatterns.length})'),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: TabBarView(
                controller: _tabs,
                children: [
                  _buildExtensionsTab(allExts),
                  _buildSitesTab(),
                  _buildPatternsTab(),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            _mutate(CaptureRules.defaults());
            _minKbCtrl.text = _rules.minSizeKb.toString();
          },
          child: const Text('Reset Defaults'),
        ),
        TextButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: _rules.toExportJson()));
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Rules JSON copied to clipboard')),
              );
            }
          },
          child: const Text('Export JSON'),
        ),
        TextButton(
          onPressed: () async {
            final data = await Clipboard.getData('text/plain');
            final txt = data?.text ?? '';
            if (txt.trim().isEmpty) return;
            try {
              final decoded = jsonDecode(txt);
              _mutate(CaptureRules.fromJsonSafe(decoded));
              _minKbCtrl.text = _rules.minSizeKb.toString();
            } catch (_) {}
          },
          child: const Text('Import JSON'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            final minKb = int.tryParse(_minKbCtrl.text.trim()) ?? _rules.minSizeKb;
            widget.onSave(_rules.copyWith(minSizeKb: minKb.clamp(0, 1048576)));
            Navigator.of(context).pop();
          },
          child: const Text('Save Rules'),
        ),
      ],
    );
  }

  Widget _buildExtensionsTab(List<String> allExts) {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _searchCtrl,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  hintText: 'Search extensions (e.g. mp4, gguf, r0*)',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                onChanged: (v) =>
                    setState(() => _search = v.trim().toLowerCase()),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 120,
              child: TextField(
                controller: _minKbCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Min KB',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _customExtCtrl,
                decoration: const InputDecoration(
                  hintText: 'Add custom extension (e.g. cso, nsp, 00*)',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonal(
              onPressed: () {
                final ext = _customExtCtrl.text
                    .trim()
                    .replaceFirst('.', '')
                    .toLowerCase();
                if (ext.isEmpty) return;
                _customExtCtrl.clear();
                final en = Set<String>.from(_rules.enabledExtensions)..add(ext);
                final dis = Set<String>.from(_rules.disabledExtensions)
                  ..remove(ext);
                _mutate(_rules.copyWith(
                  enabledExtensions: en,
                  disabledExtensions: dis,
                ));
              },
              child: const Text('Add'),
            ),
          ],
        ),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('Capture files with unknown size'),
          value: _rules.captureUnknownSize,
          onChanged: (v) => _mutate(_rules.copyWith(captureUnknownSize: v)),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.builder(
            itemCount: allExts.length,
            itemBuilder: (context, index) {
              final ext = allExts[index];
              final enabled = _rules.enabledExtensions.contains(ext);
              return CheckboxListTile(
                dense: true,
                value: enabled,
                title: Text('.${ext.toUpperCase()}'),
                onChanged: (val) {
                  final en = Set<String>.from(_rules.enabledExtensions);
                  final dis = Set<String>.from(_rules.disabledExtensions);
                  if (val == true) {
                    en.add(ext);
                    dis.remove(ext);
                  } else {
                    en.remove(ext);
                    dis.add(ext);
                  }
                  _mutate(_rules.copyWith(
                    enabledExtensions: en,
                    disabledExtensions: dis,
                  ));
                },
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildSitesTab() {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _siteCtrl,
                decoration: const InputDecoration(
                  hintText: 'Add site hostname (e.g. example.com)',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonal(
              onPressed: () {
                final host = CaptureRules.normalizeHost(_siteCtrl.text);
                if (host.isEmpty) return;
                _siteCtrl.clear();
                final next = List<String>.from(_rules.excludedSites);
                if (!next.contains(host)) next.add(host);
                _mutate(_rules.copyWith(excludedSites: next));
              },
              child: const Text('Exclude'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: ListView.builder(
            itemCount: _rules.excludedSites.length,
            itemBuilder: (context, i) {
              final site = _rules.excludedSites[i];
              return ListTile(
                dense: true,
                title: Text(site),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () {
                    final next = List<String>.from(_rules.excludedSites)
                      ..removeAt(i);
                    _mutate(_rules.copyWith(excludedSites: next));
                  },
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildPatternsTab() {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _patternCtrl,
                decoration: const InputDecoration(
                  hintText: 'Wildcard URL pattern (e.g. *doubleclick.net/*)',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonal(
              onPressed: () {
                final pat = _patternCtrl.text.trim();
                if (pat.isEmpty) return;
                _patternCtrl.clear();
                final next = List<String>.from(_rules.excludedAddressPatterns);
                if (!next.contains(pat)) next.add(pat);
                _mutate(_rules.copyWith(excludedAddressPatterns: next));
              },
              child: const Text('Add'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: ListView.builder(
            itemCount: _rules.excludedAddressPatterns.length,
            itemBuilder: (context, i) {
              final pat = _rules.excludedAddressPatterns[i];
              return ListTile(
                dense: true,
                title: Text(pat),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () {
                    final next =
                        List<String>.from(_rules.excludedAddressPatterns)
                          ..removeAt(i);
                    _mutate(_rules.copyWith(excludedAddressPatterns: next));
                  },
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
