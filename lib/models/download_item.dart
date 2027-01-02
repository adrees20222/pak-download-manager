import 'dart:math';

import 'package:pak_download_manager/services/url_sanitizer.dart';

/// Generates an immutable CSPRNG RFC 4122 UUIDv4 for permanent task identity.
String generateTaskUuid() {
  final rng = Random.secure();
  final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int b) => b.toRadixString(16).padLeft(2, '0');
  return '${hex(bytes[0])}${hex(bytes[1])}${hex(bytes[2])}${hex(bytes[3])}-'
      '${hex(bytes[4])}${hex(bytes[5])}-'
      '${hex(bytes[6])}${hex(bytes[7])}-'
      '${hex(bytes[8])}${hex(bytes[9])}-'
      '${hex(bytes[10])}${hex(bytes[11])}${hex(bytes[12])}${hex(bytes[13])}${hex(bytes[14])}${hex(bytes[15])}';
}

/// Immutable RFC 9110 resource identity snapshot captured when a download first
/// commits bytes, preserved independently of any subsequent URL refresh.
class ResourceIdentitySnapshot {
  final String originalOrigin;
  final String finalOrigin;
  final String canonicalObjectId;
  final String normalizedPath;
  final Map<String, String> representationParams;
  final String? contentEncoding;
  final int? expectedTotalSize;
  final String? etag;
  final bool isWeakEtag;
  final String? lastModified;
  final bool lastModifiedStrong;
  final bool acceptRanges;
  final String lockedFilename;
  final String? trustedDigest;
  final String? trustedDigestSource;

  const ResourceIdentitySnapshot({
    this.originalOrigin = '',
    this.finalOrigin = '',
    this.canonicalObjectId = '',
    this.normalizedPath = '',
    this.representationParams = const {},
    this.contentEncoding,
    this.expectedTotalSize,
    this.etag,
    this.isWeakEtag = false,
    this.lastModified,
    this.lastModifiedStrong = false,
    this.acceptRanges = false,
    this.lockedFilename = '',
    this.trustedDigest,
    this.trustedDigestSource,
  });

  factory ResourceIdentitySnapshot.fromJson(Map<String, dynamic> json) {
    final repRaw = json['representationParams'];
    final repParams = <String, String>{};
    if (repRaw is Map) {
      for (final e in repRaw.entries) {
        repParams[e.key.toString()] = e.value.toString();
      }
    }
    return ResourceIdentitySnapshot(
      originalOrigin: (json['originalOrigin'] ?? '').toString(),
      finalOrigin: (json['finalOrigin'] ?? '').toString(),
      canonicalObjectId: (json['canonicalObjectId'] ?? '').toString(),
      normalizedPath: (json['normalizedPath'] ?? '').toString(),
      representationParams: repParams,
      contentEncoding: json['contentEncoding']?.toString(),
      expectedTotalSize: (json['expectedTotalSize'] as num?)?.toInt(),
      etag: json['etag']?.toString(),
      isWeakEtag: json['isWeakEtag'] as bool? ?? false,
      lastModified: json['lastModified']?.toString(),
      lastModifiedStrong: json['lastModifiedStrong'] as bool? ?? false,
      acceptRanges: json['acceptRanges'] as bool? ?? false,
      lockedFilename: (json['lockedFilename'] ?? '').toString(),
      trustedDigest: json['trustedDigest']?.toString(),
      trustedDigestSource: json['trustedDigestSource']?.toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'originalOrigin': originalOrigin,
        'finalOrigin': finalOrigin,
        'canonicalObjectId': canonicalObjectId,
        'normalizedPath': normalizedPath,
        if (representationParams.isNotEmpty)
          'representationParams': representationParams,
        'contentEncoding': ?contentEncoding,
        'expectedTotalSize': ?expectedTotalSize,
        'etag': ?etag,
        'isWeakEtag': isWeakEtag,
        'lastModified': ?lastModified,
        'lastModifiedStrong': lastModifiedStrong,
        'acceptRanges': acceptRanges,
        'lockedFilename': lockedFilename,
        'trustedDigest': ?trustedDigest,
        'trustedDigestSource': ?trustedDigestSource,
      };

  static ResourceIdentitySnapshot fromUrlAndHeaders({
    required String originalUrl,
    String? finalUrl,
    int? totalSize,
    String? etag,
    bool isWeakEtag = false,
    String? lastModified,
    bool acceptRanges = false,
    String lockedFilename = '',
    String? contentEncoding,
    String? trustedDigest,
    String? trustedDigestSource,
  }) {
    String originOf(String raw) {
      final u = Uri.tryParse(raw.trim());
      if (u == null || !u.hasScheme || u.host.isEmpty) return '';
      final s = u.scheme.toLowerCase();
      final p = u.hasPort
          ? u.port
          : (s == 'https' ? 443 : (s == 'http' ? 80 : 0));
      return '$s://${u.host.toLowerCase()}:$p';
    }

    final target = Uri.tryParse((finalUrl ?? originalUrl).trim());
    final normPath = target?.path ?? '';
    final repParams = <String, String>{};
    if (target != null) {
      for (final e in target.queryParameters.entries) {
        if (!UrlSanitizer.isSecretQueryKey(e.key) &&
            !UrlSanitizer.looksOpaqueSecretValue(e.value)) {
          repParams[e.key] = e.value;
        }
      }
    }
    final finOrigin = originOf(finalUrl ?? originalUrl);
    final canonObj = finOrigin.isNotEmpty ? '$finOrigin$normPath' : normPath;
    return ResourceIdentitySnapshot(
      originalOrigin: originOf(originalUrl),
      finalOrigin: finOrigin,
      canonicalObjectId: canonObj,
      normalizedPath: normPath,
      representationParams: repParams,
      contentEncoding: contentEncoding,
      expectedTotalSize: totalSize,
      etag: etag,
      isWeakEtag: isWeakEtag || (etag?.startsWith('W/') ?? false),
      lastModified: lastModified,
      lastModifiedStrong: false,
      acceptRanges: acceptRanges,
      lockedFilename: lockedFilename,
      trustedDigest: trustedDigest,
      trustedDigestSource: trustedDigestSource,
    );
  }
}

enum DownloadItemStatus {
  queued,
  running,
  paused,
  completed,
  failed,
}

enum TaskKind {
  http,
  media,
  torrent,
  saf,
  bundle,
}

enum DownloadCategory {
  all('All', ''),
  video('Video', 'mp4,mkv,webm,avi,mov,flv,m3u8'),
  music('Music', 'mp3,aac,flac,ogg,wav,m4a,opus'),
  documents('Documents', 'pdf,doc,docx,xls,xlsx,ppt,pptx,txt,csv,epub'),
  compressed('Compressed', 'zip,rar,7z,tar,gz,xz,bz2'),
  programs('Programs', 'exe,msi,apk,dmg,deb,appimage,iso'),
  general('General', '');

  final String label;
  final String extensions;
  const DownloadCategory(this.label, this.extensions);

  static DownloadCategory fromFilename(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return DownloadCategory.general;
    final ext = name.substring(dot + 1).toLowerCase();
    for (final cat in DownloadCategory.values) {
      if (cat == DownloadCategory.all || cat == DownloadCategory.general) {
        continue;
      }
      if (cat.extensions.split(',').contains(ext)) {
        return cat;
      }
    }
    return DownloadCategory.general;
  }
}

class SegmentInfo {
  final int id;
  final int start;
  final int pos;
  final int end;

  const SegmentInfo({
    required this.id,
    required this.start,
    required this.pos,
    required this.end,
  });

  factory SegmentInfo.fromJson(Map<String, dynamic> json) {
    return SegmentInfo(
      id: (json['id'] as num?)?.toInt() ?? 0,
      start: (json['start'] as num?)?.toInt() ?? 0,
      pos: (json['pos'] as num?)?.toInt() ?? 0,
      end: (json['end'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'start': start,
        'pos': pos,
        'end': end,
      };

  double get fraction {
    final len = end - start;
    if (len <= 0) return 0;
    return ((pos - start) / len).clamp(0.0, 1.0);
  }
}

class DownloadItem {
  final int uiId;
  /// Permanent immutable CSPRNG UUIDv4 decoupled from sequential UI IDs and
  /// transient engine IDs. Used as authoritative task key across SQLite, JSON,
  /// secret vault, and recovery sessions.
  final String taskUuid;
  /// True when [taskUuid] was synthesized during migration from a pre-v1.6.4
  /// state file and should be written back once.
  bool migratedTaskUuid;
  int? engineId;
  String url;
  String filename;
  /// Locked final destination filename once bytes are committed to disk so
  /// retries or URL refreshes never silently overwrite a different file.
  String? lockedFilename;
  String saveDir;
  DownloadCategory category;
  int downloadedBytes;
  int? totalBytes;
  int speedBps;
  int activeConnections;
  int maxConnections;
  int speedLimitBps;
  String? expectedSha256;
  String? audioUrl;
  /// Slot 1 recovery page (`lastUsefulGeneratorPage`) or media page URL.
  String? sourcePageUrl;
  /// Slot 2 recovery page (`earlierStableLandingPage`) captured before a
  /// short-lived generator redirect.
  String? fallbackPageUrl;
  String? ytDlpFormat;
  String? mediaFormatId;
  String? mediaQualityLabel;
  String? mediaAudioTrack;
  String? mediaLanguage;
  String? mediaProvider;
  String? userAgent;
  String? referer;
  String? cookies;
  DownloadItemStatus status;
  bool isPausing = false;
  String? error;
  String? finalPath;
  String? playlistId;
  String? playlistTitle;
  final String? playlistBatch;
  final int? playlistParallel;
  final String? playlistEntryKey;
  String? videoId;
  bool embedSubtitles;
  bool embedAudioTags;
  bool convertToMp3;
  TaskKind taskKind;
  String? etag;
  String? lastModified;
  bool isWeakEtag;
  /// Authoritative monotonically increasing checkpoint revision synced from
  /// Rust SQLite WAL (or Dart single durable owner).
  int checkpointRevision;
  /// Monotonic execution generation incremented on start/resume/refresh/cancel
  /// to fence stale workers and FFI events.
  int generation;
  /// Preserved original RFC 9110 identity before any URL refresh occurs.
  ResourceIdentitySnapshot? originalIdentity;
  /// Optional lifecycle recovery marker (`needs_refresh`, `refreshing`, `lost_secret`, `needs_review`).
  String? recoveryState;
  // Render-only work detail. Never persist process output or credentials.
  String? activity;
  bool awaitingAccess = false;
  bool confirmedUnavailable = false;
  String? get displayActivity {
    if (awaitingAccess && status == DownloadItemStatus.queued) {
      return 'Waiting for verification · verify and retry one item';
    }
    return status == DownloadItemStatus.running || status == DownloadItemStatus.queued
        ? activity : null;
  }
  /// Opaque OS-protected vault key (`sec:<taskUuid>`) when [url] carries
  /// signed/secret tokens that must not be stored in plaintext JSON/SQLite.
  String? protectedUrlRef;
  List<int>? torrentOnlyFiles;
  double seedRatioLimit;
  String? interruptionReason;
  String? integrityStatus; // 'verified', 'unverified', 'quarantined'
  String? bundleDir;
  int bundleAssetsDone;
  int bundleAssetsTotal;
  int bundleAssetsFailed;
  List<SegmentInfo> segments;
  final DateTime createdAt;

  DownloadItem({
    required this.uiId,
    String? taskUuid,
    this.migratedTaskUuid = false,
    this.engineId,
    required this.url,
    required this.filename,
    this.lockedFilename,
    required this.saveDir,
    required this.category,
    this.downloadedBytes = 0,
    this.totalBytes,
    this.speedBps = 0,
    this.activeConnections = 0,
    this.maxConnections = 8,
    this.speedLimitBps = 0,
    this.expectedSha256,
    this.audioUrl,
    this.sourcePageUrl,
    this.fallbackPageUrl,
    this.ytDlpFormat,
    this.mediaFormatId,
    this.mediaQualityLabel,
    this.mediaAudioTrack,
    this.mediaLanguage,
    this.mediaProvider,
    this.userAgent,
    this.referer,
    this.cookies,
    this.status = DownloadItemStatus.queued,
    this.error,
    this.finalPath,
    this.playlistId,
    this.playlistTitle,
    this.playlistBatch,
    this.playlistParallel,
    this.playlistEntryKey,
    this.videoId,
    this.embedSubtitles = false,
    this.embedAudioTags = false,
    this.convertToMp3 = false,
    this.taskKind = TaskKind.http,
    this.etag,
    this.lastModified,
    this.isWeakEtag = false,
    this.checkpointRevision = 0,
    this.generation = 1,
    this.originalIdentity,
    this.recoveryState,
    this.protectedUrlRef,
    this.torrentOnlyFiles,
    this.seedRatioLimit = 0.0,
    this.interruptionReason,
    this.integrityStatus,
    this.bundleDir,
    this.bundleAssetsDone = 0,
    this.bundleAssetsTotal = 0,
    this.bundleAssetsFailed = 0,
    this.segments = const [],
    DateTime? createdAt,
  })  : taskUuid =
            (taskUuid != null && taskUuid.trim().isNotEmpty)
                ? taskUuid.trim()
                : generateTaskUuid(),
        createdAt = createdAt ?? DateTime.now();

  /// Safe display representation of [url] (host + clean path, secret query/path
  /// tokens redacted via allowlist-first rules).
  String get safeDisplayUrl => UrlSanitizer.redactForDisplay(url);

  /// Safe host summary for UI rows and notifications.
  String get safeHost => UrlSanitizer.safeHost(url);

  double? get progress {
    if (status == DownloadItemStatus.completed) return 1.0;
    if (taskKind == TaskKind.bundle && bundleAssetsTotal > 0) {
      return (bundleAssetsDone / bundleAssetsTotal).clamp(0.0, 1.0);
    }
    if (totalBytes == null || totalBytes! <= 0) return null;
    return (downloadedBytes / totalBytes!).clamp(0.0, 1.0);
  }

  String get etaText {
    if (status != DownloadItemStatus.running ||
        speedBps <= 0 ||
        totalBytes == null) {
      return '--';
    }
    final rem = totalBytes! - downloadedBytes;
    if (rem <= 0) return '0s';
    final secs = (rem / speedBps).ceil();
    if (secs < 60) return '${secs}s';
    final mins = secs ~/ 60;
    final s = secs % 60;
    if (mins < 60) return '${mins}m ${s}s';
    final hrs = mins ~/ 60;
    return '${hrs}h ${mins % 60}m';
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  Map<String, dynamic> toJson() {
    // Zero plaintext secret persistence (P1-B): redact sensitive signed URLs,
    // referers, recovery pages, and embedded error URLs before writing JSON.
    final shouldRedactUrl =
        protectedUrlRef != null || UrlSanitizer.isLikelySignedOrSensitive(url);
    final persistedUrl =
        shouldRedactUrl ? UrlSanitizer.redactForDisplay(url) : url;
    final persistedReferer = referer == null
        ? null
        : (UrlSanitizer.isLikelySignedOrSensitive(referer!)
            ? UrlSanitizer.redactForDisplay(referer!)
            : referer);
    final persistedSourcePage = sourcePageUrl == null
        ? null
        : (UrlSanitizer.isLikelySignedOrSensitive(sourcePageUrl!)
            ? (UrlSanitizer.sanitizeRecoveryPageUrl(sourcePageUrl!) ??
                UrlSanitizer.redactForDisplay(sourcePageUrl!))
            : sourcePageUrl);
    final persistedFallbackPage = fallbackPageUrl == null
        ? null
        : (UrlSanitizer.isLikelySignedOrSensitive(fallbackPageUrl!)
            ? (UrlSanitizer.sanitizeRecoveryPageUrl(fallbackPageUrl!) ??
                UrlSanitizer.redactForDisplay(fallbackPageUrl!))
            : fallbackPageUrl);
    final persistedError =
        error == null ? null : UrlSanitizer.redactUrlsInText(error!);

    return {
      'uiId': uiId,
      'taskUuid': taskUuid,
      'url': persistedUrl,
      'filename': filename,
      if (lockedFilename != null && lockedFilename!.isNotEmpty)
        'lockedFilename': lockedFilename,
      'saveDir': saveDir,
      'category': category.name,
      'downloadedBytes': downloadedBytes,
      'totalBytes': totalBytes,
      'maxConnections': maxConnections,
      'speedLimitBps': speedLimitBps,
      'expectedSha256': expectedSha256,
      'sourcePageUrl': persistedSourcePage,
      'fallbackPageUrl': ?persistedFallbackPage,
      'ytDlpFormat': ytDlpFormat,
      'mediaFormatId': ?mediaFormatId,
      'mediaQualityLabel': ?mediaQualityLabel,
      'mediaAudioTrack': ?mediaAudioTrack,
      'mediaLanguage': ?mediaLanguage,
      'mediaProvider': ?mediaProvider,
      'userAgent': userAgent,
      'referer': persistedReferer,
      if (awaitingAccess) 'awaitingAccess': true,
      if (confirmedUnavailable) 'confirmedUnavailable': true,
      'status': status.name,
      'error': persistedError,
      'finalPath': finalPath,
      'playlistId': playlistId,
      'playlistTitle': playlistTitle,
      'playlistBatch': ?playlistBatch,
      'playlistParallel': ?playlistParallel,
      if (playlistEntryKey != null) 'playlistEntryKey': playlistEntryKey,
      'videoId': videoId,
      if (embedSubtitles) 'embedSubtitles': true,
      if (embedAudioTags) 'embedAudioTags': true,
      if (convertToMp3) 'convertToMp3': true,
      'taskKind': taskKind.name,
      'etag': etag,
      'lastModified': lastModified,
      'isWeakEtag': isWeakEtag,
      'checkpointRevision': checkpointRevision,
      'generation': generation,
      if (originalIdentity != null)
        'originalIdentity': originalIdentity!.toJson(),
      'recoveryState': ?recoveryState,
      'protectedUrlRef': ?protectedUrlRef,
      'torrentOnlyFiles': torrentOnlyFiles,
      'seedRatioLimit': seedRatioLimit,
      'interruptionReason': interruptionReason,
      'integrityStatus': integrityStatus,
      'bundleDir': bundleDir,
      'bundleAssetsDone': bundleAssetsDone,
      'bundleAssetsTotal': bundleAssetsTotal,
      'bundleAssetsFailed': bundleAssetsFailed,
      'segments': segments.map((s) => s.toJson()).toList(),
      'createdAt': createdAt.toIso8601String(),
    };
  }

  factory DownloadItem.fromJson(Map<String, dynamic> json) {
    final statusName = json['status']?.toString() ?? 'paused';
    var parsedStatus = DownloadItemStatus.values.firstWhere(
      (e) => e.name == statusName,
      orElse: () => DownloadItemStatus.paused,
    );
    // Any download that was running before app exit resumes as paused.
    if (parsedStatus == DownloadItemStatus.running ||
        parsedStatus == DownloadItemStatus.queued) {
      parsedStatus = DownloadItemStatus.paused;
    }

    final catName = json['category']?.toString() ?? 'general';
    final parsedCat = DownloadCategory.values.firstWhere(
      (e) => e.name == catName,
      orElse: () => DownloadCategory.general,
    );

    final rawUuid = json['taskUuid']?.toString().trim();
    final hasUuid = rawUuid != null && rawUuid.isNotEmpty;
    final origIdRaw = json['originalIdentity'];

    return DownloadItem(
      uiId: (json['uiId'] as num?)?.toInt() ?? 0,
      taskUuid: hasUuid ? rawUuid : generateTaskUuid(),
      migratedTaskUuid: !hasUuid,
      url: (json['url'] ?? '').toString(),
      filename: (json['filename'] ?? 'download.bin').toString(),
      lockedFilename: json['lockedFilename']?.toString(),
      saveDir: (json['saveDir'] ?? '').toString(),
      category: parsedCat,
      downloadedBytes: (json['downloadedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (json['totalBytes'] as num?)?.toInt(),
      maxConnections: (json['maxConnections'] as num?)?.toInt() ?? 8,
      speedLimitBps: (json['speedLimitBps'] as num?)?.toInt() ?? 0,
      expectedSha256: json['expectedSha256']?.toString(),
      sourcePageUrl: json['sourcePageUrl']?.toString(),
      fallbackPageUrl: json['fallbackPageUrl']?.toString(),
      ytDlpFormat: json['ytDlpFormat']?.toString(),
      mediaFormatId: json['mediaFormatId']?.toString(),
      mediaQualityLabel: json['mediaQualityLabel']?.toString(),
      mediaAudioTrack: json['mediaAudioTrack']?.toString(),
      mediaLanguage: json['mediaLanguage']?.toString(),
      mediaProvider: json['mediaProvider']?.toString(),
      userAgent: json['userAgent']?.toString(),
      referer: json['referer']?.toString(),
      status: parsedStatus,
      error: json['error']?.toString(),
      finalPath: json['finalPath']?.toString(),
      playlistId: json['playlistId']?.toString(),
      playlistEntryKey: json['playlistEntryKey']?.toString(),
      playlistTitle: json['playlistTitle']?.toString(),
      playlistBatch: json['playlistBatch']?.toString(),
      playlistParallel: (json['playlistParallel'] as num?)?.toInt().clamp(1, 8),
      videoId: json['videoId']?.toString(),
      embedSubtitles: json['embedSubtitles'] as bool? ?? false,
      embedAudioTags: json['embedAudioTags'] as bool? ?? false,
      convertToMp3: json['convertToMp3'] as bool? ?? false,
      taskKind: _parseTaskKind(json),
      etag: json['etag']?.toString(),
      lastModified: json['lastModified']?.toString(),
      isWeakEtag: json['isWeakEtag'] as bool? ?? false,
      checkpointRevision: (json['checkpointRevision'] as num?)?.toInt() ?? 0,
      generation: ((json['generation'] as num?)?.toInt() ?? 1).clamp(1, 1 << 30),
      originalIdentity: origIdRaw is Map
          ? ResourceIdentitySnapshot.fromJson(
              Map<String, dynamic>.from(origIdRaw),
            )
          : null,
      recoveryState: json['recoveryState']?.toString(),
      protectedUrlRef: json['protectedUrlRef']?.toString(),
      torrentOnlyFiles: (json['torrentOnlyFiles'] is List)
          ? (json['torrentOnlyFiles'] as List)
              .whereType<num>()
              .map((n) => n.toInt())
              .toList()
          : null,
      seedRatioLimit: (json['seedRatioLimit'] as num?)?.toDouble() ?? 0.0,
      interruptionReason: json['interruptionReason']?.toString(),
      integrityStatus: json['integrityStatus']?.toString(),
      bundleDir: json['bundleDir']?.toString(),
      bundleAssetsDone: (json['bundleAssetsDone'] as num?)?.toInt() ?? 0,
      bundleAssetsTotal: (json['bundleAssetsTotal'] as num?)?.toInt() ?? 0,
      bundleAssetsFailed: (json['bundleAssetsFailed'] as num?)?.toInt() ?? 0,
      segments: (json['segments'] is List)
          ? (json['segments'] as List)
              .whereType<Map<String, dynamic>>()
              .map(SegmentInfo.fromJson)
              .toList()
          : const [],
      createdAt: DateTime.tryParse(json['createdAt']?.toString() ?? '') ??
          DateTime.now(),
    );
  }

  static TaskKind _parseTaskKind(Map<String, dynamic> json) {
    final raw = json['taskKind']?.toString();
    if (raw != null && raw.isNotEmpty) {
      return TaskKind.values.firstWhere(
        (k) => k.name == raw,
        orElse: () => TaskKind.http,
      );
    }
    final u = (json['url'] ?? '').toString().toLowerCase();
    if (u.startsWith('magnet:') || u.endsWith('.torrent')) {
      return TaskKind.torrent;
    }
    final sp = (json['sourcePageUrl'] ?? '').toString().toLowerCase();
    if (sp.contains('youtube.com') ||
        sp.contains('youtu.be') ||
        u.contains('.m3u8') ||
        u.contains('hls_playlist')) {
      return TaskKind.media;
    }
    return TaskKind.http;
  }
}
