import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/browser_sniffer_service.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/pixeldrain_service.dart';
import 'package:pak_download_manager/services/safe_redirect_http.dart';
import 'package:pak_download_manager/services/url_sanitizer.dart';

enum UrlRouteKind {
  magnetOrTorrent,
  pixeldrain,
  adaptiveStream,
  directFile,
  socialMedia,
  webPage,
  ambiguousUrl,
  webSearch,
  invalidInput,
}

class UrlRouteDecision {
  final UrlRouteKind kind;
  final String normalizedInput;
  final String hintLabel;
  final String? suggestedFilename;
  final String? resolvedUrl;
  final String? contentType;
  final int? contentLength;
  final int? httpStatus;
  final String? errorMessage;
  final bool isPlaylist;
  final bool isSuspectedSingleUse;

  const UrlRouteDecision({
    required this.kind,
    required this.normalizedInput,
    required this.hintLabel,
    this.suggestedFilename,
    this.resolvedUrl,
    this.contentType,
    this.contentLength,
    this.httpStatus,
    this.errorMessage,
    this.isPlaylist = false,
    this.isSuspectedSingleUse = false,
  });
}

/// Unified deterministic URL classifier shared across Home, Add URL, Clipboard,
/// Android Share, Built-in Browser, and Extension intake (P1-A).
///
/// - [classifyLocal] performs ZERO network I/O and is safe for live typing hints.
/// - [resolveOnSubmit] performs at most one bounded safe range probe on
///   explicitly submitted ambiguous URLs, never spending suspected single-use
///   links and never mislabeling arbitrary HTTP 401/403 as age verification.
class UrlRouter {
  static const Set<String> _directFileExts = {
    'zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'zst',
    'iso', 'img', 'bin', 'dmg', 'exe', 'msi', 'apk', 'aab', 'deb', 'rpm', 'appimage',
    'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'epub', 'csv',
    'mp4', 'mkv', 'webm', 'avi', 'mov', 'flv', 'wmv', 'ts',
    'mp3', 'm4a', 'aac', 'flac', 'ogg', 'opus', 'wav',
    'png', 'jpg', 'jpeg', 'webp', 'gif', 'svg',
  };

  static const Set<String> _singleUseParamKeys = {
    'one_time',
    'onetime',
    'nonce',
    'otk',
    'single_use',
  };

  /// Strict parsed-host social media matching (immune to lookalike domains like
  /// `notyoutube.com` or `faketiktok.example`).
  static bool isVerifiedSocialMediaUri(Uri uri) {
    final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
    final path = uri.path.toLowerCase();

    bool hostIs(String domain) => host == domain || host.endsWith('.$domain');

    if (hostIs('youtube.com') || host == 'youtu.be') {
      if (host == 'youtu.be') return uri.pathSegments.isNotEmpty;
      return path == '/watch' ||
          path.startsWith('/shorts/') ||
          path.startsWith('/live/') ||
          path.startsWith('/embed/') ||
          path == '/playlist';
    }
    if (hostIs('tiktok.com')) {
      return path.contains('/video/') ||
          path.contains('/photo/') ||
          host == 'vm.tiktok.com' ||
          host == 'vt.tiktok.com';
    }
    if (hostIs('instagram.com')) {
      return path.startsWith('/reel/') ||
          path.startsWith('/reels/') ||
          path.startsWith('/p/') ||
          path.startsWith('/tv/');
    }
    if (hostIs('facebook.com') || host == 'fb.watch') {
      return host == 'fb.watch' ||
          path.contains('/videos/') ||
          path.startsWith('/reel/') ||
          path.startsWith('/watch') ||
          path.startsWith('/share/v/') ||
          path.startsWith('/share/r/');
    }
    if (host == 'x.com' ||
        host.endsWith('.x.com') ||
        host == 'twitter.com' ||
        host.endsWith('.twitter.com')) {
      return path.contains('/status/') || path.contains('/i/status/');
    }
    return false;
  }

  static bool _isAdaptiveStreamUri(Uri uri) {
    final lowerPath = uri.path.toLowerCase();
    final lowerFull = uri.toString().toLowerCase();
    return lowerPath.endsWith('.m3u8') ||
        lowerPath.endsWith('.mpd') ||
        lowerFull.contains('hls_playlist') ||
        lowerFull.contains('manifest/hls');
  }

  static String? _extractExplicitFileExtension(Uri uri) {
    if (uri.pathSegments.isNotEmpty) {
      final last = Uri.decodeComponent(uri.pathSegments.last);
      final dot = last.lastIndexOf('.');
      if (dot > 0 && dot < last.length - 1) {
        final ext = last.substring(dot + 1).toLowerCase();
        if (_directFileExts.contains(ext)) return ext;
      }
    }
    // Check query-only filenames (e.g. `?filename=archive.zip` or `response-content-disposition`)
    for (final entry in uri.queryParameters.entries) {
      final k = entry.key.toLowerCase();
      final v = entry.value;
      if (k == 'filename' || k == 'file' || k == 'name') {
        final dot = v.lastIndexOf('.');
        if (dot > 0 && dot < v.length - 1) {
          final ext = v.substring(dot + 1).toLowerCase();
          if (_directFileExts.contains(ext)) return ext;
        }
      }
      if (k == 'response-content-disposition' &&
          v.toLowerCase().contains('attachment')) {
        return 'attachment';
      }
    }
    return null;
  }

  static String? _suggestedFilenameFromUri(Uri uri) {
    for (final entry in uri.queryParameters.entries) {
      final k = entry.key.toLowerCase();
      if (k == 'response-content-disposition') {
        final m = RegExp(
          r'''filename\*?=(?:UTF-8'')?["']?([^"';]+)["']?''',
          caseSensitive: false,
        ).firstMatch(entry.value);
        if (m != null) {
          try {
            return Uri.decodeComponent(m.group(1)!.trim());
          } catch (_) {
            return m.group(1)!.trim();
          }
        }
      }
      if ((k == 'filename' || k == 'file') && entry.value.contains('.')) {
        return entry.value.trim();
      }
    }
    if (uri.pathSegments.isNotEmpty) {
      try {
        final last = Uri.decodeComponent(uri.pathSegments.last);
        if (last.contains('.') && last.length <= 200) return last;
      } catch (_) {}
    }
    return null;
  }

  static bool _looksSingleUse(Uri uri) {
    for (final k in uri.queryParameters.keys) {
      if (_singleUseParamKeys.contains(k.toLowerCase())) return true;
    }
    return false;
  }

  /// Fast, strictly local classification (ZERO network I/O).
  static UrlRouteDecision classifyLocal(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      return const UrlRouteDecision(
        kind: UrlRouteKind.invalidInput,
        normalizedInput: '',
        hintLabel: '',
      );
    }

    final lower = trimmed.toLowerCase();

    // 1. Magnet or .torrent link
    if (BrowserSnifferService.isTorrentOrMagnet(trimmed)) {
      return UrlRouteDecision(
        kind: UrlRouteKind.magnetOrTorrent,
        normalizedInput: trimmed,
        hintLabel: 'Torrent / Magnet',
      );
    }

    // Reject dangerous/malformed non-HTTP schemes — keep them OUT of web search!
    if (lower.startsWith('javascript:') ||
        lower.startsWith('data:') ||
        lower.startsWith('file:') ||
        lower.startsWith('blob:') ||
        lower.startsWith('chrome:') ||
        lower.startsWith('edge:')) {
      return UrlRouteDecision(
        kind: UrlRouteKind.invalidInput,
        normalizedInput: trimmed,
        hintLabel: 'Unsupported scheme',
        errorMessage: 'Unsupported URL scheme.',
      );
    }

    // Detect if input looks like a URL vs plain search text
    final hasHttpScheme =
        lower.startsWith('http://') || lower.startsWith('https://');
    if (!hasHttpScheme) {
      // Malformed sensitive URLs (e.g. embedded credentials or token-heavy paste)
      // must never be sent to an external search engine.
      if (trimmed.contains('://') ||
          trimmed.contains('@') && trimmed.contains('/') ||
          UrlSanitizer.isLikelySignedOrSensitive('https://$trimmed')) {
        return UrlRouteDecision(
          kind: UrlRouteKind.invalidInput,
          normalizedInput: trimmed,
          hintLabel: 'Invalid URL',
          errorMessage: 'Please enter a valid http:// or https:// URL.',
        );
      }
      return UrlRouteDecision(
        kind: UrlRouteKind.webSearch,
        normalizedInput: trimmed,
        hintLabel: 'Web Search',
      );
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      return UrlRouteDecision(
        kind: UrlRouteKind.invalidInput,
        normalizedInput: trimmed,
        hintLabel: 'Invalid URL',
        errorMessage: uri?.userInfo.isNotEmpty == true
            ? 'Embedded URL credentials are not permitted.'
            : 'Malformed URL.',
      );
    }

    // 2. Pixeldrain file / API URL
    if (PixeldrainService.isPixeldrainFileUrl(trimmed)) {
      return UrlRouteDecision(
        kind: UrlRouteKind.pixeldrain,
        normalizedInput: trimmed,
        hintLabel: 'Pixeldrain File',
      );
    }

    // 3. Adaptive streams (HLS / DASH — even when signed!)
    if (_isAdaptiveStreamUri(uri)) {
      return UrlRouteDecision(
        kind: UrlRouteKind.adaptiveStream,
        normalizedInput: trimmed,
        hintLabel: 'Video Stream (HLS/DASH)',
      );
    }

    // 4. Verified social/media providers (parsed host + path only)
    if (isVerifiedSocialMediaUri(uri)) {
      final isPlaylist =
          MediaService.classifyYouTubeUrl(trimmed).shouldExtractPlaylistByDefault;
      return UrlRouteDecision(
        kind: UrlRouteKind.socialMedia,
        normalizedInput: trimmed,
        hintLabel: isPlaylist ? 'YouTube Playlist' : 'Social / Video Media',
        isPlaylist: isPlaylist,
      );
    }

    // 5. Explicit direct file URL (extension or attachment disposition param)
    final fileExt = _extractExplicitFileExtension(uri);
    final singleUse = _looksSingleUse(uri);
    if (fileExt != null) {
      return UrlRouteDecision(
        kind: UrlRouteKind.directFile,
        normalizedInput: trimmed,
        hintLabel: fileExt == 'attachment'
            ? 'Direct File Download'
            : 'Direct File (.${fileExt.toUpperCase()})',
        suggestedFilename: _suggestedFilenameFromUri(uri),
        isSuspectedSingleUse: singleUse,
      );
    }

    // 6. Ambiguous HTTP(S) URL (extensionless download, shortener, or normal web page)
    return UrlRouteDecision(
      kind: UrlRouteKind.ambiguousUrl,
      normalizedInput: trimmed,
      hintLabel: 'Link / Webpage',
      isSuspectedSingleUse: singleUse,
    );
  }

  /// Resolves an explicitly submitted input. Only performs a single bounded
  /// `Range: bytes=0-0` safe probe for [UrlRouteKind.ambiguousUrl] when not
  /// suspected to be single-use; real file responses always outrank page guesses.
  static Future<UrlRouteDecision> resolveOnSubmit(
    String rawInput, {
    http.Client? client,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final local = classifyLocal(rawInput);
    if (local.kind != UrlRouteKind.ambiguousUrl) {
      return local;
    }

    // Never spend a suspected single-use URL on speculative classification!
    if (local.isSuspectedSingleUse) {
      return UrlRouteDecision(
        kind: UrlRouteKind.directFile,
        normalizedInput: local.normalizedInput,
        hintLabel: 'Direct File (Single-Use)',
        isSuspectedSingleUse: true,
      );
    }

    final httpClient = client ?? http.Client();
    final shouldClose = client == null;
    try {
      final uri = Uri.parse(local.normalizedInput);
      final resp = await SafeRedirectHttpClient.sendGet(
        httpClient,
        uri,
        headers: const {
          'Range': 'bytes=0-0',
          'Accept-Encoding': 'identity',
          'User-Agent': 'PakDM/1.6.4',
        },
        timeout: timeout,
      );

      // Stop reading immediately without pulling an unexpected full body!
      try {
        final sub = resp.stream.listen((_) {});
        await sub.cancel();
      } catch (_) {}

      final finalUri = resp.request?.url ?? uri;
      final finalStr = finalUri.toString();
      final status = resp.statusCode;

      if (status == 401 || status == 403 || status == 405 || status >= 400) {
        return UrlRouteDecision(
          kind: UrlRouteKind.ambiguousUrl,
          normalizedInput: local.normalizedInput,
          resolvedUrl: finalStr,
          hintLabel: 'HTTP $status',
          httpStatus: status,
          errorMessage: status == 401
              ? 'Authentication required (HTTP 401).'
              : (status == 403
                  ? 'Access denied or expired link (HTTP 403).'
                  : (status == 405
                      ? 'Page requires form submission (HTTP 405) — open in Browser.'
                      : 'Server returned HTTP $status.')),
        );
      }

      final ct = (resp.headers['content-type'] ?? '').toLowerCase();
      final cd = resp.headers['content-disposition'] ?? '';
      final isAttachment = cd.toLowerCase().contains('attachment');
      String? cdName;
      if (cd.isNotEmpty) {
        final m = RegExp(
          r'''filename\*?=(?:UTF-8'')?["']?([^"';]+)["']?''',
          caseSensitive: false,
        ).firstMatch(cd);
        if (m != null) {
          try {
            cdName = Uri.decodeComponent(m.group(1)!.trim());
          } catch (_) {
            cdName = m.group(1)!.trim();
          }
        }
      }

      int? totalLen;
      final cr = resp.headers['content-range'];
      if (status == 206 && cr != null && cr.contains('/')) {
        totalLen = int.tryParse(cr.split('/').last.trim());
      } else {
        totalLen = int.tryParse(resp.headers['content-length'] ?? '');
      }

      // 1. Real file response ALWAYS outranks provider/page guesses!
      final isHtml = ct.contains('text/html') || ct.contains('application/xhtml');
      final isAdaptiveCt = ct.contains('mpegurl') || ct.contains('dash+xml');
      if (isAdaptiveCt || _isAdaptiveStreamUri(finalUri)) {
        return UrlRouteDecision(
          kind: UrlRouteKind.adaptiveStream,
          normalizedInput: local.normalizedInput,
          resolvedUrl: finalStr,
          hintLabel: 'Video Stream (HLS/DASH)',
          contentType: ct,
          httpStatus: status,
        );
      }
      if (isAttachment || (!isHtml && ct.isNotEmpty && !ct.startsWith('text/plain'))) {
        return UrlRouteDecision(
          kind: UrlRouteKind.directFile,
          normalizedInput: local.normalizedInput,
          resolvedUrl: finalStr,
          hintLabel: 'Direct File Download',
          suggestedFilename: cdName ?? _suggestedFilenameFromUri(finalUri),
          contentType: ct,
          contentLength: totalLen,
          httpStatus: status,
        );
      }

      // 2. Redirected shortener landing on a verified social media page
      if (isVerifiedSocialMediaUri(finalUri)) {
        final isPl = MediaService.classifyYouTubeUrl(finalStr)
            .shouldExtractPlaylistByDefault;
        return UrlRouteDecision(
          kind: UrlRouteKind.socialMedia,
          normalizedInput: local.normalizedInput,
          resolvedUrl: finalStr,
          hintLabel: isPl ? 'YouTube Playlist' : 'Social / Video Media',
          isPlaylist: isPl,
          httpStatus: status,
        );
      }

      // 3. Ordinary HTML webpage
      return UrlRouteDecision(
        kind: UrlRouteKind.webPage,
        normalizedInput: local.normalizedInput,
        resolvedUrl: finalStr,
        hintLabel: 'Webpage',
        contentType: ct,
        httpStatus: status,
      );
    } on SocketException {
      return UrlRouteDecision(
        kind: UrlRouteKind.ambiguousUrl,
        normalizedInput: local.normalizedInput,
        hintLabel: 'Offline / Unreachable',
        errorMessage: 'Network unreachable or offline.',
      );
    } catch (e) {
      return UrlRouteDecision(
        kind: UrlRouteKind.ambiguousUrl,
        normalizedInput: local.normalizedInput,
        hintLabel: 'Connection Error',
        errorMessage: 'Could not inspect URL: $e',
      );
    } finally {
      if (shouldClose) httpClient.close();
    }
  }
}
