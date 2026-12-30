import 'package:flutter/material.dart';
import 'package:pak_download_manager/models/download_item.dart';

class AppSidebar extends StatelessWidget {
  const AppSidebar({
    super.key,
    required this.selectedCategory,
    required this.onSelectCategory,
    required this.categoryCounts,
    required this.onOpenMediaDownloader,
    required this.onOpenSniffer,
    required this.onOpenSettings,
    required this.onOpenAbout,
    this.onOpenBrowser,
    this.onOpenImportExport,
    this.onOpenBatchWildcard,
    this.onOpenScheduler,
    this.onCycleSpeed,
    this.speedLabel = 'Speed: Max',
    this.schedulerEnabled = false,
    this.isBrowserSelected = false,
    this.isPlaylistSelected = false,
    this.onOpenTorrentDownloader,
    this.isTorrentSelected = false,
    this.compact = false,
  });

  final DownloadCategory selectedCategory;
  final ValueChanged<DownloadCategory> onSelectCategory;
  final Map<DownloadCategory, int> categoryCounts;
  final VoidCallback onOpenMediaDownloader;
  final VoidCallback onOpenSniffer;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenAbout;
  final VoidCallback? onOpenBrowser;
  final VoidCallback? onOpenImportExport;
  final VoidCallback? onOpenBatchWildcard;
  final VoidCallback? onOpenScheduler;
  final VoidCallback? onCycleSpeed;
  final String speedLabel;
  final bool schedulerEnabled;
  final bool isBrowserSelected;
  final bool isPlaylistSelected;
  final VoidCallback? onOpenTorrentDownloader;
  final bool isTorrentSelected;
  final bool compact;

  IconData _categoryIcon(DownloadCategory c) => switch (c) {
        DownloadCategory.all => Icons.folder_copy_outlined,
        DownloadCategory.video => Icons.movie_outlined,
        DownloadCategory.music => Icons.music_note_outlined,
        DownloadCategory.documents => Icons.description_outlined,
        DownloadCategory.compressed => Icons.archive_outlined,
        DownloadCategory.programs => Icons.apps_outlined,
        DownloadCategory.general => Icons.insert_drive_file_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final width = compact ? 72.0 : 224.0;

    return Container(
      width: width,
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        border: Border(
          right: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.4)),
        ),
      ),
      child: ListView(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
        children: [
          if (!compact)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
              child: Text(
                'CATEGORIES',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ...DownloadCategory.values.map((c) {
            final selected = c == selectedCategory;
            final count = categoryCounts[c] ?? 0;
            return _SidebarItem(
              icon: _categoryIcon(c),
              label: c.label,
              badge: count > 0 ? '$count' : null,
              selected: selected,
              compact: compact,
              onTap: () => onSelectCategory(c),
            );
          }),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Divider(height: 1),
          ),
          if (!compact)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 2, 10, 6),
              child: Text(
                'TOOLS & WINDOWS',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          _SidebarItem(
            icon: Icons.public_rounded,
            label: 'Browser',
            selected: isBrowserSelected,
            compact: compact,
            onTap: onOpenBrowser ?? onOpenSniffer,
          ),
          _SidebarItem(
            icon: Icons.playlist_play_rounded,
            label: 'Playlist Downloader',
            selected: isPlaylistSelected,
            compact: compact,
            onTap: onOpenMediaDownloader,
          ),
          if (onOpenTorrentDownloader != null)
            _SidebarItem(
              icon: Icons.hub_outlined,
              label: 'Torrent Downloader',
              selected: isTorrentSelected,
              compact: compact,
              onTap: onOpenTorrentDownloader!,
            ),
          if (onOpenImportExport != null)
            _SidebarItem(
              icon: Icons.import_export,
              label: 'Import / Export',
              compact: compact,
              onTap: onOpenImportExport!,
            ),
          if (onOpenBatchWildcard != null)
            _SidebarItem(
              icon: Icons.dynamic_feed_rounded,
              label: 'Batch Wildcard',
              compact: compact,
              onTap: onOpenBatchWildcard!,
            ),
          if (onOpenScheduler != null)
            _SidebarItem(
              icon: schedulerEnabled ? Icons.schedule_send : Icons.schedule,
              label: schedulerEnabled ? 'Scheduler (ON)' : 'Scheduler',
              compact: compact,
              onTap: onOpenScheduler!,
            ),
          if (onCycleSpeed != null)
            _SidebarItem(
              icon: Icons.speed,
              label: speedLabel,
              compact: compact,
              onTap: onCycleSpeed!,
            ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Divider(height: 1),
          ),
          _SidebarItem(
            icon: Icons.settings_outlined,
            label: 'Settings',
            compact: compact,
            onTap: onOpenSettings,
          ),
          _SidebarItem(
            icon: Icons.info_outline_rounded,
            label: 'App Info & Credits',
            compact: compact,
            onTap: onOpenAbout,
          ),
        ],
      ),
    );
  }
}

class _SidebarItem extends StatelessWidget {
  const _SidebarItem({
    required this.icon,
    required this.label,
    required this.onTap,
    this.badge,
    this.selected = false,
    this.compact = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final String? badge;
  final bool selected;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = selected ? cs.secondaryContainer : Colors.transparent;
    final fg = selected ? cs.onSecondaryContainer : cs.onSurface;

    if (compact) {
      return Tooltip(
        message: label,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: onTap,
            child: Container(
              height: 44,
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: fg, size: 22),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              Icon(icon, color: fg, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: fg,
                  ),
                ),
              ),
              if (badge != null)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: selected
                        ? cs.primary.withValues(alpha: 0.16)
                        : cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    badge!,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
