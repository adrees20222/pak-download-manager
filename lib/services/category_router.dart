import 'dart:io';

import '../models/capture_rules.dart';
import '../models/download_item.dart';

/// Resolves target category and subfolder using strict precedence:
/// 1. Explicit per-task save path (when user chose a non-default folder)
/// 2. User-configured custom folder for the resolved category
/// 3. Source / site category rule
/// 4. Automatic MIME type + file extension classification
/// 5. General fallback
class CategoryRouter {
  final Map<DownloadCategory, String> customCategoryFolders;
  final Map<String, DownloadCategory> siteCategoryRules;

  const CategoryRouter({
    this.customCategoryFolders = const {},
    this.siteCategoryRules = const {},
  });

  static String subfolderName(DownloadCategory cat, {bool isTorrent = false}) {
    if (isTorrent) return 'Torrents';
    return switch (cat) {
      DownloadCategory.video => 'Videos',
      DownloadCategory.music => 'Music',
      DownloadCategory.compressed => 'Compressed',
      DownloadCategory.documents => 'Documents',
      DownloadCategory.programs => 'Programs',
      DownloadCategory.general || DownloadCategory.all => 'General',
    };
  }

  DownloadCategory resolveCategory({
    required String filename,
    String? mimeType,
    String? sourceUrl,
    bool isTorrent = false,
  }) {
    if (sourceUrl != null && sourceUrl.isNotEmpty) {
      final host = CaptureRules.normalizeHost(sourceUrl);
      final siteCat = siteCategoryRules[host];
      if (siteCat != null && siteCat != DownloadCategory.all) {
        return siteCat;
      }
    }

    final mime = (mimeType ?? '').toLowerCase().trim();
    if (mime.startsWith('video/') ||
        mime.contains('mpegurl') ||
        mime.contains('dash+xml')) {
      return DownloadCategory.video;
    }
    if (mime.startsWith('audio/')) {
      return DownloadCategory.music;
    }
    if (mime == 'application/pdf' ||
        mime.startsWith('text/') ||
        mime.contains('wordprocessingml') ||
        mime.contains('spreadsheetml') ||
        mime.contains('presentationml') ||
        mime == 'application/epub+zip') {
      return DownloadCategory.documents;
    }
    if (mime == 'application/zip' ||
        mime == 'application/x-rar-compressed' ||
        mime == 'application/x-7z-compressed' ||
        mime == 'application/x-tar' ||
        mime == 'application/gzip') {
      return DownloadCategory.compressed;
    }
    if (mime == 'application/vnd.android.package-archive' ||
        mime == 'application/x-msdownload' ||
        mime == 'application/x-iso9660-image') {
      return DownloadCategory.programs;
    }

    return DownloadCategory.fromFilename(filename);
  }

  String resolveSaveDirectory({
    required String defaultRootDir,
    required String filename,
    String? explicitTaskDir,
    String? mimeType,
    String? sourceUrl,
    bool isTorrent = false,
    bool autoRouteSubfolders = true,
  }) {
    final explicit = explicitTaskDir?.trim() ?? '';
    if (explicit.isNotEmpty && explicit != defaultRootDir.trim()) {
      return explicit;
    }

    final cat = resolveCategory(
      filename: filename,
      mimeType: mimeType,
      sourceUrl: sourceUrl,
      isTorrent: isTorrent,
    );

    final customCatDir = customCategoryFolders[cat]?.trim() ?? '';
    if (customCatDir.isNotEmpty) {
      return customCatDir;
    }

    if (!autoRouteSubfolders || defaultRootDir.trim().isEmpty) {
      return defaultRootDir;
    }

    final sep = Platform.pathSeparator;
    final cleanRoot = defaultRootDir.replaceAll(RegExp(r'[/\\]+$'), '');
    return '$cleanRoot$sep${subfolderName(cat, isTorrent: isTorrent)}';
  }
}
