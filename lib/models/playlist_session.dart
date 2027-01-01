import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'download_item.dart' show generateTaskUuid;

enum PlaylistAvailabilityState {
  available,
  privateVideo,
  deletedVideo,
  blockedOrDrm,
  loginRequired,
  metadataFailed,
  unavailable,
  unknown,
}

extension PlaylistAvailabilityExt on PlaylistAvailabilityState {
  /// Confirmed non-downloadable items that must stay excluded from Select All,
  /// Range, Invert, Restart, and Scheduler batches.
  bool get isConfirmedBlocked =>
      this == PlaylistAvailabilityState.privateVideo ||
      this == PlaylistAvailabilityState.deletedVideo ||
      this == PlaylistAvailabilityState.blockedOrDrm ||
      this == PlaylistAvailabilityState.unavailable;

  /// Items that cannot be blindly queued without user action or re-check.
  bool get isBlocked =>
      isConfirmedBlocked ||
      this == PlaylistAvailabilityState.loginRequired ||
      this == PlaylistAvailabilityState.metadataFailed;

  String get badgeLabel => switch (this) {
        PlaylistAvailabilityState.available => 'Ready',
        PlaylistAvailabilityState.privateVideo => 'Skipped — Private',
        PlaylistAvailabilityState.deletedVideo => 'Skipped — Deleted',
        PlaylistAvailabilityState.blockedOrDrm => 'Skipped — Blocked/DRM',
        PlaylistAvailabilityState.loginRequired => 'Sign-in Required',
        PlaylistAvailabilityState.metadataFailed => 'Check Failed',
        PlaylistAvailabilityState.unavailable => 'Skipped — Unavailable',
        PlaylistAvailabilityState.unknown => 'Unverified',
      };

  static PlaylistAvailabilityState fromError(String? error) {
    final lower = (error ?? '').toLowerCase();
    if (lower.isEmpty) return PlaylistAvailabilityState.available;
    if (lower.contains('private')) {
      return PlaylistAvailabilityState.privateVideo;
    }
    if (lower.contains('deleted') || lower.contains('removed')) {
      return PlaylistAvailabilityState.deletedVideo;
    }
    if (lower.contains('login') ||
        lower.contains('sign-in') ||
        lower.contains('sign in') ||
        lower.contains('age')) {
      return PlaylistAvailabilityState.loginRequired;
    }
    if (lower.contains('drm') ||
        lower.contains('geo') ||
        lower.contains('blocked') ||
        lower.contains('country') ||
        lower.contains('region') ||
        lower.contains('copyright')) {
      return PlaylistAvailabilityState.blockedOrDrm;
    }
    if (lower.contains('timeout') ||
        lower.contains('network') ||
        lower.contains('metadata') ||
        lower.contains('check failed')) {
      return PlaylistAvailabilityState.metadataFailed;
    }
    if (lower.contains('unknown')) {
      return PlaylistAvailabilityState.unknown;
    }
    return PlaylistAvailabilityState.unavailable;
  }
}

/// Full 5-part identity key for playlist items to prevent false duplicates.
class PlaylistItemIdentity {
  final String sourcePlatform;
  final String playlistId;
  final String sourceVideoId;
  final String playlistItemId;
  final String formatProfile;

  const PlaylistItemIdentity({
    required this.sourcePlatform,
    required this.playlistId,
    required this.sourceVideoId,
    required this.playlistItemId,
    required this.formatProfile,
  });

  String get key =>
      '$sourcePlatform|$playlistId|$sourceVideoId|$playlistItemId|$formatProfile';

  Map<String, dynamic> toJson() => {
        'sourcePlatform': sourcePlatform,
        'playlistId': playlistId,
        'sourceVideoId': sourceVideoId,
        'playlistItemId': playlistItemId,
        'formatProfile': formatProfile,
      };

  factory PlaylistItemIdentity.fromJson(Map<String, dynamic> json) {
    return PlaylistItemIdentity(
      sourcePlatform: json['sourcePlatform']?.toString() ?? 'youtube',
      playlistId: json['playlistId']?.toString() ?? '',
      sourceVideoId: json['sourceVideoId']?.toString() ?? '',
      playlistItemId: json['playlistItemId']?.toString() ?? '',
      formatProfile: json['formatProfile']?.toString() ?? 'mp4_best',
    );
  }
}

class PlaylistSessionItem {
  final int index;
  final String title;
  final String url;
  final int? durationSeconds;
  final String? thumbnailUrl;
  final PlaylistItemIdentity identity;
  final PlaylistAvailabilityState availability;
  final String? availabilityDetail;
  final bool selected;
  final String? formatOverride;
  final int? queuedUiId;

  const PlaylistSessionItem({
    required this.index,
    required this.title,
    required this.url,
    this.durationSeconds,
    this.thumbnailUrl,
    required this.identity,
    this.availability = PlaylistAvailabilityState.available,
    this.availabilityDetail,
    this.selected = true,
    this.formatOverride,
    this.queuedUiId,
  });

  PlaylistSessionItem copyWith({
    int? durationSeconds,
    bool? selected,
    PlaylistAvailabilityState? availability,
    String? availabilityDetail,
    String? formatOverride,
    int? queuedUiId,
  }) {
    return PlaylistSessionItem(
      index: index,
      title: title,
      url: url,
      durationSeconds: durationSeconds ?? this.durationSeconds,
      thumbnailUrl: thumbnailUrl,
      identity: identity,
      availability: availability ?? this.availability,
      availabilityDetail: availabilityDetail ?? this.availabilityDetail,
      selected: selected ?? this.selected,
      formatOverride: formatOverride ?? this.formatOverride,
      queuedUiId: queuedUiId ?? this.queuedUiId,
    );
  }

  Map<String, dynamic> toJson() => {
        'index': index,
        'title': title,
        'url': url,
        if (durationSeconds != null) 'durationSeconds': durationSeconds,
        if (thumbnailUrl != null) 'thumbnailUrl': thumbnailUrl,
        'identity': identity.toJson(),
        'availability': availability.name,
        if (availabilityDetail != null)
          'availabilityDetail': availabilityDetail,
        'selected': selected,
        if (formatOverride != null) 'formatOverride': formatOverride,
        if (queuedUiId != null) 'queuedUiId': queuedUiId,
      };

  factory PlaylistSessionItem.fromJson(Map<String, dynamic> json) {
    final availName = json['availability']?.toString() ?? 'available';
    final avail = PlaylistAvailabilityState.values.firstWhere(
      (e) => e.name == availName,
      orElse: () => PlaylistAvailabilityState.unavailable,
    );
    return PlaylistSessionItem(
      index: (json['index'] as num?)?.toInt() ?? 0,
      title: json['title']?.toString() ?? 'Untitled',
      url: json['url']?.toString() ?? '',
      durationSeconds: (json['durationSeconds'] as num?)?.toInt(),
      thumbnailUrl: json['thumbnailUrl']?.toString(),
      identity: json['identity'] is Map
          ? PlaylistItemIdentity.fromJson(
              Map<String, dynamic>.from(json['identity'] as Map),
            )
          : const PlaylistItemIdentity(
              sourcePlatform: 'youtube',
              playlistId: '',
              sourceVideoId: '',
              playlistItemId: '',
              formatProfile: 'mp4_best',
            ),
      availability: avail,
      availabilityDetail: json['availabilityDetail']?.toString(),
      selected: json['selected'] as bool? ?? true,
      formatOverride: json['formatOverride']?.toString(),
      queuedUiId: (json['queuedUiId'] as num?)?.toInt(),
    );
  }
}

/// Durable playlist session persisted across app restarts.
class PlaylistSession {
  final String sessionId;
  final String playlistUrl;
  final String playlistId;
  final String title;
  final String? channelName;
  final bool isAudioMode;
  final String videoQuality;
  final String videoContainer;
  final String audioFormat; // 'm4a' default, 'mp3' optional
  final bool useSubfolder;
  final bool numberPrefix;
  final bool skipDuplicates;
  final bool embedSubtitles;
  final bool embedAudioTags;
  final String filenameTemplate;
  final int concurrency;
  final List<PlaylistSessionItem> items;

  const PlaylistSession({
    this.sessionId = '',
    required this.playlistUrl,
    required this.playlistId,
    required this.title,
    this.channelName,
    this.isAudioMode = false,
    this.videoQuality = 'best',
    this.videoContainer = 'mp4',
    this.audioFormat = 'm4a',
    this.useSubfolder = true,
    this.numberPrefix = true,
    this.skipDuplicates = true,
    this.embedSubtitles = false,
    this.embedAudioTags = false,
    this.filenameTemplate = '{index} - {title}',
    this.concurrency = 2,
    this.items = const [],
  });

  PlaylistSession copyWith({
    bool? isAudioMode,
    String? videoQuality,
    String? videoContainer,
    String? audioFormat,
    bool? useSubfolder,
    bool? numberPrefix,
    bool? skipDuplicates,
    bool? embedSubtitles,
    bool? embedAudioTags,
    String? filenameTemplate,
    int? concurrency,
    List<PlaylistSessionItem>? items,
  }) {
    return PlaylistSession(
      sessionId: sessionId,
      playlistUrl: playlistUrl,
      playlistId: playlistId,
      title: title,
      channelName: channelName,
      isAudioMode: isAudioMode ?? this.isAudioMode,
      videoQuality: videoQuality ?? this.videoQuality,
      videoContainer: videoContainer ?? this.videoContainer,
      audioFormat: audioFormat ?? this.audioFormat,
      useSubfolder: useSubfolder ?? this.useSubfolder,
      numberPrefix: numberPrefix ?? this.numberPrefix,
      skipDuplicates: skipDuplicates ?? this.skipDuplicates,
      embedSubtitles: embedSubtitles ?? this.embedSubtitles,
      embedAudioTags: embedAudioTags ?? this.embedAudioTags,
      filenameTemplate: filenameTemplate ?? this.filenameTemplate,
      concurrency: concurrency ?? this.concurrency,
      items: items ?? this.items,
    );
  }

  // Keep repeated URLs distinct, even when a failed batch is split differently.
  String queueKey(PlaylistSessionItem item) => sha256.convert(utf8.encode(jsonEncode([
    sessionId, playlistId, item.identity.key, item.index,
    activeFormatProfile, item.formatOverride, embedSubtitles, embedAudioTags,
  ]))).toString();

  String get activeFormatProfile =>
      isAudioMode ? audioFormat : '${videoContainer}_$videoQuality';

  Map<String, dynamic> toJson() => {
        'sessionId': sessionId,
        'playlistUrl': playlistUrl,
        'playlistId': playlistId,
        'title': title,
        if (channelName != null) 'channelName': channelName,
        'isAudioMode': isAudioMode,
        'videoQuality': videoQuality,
        'videoContainer': videoContainer,
        'audioFormat': audioFormat,
        'useSubfolder': useSubfolder,
        'numberPrefix': numberPrefix,
        'skipDuplicates': skipDuplicates,
        'embedSubtitles': embedSubtitles,
        'embedAudioTags': embedAudioTags,
        'filenameTemplate': filenameTemplate,
        'concurrency': concurrency,
        'items': [for (final it in items) it.toJson()],
      };

  static PlaylistSession? fromJsonSafe(dynamic raw) {
    if (raw is! Map) return null;
    try {
      final map = Map<String, dynamic>.from(raw);
      final rawItems = map['items'];
      final items = <PlaylistSessionItem>[];
      if (rawItems is List) {
        for (final entry in rawItems) {
          if (entry is Map) {
            items.add(
              PlaylistSessionItem.fromJson(Map<String, dynamic>.from(entry)),
            );
          }
        }
      }
      return PlaylistSession(
        sessionId: map['sessionId']?.toString().isNotEmpty == true ? map['sessionId'].toString() : generateTaskUuid(),
        playlistUrl: map['playlistUrl']?.toString() ?? '',
        playlistId: map['playlistId']?.toString() ?? '',
        title: map['title']?.toString() ?? 'Playlist',
        channelName: map['channelName']?.toString(),
        isAudioMode: map['isAudioMode'] as bool? ?? false,
        videoQuality: map['videoQuality']?.toString() ?? 'best',
        videoContainer: map['videoContainer']?.toString() ?? 'mp4',
        audioFormat: map['audioFormat']?.toString() ?? 'm4a',
        useSubfolder: map['useSubfolder'] as bool? ?? true,
        numberPrefix: map['numberPrefix'] as bool? ?? true,
        skipDuplicates: map['skipDuplicates'] as bool? ?? true,
        embedSubtitles: map['embedSubtitles'] as bool? ?? false,
        embedAudioTags: map['embedAudioTags'] as bool? ?? false,
        filenameTemplate:
            map['filenameTemplate']?.toString() ?? '{index} - {title}',
        concurrency: ((map['concurrency'] as num?)?.toInt() ?? 2).clamp(1, 3),
        items: items,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> saveToFile(File file) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(toJson()), flush: true);
    if (await file.exists()) {
      await file.delete();
    }
    await tmp.rename(file.path);
  }

  static Future<PlaylistSession?> loadFromFile(File file) async {
    try {
      if (!await file.exists()) return null;
      final txt = await file.readAsString();
      return fromJsonSafe(jsonDecode(txt));
    } catch (_) {
      return null;
    }
  }

  /// Splits large lists (>200 items) into chunks to prevent UI/SQLite freezes.
  static List<List<T>> chunkItems<T>(List<T> list, {int chunkSize = 50}) {
    if (list.isEmpty) return const [];
    final out = <List<T>>[];
    for (var i = 0; i < list.length; i += chunkSize) {
      final end = (i + chunkSize < list.length) ? i + chunkSize : list.length;
      out.add(list.sublist(i, end));
    }
    return out;
  }

  /// Validates that a downloaded MP4/M4A/MP3 file exists, is non-empty, and has
  /// a valid container header.
  static Future<bool> validateOutputMediaFile(String path) async {
    final file = File(path);
    if (!await file.exists()) return false;
    final len = await file.length();
    if (len < 32) return false;
    try {
      final raf = await file.open();
      final hdr = await raf.read(12);
      await raf.close();
      if (hdr.length < 8) return false;
      final lower = path.toLowerCase();
      if (lower.endsWith('.mp4') || lower.endsWith('.m4a')) {
        return String.fromCharCodes(hdr.sublist(4, 8)) == 'ftyp';
      }
      if (lower.endsWith('.mp3')) {
        final isId3 = hdr[0] == 0x49 && hdr[1] == 0x44 && hdr[2] == 0x33;
        final isSync = hdr[0] == 0xFF && (hdr[1] & 0xE0) == 0xE0;
        return isId3 || isSync;
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}
