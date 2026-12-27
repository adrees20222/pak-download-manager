import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/bookmarks_service.dart';

/// Full user-managed Bookmarks Manager supporting folders, search, drag reorder
/// (Windows), long-press actions (Android), and Netscape HTML import/export.
class BookmarksManagerDialog extends StatefulWidget {
  final BookmarksService service;
  final String defaultExportDir;
  final ValueChanged<String> onOpenUrl;

  const BookmarksManagerDialog({
    super.key,
    required this.service,
    required this.defaultExportDir,
    required this.onOpenUrl,
  });

  static Future<void> show(
    BuildContext context, {
    required BookmarksService service,
    required String defaultExportDir,
    required ValueChanged<String> onOpenUrl,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => BookmarksManagerDialog(
        service: service,
        defaultExportDir: defaultExportDir,
        onOpenUrl: onOpenUrl,
      ),
    );
  }

  @override
  State<BookmarksManagerDialog> createState() => _BookmarksManagerDialogState();
}

class _BookmarksManagerDialogState extends State<BookmarksManagerDialog> {
  String _selectedFolder = 'all';
  String _search = '';
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _promptCreateFolder() async {
    var folderName = '';
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New Bookmark Folder'),
        content: TextFormField(
          onChanged: (v) => folderName = v,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Folder name',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, folderName.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    if (mounted && name != null && name.isNotEmpty) {
      await widget.service.createFolder(name);
    }
  }

  Future<void> _promptEditBookmark(BrowserBookmark bm) async {
    var title = bm.title;
    var folderId = bm.folderId;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          title: const Text('Edit Bookmark'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                initialValue: bm.title,
                onChanged: (v) => title = v,
                decoration: const InputDecoration(
                  labelText: 'Title',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
                isExpanded: true,
                initialValue: widget.service.folders.any((f) => f.id == folderId)
                    ? folderId
                    : 'default',
                decoration: const InputDecoration(
                  labelText: 'Folder',
                  border: OutlineInputBorder(),
                ),
                items: widget.service.folders
                    .map((f) => DropdownMenuItem(value: f.id, child: Text(f.name)))
                    .toList(),
                onChanged: (v) {
                  if (v != null) setModal(() => folderId = v);
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    final newTitle = title.trim();
    if (mounted && ok == true) {
      await widget.service.addOrUpdate(
        url: bm.url,
        title: newTitle.isNotEmpty ? newTitle : bm.title,
        folderId: folderId,
      );
    }
  }

  Future<void> _exportHtml() async {
    final outPath =
        '${widget.defaultExportDir}${Platform.pathSeparator}pakdm_bookmarks.html';
    try {
      await Directory(widget.defaultExportDir).create(recursive: true);
      await File(outPath).writeAsString(
        widget.service.exportNetscapeHtml(),
        flush: true,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Exported bookmarks to $outPath')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Export failed: $e')),
      );
    }
  }

  Future<void> _importHtml() async {
    var importPath = '${widget.defaultExportDir}${Platform.pathSeparator}pakdm_bookmarks.html';
    final path = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Import HTML Bookmarks'),
        content: TextFormField(
          initialValue: importPath,
          onChanged: (v) => importPath = v,
          decoration: const InputDecoration(
            labelText: 'Path to bookmarks.html file',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, importPath.trim()),
            child: const Text('Import'),
          ),
        ],
      ),
    );
    if (!mounted || path == null || path.isEmpty) return;
    try {
      final f = File(path);
      if (!await f.exists()) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Bookmark file not found.')),
        );
        return;
      }
      final res = await widget.service.importNetscapeHtml(await f.readAsString());
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Imported ${res.imported} bookmark(s) (${res.skipped} duplicate/invalid skipped).',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Import failed safely: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.service,
      builder: (context, _) {
        final list = widget.service.search(
          _search,
          folderId: _selectedFolder == 'all' ? null : _selectedFolder,
        );
        final canReorder = _search.trim().isEmpty;

        final mq = MediaQuery.of(context);
        final narrow = mq.size.width < 480;
        final textScale = mq.textScaler.scale(14) / 14.0;
        final chromeReserve = (textScale > 1.35) ? 280.0 : 200.0;
        final availH = (mq.size.height - mq.viewInsets.bottom - chromeReserve)
            .clamp(140.0, 440.0);

        return AlertDialog(
          insetPadding: EdgeInsets.symmetric(
            horizontal: narrow ? 10 : 40,
            vertical: narrow ? 8 : 24,
          ),
          titlePadding: EdgeInsets.fromLTRB(
            narrow ? 14 : 24,
            narrow ? 12 : 20,
            narrow ? 14 : 24,
            8,
          ),
          contentPadding: EdgeInsets.fromLTRB(
            narrow ? 14 : 24,
            4,
            narrow ? 14 : 24,
            8,
          ),
          // Audit #5 fix: separate title row and action toolbar so narrow
          // mobile screens and 200% text scaling NEVER clip or overflow!
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const Icon(Icons.bookmarks_outlined, size: 20),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Bookmarks Manager',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      onPressed: _promptCreateFolder,
                      icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                      label: const Text(
                        'New Folder',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  if (narrow)
                    PopupMenuButton<String>(
                      tooltip: 'Import / Export Bookmarks',
                      padding: EdgeInsets.zero,
                      icon: const Icon(Icons.more_vert_rounded),
                      onSelected: (choice) {
                        if (choice == 'import') {
                          _importHtml();
                        } else if (choice == 'export') {
                          _exportHtml();
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                          value: 'import',
                          child: Row(
                            children: [
                              Icon(Icons.file_upload_outlined, size: 18),
                              SizedBox(width: 8),
                              Text('Import HTML'),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'export',
                          child: Row(
                            children: [
                              Icon(Icons.file_download_outlined, size: 18),
                              SizedBox(width: 8),
                              Text('Export HTML'),
                            ],
                          ),
                        ),
                      ],
                    )
                  else ...[
                    IconButton(
                      tooltip: 'Import HTML',
                      icon: const Icon(Icons.file_upload_outlined, size: 20),
                      onPressed: _importHtml,
                    ),
                    IconButton(
                      tooltip: 'Export HTML',
                      icon: const Icon(Icons.file_download_outlined, size: 20),
                      onPressed: _exportHtml,
                    ),
                  ],
                ],
              ),
            ],
          ),
          content: SizedBox(
            width: narrow ? mq.size.width - 48 : 540,
            height: availH,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _searchCtrl,
                  onChanged: (v) => setState(() => _search = v),
                  decoration: const InputDecoration(
                    hintText: 'Search bookmarks...',
                    prefixIcon: Icon(Icons.search, size: 18),
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      ChoiceChip(
                        label: const Text('All'),
                        selected: _selectedFolder == 'all',
                        onSelected: (_) =>
                            setState(() => _selectedFolder = 'all'),
                      ),
                      const SizedBox(width: 6),
                      ...widget.service.folders.map((f) => Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: InputChip(
                              label: Text(f.name),
                              selected: _selectedFolder == f.id,
                              onSelected: (_) =>
                                  setState(() => _selectedFolder = f.id),
                              onDeleted: f.id == 'default'
                                  ? null
                                  : () {
                                      if (_selectedFolder == f.id) {
                                        _selectedFolder = 'all';
                                      }
                                      widget.service.deleteFolder(f.id);
                                    },
                            ),
                          )),
                    ],
                  ),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Show Bookmarks Bar',
                    style: TextStyle(fontSize: 13),
                  ),
                  value: widget.service.showBookmarksBar,
                  onChanged: widget.service.setShowBookmarksBar,
                ),
                const Divider(height: 8),
                Expanded(
                  child: list.isEmpty
                      ? const Center(child: Text('No bookmarks found.'))
                      : canReorder
                          ? ReorderableListView.builder(
                              itemCount: list.length,
                              onReorderItem: (o, n) => widget.service.reorder(
                                o,
                                n,
                                folderId: _selectedFolder == 'all'
                                    ? null
                                    : _selectedFolder,
                                alreadyAdjusted: true,
                              ),
                              itemBuilder: (_, i) => _buildRow(list[i]),
                            )
                          : ListView.builder(
                              itemCount: list.length,
                              itemBuilder: (_, i) => _buildRow(list[i]),
                            ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
  }

  Widget _buildRow(BrowserBookmark bm) {
    return ListTile(
      key: ValueKey(bm.id),
      dense: true,
      leading: const Icon(Icons.star_rounded, size: 18),
      title: Text(bm.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(bm.url, maxLines: 1, overflow: TextOverflow.ellipsis),
      onTap: () {
        Navigator.pop(context);
        widget.onOpenUrl(bm.url);
      },
      onLongPress: () => _promptEditBookmark(bm),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Edit',
            icon: const Icon(Icons.edit_outlined, size: 18),
            onPressed: () => _promptEditBookmark(bm),
          ),
          IconButton(
            tooltip: 'Delete',
            icon: const Icon(Icons.delete_outline, size: 18),
            onPressed: () => widget.service.remove(bm.id),
          ),
        ],
      ),
    );
  }
}
