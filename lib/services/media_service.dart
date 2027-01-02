import 'dart:async';
import 'media_tool_update.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';
// The public getVideos iterator deduplicates IDs, destroying A-B-A positions.
// Keep this adapter isolated and recheck nextPage on dependency upgrades.
// ignore: implementation_imports
import 'package:youtube_explode_dart/src/reverse_engineering/pages/playlist_page.dart' as pages;

enum MediaQuality {
  best('Best Available (Auto)', 'bv*+ba/b'),
  p2160('2160p (4K UHD)', 'bv*[height<=2160]+ba/b[height<=2160]'),
  p1440('1440p (2K QHD)', 'bv*[height<=1440]+ba/b[height<=1440]'),
  p1080('1080p (Full HD)', 'bv*[height<=1080]+ba/b[height<=1080]'),
  p720('720p (HD)', 'bv*[height<=720]+ba/b[height<=720]'),
  p480('480p (SD)', 'bv*[height<=480]+ba/b[height<=480]'),
  p360('360p (Low Data)', 'bv*[height<=360]+ba/b[height<=360]'),
  audioMp3('Audio Only (MP3 320kbps)', 'ba/b'),
  audioM4a('Audio Only (M4A)', 'ba/b');

  final String label;
  final String formatSelector;
  const MediaQuality(this.label, this.formatSelector);

  bool get isAudioOnly =>
      this == MediaQuality.audioMp3 || this == MediaQuality.audioM4a;
}

class MediaFormatOption {
  final String label;
  final String extension;
  final int? sizeBytes;
  final bool isApproximateSize;
  final String directUrl;
  final String? audioUrl;
  final String? formatSelector;
  final String? cookies;
  final String? referer;
  final String? userAgent;

  const MediaFormatOption({
    required this.label,
    required this.extension,
    this.sizeBytes,
    this.isApproximateSize = false,
    required this.directUrl,
    this.audioUrl,
    this.formatSelector,
    this.cookies,
    this.referer,
    this.userAgent,
  });

  String get sizeLabel {
    if (sizeBytes == null || sizeBytes! <= 0) return 'Unknown size';
    final prefix = isApproximateSize ? '~' : '';
    final suffix = isApproximateSize ? ' (Approx.)' : '';
    final mb = sizeBytes! / (1024 * 1024);
    if (mb < 1) {
      return '$prefix${(sizeBytes! / 1024).toStringAsFixed(0)} KB$suffix';
    }
    return '$prefix${mb.toStringAsFixed(1)} MB$suffix';
  }
}

enum PlaylistItemAvailability {
  available('Available'),
  privateVideo('Private'),
  deleted('Deleted'),
  regionRestricted('Region Restricted'),
  loginRequired('Login Required'),
  ageRestricted('Age Restricted'),
  unavailable('Unavailable'),
  unknown('Unknown');

  final String label;
  const PlaylistItemAvailability(this.label);

  bool get isConfirmedBlocked =>
      this == privateVideo ||
      this == deleted ||
      this == regionRestricted ||
      this == unavailable;
}

class PlaylistEntry {
  final int index;
  final String videoId;
  final String title;
  final String url;
  final int? durationSeconds;
  final String? thumbnailUrl;
  final PlaylistItemAvailability availability;
  final int? exactBytes;

  const PlaylistEntry({
    this.index = 0,
    this.videoId = '',
    required this.title,
    required this.url,
    this.durationSeconds,
    this.thumbnailUrl,
    this.availability = PlaylistItemAvailability.unknown,
    this.exactBytes,
  });

  String get durationLabel {
    final s = durationSeconds;
    if (s == null || s <= 0) return '--:--';
    final m = s ~/ 60;
    final rem = s % 60;
    if (m >= 60) {
      final h = m ~/ 60;
      final mm = (m % 60).toString().padLeft(2, '0');
      return '$h:$mm:${rem.toString().padLeft(2, '0')}';
    }
    return '$m:${rem.toString().padLeft(2, '0')}';
  }

  /// Returns exact bytes if provided by metadata, else an approximate estimate
  /// from `durationSeconds * assumedCombinedBitrate / 8`.
  int? estimateBytes(MediaQuality q) {
    if (exactBytes != null && exactBytes! > 0) return exactBytes;
    final secs = durationSeconds;
    if (secs == null || secs <= 0) return null;
    final kbps = switch (q) {
      MediaQuality.p1080 => 3500,
      MediaQuality.p720 => 1800,
      MediaQuality.p480 => 900,
      MediaQuality.p360 => 500,
      MediaQuality.audioMp3 || MediaQuality.audioM4a => 128,
      _ => 1800,
    };
    return (secs * kbps * 1000) ~/ 8;
  }
}

class MediaInspectionResult {
  final String title;
  final String? channelName;
  final String? playlistId;
  final bool isPlaylist;
  final int? expectedCount;
  final bool incomplete;
  final List<MediaFormatOption> formats;
  final List<PlaylistEntry> playlistEntries;

  const MediaInspectionResult({
    required this.title,
    this.channelName,
    this.playlistId,
    this.isPlaylist = false,
    this.expectedCount,
    this.incomplete = false,
    this.formats = const [],
    this.playlistEntries = const [],
  });
}

enum YouTubeUrlKind {
  notYouTube,
  singleVideo,
  singleVideoInPlaylist,
  fullPlaylist,
}

class YouTubeUrlClassification {
  final YouTubeUrlKind kind;
  final String? videoId;
  final String? playlistId;
  final bool isAutoMix;

  const YouTubeUrlClassification({
    required this.kind,
    this.videoId,
    this.playlistId,
    this.isAutoMix = false,
  });

  bool get isYouTube => kind != YouTubeUrlKind.notYouTube;

  bool get shouldExtractPlaylistByDefault =>
      kind == YouTubeUrlKind.fullPlaylist;

  bool get hasOpenablePlaylist =>
      kind == YouTubeUrlKind.singleVideoInPlaylist &&
      playlistId != null &&
      playlistId!.isNotEmpty &&
      !isAutoMix;

  String? get canonicalSingleVideoUrl =>
      (videoId != null && videoId!.isNotEmpty)
          ? 'https://www.youtube.com/watch?v=$videoId'
          : null;

  String? get canonicalPlaylistUrl =>
      (playlistId != null && playlistId!.isNotEmpty)
          ? 'https://www.youtube.com/playlist?list=$playlistId'
          : null;
}

enum YtDlpErrorKind {
  botCheck,
  ageOrLogin,
  geoBlocked,
  privateOrDeleted,
  missingJsRuntime,
  formatUnavailable,
  rateLimited,
  network,
  unknown,
}

class ClassifiedMediaError {
  final YtDlpErrorKind kind;
  final String userMessage;
  final String rawDetail;

  const ClassifiedMediaError({
    required this.kind,
    required this.userMessage,
    required this.rawDetail,
  });
}

class MediaToolStatus {
  final String? ytDlpPath;
  final String? ffmpegPath;
  final String? denoPath;

  const MediaToolStatus({this.ytDlpPath, this.ffmpegPath, this.denoPath});

  bool get hasYtDlp => ytDlpPath != null;
  bool get hasFfmpeg => ffmpegPath != null;
  bool get hasDeno => denoPath != null;
}

/// Media & Playlist resolver for YouTube, TikTok (no watermark), Instagram,
/// Facebook, and 1,000+ sites, with exact pre-download resolution & size info.
class MediaService {
  static const _mediaHosts = [
    'youtube.com',
    'youtu.be',
    'tiktok.com',
    'instagram.com',
    'facebook.com',
    'fb.watch',
    'twitter.com',
    'x.com',
    'vimeo.com',
    'dailymotion.com',
    'twitch.tv',
    'soundcloud.com',
    'snapchat.com',
    't.snapchat.com',
  ];

  static bool isMediaSiteUrl(String rawUrl) {
    final host = Uri.tryParse(rawUrl.trim())?.host.toLowerCase() ?? '';
    return _mediaHosts.any((h) => host == h || host.endsWith('.$h'));
  }

  static final RegExp _ytVideoIdPattern = RegExp(r'^[a-zA-Z0-9_-]{11}$');

  static String? _cleanVideoId(String? candidate) {
    if (candidate == null) return null;
    final trimmed = candidate.trim();
    if (_ytVideoIdPattern.hasMatch(trimmed)) return trimmed;
    final match = RegExp(r'^([a-zA-Z0-9_-]{11})').firstMatch(trimmed);
    return match?.group(1);
  }

  /// Detects bare social media homepages or feed roots (e.g. `facebook.com/`,
  /// `instagram.com/`, `x.com/home`, `tiktok.com/foryou`, `youtube.com/`) that
  /// do not point to a specific video, Reel, post, or playlist.
  /// Returns an actionable user message when rejected, or `null` when allowed.
  static String? bareSocialFeedGuidance(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    final host = uri.host
        .toLowerCase()
        .replaceFirst(RegExp(r'^(www|m|mobile|web)\.'), '');
    final segments = uri.pathSegments
        .map((s) => s.trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toList();
    final qp = uri.queryParameters;

    var isBareFeed = false;
    if (host == 'facebook.com' || host == 'fb.com') {
      final hasVideoId = qp.containsKey('v') ||
          qp.containsKey('story_fbid') ||
          qp.containsKey('fbid');
      if (!hasVideoId) {
        isBareFeed = segments.isEmpty ||
            (segments.length == 1 &&
                const {
                  'home.php',
                  'watch',
                  'reels',
                  'reel',
                  'video',
                  'videos',
                  'feed',
                }.contains(segments.first));
      }
    } else if (host == 'instagram.com') {
      isBareFeed = segments.isEmpty ||
          (segments.length == 1 &&
              const {'explore', 'reels', 'reel', 'direct'}
                  .contains(segments.first));
    } else if (host == 'x.com' || host == 'twitter.com') {
      isBareFeed = segments.isEmpty ||
          (segments.length == 1 &&
              const {'home', 'explore', 'notifications', 'messages'}
                  .contains(segments.first));
    } else if (host == 'tiktok.com') {
      isBareFeed = segments.isEmpty ||
          (segments.length == 1 &&
              const {'foryou', 'following', 'explore', 'friends', 'live'}
                  .contains(segments.first));
    } else if (host == 'reddit.com') {
      isBareFeed = segments.isEmpty ||
          (segments.length == 1 &&
              const {'hot', 'new', 'top', 'popular', 'all'}
                  .contains(segments.first)) ||
          (segments.length == 2 && segments.first == 'r');
    } else if (host == 'youtube.com') {
      final hasTarget = qp.containsKey('v') || qp.containsKey('list');
      if (!hasTarget) {
        isBareFeed = segments.isEmpty ||
            (segments.length == 1 &&
                const {'shorts', 'feed', 'subscriptions', 'results', 'explore'}
                    .contains(segments.first)) ||
            (segments.length == 2 && segments.first == 'feed');
      }
    }

    if (!isBareFeed) return null;
    return 'This is a homepage or feed link, not a specific video. Please open the specific video or Reel directly and share its link again.';
  }

  /// Deterministically classifies YouTube URLs so `watch?v=ID&list=...` always
  /// resolves to the single video by default while `/playlist?list=...` opens
  /// the full Playlist Preview selector.
  static YouTubeUrlClassification classifyYouTubeUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return const YouTubeUrlClassification(kind: YouTubeUrlKind.notYouTube);
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) {
      return const YouTubeUrlClassification(kind: YouTubeUrlKind.notYouTube);
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return const YouTubeUrlClassification(kind: YouTubeUrlKind.notYouTube);
    }
    final host = uri.host.toLowerCase();
    final isShortHost = host == 'youtu.be' || host.endsWith('.youtu.be');
    final isFullHost = host == 'youtube.com' ||
        host.endsWith('.youtube.com') ||
        host == 'youtube-nocookie.com' ||
        host.endsWith('.youtube-nocookie.com');
    if (!isShortHost && !isFullHost) {
      return const YouTubeUrlClassification(kind: YouTubeUrlKind.notYouTube);
    }

    String? firstNonEmptyParam(String key) {
      final values = uri.queryParametersAll[key];
      if (values == null) return null;
      for (final v in values) {
        final t = v.trim();
        if (t.isNotEmpty) return t;
      }
      return null;
    }

    final playlistId = firstNonEmptyParam('list');
    String? videoId;

    final segments = uri.pathSegments.where((s) => s.trim().isNotEmpty).toList();
    if (isShortHost) {
      if (segments.isNotEmpty) {
        videoId = _cleanVideoId(segments.first);
      }
    } else {
      if (segments.length >= 2) {
        final first = segments.first.toLowerCase();
        if (first == 'shorts' ||
            first == 'live' ||
            first == 'embed' ||
            first == 'v') {
          videoId = _cleanVideoId(segments[1]);
        }
      }
      videoId ??= _cleanVideoId(firstNonEmptyParam('v'));
    }

    final isAutoMix =
        playlistId != null && RegExp(r'^RD[A-Za-z0-9_-]*$').hasMatch(playlistId);

    if (videoId != null) {
      if (playlistId != null && playlistId.isNotEmpty) {
        return YouTubeUrlClassification(
          kind: YouTubeUrlKind.singleVideoInPlaylist,
          videoId: videoId,
          playlistId: playlistId,
          isAutoMix: isAutoMix,
        );
      }
      return YouTubeUrlClassification(
        kind: YouTubeUrlKind.singleVideo,
        videoId: videoId,
      );
    }

    if (playlistId != null && playlistId.isNotEmpty) {
      return YouTubeUrlClassification(
        kind: YouTubeUrlKind.fullPlaylist,
        playlistId: playlistId,
        isAutoMix: isAutoMix,
      );
    }

    return const YouTubeUrlClassification(kind: YouTubeUrlKind.notYouTube);
  }

  /// Maps raw `yt-dlp` / extractor errors into accurate, user-actionable guidance.
  static ClassifiedMediaError classifyYtDlpError(String rawError) {
    final cleaned = rawError.replaceFirst(RegExp(r'^Exception:\s*'), '').trim();
    final lower = cleaned.toLowerCase();

    if (lower.contains('not a bot') ||
        lower.contains("confirm you're not a bot") ||
        lower.contains('confirm you\u2019re not a bot') ||
        lower.contains('bot check')) {
      return ClassifiedMediaError(
        kind: YtDlpErrorKind.botCheck,
        userMessage:
            'YouTube asked for bot verification. Open this video in PakDM Built-in Browser (sign in if needed) and tap Download.',
        rawDetail: cleaned,
      );
    }
    if (lower.contains('confirm your age') ||
        lower.contains('age-restricted') ||
        lower.contains('sign in') ||
        lower.contains('login required') ||
        lower.contains('members-only') ||
        lower.contains('use --cookies')) {
      return ClassifiedMediaError(
        kind: YtDlpErrorKind.ageOrLogin,
        userMessage:
            'Login or age verification is required for this video. Open it in PakDM Built-in Browser and sign in first.',
        rawDetail: cleaned,
      );
    }
    if (lower.contains('not available in your country') ||
        lower.contains('geo-restricted') ||
        lower.contains('geo restricted') ||
        lower.contains('uploader has not made this video available in your country')) {
      return ClassifiedMediaError(
        kind: YtDlpErrorKind.geoBlocked,
        userMessage: 'This video is region-restricted in your location.',
        rawDetail: cleaned,
      );
    }
    if (lower.contains('private video') ||
        lower.contains('video unavailable') ||
        lower.contains('has been removed') ||
        lower.contains('account associated with this video has been terminated')) {
      return ClassifiedMediaError(
        kind: YtDlpErrorKind.privateOrDeleted,
        userMessage: 'This video is private, deleted, or unavailable.',
        rawDetail: cleaned,
      );
    }
    if (lower.contains('n challenge') ||
        lower.contains('js runtime') ||
        lower.contains('javascript runtime') ||
        lower.contains('no supported javascript runtime') ||
        lower.contains('ejs')) {
      return ClassifiedMediaError(
        kind: YtDlpErrorKind.missingJsRuntime,
        userMessage:
            'YouTube JS challenge solver needed (Deno/Node). Install Deno from Settings or open in PakDM Built-in Browser.',
        rawDetail: cleaned,
      );
    }
    if (lower.contains('requested format is not available') ||
        lower.contains('no video formats found') ||
        lower.contains('no downloadable streams')) {
      return ClassifiedMediaError(
        kind: YtDlpErrorKind.formatUnavailable,
        userMessage:
            'Requested resolution is unavailable for this video. Try another quality or Best Available.',
        rawDetail: cleaned,
      );
    }
    if (lower.contains('http error 429') ||
        lower.contains('too many requests') ||
        lower.contains('rate limit')) {
      return ClassifiedMediaError(
        kind: YtDlpErrorKind.rateLimited,
        userMessage:
            'Temporarily rate-limited by server. Wait a few moments and retry.',
        rawDetail: cleaned,
      );
    }
    if (lower.contains('timed out') ||
        lower.contains('timeout') ||
        lower.contains('failed to resolve') ||
        lower.contains('getaddrinfo') ||
        lower.contains('socketexception') ||
        lower.contains('connection reset')) {
      return ClassifiedMediaError(
        kind: YtDlpErrorKind.network,
        userMessage:
            'Network error while fetching video info. Check your connection and retry.',
        rawDetail: cleaned,
      );
    }

    final shortMsg =
        cleaned.length > 220 ? '${cleaned.substring(0, 220)}...' : cleaned;
    return ClassifiedMediaError(
      kind: YtDlpErrorKind.unknown,
      userMessage: shortMsg.isEmpty ? 'Failed to inspect media URL.' : shortMsg,
      rawDetail: cleaned,
    );
  }

  static String sanitizeTitle(String title) {
    final cleaned = title
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'^[._\s]+|[._\s]+$'), '');
    if (cleaned.isEmpty) return 'video';
    return cleaned.length > 90 ? cleaned.substring(0, 90).trim() : cleaned;
  }

  // An HTTP Cookie header carries no host-only, path or expiry information.
  // Never invent a wider scope or materialize it as a portable cookie jar.
  static String buildNetscapeCookieFile(String cookieHeader, Uri targetUri) => '';

  static int sessionRevision = 0;
  static final _pending = <String, Future<MediaInspectionResult>>{};

  static void invalidateSite(String host) {
    // A site can use a different CDN, invalidate dependent guest results too.
    sessionRevision++;
    _pending.clear();
    _cache.clear();
  }

  static bool _fresh(MediaInspectionResult result) {
    if (result.isPlaylist || result.formats.isEmpty) return false;
    final limit = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 90;
    for (final f in result.formats) {
      if (f.cookies?.isNotEmpty == true) return false;
      for (final url in [f.directUrl, ?f.audioUrl]) {
        final uri = Uri.tryParse(url);
        if (uri == null || !{'http','https'}.contains(uri.scheme)) return false;
        final q = uri.queryParameters;
        final expiry = q['expire'] ?? q['expires'] ?? q['Expires'] ??
            RegExp(r'/expire/(\d+)').firstMatch(uri.path)?.group(1);
        if (expiry != null && (int.tryParse(expiry) ?? 0) <= limit) return false;
        if (expiry == null && q.keys.any((k) =>
            RegExp('sig|token|auth|policy', caseSensitive: false).hasMatch(k))) return false;
      }
    }
    return true;
  }

  static const int maxCacheEntries = 64;
  static const Duration _cacheTtl = Duration(minutes: 15);
  static final Map<String, ({DateTime at, MediaInspectionResult result})> _cache = {};

  /// Bounded metadata cache insert (#14): evicts expired entries first, then
  /// oldest entries beyond [maxCacheEntries] so long sessions never leak RAM.
  static void _putCache(String key, MediaInspectionResult result) {
    final now = DateTime.now();
    _cache.removeWhere((_, v) => now.difference(v.at) >= _cacheTtl);
    _cache.remove(key);
    _cache[key] = (at: now, result: result);
    while (_cache.length > maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  /// Inspects a YouTube, TikTok, Instagram, or Facebook URL and returns
  /// available resolutions with exact file sizes (or playlist items).
  /// Optional [cookies] are used strictly in-memory for authenticated/age-gated
  /// desktop captures and are never cached or persisted.
  static Future<MediaInspectionResult> inspectUrl(
    String rawUrl, {
    String? cookies,
    bool forcePlaylist = false,
    bool forceRefresh = false,
  }) async {
    final url = rawUrl.trim();
    final ytClass = classifyYouTubeUrl(url);
    final isYouTube = ytClass.isYouTube;
    final shouldExtractPlaylist =
        isYouTube && (forcePlaylist || ytClass.shouldExtractPlaylistByDefault);
    final effectiveUrl = isYouTube
        ? (shouldExtractPlaylist
            ? (ytClass.canonicalPlaylistUrl ?? url)
            : (ytClass.canonicalSingleVideoUrl ?? url))
        : url;

    final cacheKey = '${shouldExtractPlaylist ? 'pl:' : 'vid:'}$effectiveUrl';
    final hasCookies = cookies != null && cookies.trim().isNotEmpty;
    final revision = sessionRevision;
    Future<MediaInspectionResult> resolve() async {
      final host = Uri.tryParse(effectiveUrl)?.host.toLowerCase() ?? '';

      MediaInspectionResult res;
      Object? instagramErr;
      Object? ytDlpErr;
      if (Platform.isWindows && isYouTube && !shouldExtractPlaylist) {
        try {
          res = await _inspectWithYtDlp(
            effectiveUrl,
            cookies: cookies,
            allowPlaylist: false,
          );
          return res;
        } catch (e) {
          ytDlpErr = e;
          // Fall through to pure-Dart Innertube if yt-dlp fails.
        }
      }
      if (isYouTube && !shouldExtractPlaylist) {
        try {
          res = await _inspectYouTube(effectiveUrl, allowPlaylist: false);
          return res;
        } catch (e) {
          if (ytDlpErr != null) {
            throw ytDlpErr;
          }
          // Fall through to yt-dlp on desktop if pure-Dart Innertube fails.
        }
      } else if (host.contains('instagram.com')) {
        try {
          res = await _inspectInstagram(effectiveUrl, cookies: cookies);
          return res;
        } catch (e) {
          instagramErr = e;
          // Fall through to yt-dlp on desktop (with browser cookies if present).
        }
      }

      if (Platform.isWindows) {
        try {
          res = await _inspectWithYtDlp(
            effectiveUrl,
            cookies: cookies,
            allowPlaylist: shouldExtractPlaylist,
          );
          return res;
        } catch (_) {
          // Fall through to pure-Dart extractors if yt-dlp fails.
        }
      }

      if (host.contains('instagram.com') && instagramErr != null) {
        throw instagramErr;
      }

      if (isYouTube) {
        res = await _inspectYouTube(
          effectiveUrl,
          allowPlaylist: shouldExtractPlaylist,
        );
      } else if (host.contains('tiktok.com')) {
        res = await _inspectTikTok(effectiveUrl);
      } else if (host.contains('x.com') || host.contains('twitter.com')) {
        res = await _inspectTwitter(effectiveUrl);
      } else if (host.contains('instagram.com')) {
        res = await _inspectInstagram(effectiveUrl, cookies: cookies);
      } else if (host.contains('snapchat.com')) {
        res = await _inspectSnapchat(effectiveUrl);
      } else {
        res = await _inspectGenericSocial(effectiveUrl);
      }
      return res;
    }

    if (hasCookies || shouldExtractPlaylist) return resolve();
    final cached = _cache[cacheKey];
    if (!forceRefresh && cached != null &&
        DateTime.now().difference(cached.at) < _cacheTtl && _fresh(cached.result)) {
      return cached.result;
    }
    _cache.remove(cacheKey);
    final pending = _pending[cacheKey];
    if (!forceRefresh && pending != null) return pending;
    if (_pending.length >= maxCacheEntries && pending == null) return resolve();
    final request = resolve();
    _pending[cacheKey] = request;
    try {
      final value = await request;
      if (revision == sessionRevision && identical(_pending[cacheKey], request) &&
          _fresh(value)) _putCache(cacheKey, value);
      return value;
    } finally {
      if (identical(_pending[cacheKey], request)) _pending.remove(cacheKey);
    }
  }

  /// Each yield contains only new positions. Do not confuse fetch pages with
  /// the independently durable 50-item queue writes.
  static Stream<MediaInspectionResult> playlistPages(String url,
      {required bool Function() cancelled}) async* {
    final id = Uri.tryParse(url)?.queryParameters['list'] ?? '';
    if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
      throw const FormatException('Invalid playlist');
    }
    if (Platform.isWindows) {
      var offset = 1;
      while (!cancelled()) {
        MediaInspectionResult page;
        try {
          page = await _inspectWithYtDlp(url, allowPlaylist: true,
              first: offset, last: offset + 49);
        } catch (e) {
          if (offset > 1) rethrow;
          break; // Preserve the existing Dart fallback when tools are absent.
        }
        if (cancelled()) return;
        final entries = page.playlistEntries;
        if (entries.isEmpty) {
          if (offset == 1) break;
          return;
        }
        if (entries.first.index < offset) throw StateError('Repeated page');
        yield page;
        if (entries.length < 50 ||
            (page.expectedCount != null && entries.last.index >= page.expectedCount!)) return;
        offset += 50;
      }
    }
    if (cancelled()) return;
    final client = YoutubeHttpClient();
    var loaded = 0;
    try {
      var page = await pages.PlaylistPage.get(client, id)
          .timeout(const Duration(seconds: 20));
      final title = page.title ?? 'YouTube Playlist';
      final expected = page.videoCount;
      final author = page.author;
      final seenTokens = <String>{};
      while (!cancelled()) {
        final chunk = <PlaylistEntry>[];
        for (final video in page.videos) {
          final raw = video.root;
          final vid = raw['videoId']?.toString() ?? '';
          final name = video.title.trim();
          final lower = name.toLowerCase().replaceAll(RegExp(r'[\[\]]'), '');
          final duration = video.duration?.inSeconds ??
              int.tryParse(raw['lengthSeconds']?.toString() ?? '');
          final state = lower == 'private video' ? PlaylistItemAvailability.privateVideo
              : lower == 'deleted video' ? PlaylistItemAvailability.deleted
              : lower == 'unavailable video' || raw['isPlayable'] == false
                  ? PlaylistItemAvailability.unavailable
                  : vid.isEmpty || (name.isEmpty && duration == null)
                      ? PlaylistItemAvailability.unknown : PlaylistItemAvailability.available;
          loaded++;
          chunk.add(PlaylistEntry(
            index: loaded, videoId: vid, durationSeconds: duration, availability: state,
            title: name.isEmpty ? 'Video #$loaded' : name,
            url: vid.isEmpty ? '' : 'https://www.youtube.com/watch?v=$vid',
          ));
          if (chunk.length == 50) {
            yield MediaInspectionResult(title: title, channelName: author, playlistId: id,
                isPlaylist: true, expectedCount: expected, playlistEntries: List.of(chunk));
            chunk.clear();
            if (cancelled()) return;
          }
        }
        if (chunk.isNotEmpty) {
          yield MediaInspectionResult(title: title, channelName: author, playlistId: id,
              isPlaylist: true, expectedCount: expected, playlistEntries: chunk);
        }
        if (cancelled()) return;
        // The pinned playlist API returns null for both failure and exhaustion.
        // Read the continuation first so a missing page is never reported complete.
        // ignore: invalid_use_of_internal_member
        final token = page.initialData.continuationToken;
        if (token == null || token.isEmpty) break;
        if (!seenTokens.add(token)) throw StateError('Repeated continuation');
        final next = await page.nextPage(client).timeout(const Duration(seconds: 20));
        if (next == null || next.videos.isEmpty) throw StateError('Missing page');
        page = next;
      }
      if (loaded > 0 || cancelled()) return;
    } catch (_) {
      if (loaded > 0) rethrow;
    } finally {
      client.close();
    }
    if (cancelled()) return;
    final fallback = await _inspectYouTube(url, allowPlaylist: true)
        .timeout(const Duration(seconds: 35));
    yield MediaInspectionResult(title: fallback.title, channelName: fallback.channelName,
        playlistId: id, isPlaylist: true, incomplete: true,
        playlistEntries: fallback.playlistEntries);
  }

  static Future<MediaInspectionResult> _inspectWithYtDlp(
    String url, {
    String? cookies,
    bool allowPlaylist = false,
    int? first,
    int? last,
  }) async {
    var tools = await detectTools();
    if (!tools.hasYtDlp && Platform.isWindows) {
      await installOrUpdateYtDlp();
      tools = await detectTools();
    }
    final ytDlp = tools.ytDlpPath;
    if (ytDlp == null) {
      throw Exception('yt-dlp not available');
    }

    final isYt = url.contains('youtube.com') || url.contains('youtu.be');
      final jsRuntime = isYt ? await detectJsRuntimeArg() : null;
      final baseArgs = <String>[
        '-J',
        '--ignore-config',
        '--no-warnings',
        '--ignore-errors',
        if (allowPlaylist) ...['--yes-playlist', '--flat-playlist'] else '--no-playlist',
        if (first != null && last != null) ...['--playlist-items', '$first:$last'],
        if (jsRuntime != null) ...['--js-runtimes', jsRuntime],
      ];
      // Account verification is an explicit user action. Don't retry it
      // through a different client or copy browser sessions into a CLI.
      final proc = await Process.run(
        ytDlp, [...baseArgs, '--', url],
        environment: {'PYTHONIOENCODING': 'utf-8'},
      ).timeout(const Duration(seconds: 45));

    if (proc.exitCode != 0) {
      throw Exception(proc.stderr.toString().trim());
    }

    final json = jsonDecode(proc.stdout.toString());
    if (json is! Map<String, dynamic>) {
      throw Exception('Invalid yt-dlp metadata');
    }

    final title = (json['title'] ?? 'video').toString();
    if (json['_type'] == 'playlist' && json['entries'] is List) {
      final entries = <PlaylistEntry>[];
      var idx = first ?? 1;
      for (final e in (json['entries'] as List)) {
        final position = idx++;
        if (e is Map<String, dynamic>) {
          final rawTitle = e['title']?.toString().trim();
          final hasRealTitle = rawTitle != null && rawTitle.isNotEmpty;
          final eTitle = hasRealTitle ? rawTitle : 'Video #$position';
          final rawId = (e['id'] ?? '').toString();
          final eUrl = (e['webpage_url'] ??
                  e['url'] ??
                  (rawId.isNotEmpty
                      ? 'https://www.youtube.com/watch?v=$rawId'
                      : ''))
              .toString();
          final availRaw = (e['availability'] ?? '').toString().toLowerCase();
          final lowerTitle = eTitle.toLowerCase();
          final dur = (e['duration'] as num?)?.round();
          PlaylistItemAvailability avail = PlaylistItemAvailability.available;
          if (lowerTitle == '[private video]' ||
              lowerTitle == 'private video' ||
              availRaw == 'private') {
            avail = PlaylistItemAvailability.privateVideo;
          } else if (lowerTitle == '[deleted video]' ||
              lowerTitle == 'deleted video') {
            avail = PlaylistItemAvailability.deleted;
          } else if (lowerTitle == '[unavailable video]' ||
              lowerTitle == 'unavailable video') {
            avail = PlaylistItemAvailability.unavailable;
          } else if (availRaw == 'needs_auth' || availRaw == 'subscriber_only') {
            avail = PlaylistItemAvailability.loginRequired;
          } else if (availRaw == 'premium_only') {
            avail = PlaylistItemAvailability.unavailable;
          } else if (!eUrl.startsWith('http') || (!hasRealTitle && dur == null)) {
            avail = PlaylistItemAvailability.unknown;
          }
          final exact = (e['filesize_approx'] as num?)?.toInt() ??
              (e['filesize'] as num?)?.toInt();
          String? thumb;
          if (e['thumbnails'] is List && (e['thumbnails'] as List).isNotEmpty) {
            final last = (e['thumbnails'] as List).last;
            if (last is Map) thumb = last['url']?.toString();
          }
          entries.add(PlaylistEntry(
            index: (e['playlist_index'] as num?)?.toInt() ?? position,
            videoId: rawId,
            title: eTitle,
            url: eUrl.startsWith('http') ? eUrl : '',
            durationSeconds: dur,
            thumbnailUrl: thumb,
            availability: avail,
            exactBytes: exact,
          ));
        }
      }
      if (entries.isNotEmpty) {
        return MediaInspectionResult(
          title: title,
          channelName: (json['uploader'] ?? json['channel'])?.toString(),
          playlistId: json['id']?.toString(),
          expectedCount: (json['playlist_count'] as num?)?.toInt(),
          isPlaylist: true,
          playlistEntries: entries,
        );
      }
    }

    final formatsRaw = (json['formats'] as List?) ?? const [];
    final muxedByHeight = <int, MediaFormatOption>{};
    final videoByHeight = <int, MediaFormatOption>{};
    MediaFormatOption? bestM4a;
    int? bestAudioSize;
    final durationSec = (json['duration'] as num?)?.toDouble();

    int? parseClen(String rawUrl) {
      final q = Uri.tryParse(rawUrl)?.queryParameters['clen'];
      final v = q != null ? int.tryParse(q) : null;
      return (v != null && v > 0) ? v : null;
    }

    for (final f in formatsRaw.whereType<Map<String, dynamic>>()) {
      final fUrl = (f['url'] ?? '').toString();
      if (!fUrl.startsWith('http')) continue;
      final vcodec = (f['vcodec'] ?? 'none').toString();
      final acodec = (f['acodec'] ?? 'none').toString();
      final ext = (f['ext'] ?? 'mp4').toString().toLowerCase();
      var size = (f['filesize'] as num?)?.toInt() ?? parseClen(fUrl);
      var approx = size == null && f['filesize_approx'] != null;
      size ??= (f['filesize_approx'] as num?)?.toInt();
      if (size == null && durationSec != null && durationSec > 0) {
        final tbrKbps = (f['tbr'] as num?)?.toDouble() ??
            (f['vbr'] as num?)?.toDouble() ??
            (f['abr'] as num?)?.toDouble();
        if (tbrKbps != null && tbrKbps > 0) {
          size = ((tbrKbps * 1000.0 / 8.0) * durationSec).round();
          approx = true;
        }
      }

      if (vcodec == 'none' && acodec != 'none') {
        final audioExt = ext == 'webm' ? 'm4a' : ext;
        if (bestM4a == null || ext == 'm4a' || ext == 'mp3') {
          bestAudioSize = size;
          final acTag = _codecLabel(acodec);
          bestM4a = MediaFormatOption(
            label:
                'Audio Only ${acTag.isNotEmpty ? "$acTag " : ""}(${audioExt.toUpperCase()})',
            extension: audioExt,
            sizeBytes: size,
            isApproximateSize: approx,
            directUrl: fUrl,
            formatSelector: f['format_id'] != null
                ? '${f['format_id']}/ba/b'
                : 'ba/b',
          );
        }
      } else if (vcodec != 'none' && acodec != 'none') {
        final h = (f['height'] as num?)?.toInt() ?? 0;
        if (h > 0 && (ext == 'mp4' || !muxedByHeight.containsKey(h))) {
          final fid = f['format_id']?.toString();
          final vcTag = _codecLabel(vcodec);
          muxedByHeight[h] = MediaFormatOption(
            label:
                '${h}p ${vcTag.isNotEmpty ? "$vcTag " : ""}Video + Audio (${ext.toUpperCase()})',
            extension: ext,
            sizeBytes: size,
            isApproximateSize: approx,
            directUrl: fUrl,
            formatSelector: fid != null
                ? '$fid/bv*[height<=$h]+ba/b[height<=$h]'
                : 'bv*[height<=$h]+ba/b[height<=$h]',
          );
        }
      } else if (vcodec != 'none' && acodec == 'none') {
        final h = (f['height'] as num?)?.toInt() ?? 0;
        if (h >= 360 && (ext == 'mp4' || !videoByHeight.containsKey(h))) {
          final fid = f['format_id']?.toString();
          final vcTag = _codecLabel(vcodec);
          videoByHeight[h] = MediaFormatOption(
            label:
                '${h}p ${vcTag.isNotEmpty ? "$vcTag " : ""}HD (${ext.toUpperCase()})',
            extension: ext,
            sizeBytes: size,
            isApproximateSize: approx,
            directUrl: fUrl,
            formatSelector: fid != null
                ? '$fid+ba/bv*[height<=$h]+ba/b[height<=$h]'
                : 'bv*[height<=$h]+ba/b[height<=$h]',
          );
        }
      }
    }

    // Ensure every video-only entry carries the best audio URL and audio size.
    if (bestM4a != null) {
      for (final h in videoByHeight.keys.toList()) {
        final v = videoByHeight[h]!;
        if (v.audioUrl == null) {
          final combinedSize = (v.sizeBytes != null && bestAudioSize != null)
              ? v.sizeBytes! + bestAudioSize
              : null;
          videoByHeight[h] = MediaFormatOption(
            label: v.label,
            extension: v.extension,
            sizeBytes: combinedSize,
            isApproximateSize: v.isApproximateSize || bestM4a.isApproximateSize,
            directUrl: v.directUrl,
            audioUrl: bestM4a.directUrl,
            formatSelector: v.formatSelector,
          );
        }
      }
    }

    final merged = <int, MediaFormatOption>{...videoByHeight, ...muxedByHeight};
    final sortedHeights = merged.keys.toList()..sort((a, b) => b.compareTo(a));
    final formats = <MediaFormatOption>[
      for (final h in sortedHeights) merged[h]!,
      ?bestM4a,
    ];

    // Probe Content-Length for top formats when metadata omits filesize (e.g. Instagram).
    final unknownIndices = <int>[
      for (var i = 0; i < formats.length && i < 4; i++)
        if (formats[i].sizeBytes == null) i,
    ];
    if (unknownIndices.isNotEmpty) {
      await Future.wait(unknownIndices.map((idx) async {
        final f = formats[idx];
        final probed = await _probeContentLength(f.directUrl);
        int? audioProbed;
        if (f.audioUrl != null && f.audioUrl!.isNotEmpty) {
          audioProbed = await _probeContentLength(f.audioUrl!);
        }
        if (probed != null && (f.audioUrl == null || audioProbed != null)) {
          formats[idx] = MediaFormatOption(
            label: f.label,
            extension: f.extension,
            sizeBytes: probed + (audioProbed ?? 0),
            directUrl: f.directUrl,
            audioUrl: f.audioUrl,
            formatSelector: f.formatSelector,
            cookies: f.cookies,
            referer: f.referer,
            userAgent: f.userAgent,
          );
        }
      }));
    }

    if (formats.isEmpty) {
      final fallbackUrl = (json['url'] ?? '').toString();
      if (fallbackUrl.startsWith('http')) {
        formats.add(MediaFormatOption(
          label: 'Best (${(json['ext'] ?? 'mp4').toString().toUpperCase()})',
          extension: (json['ext'] ?? 'mp4').toString(),
          sizeBytes: (json['filesize'] as num?)?.toInt(),
          directUrl: fallbackUrl,
        ));
      }
    }

    if (formats.isEmpty) {
      throw Exception('No direct streams returned.');
    }

    return MediaInspectionResult(title: title, formats: formats);
  }

  static Future<String> installOrUpdateYtDlp() async =>
      MediaToolUpdate.install(await toolsDir());

  static String _normalizeYouTubeUrl(String url, {bool allowPlaylist = false}) {
    final c = classifyYouTubeUrl(url);
    if (!c.isYouTube) return url;
    if (allowPlaylist && c.canonicalPlaylistUrl != null) {
      return c.canonicalPlaylistUrl!;
    }
    if (!allowPlaylist && c.canonicalSingleVideoUrl != null) {
      return c.canonicalSingleVideoUrl!;
    }
    return url;
  }

  static Future<MediaInspectionResult> _inspectYouTube(
    String rawUrl, {
    bool allowPlaylist = false,
  }) async {
    final c = classifyYouTubeUrl(rawUrl);
    final isPlaylist =
        allowPlaylist || c.shouldExtractPlaylistByDefault;
    final url = _normalizeYouTubeUrl(rawUrl, allowPlaylist: isPlaylist);
    final yt = YoutubeExplode();
    try {
      if (isPlaylist) {
        final listId =
            c.playlistId ?? Uri.tryParse(url)?.queryParameters['list'] ?? '';
        if (listId.isNotEmpty) {
          final htmlRes = await _fetchYouTubePlaylistViaHtml(listId);
          if (htmlRes.entries.isNotEmpty) {
            return MediaInspectionResult(
              title: htmlRes.title ?? 'YouTube Playlist',
              channelName: htmlRes.channelName,
              playlistId: listId,
              isPlaylist: true,
              playlistEntries: htmlRes.entries,
            );
          }
        }

        final playlist =
            await yt.playlists.get(url).timeout(const Duration(seconds: 12));
        final videos = await yt.playlists
            .getVideos(url)
            .toList()
            .timeout(const Duration(seconds: 20));
        var idx = 1;
        final entries = videos.map((v) {
          final rawT = v.title.trim();
          final lowerT = rawT.toLowerCase();
          final avail = lowerT == '[private video]' || lowerT == 'private video'
              ? PlaylistItemAvailability.privateVideo
              : lowerT == '[deleted video]' || lowerT == 'deleted video'
                  ? PlaylistItemAvailability.deleted
                  : (lowerT == '[unavailable video]' ||
                          lowerT == 'unavailable video')
                      ? PlaylistItemAvailability.unavailable
                      : rawT.isEmpty && v.duration == null
                          ? PlaylistItemAvailability.unknown
                          : PlaylistItemAvailability.available;
          return PlaylistEntry(
            index: idx++,
            videoId: v.id.value,
            title: v.title,
            url: v.url,
            durationSeconds: v.duration?.inSeconds,
            thumbnailUrl: v.thumbnails.mediumResUrl,
            availability: avail,
          );
        }).toList();

        return MediaInspectionResult(
          title: playlist.title,
          channelName: playlist.author,
          playlistId: playlist.id.value,
          isPlaylist: true,
          playlistEntries: entries,
        );
      }

      final videoId = VideoId(url);
      final fastVision = await _inspectYouTubeInnertubeVisionOs(videoId.value);
      if (fastVision != null) {
        return fastVision;
      }
      var videoTitle = 'youtube_${videoId.value}';
      final titleFuture = http
          .get(Uri.parse(
              'https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=${videoId.value}&format=json'))
          .timeout(const Duration(seconds: 4))
          .then((oe) {
        if (oe.statusCode == 200) {
          final oeJson = jsonDecode(_decodeUtf8(oe));
          if (oeJson is Map && oeJson['title'] != null) {
            final t = oeJson['title'].toString().trim();
            if (t.isNotEmpty) videoTitle = t;
          }
        }
      }).catchError((_) {});

      StreamManifest? manifest;
      final clientGroups = [
        [YoutubeApiClient.androidVr, YoutubeApiClient.tv],
        [YoutubeApiClient.safari],
        [YoutubeApiClient.ios, YoutubeApiClient.android],
      ];
      final race = Completer<StreamManifest?>();
      var remaining = clientGroups.length;
      for (final clients in clientGroups) {
        yt.videos.streams
            .getManifest(videoId, ytClients: clients)
            .timeout(const Duration(seconds: 6))
            .then((candidate) {
          if (!race.isCompleted &&
              (candidate.muxed.isNotEmpty || candidate.videoOnly.isNotEmpty)) {
            race.complete(candidate);
          }
        }).catchError((_) {}).whenComplete(() {
          remaining--;
          if (remaining == 0 && !race.isCompleted) {
            race.complete(null);
          }
        });
      }
      manifest = await race.future;
      if (manifest == null) {
        try {
          manifest = await yt.videos.streams
              .getManifest(videoId, ytClients: [YoutubeApiClient.mweb])
              .timeout(const Duration(seconds: 5));
        } catch (_) {}
      }
      await titleFuture;

      if (manifest == null) {
        throw Exception('Could not fetch YouTube stream manifest.');
      }

      final byHeight = <int, MediaFormatOption>{};

      // Prefer MP4 muxed streams (video + audio together).
      for (final s in manifest.muxed) {
        final h = s.videoResolution.height;
        final isMp4 = s.container.name.toLowerCase() == 'mp4';
        if (isMp4 || !byHeight.containsKey(h)) {
          byHeight[h] = MediaFormatOption(
            label: '${s.qualityLabel} Video + Audio (${s.container.name.toUpperCase()})',
            extension: s.container.name,
            sizeBytes: s.size.totalBytes,
            directUrl: s.url.toString(),
            formatSelector: 'bv*[height<=$h]+ba/b[height<=$h]',
          );
        }
      }

      // Highest-bitrate Audio-only stream (prefer M4A/MP4 over WebM).
      final audioStreams = manifest.audioOnly.toList()
        ..sort((a, b) {
          final aMp4 = a.container.name == 'mp4' ? 1 : 0;
          final bMp4 = b.container.name == 'mp4' ? 1 : 0;
          if (aMp4 != bMp4) return bMp4.compareTo(aMp4);
          return b.bitrate.compareTo(a.bitrate);
        });
      final bestAudio = audioStreams.isNotEmpty ? audioStreams.first : null;

      // Include HD video-only streams (muxed with FFmpeg on Desktop, MediaMuxer on Android).
      if (!Platform.isAndroid || byHeight.isEmpty || bestAudio != null) {
        for (final s in manifest.videoOnly) {
          final h = s.videoResolution.height;
          final isMp4 = s.container.name.toLowerCase() == 'mp4';
          if (h >= 360 && isMp4 && !byHeight.containsKey(h)) {
            byHeight[h] = MediaFormatOption(
              label: '${s.qualityLabel} (MP4)',
              extension: 'mp4',
              sizeBytes: bestAudio != null
                  ? s.size.totalBytes + bestAudio.size.totalBytes
                  : s.size.totalBytes,
              directUrl: s.url.toString(),
              audioUrl: bestAudio?.url.toString(),
              formatSelector: 'bv*[height<=$h]+ba/b[height<=$h]',
            );
          }
        }
      }

      final sortedHeights = byHeight.keys.toList()..sort((a, b) => b.compareTo(a));
      final formats = <MediaFormatOption>[
        for (final h in sortedHeights) byHeight[h]!,
      ];

      if (bestAudio != null) {
        final ext = bestAudio.container.name == 'mp4' ? 'm4a' : bestAudio.container.name;
        formats.add(MediaFormatOption(
          label: 'Audio Only (${ext.toUpperCase()})',
          extension: ext,
          sizeBytes: bestAudio.size.totalBytes,
          directUrl: bestAudio.url.toString(),
          formatSelector: 'ba/b',
        ));
      }

      if (formats.isEmpty) {
        throw Exception('No downloadable streams found for this YouTube video.');
      }

      return MediaInspectionResult(title: videoTitle, formats: formats);
    } finally {
      yt.close();
    }
  }

  /// Resolves a single YouTube video URL to its best matching direct stream URL
  /// for the chosen [maxHeight] or [audioOnly] (used when batch-downloading playlists).
  static Future<MediaFormatOption?> resolveBestYouTubeStream(
    String videoUrl, {
    int maxHeight = 720,
    bool audioOnly = false,
  }) async {
    final res = await _inspectYouTube(videoUrl);
    if (res.formats.isEmpty) return null;
    if (audioOnly) {
      return res.formats.last;
    }
    return atOrBelowHeight(res.formats, maxHeight);
  }

  static MediaFormatOption? selectForPlan(
    Iterable<MediaFormatOption> formats, String selector, {bool audio = false}
  ) {
    bool audioOnly(MediaFormatOption f) =>
        {'mp3', 'm4a', 'opus', 'aac'}.contains(f.extension.toLowerCase()) ||
        f.label.toLowerCase().contains('audio only');
    if (audio || selector.startsWith('bestaudio')) {
      return formats.where(audioOnly).firstOrNull;
    }
    final video = formats.where((f) => !audioOnly(f)).toList();
    final cap = RegExp(r'height<=(\d+)').firstMatch(selector);
    if (cap != null) return atOrBelowHeight(video, int.parse(cap.group(1)!));
    if (selector.contains('bv') || selector.contains('best')) {
      return atOrBelowHeight(video, 100000) ?? video.firstOrNull;
    }
    return null;
  }

  static MediaFormatOption? atOrBelowHeight(List<MediaFormatOption> formats, int ceiling) {
    MediaFormatOption? best;
    var height = 0;
    for (final format in formats) {
      final h = int.tryParse(RegExp(r'(\d+)p').firstMatch(format.label)?.group(1) ?? '') ?? 0;
      if (h > height && h <= ceiling) {
        best = format;
        height = h;
      }
    }
    return best;
  }

  static Future<MediaInspectionResult> _inspectTikTok(String url) async {
    final apiUri = Uri.parse(
        'https://www.tikwm.com/api/?url=${Uri.encodeComponent(url)}&hd=1');
    final resp = await http.get(apiUri).timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) {
      throw HttpException('TikTok resolver returned HTTP ${resp.statusCode}');
    }
    final decoded = jsonDecode(_decodeUtf8(resp));
    if (decoded is! Map<String, dynamic> || decoded['data'] is! Map) {
      throw Exception('Could not extract TikTok video.');
    }
    final data = decoded['data'] as Map<String, dynamic>;
    final rawTitle = (data['title'] ?? '').toString().trim();
    final videoId = (data['id'] ?? '').toString().trim();
    final sanitized = rawTitle.isEmpty ? '' : sanitizeTitle(rawTitle);
    final title = (sanitized.isNotEmpty && sanitized != 'video')
        ? rawTitle
        : (videoId.isNotEmpty
            ? 'tiktok_$videoId'
            : 'tiktok_${DateTime.now().millisecondsSinceEpoch}');
    final formats = <MediaFormatOption>[];

    Future<void> addIfValid(String label, String ext, dynamic rawUrl, dynamic sizeHint) async {
      var u = rawUrl?.toString().trim() ?? '';
      if (u.startsWith('/')) {
        u = 'https://www.tikwm.com$u';
      }
      if (!u.startsWith('http')) return;
      var size = (sizeHint is num) ? sizeHint.toInt() : null;
      size ??= await _probeContentLength(u);
      formats.add(MediaFormatOption(
        label: label,
        extension: ext,
        sizeBytes: size,
        directUrl: u,
      ));
    }

    await addIfValid('HD No-Watermark (MP4)', 'mp4', data['hdplay'], data['hd_size']);
    await addIfValid('Standard No-Watermark (MP4)', 'mp4', data['play'], data['size']);
    await addIfValid('Audio Only (MP3)', 'mp3', data['music'], null);

    if (formats.isEmpty) {
      throw Exception('No TikTok media streams found.');
    }

    return MediaInspectionResult(title: title, formats: formats);
  }

  static String _decodeHtmlEntities(String input) {
    var s = input
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>');
    s = s.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
      final code = int.tryParse(m.group(1)!, radix: 16);
      return code != null ? String.fromCharCode(code) : m.group(0)!;
    });
    s = s.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
      final code = int.tryParse(m.group(1)!);
      return code != null ? String.fromCharCode(code) : m.group(0)!;
    });
    return s;
  }

  static Future<MediaInspectionResult> _inspectTwitter(String url) async {
    final m = RegExp(
      r'(?:x\.com|twitter\.com)/([^/]+)/status/(\d+)',
      caseSensitive: false,
    ).firstMatch(url);
    final idOnly = RegExp(r'/status/(\d+)').firstMatch(url)?.group(1);
    final user = m?.group(1) ?? 'i';
    final id = m?.group(2) ?? idOnly;
    if (id == null) {
      return _inspectGenericSocial(url);
    }

    final formats = <MediaFormatOption>[];
    var title = 'x_video_$id';

    // 1. Try FxTwitter API (public, no login required)
    try {
      final resp = await http
          .get(
            Uri.parse('https://api.fxtwitter.com/$user/status/$id'),
            headers: {'User-Agent': 'PakDownloadManager/1.2'},
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode == 200) {
        final json = jsonDecode(_decodeUtf8(resp));
        if (json is Map && json['tweet'] is Map) {
          final tweet = json['tweet'] as Map;
          final text = (tweet['text'] ?? '').toString().trim();
          if (text.isNotEmpty) {
            title = text.length > 70 ? text.substring(0, 70) : text;
          }
          final media = tweet['media'];
          final videos = (media is Map ? media['videos'] : null) as List? ?? [];
          for (final v in videos.whereType<Map>()) {
            final vUrl = (v['url'] ?? '').toString();
            if (vUrl.startsWith('http')) {
              final w = v['width'];
              final h = v['height'];
              final size = await _probeContentLength(vUrl);
              formats.add(MediaFormatOption(
                label: (w != null && h != null)
                    ? 'HD Video (${w}x$h MP4)'
                    : 'Video (MP4)',
                extension: 'mp4',
                sizeBytes: size,
                directUrl: vUrl,
              ));
            }
          }
        }
      }
    } catch (_) {}

    // 2. Fallback to VxTwitter API
    if (formats.isEmpty) {
      try {
        final resp = await http
            .get(
              Uri.parse('https://api.vxtwitter.com/$user/status/$id'),
              headers: {'User-Agent': 'PakDownloadManager/1.2'},
            )
            .timeout(const Duration(seconds: 15));
        if (resp.statusCode == 200) {
          final json = jsonDecode(_decodeUtf8(resp));
          if (json is Map) {
            final text = (json['text'] ?? '').toString().trim();
            if (text.isNotEmpty) {
              title = text.length > 70 ? text.substring(0, 70) : text;
            }
            final mediaExt = (json['media_extended'] as List?) ?? [];
            for (final mItem in mediaExt.whereType<Map>()) {
              final vUrl = (mItem['url'] ?? '').toString();
              if (vUrl.startsWith('http') &&
                  (mItem['type'] == 'video' || vUrl.contains('.mp4'))) {
                final size = await _probeContentLength(vUrl);
                formats.add(MediaFormatOption(
                  label: 'Video (MP4)',
                  extension: 'mp4',
                  sizeBytes: size,
                  directUrl: vUrl,
                ));
              }
            }
          }
        }
      } catch (_) {}
    }

    if (formats.isNotEmpty) {
      return MediaInspectionResult(title: title, formats: formats);
    }
    return _inspectGenericSocial(url);
  }

  static Future<MediaInspectionResult> _inspectInstagram(
    String url, {
    String? cookies,
  }) async {
    final code = RegExp(
      r'instagram\.com/(?:reel|reels|p|tv)/([a-zA-Z0-9_-]+)',
      caseSensitive: false,
    ).firstMatch(url)?.group(1);

    if (code != null) {
      // 0. If active browser session cookies are available (e.g. Chrome/Edge),
      //    query Instagram's authenticated media info API first so age-gated &
      //    followers-only Reels download in 1 click without logging in again.
      if (cookies != null && cookies.contains('sessionid=')) {
        try {
          final authed = await _inspectInstagramAuthenticated(code, cookies);
          if (authed != null) return authed;
        } catch (_) {}
      }

      // 1. Live-proven 3-step Instagram Polaris GraphQL session flow (no login needed)
      bool isGated = false;
      try {
        final polaris = await _inspectInstagramPolaris(code);
        if (polaris.result != null) return polaris.result!;
        isGated = polaris.gated;
      } catch (_) {}

      if (isGated) {
        if (Platform.isWindows) {
          throw Exception(
            'This Instagram Reel is age-gated or private. Open it while logged into Instagram in Chrome/Edge and click "Download with Pak".',
          );
        }
        throw Exception(
          'This Instagram Reel is age-gated or private. Tap "Open in Built-in Browser" below, sign in once, and tap Capture Video.',
        );
      }

      // 2. Try mobile ?__a=1&__d=dis endpoint
      try {
        final a1Resp = await http
            .get(
              Uri.parse('https://www.instagram.com/p/$code/?__a=1&__d=dis'),
              headers: {
                'User-Agent':
                    'Instagram 275.0.0.27.98 Android (33/13; 420dpi; 1080x2400; samsung; SM-S918B)',
                'X-IG-App-ID': '936619743392459',
              },
            )
            .timeout(const Duration(seconds: 8));
        if (a1Resp.statusCode == 200) {
          final vMatch = RegExp(
            r'"url"\s*:\s*"(https:[^"]+\.mp4[^"]*)"',
          ).firstMatch(_decodeUtf8(a1Resp));
          if (vMatch != null) {
            final vUrl = vMatch
                .group(1)!
                .replaceAll(r'\/', '/')
                .replaceAll(r'\u0026', '&');
            final size = await _probeContentLength(vUrl);
            return MediaInspectionResult(
              title: 'instagram_$code',
              formats: [
                MediaFormatOption(
                  label: 'HD Reel / Video (MP4)',
                  extension: 'mp4',
                  sizeBytes: size,
                  directUrl: vUrl,
                ),
              ],
            );
          }
        }
      } catch (_) {}
      // 3. Try Instagram mobile media info API using deterministic shortcode -> mediaId
      try {
        final mediaId = _instagramShortcodeToMediaId(code);
        if (mediaId != null) {
          final infoResp = await http
              .get(
                Uri.parse('https://i.instagram.com/api/v1/media/$mediaId/info/'),
                headers: {
                  'User-Agent':
                      'Instagram 275.0.0.27.98 Android (33/13; 420dpi; 1080x2400; samsung; SM-S918B)',
                  'X-IG-App-ID': '936619743392459',
                },
              )
              .timeout(const Duration(seconds: 12));
          if (infoResp.statusCode == 200) {
            final vMatch = RegExp(
              r'"url"\s*:\s*"(https:[^"]+\.mp4[^"]*)"',
            ).firstMatch(_decodeUtf8(infoResp));
            if (vMatch != null) {
              final vUrl = vMatch
                  .group(1)!
                  .replaceAll(r'\/', '/')
                  .replaceAll(r'\u0026', '&');
              final size = await _probeContentLength(vUrl);
              return MediaInspectionResult(
                title: 'instagram_$code',
                formats: [
                  MediaFormatOption(
                    label: 'HD Reel / Video (MP4)',
                    extension: 'mp4',
                    sizeBytes: size,
                    directUrl: vUrl,
                  ),
                ],
              );
            }
          }
        }
      } catch (_) {}

      // 4. Try ddinstagram / kkinstagram public proxy fallbacks
      for (final proxyUrl in [
        'https://www.ddinstagram.com/reel/$code/',
        'https://www.kkinstagram.com/reel/$code/',
      ]) {
        try {
          final ddResp = await http
              .get(
                Uri.parse(proxyUrl),
                headers: {'User-Agent': 'TelegramBot (like TwitterBot)'},
              )
              .timeout(const Duration(seconds: 5));
          if (ddResp.statusCode == 200) {
            final ogVid = RegExp(
              r'''<meta[^>]+property=["']og:video(?::secure_url)?["'][^>]+content=["']([^"']+)["']''',
              caseSensitive: false,
            ).firstMatch(_decodeUtf8(ddResp))?.group(1);
            if (ogVid != null && ogVid.startsWith('http')) {
              final cleanVid = ogVid.replaceAll('&amp;', '&');
              final size = await _probeContentLength(cleanVid);
              return MediaInspectionResult(
                title: 'instagram_$code',
                formats: [
                  MediaFormatOption(
                    label: 'HD Reel / Video (MP4)',
                    extension: 'mp4',
                    sizeBytes: size,
                    directUrl: cleanVid,
                  ),
                ],
              );
            }
          }
        } catch (_) {}
      }
    }

    return _inspectGenericSocial(url);
  }

  static String? _instagramShortcodeToMediaId(String shortcode) {
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    var id = BigInt.zero;
    for (var i = 0; i < shortcode.length; i++) {
      final idx = alphabet.indexOf(shortcode[i]);
      if (idx < 0) return null;
      id = id * BigInt.from(64) + BigInt.from(idx);
    }
    return id.toString();
  }

  static Future<MediaInspectionResult> _inspectSnapchat(String url) async {
    try {
      final resp = await http.get(
        Uri.parse(url),
        headers: {
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
        },
      ).timeout(const Duration(seconds: 15));

      if (resp.statusCode == 200) {
        final nextData = RegExp(
          r'<script[^>]+id="__NEXT_DATA__"[^>]*>(.*?)</script>',
          dotAll: true,
        ).firstMatch(_decodeUtf8(resp))?.group(1);

        if (nextData != null) {
          // Prefer raw unwatermarked boltMediaUrl / cf-st.sc-cdn.net stream (avoid composite/share/watermark)
          final boltMatches = RegExp(
            r'"(boltMediaUrl|mediaUrl)"\s*:\s*"(https:[^"]+sc-cdn\.net[^"]+)"',
          ).allMatches(nextData);
          String? bestClean;
          for (final m in boltMatches) {
            final key = m.group(1) ?? '';
            final candidate = m
                .group(2)!
                .replaceAll(r'\/', '/')
                .replaceAll(r'\u0026', '&');
            final lower = candidate.toLowerCase();
            if (lower.contains('composite') || lower.contains('watermark')) {
              continue;
            }
            if (key == 'boltMediaUrl' || bestClean == null) {
              bestClean = candidate;
              if (key == 'boltMediaUrl') break;
            }
          }
          if (bestClean != null) {
            final size = await _probeContentLength(bestClean);
            return MediaInspectionResult(
              title: 'snapchat_video',
              formats: [
                MediaFormatOption(
                  label: 'Clean Video (MP4)',
                  extension: 'mp4',
                  sizeBytes: size,
                  directUrl: bestClean,
                ),
              ],
            );
          }
        }
      }
    } catch (_) {}
    return _inspectGenericSocial(url);
  }

  static String _decodeUtf8(http.Response r) =>
      utf8.decode(r.bodyBytes, allowMalformed: true);

  static String _codecLabel(String mimeOrCodec) {
    final l = mimeOrCodec.toLowerCase();
    if (l.contains('avc1') || l.contains('h264')) return 'H.264';
    if (l.contains('vp09') || l.contains('vp9')) return 'VP9';
    if (l.contains('av01') || l.contains('av1')) return 'AV1';
    if (l.contains('mp4a') || l.contains('aac')) return 'AAC';
    if (l.contains('opus')) return 'Opus';
    return '';
  }

  static Future<MediaInspectionResult?> _inspectInstagramAuthenticated(
    String code,
    String cookieHeader,
  ) async {
    final mediaId = _instagramShortcodeToMediaId(code);
    if (mediaId == null) return null;

    const ua =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
    final csrf = RegExp(r'(?:^|;\s*)csrftoken=([^;]+)')
        .firstMatch(cookieHeader)
        ?.group(1);

    final headers = <String, String>{
      'User-Agent': ua,
      'Cookie': cookieHeader,
      'X-IG-App-ID': '936619743392459',
      'X-ASBD-ID': '359341',
      'X-Requested-With': 'XMLHttpRequest',
      'Origin': 'https://www.instagram.com',
      'Referer': 'https://www.instagram.com/reels/$code/',
      'Accept': '*/*',
      if (csrf != null && csrf.isNotEmpty) 'X-CSRFToken': csrf,
    };

    for (final endpoint in [
      'https://www.instagram.com/api/v1/media/$mediaId/info/',
      'https://i.instagram.com/api/v1/media/$mediaId/info/',
    ]) {
      try {
        final resp = await http
            .get(Uri.parse(endpoint), headers: headers)
            .timeout(const Duration(seconds: 12));
        if (resp.statusCode != 200) continue;
        final body = _decodeUtf8(resp);
        if (!body.trimLeft().startsWith('{')) continue;
        final j = jsonDecode(body);
        if (j is! Map<String, dynamic>) continue;
        final items = j['items'];
        if (items is! List || items.isEmpty) continue;
        final first = items.first;
        if (first is! Map<String, dynamic>) continue;

        final vvs = <dynamic>[
          ...?((first['video_versions'] as List?)),
        ];
        if (vvs.isEmpty && first['carousel_media'] is List) {
          for (final cm in (first['carousel_media'] as List).whereType<Map>()) {
            if (cm['video_versions'] is List) {
              vvs.addAll(cm['video_versions'] as List);
            }
          }
        }
        if (vvs.isEmpty) continue;

        final owner = (first['user']?['username'] ?? '').toString().trim();
        final title = owner.isNotEmpty ? 'Video by $owner' : 'instagram_$code';

        final seenUrls = <String>{};
        final rawOpts = <({String label, String url})>[];
        for (final v in vvs.whereType<Map<String, dynamic>>()) {
          final u = (v['url'] ?? '').toString().trim();
          if (!u.startsWith('http') || !seenUrls.add(u)) continue;
          final w = (v['width'] as num?)?.toInt() ?? 0;
          final h = (v['height'] as num?)?.toInt() ?? 0;
          final label = (w > 0 && h > 0)
              ? '${h}p Video + Audio (${w}x$h MP4)'
              : 'HD Reel Video + Audio (MP4)';
          rawOpts.add((label: label, url: u));
          if (rawOpts.length >= 3) break;
        }
        if (rawOpts.isEmpty) continue;

        final sizes = await Future.wait(
          rawOpts.map((o) => _probeContentLength(o.url)),
        );
        final formats = <MediaFormatOption>[
          for (var i = 0; i < rawOpts.length; i++)
            MediaFormatOption(
              label: rawOpts[i].label,
              extension: 'mp4',
              sizeBytes: sizes[i],
              directUrl: rawOpts[i].url,
              userAgent: ua,
            ),
        ];
        return MediaInspectionResult(title: title, formats: formats);
      } catch (_) {}
    }
    return null;
  }

  static Future<({MediaInspectionResult? result, bool gated})>
      _inspectInstagramPolaris(
    String code,
  ) async {
    final mediaId = _instagramShortcodeToMediaId(code);
    if (mediaId == null) return (result: null, gated: false);

    const ua =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
    const appId = '936619743392459';
    final cookies = <String, String>{};
    final client = HttpClient()
      ..userAgent = ua
      ..connectionTimeout = const Duration(seconds: 10);

    void absorb(HttpClientResponse r) {
      for (final c in r.cookies) {
        cookies[c.name] = c.value;
      }
    }

    String cookieHeader() =>
        cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');

    bool gated = false;
    try {
      // Step 0: Establish anonymous session + real LSD token
      final req0 = await client
          .getUrl(Uri.parse('https://www.instagram.com/'))
          .timeout(const Duration(seconds: 10));
      req0.headers.set(
        'Accept',
        'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
      );
      req0.headers.set('Accept-Language', 'en-US,en;q=0.9');
      final res0 = await req0.close().timeout(const Duration(seconds: 10));
      absorb(res0);
      final html0 = await utf8.decoder.bind(res0).join();
      final lsd = (RegExp(r'\["LSD",\[\],\{"token":"([^"]+)"')
                  .firstMatch(html0) ??
              RegExp(r'"l":"([^"]+)"').firstMatch(html0))
          ?.group(1);
      if (lsd == null || lsd.isEmpty) return (result: null, gated: false);

      // Step 1: Accessibility check & fresh csrftoken
      final req1 = await client
          .getUrl(Uri.parse(
              'https://www.instagram.com/api/v1/web/get_ruling_for_content/?content_type=MEDIA&target_id=$mediaId'))
          .timeout(const Duration(seconds: 10));
      req1.headers.set('X-IG-App-ID', appId);
      req1.headers.set('X-ASBD-ID', '359341');
      req1.headers.set('X-IG-WWW-Claim', '0');
      req1.headers.set('Origin', 'https://www.instagram.com');
      req1.headers.set('Referer', 'https://www.instagram.com/');
      req1.headers.set('Cookie', cookieHeader());
      final res1 = await req1.close().timeout(const Duration(seconds: 10));
      absorb(res1);
      final rulingBody = await utf8.decoder.bind(res1).join();
      if (rulingBody.trimLeft().startsWith('{')) {
        try {
          final ruling = jsonDecode(rulingBody);
          if (ruling is Map<String, dynamic> &&
              ruling['gating_type_thrift'] != null) {
            gated = true;
            return (result: null, gated: true);
          }
        } catch (_) {}
      }

      // Step 2: PolarisLoggedOutDesktopWWWPostRootContentQuery
      final req2 = await client
          .postUrl(Uri.parse('https://www.instagram.com/api/graphql'))
          .timeout(const Duration(seconds: 10));
      req2.headers.set('Content-Type', 'application/x-www-form-urlencoded');
      req2.headers.set('X-IG-App-ID', appId);
      req2.headers.set('X-ASBD-ID', '359341');
      req2.headers.set('X-IG-WWW-Claim', '0');
      req2.headers.set('Origin', 'https://www.instagram.com');
      req2.headers.set('Referer', 'https://www.instagram.com/reels/$code/');
      req2.headers.set(
        'X-FB-Friendly-Name',
        'PolarisLoggedOutDesktopWWWPostRootContentQuery',
      );
      req2.headers.set('X-FB-LSD', lsd);
      req2.headers.set('X-Requested-With', 'XMLHttpRequest');
      req2.headers.set('Sec-Fetch-Site', 'same-origin');
      req2.headers.set('Sec-Fetch-Mode', 'cors');
      req2.headers.set('Sec-Fetch-Dest', 'empty');
      if (cookies['csrftoken'] != null) {
        req2.headers.set('X-CSRFToken', cookies['csrftoken']!);
      }
      req2.headers.set('Cookie', cookieHeader());
      req2.write(Uri(queryParameters: {
        'lsd': lsd,
        'fb_api_caller_class': 'RelayModern',
        'fb_api_req_friendly_name':
            'PolarisLoggedOutDesktopWWWPostRootContentQuery',
        'server_timestamps': 'true',
        'variables': jsonEncode({'media_id': mediaId}),
        'doc_id': '27130156389949648',
      }).query);
      final res2 = await req2.close().timeout(const Duration(seconds: 12));
      if (res2.statusCode != 200) return (result: null, gated: gated);
      final body2 = await utf8.decoder.bind(res2).join();
      if (!body2.trimLeft().startsWith('{')) return (result: null, gated: gated);

      final j2 = jsonDecode(body2);
      if (j2 is! Map<String, dynamic>) return (result: null, gated: gated);
      final prod = j2['data']?['xig_polaris_media']?['if_not_gated_logged_out'];
      if (prod is! Map<String, dynamic>) return (result: null, gated: gated);

      final vvs = (prod['video_versions'] as List?) ?? const [];
      if (vvs.isEmpty) return (result: null, gated: gated);

      final owner = (prod['user']?['username'] ??
              prod['owner']?['username'] ??
              '')
          .toString()
          .trim();
      final title = owner.isNotEmpty ? 'Video by $owner' : 'instagram_$code';

      final seenUrls = <String>{};
      final rawOpts = <({String label, String url})>[];
      for (final v in vvs.whereType<Map<String, dynamic>>()) {
        final u = (v['url'] ?? '').toString().trim();
        if (!u.startsWith('http') || !seenUrls.add(u)) continue;
        final w = (v['width'] as num?)?.toInt() ?? 0;
        final h = (v['height'] as num?)?.toInt() ?? 0;
        final label = (w > 0 && h > 0)
            ? '${h}p Video + Audio (${w}x$h MP4)'
            : 'HD Reel Video + Audio (MP4)';
        rawOpts.add((label: label, url: u));
        if (rawOpts.length >= 3) break;
      }
      if (rawOpts.isEmpty) return (result: null, gated: gated);

      final sizes = await Future.wait(
        rawOpts.map((o) => _probeContentLength(o.url)),
      );
      final formats = <MediaFormatOption>[
        for (var i = 0; i < rawOpts.length; i++)
          MediaFormatOption(
            label: rawOpts[i].label,
            extension: 'mp4',
            sizeBytes: sizes[i],
            directUrl: rawOpts[i].url,
            userAgent: ua,
          ),
      ];
      return (
        result: MediaInspectionResult(title: title, formats: formats),
        gated: false,
      );
    } finally {
      client.close(force: true);
    }
  }

  static String? _ytVisitorData;
  static DateTime? _ytVisitorDataAt;

  static Future<String?> _getYouTubeVisitorData(String ua) async {
    if (_ytVisitorData != null &&
        _ytVisitorDataAt != null &&
        DateTime.now().difference(_ytVisitorDataAt!) <
            const Duration(minutes: 30)) {
      return _ytVisitorData;
    }
    try {
      final sw = await http
          .get(
            Uri.parse('https://www.youtube.com/sw.js_data'),
            headers: {'User-Agent': ua},
          )
          .timeout(const Duration(seconds: 5));
      final m = RegExp(r'"(Cg[a-zA-Z0-9_%-]{10,})"')
          .firstMatch(_decodeUtf8(sw));
      if (m != null) {
        _ytVisitorData = m.group(1);
        _ytVisitorDataAt = DateTime.now();
      }
    } catch (_) {}
    return _ytVisitorData;
  }

  static Future<MediaInspectionResult?> _inspectYouTubeInnertubeVisionOs(
    String videoId,
  ) async {
    const visionUa =
        'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15';
    try {
      final visitorData = await _getYouTubeVisitorData(visionUa);
      final resp = await http
          .post(
            Uri.parse(
                'https://www.youtube.com/youtubei/v1/player?prettyPrint=false'),
            headers: {
              'Content-Type': 'application/json',
              'User-Agent': visionUa,
              'X-YouTube-Client-Name': '101',
              'X-YouTube-Client-Version': '1.02',
              'X-Goog-Visitor-Id': ?visitorData,
            },
            body: jsonEncode({
              'videoId': videoId,
              'context': {
                'client': {
                  'clientName': 'VISIONOS',
                  'clientVersion': '1.02',
                  'deviceMake': 'Apple',
                  'deviceModel': 'RealityDevice17,1',
                  'osName': 'visionOS',
                  'osVersion': '26.5.23O471',
                  'hl': 'en',
                  'gl': 'US',
                  'visitorData': ?visitorData,
                }
              },
              'contentCheckOk': true,
              'racyCheckOk': true,
            }),
          )
          .timeout(const Duration(seconds: 7));
      if (resp.statusCode != 200) return null;
      final j = jsonDecode(_decodeUtf8(resp));
      if (j is! Map<String, dynamic>) return null;
      if (j['playabilityStatus']?['status'] != 'OK') return null;

      final title =
          (j['videoDetails']?['title'] ?? 'youtube_$videoId').toString().trim();
      final durationSec =
          int.tryParse((j['videoDetails']?['lengthSeconds'] ?? '').toString()) ??
              0;
      final sd = j['streamingData'] as Map<String, dynamic>?;
      if (sd == null) return null;

      final afmts = (sd['adaptiveFormats'] as List?) ?? const [];
      final mfmts = (sd['formats'] as List?) ?? const [];
      final hlsManifestUrl = (sd['hlsManifestUrl'] ?? '').toString().trim();

      // On Android, YouTube GVS allows Range bytes=0-0 (HTTP 206) on adaptiveFormats
      // but blocks bytes past ~4 MB with HTTP 403. VISIONOS HLS (H.264 MPEG-TS +
      // 128kbps AAC) returns HTTP 200 on every segment (first, mid, last) with zero 403!
      if (Platform.isAndroid && hlsManifestUrl.startsWith('http')) {
        final hlsRes = await _parseVisionOsHlsManifest(
          hlsManifestUrl,
          title: title.isNotEmpty ? title : 'youtube_$videoId',
          durationSec: durationSec,
          ua: visionUa,
        );
        if (hlsRes != null && hlsRes.formats.isNotEmpty) {
          return hlsRes;
        }
      }

      // Prefer itag=140 (128kbps AAC-LC mp4a.40.2) and default/original audio track.
      MediaFormatOption? bestAudio;
      int? bestAudioSize;
      int bestAudioScore = -1;
      for (final f in afmts.whereType<Map<String, dynamic>>()) {
        final mime = (f['mimeType'] ?? '').toString().toLowerCase();
        final u = (f['url'] ?? '').toString();
        if (!u.startsWith('http') || !mime.startsWith('audio/')) continue;
        final itag = (f['itag'] as num?)?.toInt() ?? 0;
        final isM4a = mime.contains('mp4');
        final isAacLc = mime.contains('mp4a.40.2') || itag == 140;
        final track = f['audioTrack'];
        final isDefault = track == null ||
            (track is Map && track['audioIsDefault'] == true);
        final bitrate = (f['bitrate'] as num?)?.toInt() ?? 0;
        final score = (isAacLc ? 1000 : (isM4a ? 500 : 100)) +
            (isDefault ? 200 : 0) +
            (bitrate ~/ 1000).clamp(0, 199);
        if (score > bestAudioScore) {
          bestAudioScore = score;
          final size = int.tryParse((f['contentLength'] ?? '').toString());
          bestAudioSize = size;
          final ext = isM4a ? 'm4a' : 'webm';
          final codec = _codecLabel(mime);
          bestAudio = MediaFormatOption(
            label:
                'Audio Only ${codec.isNotEmpty ? "$codec " : ""}(${ext.toUpperCase()})',
            extension: ext,
            sizeBytes: size,
            directUrl: u,
            formatSelector: 'ba/b',
            userAgent: visionUa,
          );
        }
      }

      final byHeight = <int, MediaFormatOption>{};
      final codecRankByHeight = <int, int>{}; // 3 = muxed, 2 = avc1 H.264, 1 = other mp4, 0 = webm
      for (final f in mfmts.whereType<Map<String, dynamic>>()) {
        final u = (f['url'] ?? '').toString();
        final w = (f['width'] as num?)?.toInt() ?? 0;
        final rawH = (f['height'] as num?)?.toInt() ?? 0;
        final h = (w > 0 && rawH > 0 && rawH > w) ? w : rawH;
        if (!u.startsWith('http') || h <= 0) continue;
        final mime = (f['mimeType'] ?? '').toString();
        final codec = _codecLabel(mime);
        final size = int.tryParse((f['contentLength'] ?? '').toString());
        byHeight[h] = MediaFormatOption(
          label:
              '${h}p ${codec.isNotEmpty ? "$codec " : ""}Video + Audio (MP4)',
          extension: 'mp4',
          sizeBytes: size,
          directUrl: u,
          formatSelector: 'bv*[height<=$h]+ba/b[height<=$h]',
          userAgent: visionUa,
        );
        codecRankByHeight[h] = 3;
      }

      for (final f in afmts.whereType<Map<String, dynamic>>()) {
        final mime = (f['mimeType'] ?? '').toString().toLowerCase();
        final u = (f['url'] ?? '').toString();
        final w = (f['width'] as num?)?.toInt() ?? 0;
        final rawH = (f['height'] as num?)?.toInt() ?? 0;
        final h = (w > 0 && rawH > 0 && rawH > w) ? w : rawH;
        if (!u.startsWith('http') || !mime.startsWith('video/') || h < 360) {
          continue;
        }
        final isMp4 = mime.contains('mp4');
        final isAvc1 = mime.contains('avc1');
        // On Android, MediaMuxer requires H.264 (avc1) for MP4 container muxing.
        if (Platform.isAndroid && !isAvc1) continue;
        final rank = isAvc1 ? 2 : (isMp4 ? 1 : 0);
        final prevRank = codecRankByHeight[h] ?? -1;
        if (rank <= prevRank) continue;

        final size = int.tryParse((f['contentLength'] ?? '').toString());
        final codec = _codecLabel(mime);
        byHeight[h] = MediaFormatOption(
          label: '${h}p ${codec.isNotEmpty ? "$codec " : ""}(MP4)',
          extension: 'mp4',
          sizeBytes: size != null && bestAudioSize != null
              ? size + bestAudioSize
              : size,
          directUrl: u,
          audioUrl: bestAudio?.directUrl,
          formatSelector: 'bv*[height<=$h]+ba/b[height<=$h]',
          userAgent: visionUa,
        );
        codecRankByHeight[h] = rank;
      }

      final heights = byHeight.keys.toList()..sort((a, b) => b.compareTo(a));
      final formats = <MediaFormatOption>[
        for (final h in heights) byHeight[h]!,
        ?bestAudio,
      ];

      // Probe the top direct stream with a 1-byte Range request (~80ms).
      // Music/VEVO/PO-Token-gated videos return HTTP 403 on adaptiveFormats
      // but return HTTP 200 on VISIONOS hlsManifestUrl with H.264 + AAC!
      if (formats.isNotEmpty && hlsManifestUrl.startsWith('http')) {
        bool directWorks = true;
        final probeClient = http.Client();
        try {
          final probeReq = http.Request('GET', Uri.parse(formats.first.directUrl))
            ..headers['User-Agent'] = visionUa
            ..headers['Range'] = 'bytes=0-0';
          final probeRes = await probeClient
              .send(probeReq)
              .timeout(const Duration(seconds: 4));
          await probeRes.stream.drain<void>();
          if (probeRes.statusCode == 403 || probeRes.statusCode >= 400) {
            directWorks = false;
          }
        } catch (_) {
          directWorks = false;
        } finally {
          probeClient.close();
        }

        if (!directWorks) {
          final hlsRes = await _parseVisionOsHlsManifest(
            hlsManifestUrl,
            title: title.isNotEmpty ? title : 'youtube_$videoId',
            durationSec: durationSec,
            ua: visionUa,
          );
          if (hlsRes != null && hlsRes.formats.isNotEmpty) {
            return hlsRes;
          }
        }
      }

      if (formats.isEmpty && hlsManifestUrl.startsWith('http')) {
        return await _parseVisionOsHlsManifest(
          hlsManifestUrl,
          title: title.isNotEmpty ? title : 'youtube_$videoId',
          durationSec: durationSec,
          ua: visionUa,
        );
      }

      if (formats.isEmpty) return null;
      return MediaInspectionResult(
        title: title.isNotEmpty ? title : 'youtube_$videoId',
        formats: formats,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<MediaInspectionResult?> _parseVisionOsHlsManifest(
    String manifestUrl, {
    required String title,
    required int durationSec,
    required String ua,
  }) async {
    try {
      final resp = await http
          .get(Uri.parse(manifestUrl), headers: {'User-Agent': ua})
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) return null;
      final lines = _decodeUtf8(resp)
          .split(RegExp(r'\r?\n'))
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();

      final audioByGroup = <String, String>{};
      final audioSizeByGroup = <String, int?>{};
      for (final line in lines) {
        if (!line.startsWith('#EXT-X-MEDIA:') || !line.contains('TYPE=AUDIO')) {
          continue;
        }
        final gid = RegExp(r'GROUP-ID="([^"]+)"').firstMatch(line)?.group(1);
        final uri = RegExp(r'URI="([^"]+)"').firstMatch(line)?.group(1);
        if (gid == null || uri == null || !uri.startsWith('http')) continue;
        final isDefault = line.contains('DEFAULT=YES');
        if (!audioByGroup.containsKey(gid) || isDefault) {
          audioByGroup[gid] = uri;
          final clen = RegExp(r'clen(?:%3D|=)(\d+)')
              .firstMatch(uri)
              ?.group(1);
          audioSizeByGroup[gid] = clen != null ? int.tryParse(clen) : null;
        }
      }

      final preferredAudioGroup = audioByGroup.containsKey('234')
          ? '234'
          : (audioByGroup.isNotEmpty ? audioByGroup.keys.first : null);
      final preferredAudioUrl =
          preferredAudioGroup != null ? audioByGroup[preferredAudioGroup] : null;
      final preferredAudioSize = preferredAudioGroup != null
          ? audioSizeByGroup[preferredAudioGroup]
          : null;

      final byHeight = <int, MediaFormatOption>{};
      final scoreByHeight = <int, int>{};
      for (var i = 0; i < lines.length - 1; i++) {
        final line = lines[i];
        if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
        final streamUrl = lines[i + 1];
        if (!streamUrl.startsWith('http')) continue;

        final codecs =
            RegExp(r'CODECS="([^"]+)"').firstMatch(line)?.group(1) ?? '';
        final isAvc1 = codecs.toLowerCase().contains('avc1');
        if (!isAvc1) continue; // H.264 MPEG-TS works cleanly on Android MediaMuxer

        final resM = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(line);
        if (resM == null) continue;
        final w = int.tryParse(resM.group(1)!) ?? 0;
        final rawH = int.tryParse(resM.group(2)!) ?? 0;
        final h = (w > 0 && rawH > 0 && rawH > w) ? w : rawH;
        if (h < 240) continue;

        final audioGid =
            RegExp(r'AUDIO="([^"]+)"').firstMatch(line)?.group(1);
        final bw = int.tryParse(
                RegExp(r'BANDWIDTH=(\d+)').firstMatch(line)?.group(1) ?? '') ??
            0;
        final isHighAudio = audioGid == '234';
        final score = (isHighAudio ? 100 : 10) + (bw > 0 ? 1 : 0);
        if (score <= (scoreByHeight[h] ?? -1)) continue;

        final matchedAudio = (audioGid != null ? audioByGroup[audioGid] : null) ??
            preferredAudioUrl;
        final estBytes = (bw > 0 && durationSec > 0)
            ? ((bw / 8) * durationSec).round()
            : null;
        byHeight[h] = MediaFormatOption(
          label: '${h}p H.264 (MP4)',
          extension: 'mp4',
          sizeBytes: estBytes,
          directUrl: streamUrl,
          audioUrl: matchedAudio,
          formatSelector: 'bv*[height<=$h]+ba/b[height<=$h]',
          userAgent: ua,
        );
        scoreByHeight[h] = score;
      }

      final heights = byHeight.keys.toList()..sort((a, b) => b.compareTo(a));
      final formats = <MediaFormatOption>[
        for (final h in heights) byHeight[h]!,
        if (preferredAudioUrl != null)
          MediaFormatOption(
            label: 'Audio Only AAC (M4A)',
            extension: 'm4a',
            sizeBytes: preferredAudioSize,
            directUrl: preferredAudioUrl,
            formatSelector: 'ba/b',
            userAgent: ua,
          ),
      ];
      if (formats.isEmpty) return null;
      return MediaInspectionResult(title: title, formats: formats);
    } catch (_) {
      return null;
    }
  }

  static Future<MediaInspectionResult> _inspectGenericSocial(String url) async {
    final headers = {
      'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
      'Accept':
          'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8',
      'Accept-Language': 'en-US,en;q=0.9',
      'Sec-Fetch-Mode': 'navigate',
      'Sec-Fetch-Site': 'none',
    };

    var targetUrl = url;
    var resp = await http
        .get(Uri.parse(targetUrl), headers: headers)
        .timeout(const Duration(seconds: 15));

    // Instagram Reels fallback: try /embed/captioned/ if main page blocks
    if (targetUrl.contains('instagram.com/') &&
        !targetUrl.contains('/embed') &&
        (resp.statusCode != 200 || !_decodeUtf8(resp).contains('video_url'))) {
      final clean = targetUrl.split('?').first.replaceAll(RegExp(r'/$'), '');
      final embedResp = await http
          .get(Uri.parse('$clean/embed/captioned/'), headers: headers)
          .timeout(const Duration(seconds: 15));
      if (embedResp.statusCode == 200) {
        resp = embedResp;
      }
    }

    if (resp.statusCode != 200) {
      throw HttpException('Page returned HTTP ${resp.statusCode}');
    }

    final body = _decodeUtf8(resp);
    String? extractedUrl;
    String? hdUrl;

    // 1. Facebook / Instagram JSON embedded stream URLs
    for (final key in ['playable_url_quality_hd', 'browser_native_hd_url']) {
      final m = RegExp('"$key"\\s*:\\s*"([^"]+)"').firstMatch(body);
      if (m != null) {
        hdUrl = m.group(1)!.replaceAll(r'\/', '/').replaceAll(r'\u0025', '%');
        break;
      }
    }
    for (final key in ['playable_url', 'browser_native_sd_url', 'video_url']) {
      final m = RegExp('"$key"\\s*:\\s*"([^"]+)"').firstMatch(body);
      if (m != null) {
        extractedUrl = m.group(1)!.replaceAll(r'\/', '/').replaceAll(r'\u0025', '%');
        break;
      }
    }

    // 2. Fallback to og:video meta tag
    extractedUrl ??= RegExp(
      r'''<meta[^>]+property=["']og:video(?::secure_url)?["'][^>]+content=["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(body)?.group(1);

    final ogTitleRaw = RegExp(
          r'''<meta[^>]+property=["']og:title["'][^>]+content=["']([^"']+)["']''',
          caseSensitive: false,
        ).firstMatch(body)?.group(1) ??
        'social_video';
    final ogTitle = _decodeHtmlEntities(ogTitleRaw);

    final bestUrl = hdUrl ?? extractedUrl;
    if (bestUrl == null || !bestUrl.startsWith('http')) {
      throw Exception(
        'Could not extract direct stream (private video or login required).',
      );
    }

    // INVARIANT (#10): Probe HD & SD content-lengths in parallel (max 2) with
    // a bounded 4s timeout instead of sequentially (6s + 6s) so social share
    // dialogs open quickly on mobile.
    final cleanHd =
        (hdUrl != null && hdUrl.startsWith('http')) ? hdUrl.replaceAll('&amp;', '&') : null;
    final cleanSd = (extractedUrl != null &&
            extractedUrl.startsWith('http') &&
            extractedUrl != hdUrl)
        ? extractedUrl.replaceAll('&amp;', '&')
        : null;

    final sizes = await Future.wait<int?>([
      if (cleanHd != null) _probeContentLength(cleanHd),
      if (cleanSd != null) _probeContentLength(cleanSd),
    ]);
    var sizeIdx = 0;
    final formats = <MediaFormatOption>[];
    if (cleanHd != null) {
      formats.add(MediaFormatOption(
        label: 'HD Video (MP4)',
        extension: 'mp4',
        sizeBytes: sizes[sizeIdx++],
        directUrl: cleanHd,
      ));
    }
    if (cleanSd != null) {
      formats.add(MediaFormatOption(
        label: cleanHd != null ? 'SD Video (MP4)' : 'Video (MP4)',
        extension: 'mp4',
        sizeBytes: sizes[sizeIdx++],
        directUrl: cleanSd,
      ));
    }

    return MediaInspectionResult(title: ogTitle, formats: formats);
  }

  static Future<int?> _probeContentLength(String url) async {
    try {
      final resp =
          await http.head(Uri.parse(url)).timeout(const Duration(seconds: 4));
      final type = resp.headers['content-type']?.toLowerCase() ?? '';
      if (resp.statusCode != 200 || type.contains('mpegurl') ||
          type.contains('dash+xml') || type.contains('text/') ||
          RegExp(r'\.(m3u8|mpd)$', caseSensitive: false).hasMatch(Uri.parse(url).path)) {
        return null;
      }
      final len = resp.headers['content-length'];
      return len != null ? int.tryParse(len) : null;
    } catch (_) {
      return null;
    }
  }

  // --- Windows FFmpeg / yt-dlp helpers ---

  static Future<Directory> toolsDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}${Platform.pathSeparator}tools');
    await dir.create(recursive: true);
    return dir;
  }

  static Future<({String? title, String? channelName, List<PlaylistEntry> entries})>
      _fetchYouTubePlaylistViaHtml(String playlistId) async {
    final client = http.Client();
    Timer? cancelTimer;
    try {
      cancelTimer = Timer(const Duration(seconds: 15), client.close);
      final res = await client
          .get(
            Uri.parse('https://www.youtube.com/playlist?list=$playlistId'),
            headers: const {
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
              'Accept-Language': 'en-US,en;q=0.9',
            },
          )
          .timeout(const Duration(seconds: 15));
      cancelTimer.cancel();
      const maxHtmlBytes = 6 * 1024 * 1024;
      if (res.statusCode != 200 || res.bodyBytes.length > maxHtmlBytes) {
        return (title: null, channelName: null, entries: const <PlaylistEntry>[]);
      }
      final body = res.body;
      return await Isolate.run(() => _parseYouTubePlaylistHtmlIsolate(body));
    } catch (_) {
      return (title: null, channelName: null, entries: const <PlaylistEntry>[]);
    } finally {
      cancelTimer?.cancel();
      client.close();
    }
  }

  static ({String? title, String? channelName, List<PlaylistEntry> entries})
      _parseYouTubePlaylistHtmlIsolate(String body) {
    try {
      final keyIdx = body.indexOf('var ytInitialData');
      if (keyIdx < 0) {
        return (title: null, channelName: null, entries: const <PlaylistEntry>[]);
      }
      final startBrace = body.indexOf('{', keyIdx);
      if (startBrace < 0) {
        return (title: null, channelName: null, entries: const <PlaylistEntry>[]);
      }
      var depth = 0;
      var inString = false;
      var escaped = false;
      var endBrace = -1;
      for (var i = startBrace; i < body.length; i++) {
        final ch = body.codeUnitAt(i);
        if (escaped) {
          escaped = false;
          continue;
        }
        if (ch == 92 && inString) {
          escaped = true;
          continue;
        }
        if (ch == 34) {
          inString = !inString;
          continue;
        }
        if (inString) continue;
        if (ch == 123) {
          depth++;
        } else if (ch == 125) {
          depth--;
          if (depth == 0) {
            endBrace = i;
            break;
          }
        }
      }
      if (endBrace <= startBrace) {
        return (title: null, channelName: null, entries: const <PlaylistEntry>[]);
      }

      final root = jsonDecode(body.substring(startBrace, endBrace + 1));
      String? playlistTitle;
      String? channelName;
      final entries = <PlaylistEntry>[];
      final seen = <String>{};

      int? parseDurationText(String raw) {
        final parts = raw.trim().split(':').map(int.tryParse).toList();
        if (parts.any((e) => e == null)) return null;
        if (parts.length == 2) return parts[0]! * 60 + parts[1]!;
        if (parts.length == 3) {
          return parts[0]! * 3600 + parts[1]! * 60 + parts[2]!;
        }
        return null;
      }

      void addEntry({
        required String vid,
        required String title,
        int? lenSec,
        bool? isPlayable,
        int? position,
      }) {
        if (vid.isEmpty || (position != null && !seen.add('$position:$vid'))) return;
        final lowerT = title.trim().toLowerCase();
        final avail = lowerT == '[private video]' || lowerT == 'private video'
            ? PlaylistItemAvailability.privateVideo
            : lowerT == '[deleted video]' || lowerT == 'deleted video'
                ? PlaylistItemAvailability.deleted
                : (isPlayable == false ||
                        lowerT == '[unavailable video]' ||
                        lowerT == 'unavailable video')
                    ? PlaylistItemAvailability.unavailable
                    : PlaylistItemAvailability.available;
        entries.add(PlaylistEntry(
          index: entries.length + 1,
          videoId: vid,
          title: title,
          url: 'https://www.youtube.com/watch?v=$vid',
          durationSeconds: lenSec,
          thumbnailUrl: 'https://i.ytimg.com/vi/$vid/mqdefault.jpg',
          availability: avail,
        ));
      }

      void walk(dynamic node) {
        if (node is Map) {
          if (playlistTitle == null &&
              node['playlistMetadataRenderer'] is Map) {
            final t = node['playlistMetadataRenderer']['title']
                ?.toString()
                .trim();
            if (t != null && t.isNotEmpty) playlistTitle = t;
          }
          if (channelName == null && node['videoOwnerRenderer'] is Map) {
            final runs = node['videoOwnerRenderer']['title']?['runs'];
            if (runs is List && runs.isNotEmpty && runs.first is Map) {
              final c = runs.first['text']?.toString().trim();
              if (c != null && c.isNotEmpty) channelName = c;
            }
          }
          final renderer = node['playlistVideoRenderer'];
          if (renderer is Map) {
            final vid = (renderer['videoId'] ?? '').toString().trim();
            String title = 'Video $vid';
            final titleObj = renderer['title'];
            if (titleObj is Map) {
              final runs = titleObj['runs'];
              if (runs is List && runs.isNotEmpty && runs.first is Map) {
                title = (runs.first['text'] ?? title).toString();
              } else if (titleObj['simpleText'] != null) {
                title = titleObj['simpleText'].toString();
              }
            }
            var lenSec =
                int.tryParse((renderer['lengthSeconds'] ?? '').toString());
            if (lenSec == null && renderer['lengthText'] is Map) {
              final lt = renderer['lengthText'] as Map;
              final txt = lt['simpleText']?.toString() ??
                  ((lt['runs'] is List && (lt['runs'] as List).isNotEmpty && lt['runs'].first is Map)
                      ? lt['runs'].first['text']?.toString()
                      : null);
              if (txt != null) lenSec = parseDurationText(txt);
            }
            addEntry(
              vid: vid,
              title: title,
              lenSec: lenSec,
              position: int.tryParse(renderer['index']?['simpleText']?.toString() ?? ''),
              isPlayable: renderer['isPlayable'] as bool?,
            );
          }

          final lockup = node['lockupViewModel'];
          if (lockup is Map &&
              lockup['contentType'] == 'LOCKUP_CONTENT_TYPE_VIDEO') {
            final vid = (lockup['contentId'] ?? '').toString().trim();
            String title = '';
            final meta = lockup['metadata'];
            if (meta is Map) {
              final lm = meta['lockupMetadataViewModel'];
              if (lm is Map && lm['title'] is Map) {
                title = (lm['title']['content'] ?? '').toString().trim();
              }
            }
            if (title.isEmpty) {
              final rc = lockup['rendererContext'];
              if (rc is Map && rc['accessibilityContext'] is Map) {
                title = (rc['accessibilityContext']['label'] ?? '')
                    .toString()
                    .trim();
              }
            }
            if (title.isEmpty) title = 'Video $vid';

            int? lenSec;
            final ci = lockup['contentImage'];
            if (ci is Map && ci['thumbnailViewModel'] is Map) {
              final overlays = ci['thumbnailViewModel']['overlays'];
              if (overlays is List) {
                for (final ov in overlays) {
                  if (ov is! Map) continue;
                  final badgeList = (ov['thumbnailBottomOverlayViewModel'] is Map
                          ? ov['thumbnailBottomOverlayViewModel']['badges']
                          : null) ??
                      (ov['thumbnailOverlayBadgeViewModel'] is Map
                          ? ov['thumbnailOverlayBadgeViewModel']
                              ['thumbnailBadges']
                          : null);
                  if (badgeList is List) {
                    for (final b in badgeList) {
                      if (b is Map && b['thumbnailBadgeViewModel'] is Map) {
                        final txt =
                            (b['thumbnailBadgeViewModel']['text'] ?? '')
                                .toString();
                        final parsed = parseDurationText(txt);
                        if (parsed != null) {
                          lenSec = parsed;
                          break;
                        }
                      }
                    }
                  }
                  if (lenSec != null) break;
                }
              }
            }
            addEntry(vid: vid, title: title, lenSec: lenSec);
          }

          for (final v in node.values) {
            walk(v);
          }
        } else if (node is List) {
          for (final v in node) {
            walk(v);
          }
        }
      }

      walk(root);
      return (title: playlistTitle, channelName: channelName, entries: entries);
    } catch (_) {
      return (title: null, channelName: null, entries: const <PlaylistEntry>[]);
    }
  }

  static Future<MediaToolStatus> detectTools() async {
    final tools = await toolsDir();
    final ytName = Platform.isWindows ? 'yt-dlp.exe' : 'yt-dlp';
    final ffName = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
    final denoName = Platform.isWindows ? 'deno.exe' : 'deno';

    return MediaToolStatus(
      ytDlpPath: await _findBinary(ytName, tools),
      ffmpegPath: await _findBinary(ffName, tools),
      denoPath: await _findBinary(denoName, tools),
    );
  }

  /// Installs official portable Deno into `tools/deno.exe` (Windows x64) to assist
  /// yt-dlp with YouTube JS/EJS challenges. Optional; does not guarantee unlocking
  /// all restricted videos.
  static Future<String> installDeno({
    void Function(String status)? onStatus,
  }) async {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        'Portable Deno auto-install is currently supported on Windows desktop.',
      );
    }
    final dir = await toolsDir();
    final zipFile = File('${dir.path}\\deno_tmp.zip');
    final target = File('${dir.path}\\deno.exe');

    onStatus?.call('Downloading portable Deno JS runtime...');
    final uri = Uri.parse(
      'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip',
    );
    final client = http.Client();
    IOSink? sink;
    try {
      final streamed = await client.send(http.Request('GET', uri));
      if (streamed.statusCode != 200) {
        throw HttpException(
          'Failed to download Deno: HTTP ${streamed.statusCode}',
        );
      }
      var got = 0;
      sink = zipFile.openWrite();
      await for (final chunk in streamed.stream) {
        sink.add(chunk);
        got += chunk.length;
        onStatus?.call(
          'Downloading Deno: ${(got / (1024 * 1024)).toStringAsFixed(1)} MB',
        );
      }
      await sink.flush();
      await sink.close();
      sink = null;

      onStatus?.call('Extracting deno.exe...');
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        "Expand-Archive -Path '${zipFile.path}' -DestinationPath '${dir.path}\\deno_ext' -Force; "
            "Get-ChildItem -Recurse -Filter deno.exe '${dir.path}\\deno_ext' | Select-Object -First 1 | Copy-Item -Destination '${target.path}' -Force; "
            "Remove-Item -Recurse -Force '${dir.path}\\deno_ext', '${zipFile.path}'",
      ]);
      if (res.exitCode != 0 || !await target.exists()) {
        throw Exception('Failed to extract deno.exe');
      }
      return target.path;
    } finally {
      await sink?.close();
      client.close();
    }
  }

  static Future<String?> detectJsRuntimeArg() async {
    final tools = await toolsDir();
    final deno = await _findBinary(Platform.isWindows ? 'deno.exe' : 'deno', tools);
    if (deno != null) return 'deno:$deno';
    final node = await _findBinary(Platform.isWindows ? 'node.exe' : 'node', tools);
    if (node != null) return 'node:$node';
    if (Platform.isWindows) {
      const winNode = r'C:\Program Files\nodejs\node.exe';
      if (await File(winNode).exists()) return 'node:$winNode';
    }
    return null;
  }

  static Future<String?> _findBinary(String name, Directory tools) async {
    final local = File('${tools.path}${Platform.pathSeparator}$name');
    if (await local.exists()) return local.path;

    final pathEnv = Platform.environment['PATH'] ?? '';
    final sep = Platform.isWindows ? ';' : ':';
    for (final dir in pathEnv.split(sep)) {
      if (dir.trim().isEmpty) continue;
      final candidate = File('${dir.trim()}${Platform.pathSeparator}$name');
      if (await candidate.exists()) return candidate.path;
    }

    if (Platform.isWindows) {
      final localApp = Platform.environment['LOCALAPPDATA'] ?? '';
      if (localApp.isNotEmpty) {
        final winget = File('$localApp\\Microsoft\\WinGet\\Links\\$name');
        if (await winget.exists()) return winget.path;
      }
    }
    return null;
  }

  static Future<String> installFfmpeg({
    void Function(String status)? onStatus,
  }) async {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        'Converter FFmpeg auto-install is supported on Windows desktop.',
      );
    }
    final dir = await toolsDir();
    final zipFile = File('${dir.path}\\ffmpeg_tmp.zip');
    final target = File('${dir.path}\\ffmpeg.exe');

    onStatus?.call('Downloading FFmpeg...');
    final uri = Uri.parse(
        'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip');
    final client = http.Client();
    IOSink? sink;
    try {
      final streamed = await client.send(http.Request('GET', uri));
      if (streamed.statusCode != 200) {
        throw HttpException('Failed to download ffmpeg: HTTP ${streamed.statusCode}');
      }
      var got = 0;
      sink = zipFile.openWrite();
      await for (final chunk in streamed.stream) {
        sink.add(chunk);
        got += chunk.length;
        onStatus?.call('Downloading FFmpeg: ${(got / (1024 * 1024)).toStringAsFixed(1)} MB');
      }
      await sink.flush();
      await sink.close();
      sink = null;

      onStatus?.call('Extracting ffmpeg.exe...');
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        "Expand-Archive -Path '${zipFile.path}' -DestinationPath '${dir.path}\\ff_ext' -Force; "
            "Get-ChildItem -Recurse -Filter ffmpeg.exe '${dir.path}\\ff_ext' | Select-Object -First 1 | Copy-Item -Destination '${target.path}' -Force; "
            "Remove-Item -Recurse -Force '${dir.path}\\ff_ext', '${zipFile.path}'",
      ]);
      if (res.exitCode != 0 || !await target.exists()) {
        throw Exception('Failed to extract ffmpeg.exe');
      }
      return target.path;
    } finally {
      await sink?.close();
      client.close();
    }
  }

  static List<String> buildArguments({
    required String url,
    required String saveDir,
    required MediaQuality quality,
    required bool allowPlaylist,
    required bool embedSubtitles,
    required bool skipSponsors,
    String? ffmpegPath,
  }) {
    final args = <String>[
      '--ignore-config',
      '--newline',
      '--encoding',
      'utf-8',
      '-P',
      saveDir,
      '-o',
      allowPlaylist
          ? '%(playlist_title,uploader)s/%(title)s.%(ext)s'
          : '%(title)s.%(ext)s',
      '-f',
      quality.formatSelector,
      if (!allowPlaylist) '--no-playlist' else '--yes-playlist',
    ];

    if (ffmpegPath != null) {
      args.addAll(['--ffmpeg-location', ffmpegPath]);
    }
    if (quality == MediaQuality.audioMp3) {
      args.addAll(['-x', '--audio-format', 'mp3', '--embed-thumbnail', '--add-metadata']);
    } else if (quality == MediaQuality.audioM4a) {
      args.addAll(['-x', '--audio-format', 'm4a', '--embed-thumbnail', '--add-metadata']);
    } else {
      args.addAll(['--merge-output-format', 'mp4']);
    }
    if (embedSubtitles && !quality.isAudioOnly) {
      args.addAll(['--write-subs', '--write-auto-subs', '--embed-subs']);
    }
    if (skipSponsors) {
      args.addAll(['--sponsorblock-remove', 'sponsor']);
    }
    args.add(url);
    return args;
  }
}
