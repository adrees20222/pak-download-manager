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
  int? engineId;
  String url;
  String filename;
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
  String? sourcePageUrl;
  String? ytDlpFormat;
  String? userAgent;
  String? referer;
  String? cookies;
  DownloadItemStatus status;
  String? error;
  String? finalPath;
  String? playlistId;
  String? playlistTitle;
  String? videoId;
  TaskKind taskKind;
  String? etag;
  String? lastModified;
  bool isWeakEtag;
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
    this.engineId,
    required this.url,
    required this.filename,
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
    this.ytDlpFormat,
    this.userAgent,
    this.referer,
    this.cookies,
    this.status = DownloadItemStatus.queued,
    this.error,
    this.finalPath,
    this.playlistId,
    this.playlistTitle,
    this.videoId,
    this.taskKind = TaskKind.http,
    this.etag,
    this.lastModified,
    this.isWeakEtag = false,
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
  }) : createdAt = createdAt ?? DateTime.now();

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

  Map<String, dynamic> toJson() => {
        'uiId': uiId,
        'url': url,
        'filename': filename,
        'saveDir': saveDir,
        'category': category.name,
        'downloadedBytes': downloadedBytes,
        'totalBytes': totalBytes,
        'maxConnections': maxConnections,
        'speedLimitBps': speedLimitBps,
        'expectedSha256': expectedSha256,
        'sourcePageUrl': sourcePageUrl,
        'ytDlpFormat': ytDlpFormat,
        'userAgent': userAgent,
        'referer': referer,
        'status': status.name,
        'error': error,
        'finalPath': finalPath,
        'playlistId': playlistId,
        'playlistTitle': playlistTitle,
        'videoId': videoId,
        'taskKind': taskKind.name,
        'etag': etag,
        'lastModified': lastModified,
        'isWeakEtag': isWeakEtag,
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

    return DownloadItem(
      uiId: (json['uiId'] as num?)?.toInt() ?? 0,
      url: (json['url'] ?? '').toString(),
      filename: (json['filename'] ?? 'download.bin').toString(),
      saveDir: (json['saveDir'] ?? '').toString(),
      category: parsedCat,
      downloadedBytes: (json['downloadedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (json['totalBytes'] as num?)?.toInt(),
      maxConnections: (json['maxConnections'] as num?)?.toInt() ?? 8,
      speedLimitBps: (json['speedLimitBps'] as num?)?.toInt() ?? 0,
      expectedSha256: json['expectedSha256']?.toString(),
      sourcePageUrl: json['sourcePageUrl']?.toString(),
      ytDlpFormat: json['ytDlpFormat']?.toString(),
      userAgent: json['userAgent']?.toString(),
      referer: json['referer']?.toString(),
      status: parsedStatus,
      error: json['error']?.toString(),
      finalPath: json['finalPath']?.toString(),
      playlistId: json['playlistId']?.toString(),
      playlistTitle: json['playlistTitle']?.toString(),
      videoId: json['videoId']?.toString(),
      taskKind: _parseTaskKind(json),
      etag: json['etag']?.toString(),
      lastModified: json['lastModified']?.toString(),
      isWeakEtag: json['isWeakEtag'] as bool? ?? false,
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
