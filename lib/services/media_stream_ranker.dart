import 'package:pak_download_manager/services/browser_sniffer_service.dart';

/// Explicit DRM / encryption classification for detected media streams.
/// Widevine, FairPlay, PlayReady, and SAMPLE-AES are never bypassed or decrypted.
enum StreamDrmState {
  drmProtected('DRM_PROTECTED'),
  unsupportedEncryption('UNSUPPORTED_ENCRYPTION'),
  authorizedUnencryptedStream('AUTHORIZED_UNENCRYPTED_STREAM'),
  unknownStream('UNKNOWN_STREAM');

  final String code;
  const StreamDrmState(this.code);
}

/// Metadata for a media stream or attachment detected in the built-in browser.
/// Cookies are NEVER stored here; they are resolved on-demand only at explicit
/// download handoff time.
class DetectedMediaCandidate {
  final String url;
  final String pageUrl;
  final String? referer;
  final String? userAgent;
  final String? contentType;
  final int? estimatedSize;
  final String title;
  final double? durationSeconds;
  final String mediaKind; // 'hls', 'dash', 'mp4', 'webm', 'm4v', 'mp3', 'm4a', 'audio', 'video'
  final bool isLive;
  final DateTime? expiresAt;
  final bool isIframe;
  final bool isMuted;
  final bool isHidden;
  final bool isAutoplay;
  final bool isPlayerVisible;
  final bool hasAnchorOverlay;
  final String requestType; // 'media', 'xhr', 'fetch', 'document', 'attachment'
  final StreamDrmState drmState;
  final String? drmDetail;
  final DateTime detectedAt;

  DetectedMediaCandidate({
    required this.url,
    required this.pageUrl,
    this.referer,
    this.userAgent,
    this.contentType,
    this.estimatedSize,
    required this.title,
    this.durationSeconds,
    required this.mediaKind,
    this.isLive = false,
    this.expiresAt,
    this.isIframe = false,
    this.isMuted = false,
    this.isHidden = false,
    this.isAutoplay = false,
    this.isPlayerVisible = true,
    this.hasAnchorOverlay = false,
    this.requestType = 'media',
    this.drmState = StreamDrmState.unknownStream,
    this.drmDetail,
    DateTime? detectedAt,
  }) : detectedAt = detectedAt ?? DateTime.now();

  bool get isPlayableDownloadable =>
      drmState != StreamDrmState.drmProtected &&
      drmState != StreamDrmState.unsupportedEncryption;
}

/// Multi-signal Ad-vs-Content stream ranker and DRM classifier.
/// Duration `< 15s` is treated ONLY as a weak signal, never a sole filter.
class MediaStreamRanker {
  static final RegExp _adPathRx = RegExp(
    r'(/vast|/vmap|/preroll|/midroll|/postroll|/adserver|/pagead/|/ads/|doubleclick|googlesyndication|adsystem|exoclick|juicyads|popads)',
    caseSensitive: false,
  );

  static const Set<String> supportedMediaMimePrefixes = {
    'video/',
    'audio/',
  };

  static const Set<String> supportedPlaylistMimes = {
    'application/vnd.apple.mpegurl',
    'application/x-mpegurl',
    'application/dash+xml',
  };

  static bool isSupportedMediaResponse({
    required String url,
    String? contentType,
    String? contentDisposition,
  }) {
    final ct = (contentType ?? '').split(';').first.trim().toLowerCase();
    if (supportedPlaylistMimes.contains(ct)) return true;
    if (supportedMediaMimePrefixes.any((p) => ct.startsWith(p))) return true;
    final cleanUrl = url.split('?').first.split('#').first.toLowerCase();
    for (final ext in const [
      '.m3u8',
      '.mpd',
      '.mp4',
      '.webm',
      '.m4v',
      '.mp3',
      '.m4a',
    ]) {
      if (cleanUrl.endsWith(ext)) return true;
    }
    final disp = (contentDisposition ?? '').toLowerCase();
    if (disp.contains('attachment') &&
        (ct.startsWith('video/') || ct.startsWith('audio/'))) {
      return true;
    }
    return false;
  }

  /// Classifies HLS `#EXT-X-KEY` / `#EXT-X-SESSION-KEY` directives explicitly.
  static ({StreamDrmState state, String? detail}) classifyHlsEncryption(
    String playlistBody,
  ) {
    final lines = playlistBody.split(RegExp(r'\r?\n'));
    var hasAes128 = false;
    for (final raw in lines) {
      final line = raw.trim();
      if (!line.startsWith('#EXT-X-KEY:') &&
          !line.startsWith('#EXT-X-SESSION-KEY:')) {
        continue;
      }
      final upper = line.toUpperCase();
      if (upper.contains('SAMPLE-AES') ||
          upper.contains('WIDEVINE') ||
          upper.contains('FAIRPLAY') ||
          upper.contains('PLAYREADY') ||
          upper.contains('STREAMINGKEYDELIVERY') ||
          upper.contains('EDEF8BA9-79D6-4ACE-A3C8-27DCD51D21ED')) {
        return (
          state: StreamDrmState.drmProtected,
          detail: 'DRM-protected stream (Widevine/FairPlay/SAMPLE-AES).',
        );
      }
      if (upper.contains('METHOD=AES-128')) {
        hasAes128 = true;
      } else if (!upper.contains('METHOD=NONE')) {
        return (
          state: StreamDrmState.unsupportedEncryption,
          detail: 'Unsupported HLS encryption method.',
        );
      }
    }
    if (hasAes128) {
      return (
        state: StreamDrmState.authorizedUnencryptedStream,
        detail: 'Standard AES-128 HLS key',
      );
    }
    return (
      state: StreamDrmState.authorizedUnencryptedStream,
      detail: null,
    );
  }

  /// Scores a detected stream using multiple independent signals.
  static ({int score, bool isLikelyAd, List<String> reasons}) scoreCandidate(
    DetectedMediaCandidate c,
  ) {
    var score = 0;
    final reasons = <String>[];

    // 1. Ad / tracker domain signal
    final blockKind = BrowserSnifferService.classifyBlockKind(
      c.url,
      sourceUrl: c.pageUrl,
      requestType: c.requestType,
    );
    if (blockKind != 0) {
      score -= 100;
      reasons.add('ad_tracker_domain');
    }

    // 2. Known ad URL path pattern
    if (_adPathRx.hasMatch(c.url)) {
      score -= 80;
      reasons.add('ad_url_pattern');
    }

    // 3. Player visibility & hidden state
    if (c.isHidden || !c.isPlayerVisible) {
      score -= 45;
      reasons.add('hidden_or_not_visible');
    } else {
      score += 35;
      reasons.add('visible_player');
    }

    // 4. Muted + autoplay (common background/pre-roll ad pattern) & hyperlink wrapper
    if (c.hasAnchorOverlay) {
      score -= 60;
      reasons.add('hyperlink_ad_overlay');
    }
    if (c.isMuted && c.isAutoplay) {
      score -= 25;
      reasons.add('muted_autoplay');
    } else if (!c.isMuted) {
      score += 15;
    }

    // 5. Cross-origin iframe context
    if (c.isIframe) {
      final pageHost = Uri.tryParse(c.pageUrl)?.host.toLowerCase() ?? '';
      final streamHost = Uri.tryParse(c.url)?.host.toLowerCase() ?? '';
      if (pageHost.isNotEmpty &&
          streamHost.isNotEmpty &&
          pageHost != streamHost) {
        score -= 15;
        reasons.add('cross_origin_iframe');
      }
    }

    // 6. Duration: <15s is strictly a WEAK signal (-10), >=30s boosts main content
    if (c.durationSeconds != null) {
      if (c.durationSeconds! < 15) {
        score -= 10;
        reasons.add('short_duration_weak_signal');
      } else if (c.durationSeconds! >= 30) {
        score += 20;
        reasons.add('long_content_duration');
      }
    }

    // 7. Stream type & size & referer
    if (c.mediaKind == 'hls' || c.mediaKind == 'dash') {
      score += 20;
    }
    if (c.estimatedSize != null && c.estimatedSize! > 1024 * 1024) {
      score += 10;
    }
    if (c.referer != null && c.referer!.isNotEmpty) {
      score += 10;
    }

    final isLikelyAd = blockKind != 0 ||
        _adPathRx.hasMatch(c.url) ||
        c.hasAnchorOverlay ||
        score < 0;
    return (score: score, isLikelyAd: isLikelyAd, reasons: reasons);
  }

  /// Filters out ad streams, deduplicates by URL, and returns highest-ranked first.
  static List<DetectedMediaCandidate> rankAndFilter(
    Iterable<DetectedMediaCandidate> items,
  ) {
    final byUrl = <String, ({DetectedMediaCandidate item, int score})>{};
    for (final item in items) {
      final res = scoreCandidate(item);
      if (res.isLikelyAd) continue;
      final existing = byUrl[item.url];
      if (existing == null || res.score > existing.score) {
        byUrl[item.url] = (item: item, score: res.score);
      }
    }
    final sorted = byUrl.values.toList()
      ..sort((a, b) => b.score.compareTo(a.score));
    return sorted.map((e) => e.item).toList();
  }
}
