import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import '../services/app_profile.dart';
import '../services/queue_store.dart';

enum DownloadColumn {
  file('File Name', 350, 190),
  size('Size', 140, 82),
  status('Status / Progress', 178, 160),
  speed('Speed', 96, 70),
  eta('ETA', 72, 56),
  actions('Actions', 208, 204),
  date('Date Added', 160, 96),
  category('Category', 104, 76),
  folder('Save Folder', 240, 100),
  host('Host / Source', 175, 100),
  connections('Connections', 106, 80);

  const DownloadColumn(this.label, this.width, this.minimum);
  final String label;
  final double width, minimum;
}

class DownloadColumns extends StatefulWidget {
  final int count;
  final Widget Function(
    BuildContext,
    int,
    Widget Function(Widget Function(DownloadColumn)),
  )
  buildRow;
  const DownloadColumns({
    super.key,
    required this.count,
    required this.buildRow,
  });

  @override
  State<DownloadColumns> createState() => _DownloadColumnsState();
}

class _DownloadColumnsState extends State<DownloadColumns> {
  final _scroll = ScrollController();
  var _order = DownloadColumn.values.toList();
  var _visible = DownloadColumn.values.take(6).toSet();
  final _widths = <DownloadColumn, double>{};
  bool _changed = false;
  static Future<void> _writer = Future.value();

  static Future<File> _file() async => File(
    '${(await AppProfile.supportDirectory()).path}${Platform.pathSeparator}columns.json',
  );

  @override
  void initState() {
    super.initState();
    unawaited(_restore());
  }

  Future<void> _restore() async {
    try {
      await _writer;
      final raw = jsonDecode(await (await _file()).readAsString()) as Map;
      if (!mounted || _changed) return;
      final list = (raw['order'] as List).whereType<String>();
      final order = {
        ...list.map(DownloadColumn.values.byName),
        ...DownloadColumn.values,
      };
      final visible = (raw['show'] as List).whereType<String>();
      final chosen = {
        DownloadColumn.file,
        ...visible.map(DownloadColumn.values.byName),
      };
      final widths = <DownloadColumn, double>{};
      for (final c in order) {
        final value = raw[c.name];
        if (value is num) widths[c] = value.clamp(c.minimum, 900).toDouble();
      }
      setState(() {
        _order = order.toList();
        _visible = chosen;
        _widths.addAll(widths);
      });
    } catch (_) {
      /* Missing or older preferences use the safe defaults. */
    }
  }

  void _save() {
    _changed = true;
    final text = jsonEncode({
      'order': _order.map((c) => c.name).toList(),
      'show': _visible.map((c) => c.name).toList(),
      for (final c in _widths.keys) c.name: _widths[c],
    });
    _writer = _writer
        .then((_) async {
          final file = await _file();
          await file.parent.create(recursive: true);
          final tmp = await File(
            '${file.path}.tmp',
          ).writeAsString(text, flush: true);
          await QueueStore.replace(tmp, file.path);
        })
        .catchError((Object _) {
          if (mounted)
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Could not save table preferences.'),
              ),
            );
        });
  }

  Future<void> _choose() async {
    var order = [..._order];
    var visible = {..._visible};
    var reset = false;
    final apply = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, edit) {
          void move(int i, int by) =>
              edit(() => order.insert(i + by, order.removeAt(i)));
          return AlertDialog(
            title: const Text('Download columns'),
            content: SizedBox(
              width: 400,
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    for (var i = 0; i < order.length; i++)
                      Row(
                        children: [
                          Checkbox(
                            value: visible.contains(order[i]),
                            onChanged: order[i] == DownloadColumn.file
                                ? null
                                : (v) => edit(() {
                                    if (v == true) {
                                      visible.add(order[i]);
                                    } else {
                                      visible.remove(order[i]);
                                    }
                                  }),
                          ),
                          Expanded(child: Text(order[i].label)),
                          IconButton(
                            tooltip: 'Move up',
                            onPressed: i == 0 ? null : () => move(i, -1),
                            icon: const Icon(Icons.arrow_upward),
                          ),
                          IconButton(
                            tooltip: 'Move down',
                            onPressed: i == order.length - 1
                                ? null
                                : () => move(i, 1),
                            icon: const Icon(Icons.arrow_downward),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => edit(() {
                  order = DownloadColumn.values.toList();
                  visible = order.take(6).toSet();
                  reset = true;
                }),
                child: const Text('Reset'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Apply'),
              ),
            ],
          );
        },
      ),
    );
    if (mounted && apply == true) {
      setState(() {
        _order = order;
        _visible = visible;
        if (reset) _widths.clear();
      });
      _save();
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final columns = _order.where(_visible.contains).toList();
      final widths = {for (final c in columns) c: _widths[c] ?? c.width};
      var total = widths.values.fold<double>(0, (a, b) => a + b);
      if (total < box.maxWidth) {
        widths[columns.last] = widths[columns.last]! + box.maxWidth - total;
        total = box.maxWidth;
      }
      Widget cells(Widget Function(DownloadColumn) cell) => Row(
        children: [
          for (final c in columns)
            SizedBox(
              width: widths[c],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: cell(c),
              ),
            ),
        ],
      );
      return Scrollbar(
        controller: _scroll,
        thumbVisibility: true,
        notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: total,
            height: box.maxHeight,
            child: Column(
              children: [
                GestureDetector(
                  onSecondaryTap: _choose,
                  child: ColoredBox(
                    color: Theme.of(
                      context,
                    ).colorScheme.surfaceContainerHighest,
                    child: Row(
                      children: [
                        for (final c in columns)
                          SizedBox(
                            width: widths[c],
                            height: 40,
                            child: Row(
                              children: [
                                if (c == DownloadColumn.file)
                                  IconButton(
                                    tooltip: 'Columns',
                                    onPressed: _choose,
                                    icon: const Icon(
                                      Icons.view_column_outlined,
                                      size: 18,
                                    ),
                                  ),
                                const SizedBox(width: 5),
                                Expanded(
                                  child: Text(
                                    c.label,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.labelMedium,
                                  ),
                                ),
                                MouseRegion(
                                  cursor: SystemMouseCursors.resizeColumn,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onHorizontalDragUpdate: (d) => setState(() {
                                      _changed = true;
                                      _widths[c] = (widths[c]! + d.delta.dx)
                                          .clamp(c.minimum, 900)
                                          .toDouble();
                                    }),
                                    onHorizontalDragEnd: (_) => _save(),
                                    child: const SizedBox(
                                      width: 12,
                                      height: 40,
                                      child: VerticalDivider(
                                        indent: 8,
                                        endIndent: 8,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: ListView.separated(
                    primary: false,
                    padding: const EdgeInsets.only(bottom: 72),
                    itemCount: widget.count,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, i) =>
                        widget.buildRow(context, i, cells),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
