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

  /// INVARIANT (#03): Flat category folder names prefixed with `PakDM` (or
  /// `PakDM_Debug` / `PakDM_Profile` in isolated debug builds) so categories
  /// sit directly under the user's Downloads folder (`Downloads\PakDM Video`,
  /// `Downloads\PakDM Documents`, etc.) without nesting inside a `PakDM\` parent.
  static String subfolderName(
    DownloadCategory cat, {
    bool isTorrent = false,
    String prefix = 'PakDM',
  }) {
    final cleanPrefix = prefix.trim().isEmpty ? 'PakDM' : prefix.trim();
    if (isTorrent) return '$cleanPrefix Torrents';
    final suffix = switch (cat) {
      DownloadCategory.video => 'Video',
      DownloadCategory.music => 'Music',
      DownloadCategory.compressed => 'Compressed',
      DownloadCategory.documents => 'Documents',
      DownloadCategory.programs => 'Programs',
      DownloadCategory.general || DownloadCategory.all => 'General',
    };
    return '$cleanPrefix $suffix';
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
    // If defaultRootDir ends with a managed PakDM root (`...\Downloads\PakDM`
    // or `...\Downloads\PakDM_Debug`), flatten into `...\Downloads\PakDM Video`
    // (or `...\Downloads\PakDM_Debug Video`) while leaving custom user roots intact.
    final managedMatch = RegExp(r'^(.*)[/\\](PakDM(?:_Debug|_Profile)?)$',
            caseSensitive: false)
        .firstMatch(cleanRoot);
    if (managedMatch != null) {
      final parentDir = managedMatch.group(1) ?? '';
      final prefix = managedMatch.group(2) ?? 'PakDM';
      final flatName =
          subfolderName(cat, isTorrent: isTorrent, prefix: prefix);
      return parentDir.isNotEmpty ? '$parentDir$sep$flatName' : flatName;
    }
    return '$cleanRoot$sep${subfolderName(cat, isTorrent: isTorrent)}';
  }
}
