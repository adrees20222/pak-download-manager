import 'dart:io';

import 'package:pak_download_manager/services/app_profile.dart';

enum DownloadLaunchSource {
  manualAdd,
  retry,
  extensionCapture,
  androidShare,
  playlistBatch,
}

/// Centralized launch & staging policy for v1.7.3+.
/// Guarantees:
/// - 1st Details dialog shown for manual/retry/extension/share.
/// - 2nd Progress ("Download in Background") popup NEVER shown after Start.
/// - Private per-task media staging outside user Downloads.
/// - Safe Windows browser cookie database detection (never blindly assumes Edge).
class DownloadLaunchPolicy {
  DownloadLaunchPolicy._();

  static bool popupPolicyEnabled = true;
  static bool privateTempStagingEnabled = true;
  static bool safeCookieFallbackEnabled = true;
  static bool playlistAutoClearEnabled = true;

  static bool shouldShowDetailsDialog(DownloadLaunchSource source) =>
      source != DownloadLaunchSource.playlistBatch;

  /// Policy-enforced: never open the 2nd DownloadProgressDialog after Start.
  static bool get shouldShowProgressDialogAfterStart => false;

  /// Returns the first Windows browser name whose cookies DB actually exists on disk,
  /// or null if none are found. Prevents hardcoded `--cookies-from-browser edge` failures.
  static Future<String?> detectAvailableCookieBrowser({
    Map<String, String>? envOverride,
    Future<bool> Function(String path)? existsCheck,
  }) async {
    if (!Platform.isWindows && envOverride == null) return null;
    final env = envOverride ?? Platform.environment;
    final localAppData = env['LOCALAPPDATA'] ?? '';
    final appData = env['APPDATA'] ?? '';
    final exists = existsCheck ?? ((p) => File(p).exists());

    final candidates = <MapEntry<String, List<String>>>[
      if (localAppData.isNotEmpty) ...[
        MapEntry('chrome', [
          '$localAppData\\Google\\Chrome\\User Data\\Default\\Network\\Cookies',
          '$localAppData\\Google\\Chrome\\User Data\\Default\\Cookies',
        ]),
        MapEntry('brave', [
          '$localAppData\\BraveSoftware\\Brave-Browser\\User Data\\Default\\Network\\Cookies',
          '$localAppData\\BraveSoftware\\Brave-Browser\\User Data\\Default\\Cookies',
        ]),
        MapEntry('edge', [
          '$localAppData\\Microsoft\\Edge\\User Data\\Default\\Network\\Cookies',
          '$localAppData\\Microsoft\\Edge\\User Data\\Default\\Cookies',
        ]),
      ],
    ];

    for (final entry in candidates) {
      for (final p in entry.value) {
        try {
          if (await exists(p)) return entry.key;
        } catch (_) {}
      }
    }

    if (appData.isNotEmpty) {
      try {
        final ffProfiles = Directory('$appData\\Mozilla\\Firefox\\Profiles');
        if (await ffProfiles.exists()) {
          await for (final entity in ffProfiles.list()) {
            if (entity is Directory &&
                await exists('${entity.path}\\cookies.sqlite')) {
              return 'firefox';
            }
          }
        }
      } catch (_) {}
    }
    return null;
  }

  /// Returns the app-private staging root (`.../media_stage`) outside user Downloads.
  static Future<Directory> mediaStageRoot() async {
    final base = await AppProfile.supportDirectory();
    final dir = Directory('${base.path}${Platform.pathSeparator}media_stage');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static String _sanitizeTaskKey(String taskUuid) {
    final clean = taskUuid.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    return clean.isEmpty ? 'unknown' : clean;
  }

  static Future<Directory> createTaskStageDir(String taskUuid) async {
    final root = await mediaStageRoot();
    final safeKey = _sanitizeTaskKey(taskUuid);
    final dir = Directory('${root.path}${Platform.pathSeparator}$safeKey');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<void> deleteTaskStageDir(String taskUuid) async {
    try {
      final root = await mediaStageRoot();
      final safeKey = _sanitizeTaskKey(taskUuid);
      final dir = Directory('${root.path}${Platform.pathSeparator}$safeKey');
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  /// Deletes ONLY orphaned stage directories whose taskUuid is NOT in [liveTaskUuids].
  /// Active, paused, and queued tasks are preserved 100%.
  static Future<int> cleanupOrphanMediaStages(Set<String> liveTaskUuids) async {
    var removed = 0;
    try {
      final root = await mediaStageRoot();
      if (!await root.exists()) return 0;
      final allowed = liveTaskUuids.map(_sanitizeTaskKey).toSet();
      await for (final entity in root.list()) {
        if (entity is! Directory) continue;
        final name = entity.uri.pathSegments
            .where((s) => s.isNotEmpty)
            .lastOrNull;
        if (name == null || allowed.contains(name)) continue;
        try {
          await entity.delete(recursive: true);
          removed++;
        } catch (_) {}
      }
    } catch (_) {}
    return removed;
  }

  /// Deletes ALL stage directories (used only by Delete All after active workers stop).
  static Future<void> deleteAllMediaStages() async {
    try {
      final root = await mediaStageRoot();
      if (!await root.exists()) return;
      await for (final entity in root.list()) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }
}

/// One staging owner per task, including the time spent closing the process.
/// An old generation may finish after a quick Pause -> Resume.
class MediaTaskRuns {
  final _tails = <String, Future<void>>{};

  Future<void> serialize(String id, Future<void> Function() action) {
    final prior = _tails[id] ?? Future<void>.value();
    late final Future<void> next;
    next = prior.catchError((Object _) {}).then((_) => action()).whenComplete(() {
      if (identical(_tails[id], next)) _tails.remove(id);
    });
    _tails[id] = next;
    return next;
  }
}
