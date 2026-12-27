import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/media_stream_ranker.dart';
import 'package:pak_download_manager/services/safe_redirect_http.dart';

class HlsVariant {
  final Uri uri;
  final int? bandwidth;
  final String? resolution;
  final String? codecs;
  final String? audioGroup;
  final String? subtitleGroup;

  const HlsVariant({
    required this.uri,
    this.bandwidth,
    this.resolution,
    this.codecs,
    this.audioGroup,
    this.subtitleGroup,
  });

  String get displayLabel {
    final parts = <String>[
      if (resolution != null && resolution!.isNotEmpty) resolution!,
      if (bandwidth != null && bandwidth! > 0)
        '${(bandwidth! / 1000).round()} kbps',
    ];
    return parts.isEmpty ? uri.pathSegments.last : parts.join(' • ');
  }
}

class HlsMediaTrack {
  final String type; // 'AUDIO', 'SUBTITLES'
  final String groupId;
  final String name;
  final String? language;
  final Uri? uri;

  const HlsMediaTrack({
    required this.type,
    required this.groupId,
    required this.name,
    this.language,
    this.uri,
  });
}

class HlsSegment {
  final int index;
  final Uri uri;
  final double duration;
  final bool discontinuity;
  final Uri? initMapUri;
  final String? keyMethod;
  final Uri? keyUri;
  final String? keyIv;

  const HlsSegment({
    required this.index,
    required this.uri,
    required this.duration,
    this.discontinuity = false,
    this.initMapUri,
    this.keyMethod,
    this.keyUri,
    this.keyIv,
  });
}

class HlsParsedPlaylist {
  final bool isMaster;
  final bool isLive;
  final StreamDrmState drmState;
  final String? drmDetail;
  final List<HlsVariant> variants;
  final List<HlsMediaTrack> mediaTracks;
  final List<HlsSegment> segments;

  const HlsParsedPlaylist({
    required this.isMaster,
    required this.isLive,
    required this.drmState,
    this.drmDetail,
    this.variants = const [],
    this.mediaTracks = const [],
    this.segments = const [],
  });
}

/// Dedicated HLS (.m3u8) Master & Media Playlist parser supporting relative URL
/// resolution, EXT-X-KEY DRM classification, EXT-X-MAP, discontinuities, and
/// Live vs VOD detection.
class HlsPlaylistParser {
  static Map<String, String> _parseAttributes(String attrLine) {
    final map = <String, String>{};
    final rx = RegExp(r'([A-Z0-9-]+)=("([^"]*)"|[^,]*)');
    for (final m in rx.allMatches(attrLine)) {
      final k = m.group(1)!;
      final v = m.group(3) ?? m.group(2) ?? '';
      map[k] = v;
    }
    return map;
  }

  static HlsParsedPlaylist parse(String body, Uri baseUri) {
    final lines = body.split(RegExp(r'\r?\n'));
    final drm = MediaStreamRanker.classifyHlsEncryption(body);
    final isMaster = lines.any((l) => l.trim().startsWith('#EXT-X-STREAM-INF:'));
    final isLive = !isMaster &&
        !lines.any((l) => l.trim() == '#EXT-X-ENDLIST');

    if (isMaster) {
      final variants = <HlsVariant>[];
      final tracks = <HlsMediaTrack>[];
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trim();
        if (line.startsWith('#EXT-X-MEDIA:')) {
          final attrs = _parseAttributes(line.substring('#EXT-X-MEDIA:'.length));
          final uriStr = attrs['URI'];
          tracks.add(HlsMediaTrack(
            type: attrs['TYPE'] ?? '',
            groupId: attrs['GROUP-ID'] ?? '',
            name: attrs['NAME'] ?? 'Track',
            language: attrs['LANGUAGE'],
            uri: (uriStr != null && uriStr.isNotEmpty)
                ? baseUri.resolve(uriStr)
                : null,
          ));
        } else if (line.startsWith('#EXT-X-STREAM-INF:')) {
          final attrs =
              _parseAttributes(line.substring('#EXT-X-STREAM-INF:'.length));
          var nextIdx = i + 1;
          while (nextIdx < lines.length &&
              (lines[nextIdx].trim().isEmpty ||
                  lines[nextIdx].trim().startsWith('#'))) {
            nextIdx++;
          }
          if (nextIdx < lines.length) {
            final target = lines[nextIdx].trim();
            variants.add(HlsVariant(
              uri: baseUri.resolve(target),
              bandwidth: int.tryParse(attrs['BANDWIDTH'] ?? ''),
              resolution: attrs['RESOLUTION'],
              codecs: attrs['CODECS'],
              audioGroup: attrs['AUDIO'],
              subtitleGroup: attrs['SUBTITLES'],
            ));
            i = nextIdx;
          }
        }
      }
      variants.sort((a, b) => (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0));
      return HlsParsedPlaylist(
        isMaster: true,
        isLive: false,
        drmState: drm.state,
        drmDetail: drm.detail,
        variants: variants,
        mediaTracks: tracks,
      );
    }

    final segments = <HlsSegment>[];
    Uri? currentInitMap;
    String? currentKeyMethod;
    Uri? currentKeyUri;
    String? currentKeyIv;
    var nextDiscontinuity = false;
    var pendingDuration = 0.0;
    var hasPendingInf = false;

    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-MAP:')) {
        final attrs = _parseAttributes(line.substring('#EXT-X-MAP:'.length));
        final u = attrs['URI'];
        if (u != null && u.isNotEmpty) {
          currentInitMap = baseUri.resolve(u);
        }
      } else if (line.startsWith('#EXT-X-KEY:')) {
        final attrs = _parseAttributes(line.substring('#EXT-X-KEY:'.length));
        currentKeyMethod = attrs['METHOD'];
        final u = attrs['URI'];
        currentKeyUri =
            (u != null && u.isNotEmpty) ? baseUri.resolve(u) : null;
        currentKeyIv = attrs['IV'];
      } else if (line == '#EXT-X-DISCONTINUITY') {
        nextDiscontinuity = true;
      } else if (line.startsWith('#EXTINF:')) {
        final durPart = line.substring('#EXTINF:'.length).split(',').first;
        pendingDuration = double.tryParse(durPart.trim()) ?? 0.0;
        hasPendingInf = true;
      } else if (!line.startsWith('#') && hasPendingInf) {
        segments.add(HlsSegment(
          index: segments.length,
          uri: baseUri.resolve(line),
          duration: pendingDuration,
          discontinuity: nextDiscontinuity,
          initMapUri: currentInitMap,
          keyMethod: currentKeyMethod,
          keyUri: currentKeyUri,
          keyIv: currentKeyIv,
        ));
        hasPendingInf = false;
        nextDiscontinuity = false;
      }
    }

    return HlsParsedPlaylist(
      isMaster: false,
      isLive: isLive,
      drmState: drm.state,
      drmDetail: drm.detail,
      segments: segments,
    );
  }
}

/// Durable checkpoint state for HLS segment-level pause/resume & cleanup.
class HlsCheckpointState {
  final String playlistUrl;
  final int lastVerifiedSegment;
  final int totalSegments;
  final int bytesWritten;

  const HlsCheckpointState({
    required this.playlistUrl,
    required this.lastVerifiedSegment,
    required this.totalSegments,
    required this.bytesWritten,
  });

  Map<String, dynamic> toJson() => {
        'playlistUrl': playlistUrl,
        'lastVerifiedSegment': lastVerifiedSegment,
        'totalSegments': totalSegments,
        'bytesWritten': bytesWritten,
      };

  static HlsCheckpointState? load(File file) {
    try {
      if (!file.existsSync()) return null;
      final d = jsonDecode(file.readAsStringSync());
      if (d is! Map) return null;
      return HlsCheckpointState(
        playlistUrl: (d['playlistUrl'] ?? '').toString(),
        lastVerifiedSegment: (d['lastVerifiedSegment'] as num?)?.toInt() ?? -1,
        totalSegments: (d['totalSegments'] as num?)?.toInt() ?? 0,
        bytesWritten: (d['bytesWritten'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> saveAtomic(File file) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(toJson()), flush: true);
    if (await file.exists()) {
      await file.delete();
    }
    await tmp.rename(file.path);
  }
}

/// Dedicated HLS segment downloader with bounded retry backoff, last-verified
/// segment resume, DRM guard, and expired-URL signaling.
class HlsDownloadPipeline {
  static Future<HlsParsedPlaylist> fetchAndParse(
    http.Client client,
    Uri url, {
    Map<String, String> headers = const {},
  }) async {
    final res = await SafeRedirectHttpClient.getBytes(
      client,
      url,
      headers: headers,
      timeout: const Duration(seconds: 20),
    );
    if (res.statusCode >= 400) {
      throw HttpException('HTTP ${res.statusCode}', uri: url);
    }
    return HlsPlaylistParser.parse(
      utf8.decode(res.bodyBytes, allowMalformed: true),
      url,
    );
  }

  /// Downloads [segments] starting after `checkpoint.lastVerifiedSegment` with
  /// bounded backoff retries, stopping cleanly when [isCancelled] returns true.
  static Future<({bool completed, bool expired, int bytesWritten, String? error})>
      downloadSegments({
    required http.Client client,
    required List<HlsSegment> segments,
    required Directory workDir,
    required File checkpointFile,
    required String playlistUrl,
    required Map<String, String> headers,
    required bool Function() isCancelled,
    void Function(int doneSegments, int totalSegments, int bytes)? onProgress,
  }) async {
    await workDir.create(recursive: true);
    final prev = HlsCheckpointState.load(checkpointFile);
    var startIndex = (prev != null && prev.playlistUrl == playlistUrl)
        ? (prev.lastVerifiedSegment + 1).clamp(0, segments.length)
        : 0;
    var totalBytes = (prev != null && prev.playlistUrl == playlistUrl)
        ? prev.bytesWritten
        : 0;

    Uri? downloadedInitUri;
    for (var i = startIndex; i < segments.length; i++) {
      if (isCancelled()) {
        return (
          completed: false,
          expired: false,
          bytesWritten: totalBytes,
          error: null,
        );
      }
      final seg = segments[i];
      if (seg.initMapUri != null && seg.initMapUri != downloadedInitUri) {
        final initFile = File('${workDir.path}${Platform.pathSeparator}init.mp4');
        final initRes = await _fetchWithBackoff(
          client,
          seg.initMapUri!,
          headers: headers,
          isCancelled: isCancelled,
        );
        if (initRes.expired) {
          return (
            completed: false,
            expired: true,
            bytesWritten: totalBytes,
            error: 'HLS init segment expired (HTTP 403/410)',
          );
        }
        if (initRes.bytes == null) {
          return (
            completed: false,
            expired: false,
            bytesWritten: totalBytes,
            error: initRes.error ?? 'Failed to fetch fMP4 init segment',
          );
        }
        await initFile.writeAsBytes(initRes.bytes!, flush: true);
        downloadedInitUri = seg.initMapUri;
      }

      final segRes = await _fetchWithBackoff(
        client,
        seg.uri,
        headers: headers,
        isCancelled: isCancelled,
      );
      if (isCancelled()) {
        return (
          completed: false,
          expired: false,
          bytesWritten: totalBytes,
          error: null,
        );
      }
      if (segRes.expired) {
        return (
          completed: false,
          expired: true,
          bytesWritten: totalBytes,
          error: 'HLS segment URL expired (HTTP 403/410)',
        );
      }
      if (segRes.bytes == null) {
        return (
          completed: false,
          expired: false,
          bytesWritten: totalBytes,
          error: segRes.error ?? 'Segment $i download failed',
        );
      }
      final segFile = File(
        '${workDir.path}${Platform.pathSeparator}seg_${i.toString().padLeft(6, '0')}.ts',
      );
      final partSeg = File('${segFile.path}.part');
      await partSeg.writeAsBytes(segRes.bytes!, flush: true);
      if (await segFile.exists()) await segFile.delete();
      await partSeg.rename(segFile.path);

      totalBytes += segRes.bytes!.length;
      await HlsCheckpointState(
        playlistUrl: playlistUrl,
        lastVerifiedSegment: i,
        totalSegments: segments.length,
        bytesWritten: totalBytes,
      ).saveAtomic(checkpointFile);
      onProgress?.call(i + 1, segments.length, totalBytes);
    }

    return (
      completed: true,
      expired: false,
      bytesWritten: totalBytes,
      error: null,
    );
  }

  static Future<({List<int>? bytes, bool expired, String? error})>
      _fetchWithBackoff(
    http.Client client,
    Uri uri, {
    required Map<String, String> headers,
    required bool Function() isCancelled,
  }) async {
    const delaysMs = [300, 900, 2100];
    Object? lastErr;
    for (var attempt = 0; attempt <= delaysMs.length; attempt++) {
      if (isCancelled()) {
        return (bytes: null, expired: false, error: 'Cancelled');
      }
      try {
        final res = await SafeRedirectHttpClient.getBytes(
          client,
          uri,
          headers: headers,
          timeout: const Duration(seconds: 15),
        );
        if (res.statusCode == 403 || res.statusCode == 410) {
          return (bytes: null, expired: true, error: 'HTTP ${res.statusCode}');
        }
        if (res.statusCode >= 400) {
          throw HttpException('HTTP ${res.statusCode}', uri: uri);
        }
        return (bytes: res.bodyBytes, expired: false, error: null);
      } catch (e) {
        lastErr = e;
        final msg = e.toString();
        if (msg.contains('HTTP 403') || msg.contains('HTTP 410')) {
          return (bytes: null, expired: true, error: msg);
        }
        if (attempt < delaysMs.length) {
          await Future<void>.delayed(Duration(milliseconds: delaysMs[attempt]));
        }
      }
    }
    return (bytes: null, expired: false, error: lastErr?.toString());
  }
}
