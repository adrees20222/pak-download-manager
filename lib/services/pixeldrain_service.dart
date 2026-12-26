import 'dart:convert';
import 'dart:io';

/// Pre-download metadata returned by Pixeldrain's official API
/// (`GET https://pixeldrain.com/api/file/{id}/info`) or `HEAD` fallback.
class PixeldrainFileInfo {
  final String fileId;
  final String name;
  final int? sizeBytes;
  final String mimeType;
  final String? sha256;
  final bool fromOfficialApi;

  const PixeldrainFileInfo({
    required this.fileId,
    required this.name,
    this.sizeBytes,
    required this.mimeType,
    this.sha256,
    required this.fromOfficialApi,
  });

  String get officialDownloadUrl =>
      'https://pixeldrain.com/api/file/$fileId?download';

  /// Optional third-party bypass mirror — NEVER used unless explicitly enabled
  /// by the user, and NEVER sent cookies or auth headers.
  String get fastMirrorUrl => 'https://cdn.pixeldrain.eu.cc/$fileId?download';

  bool get hasSha256 => sha256 != null && sha256!.trim().length == 64;

  String get fileTypeLabel {
    final ext = _extractExtension(name).toUpperCase();
    final lowerMime = mimeType.toLowerCase();
    if (lowerMime.startsWith('video/')) {
      return ext.isNotEmpty ? '$ext Video' : 'Video';
    }
    if (lowerMime.startsWith('audio/')) {
      return ext.isNotEmpty ? '$ext Audio' : 'Audio';
    }
    if (lowerMime.startsWith('image/')) {
      return ext.isNotEmpty ? '$ext Image' : 'Image';
    }
    if (lowerMime.contains('zip') ||
        lowerMime.contains('rar') ||
        lowerMime.contains('7z') ||
        lowerMime.contains('gzip') ||
        lowerMime.contains('compressed')) {
      return ext.isNotEmpty ? '$ext Archive' : 'Archive';
    }
    if (lowerMime.contains('pdf')) return 'PDF Document';
    if (ext.isNotEmpty) return '$ext File';
    if (mimeType.isNotEmpty && mimeType != 'application/octet-stream') {
      return mimeType;
    }
    return 'File';
  }

  static String _extractExtension(String filename) {
    final clean = filename.trim();
    final dot = clean.lastIndexOf('.');
    if (dot <= 0 || dot == clean.length - 1) return '';
    final ext = clean.substring(dot + 1);
    return ext.length <= 8 ? ext : '';
  }
}

class _CachedInfo {
  final PixeldrainFileInfo info;
  final DateTime fetchedAt;
  const _CachedInfo(this.info, this.fetchedAt);
}

/// Inspects Pixeldrain links using the official API BEFORE download starts so
/// the user sees exact filename, extension, file type, file size, and SHA-256
/// integrity status. Official Pixeldrain is always the default transfer source.
class PixeldrainService {
  static final RegExp _fileUrlRe = RegExp(
    r'^https?://(?:www\.)?pixeldrain\.com/(?:u|api/file)/([a-zA-Z0-9_-]+)',
    caseSensitive: false,
  );

  static final Map<String, _CachedInfo> _cache = <String, _CachedInfo>{};
  static const Duration _cacheTtl = Duration(minutes: 10);

  static bool isPixeldrainFileUrl(String rawUrl) =>
      extractFileId(rawUrl) != null;

  static String? extractFileId(String rawUrl) {
    final m = _fileUrlRe.firstMatch(rawUrl.trim());
    return m?.group(1);
  }

  static String resolveDownloadUrl(
    String rawUrl, {
    required bool useFastMirror,
  }) {
    final id = extractFileId(rawUrl);
    if (id == null) return rawUrl;
    return useFastMirror
        ? 'https://cdn.pixeldrain.eu.cc/$id?download'
        : 'https://pixeldrain.com/api/file/$id?download';
  }

  static bool isThirdPartyMirrorUrl(String rawUrl) {
    final host = Uri.tryParse(rawUrl.trim())
            ?.host
            .replaceFirst(RegExp(r'\.+$'), '')
            .toLowerCase() ??
        '';
    return host == 'pixeldrain.eu.cc' || host.endsWith('.pixeldrain.eu.cc');
  }

  static PixeldrainFileInfo? parseOfficialInfoJson(
    String fileId,
    Map<String, dynamic> decoded,
  ) {
    if (decoded['success'] == false) return null;
    final rawName = (decoded['name'] ?? '').toString().trim();
    final safeName = rawName.isNotEmpty ? rawName : fileId;
    final rawSize = decoded['size'];
    final sizeBytes =
        (rawSize is num && rawSize >= 0) ? rawSize.toInt() : null;
    final mime = (decoded['mime_type'] ?? 'application/octet-stream')
        .toString()
        .trim();
    final rawSha = (decoded['hash_sha256'] ?? '').toString().trim().toLowerCase();
    final sha256 = RegExp(r'^[0-9a-f]{64}$').hasMatch(rawSha) ? rawSha : null;
    return PixeldrainFileInfo(
      fileId: fileId,
      name: safeName,
      sizeBytes: sizeBytes,
      mimeType: mime.isNotEmpty ? mime : 'application/octet-stream',
      sha256: sha256,
      fromOfficialApi: true,
    );
  }

  /// Fetches metadata via official `GET https://pixeldrain.com/api/file/{id}/info`,
  /// falling back to HTTP `HEAD` on official download endpoint if needed.
  /// Never sends cookies or auth headers.
  static Future<PixeldrainFileInfo?> inspect(
    String rawUrl, {
    Duration timeout = const Duration(seconds: 6),
    String? apiBaseUrlOverride,
  }) async {
    if (inspectOverrideForTest != null) {
      return inspectOverrideForTest!(rawUrl);
    }
    final id = extractFileId(rawUrl);
    if (id == null) return null;

    final now = DateTime.now();
    if (apiBaseUrlOverride == null) {
      final cached = _cache[id];
      if (cached != null && now.difference(cached.fetchedAt) < _cacheTtl) {
        return cached.info;
      }
    }

    final base = apiBaseUrlOverride ?? 'https://pixeldrain.com';
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      // 1. Official metadata API
      try {
        final req = await client
            .getUrl(Uri.parse('$base/api/file/$id/info'))
            .timeout(timeout);
        req.headers.set('accept', 'application/json');
        final resp = await req.close().timeout(timeout);
        final body = await utf8.decoder.bind(resp).join().timeout(timeout);
        if (resp.statusCode == HttpStatus.ok) {
          final decoded = jsonDecode(body);
          if (decoded is Map<String, dynamic>) {
            final parsed = parseOfficialInfoJson(id, decoded);
            if (parsed != null) {
              _remember(id, parsed);
              return parsed;
            }
          }
        }
      } catch (_) {}

      // 2. HTTP HEAD fallback on official file endpoint
      try {
        final req = await client
            .headUrl(Uri.parse('$base/api/file/$id?download'))
            .timeout(timeout);
        final resp = await req.close().timeout(timeout);
        await resp.drain<void>();
        if (resp.statusCode >= 200 && resp.statusCode < 400) {
          final cd = resp.headers.value('content-disposition') ?? '';
          final name = _parseContentDispositionFilename(cd) ?? id;
          final ct = resp.headers.value('content-type') ??
              'application/octet-stream';
          final len = resp.contentLength >= 0 ? resp.contentLength : null;
          final parsed = PixeldrainFileInfo(
            fileId: id,
            name: name,
            sizeBytes: len,
            mimeType: ct.split(';').first.trim(),
            sha256: null,
            fromOfficialApi: false,
          );
          _remember(id, parsed);
          return parsed;
        }
      } catch (_) {}

      return null;
    } finally {
      client.close(force: true);
    }
  }

  static void _remember(String id, PixeldrainFileInfo info) {
    if (_cache.length > 64) {
      _cache.remove(_cache.keys.first);
    }
    _cache[id] = _CachedInfo(info, DateTime.now());
  }

  static String? _parseContentDispositionFilename(String header) {
    if (header.trim().isEmpty) return null;
    final utf8Match = RegExp(
      r'''filename\*\s*=\s*(?:UTF-8''|utf-8'')([^;\r\n]+)''',
      caseSensitive: false,
    ).firstMatch(header);
    if (utf8Match != null) {
      try {
        final dec = Uri.decodeComponent(utf8Match.group(1)!.trim());
        if (dec.isNotEmpty) return dec;
      } catch (_) {}
    }
    final plainMatch = RegExp(
      r'''filename\s*=\s*"?([^";\r\n]+)"?''',
      caseSensitive: false,
    ).firstMatch(header);
    final raw = plainMatch?.group(1)?.trim();
    return (raw != null && raw.isNotEmpty) ? raw : null;
  }

  static String? apiBaseUrlOverrideForTest;
  static Future<PixeldrainFileInfo?> Function(String url)?
      inspectOverrideForTest;

  /// Centralized Pixeldrain download preparation used by EVERY entry point
  /// (Add Download, Capture Popup, silent auto-capture, Built-in Browser
  /// download interception, detected media, and clipboard/share flows).
  ///
  /// Guarantees:
  /// - Inspects official metadata (`name`, `sizeBytes`, `mimeType`, `sha256`)
  ///   whenever a Pixeldrain file URL lacks pre-inspected metadata or hash.
  /// - Defaults to official Pixeldrain (`useFastMirror == false`).
  /// - Never forwards cookies or auth headers to any optional third-party mirror.
  static Future<
      ({
        String url,
        String? filename,
        int? sizeBytes,
        String? expectedSha256,
        String? cookies,
        PixeldrainFileInfo? info,
      })> prepareDownload({
    required String rawUrl,
    String? filename,
    String? expectedSha256,
    String? cookies,
    bool useFastMirror = false,
    Duration timeout = const Duration(seconds: 6),
    String? apiBaseUrlOverride,
  }) async {
    final trimmedUrl = rawUrl.trim();
    final id = extractFileId(trimmedUrl);
    if (id == null) {
      return (
        url: trimmedUrl,
        filename: filename,
        sizeBytes: null,
        expectedSha256: expectedSha256,
        cookies: cookies,
        info: null,
      );
    }

    final cleanName = filename?.trim() ?? '';
    final cleanSha = expectedSha256?.trim() ?? '';
    final needsName = cleanName.isEmpty ||
        cleanName == id ||
        cleanName.toLowerCase() == 'download' ||
        cleanName.toLowerCase() == 'download.bin' ||
        cleanName.toLowerCase() == '$id.bin';
    final needsSha = !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(cleanSha);

    PixeldrainFileInfo? info;
    if (needsName || needsSha) {
      info = await inspect(
        trimmedUrl,
        timeout: timeout,
        apiBaseUrlOverride: apiBaseUrlOverride ?? apiBaseUrlOverrideForTest,
      );
    }

    final resolvedUrl = resolveDownloadUrl(
      trimmedUrl,
      useFastMirror: useFastMirror,
    );
    final finalName = (!needsName && cleanName.isNotEmpty)
        ? cleanName
        : (info != null && info.name.isNotEmpty
            ? info.name
            : (cleanName.isNotEmpty ? cleanName : null));
    final finalSha = !needsSha
        ? cleanSha.toLowerCase()
        : (info?.hasSha256 == true ? info!.sha256 : null);
    final safeCookies =
        (useFastMirror || isThirdPartyMirrorUrl(resolvedUrl)) ? null : cookies;

    return (
      url: resolvedUrl,
      filename: finalName,
      sizeBytes: info?.sizeBytes,
      expectedSha256: finalSha,
      cookies: safeCookies,
      info: info,
    );
  }

  static void clearCacheForTest() {
    _cache.clear();
    apiBaseUrlOverrideForTest = null;
    inspectOverrideForTest = null;
  }
}
