import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/safe_redirect_http.dart';

/// Resolves real filenames from signed S3/R2 URLs, `response-content-disposition`
/// query parameters, and `Content-Disposition` HTTP headers (RFC 5987).
class FilenameResolver {
  static final _hexHashRe = RegExp(r'^[a-f0-9]{20,}$', caseSensitive: false);

  static bool isHashLikeWithoutExtension(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return true;
    if (!trimmed.contains('.')) return _hexHashRe.hasMatch(trimmed);
    return false;
  }

  static final _reservedWinRe = RegExp(
    r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$',
    caseSensitive: false,
  );

  static String sanitizeFilename(String raw) {
    var clean = raw.trim();
    // Strip path components (including UNC paths) and Windows drive prefixes.
    clean = clean.split(RegExp(r'[/\\]')).last;
    clean = clean.replaceFirst(RegExp(r'^[A-Za-z]:'), '');
    clean = clean.replaceAll(RegExp(r'[\x00-\x1F<>:"/\\|?*]'), '_').trim();
    while (clean.startsWith('.')) {
      clean = clean.substring(1);
    }
    clean = clean.replaceAll(RegExp(r'[\s.]+$'), '');
    // Normalize stem before extension for reserved Windows device check (e.g. "CON .mkv").
    final dotIdx = clean.lastIndexOf('.');
    if (dotIdx > 0) {
      final stem = clean.substring(0, dotIdx).trimRight();
      final ext = clean.substring(dotIdx);
      clean = '$stem$ext';
    }
    if (_reservedWinRe.hasMatch(clean)) {
      clean = '_$clean';
    }
    if (clean.length > 200) {
      final dot = clean.lastIndexOf('.');
      if (dot > 0 && clean.length - dot <= 12) {
        final ext = clean.substring(dot);
        clean = '${clean.substring(0, 200 - ext.length)}$ext';
      } else {
        clean = clean.substring(0, 200);
      }
    }
    return clean;
  }

  /// Parses RFC 5987 `filename*=` and standard `filename=` from Content-Disposition.
  static String? parseContentDisposition(String? header) {
    if (header == null || header.trim().isEmpty) return null;
    final starMatch = RegExp(
      r'''filename\*\s*=\s*(?:UTF-8''|utf-8'')([^;\r\n]+)''',
      caseSensitive: false,
    ).firstMatch(header);
    if (starMatch != null) {
      try {
        final decoded =
            Uri.decodeComponent(starMatch.group(1)!.trim().replaceAll('"', ''));
        final safe = sanitizeFilename(decoded);
        if (safe.isNotEmpty) return safe;
      } catch (_) {}
    }

    final plainMatch = RegExp(
      r'''filename\s*=\s*(?:"([^"]+)"|'([^']+)'|([^;\r\n]+))''',
      caseSensitive: false,
    ).firstMatch(header);
    if (plainMatch != null) {
      final raw =
          plainMatch.group(1) ?? plainMatch.group(2) ?? plainMatch.group(3) ?? '';
      try {
        final decoded = Uri.decodeComponent(raw.trim());
        final safe = sanitizeFilename(decoded);
        if (safe.isNotEmpty) return safe;
      } catch (_) {
        final safe = sanitizeFilename(raw);
        if (safe.isNotEmpty) return safe;
      }
    }
    return null;
  }

  /// Extracts filename from signed URL query parameters such as
  /// `response-content-disposition=attachment; filename="..."`.
  static String? extractFromSignedQuery(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    for (final entry in uri.queryParameters.entries) {
      final k = entry.key.toLowerCase();
      if (k == 'response-content-disposition' || k == 'rscd' || k == 'filename') {
        if (k == 'filename') {
          final safe = sanitizeFilename(entry.value);
          if (safe.isNotEmpty) return safe;
        } else {
          final parsed = parseContentDisposition(entry.value);
          if (parsed != null && parsed.isNotEmpty) return parsed;
        }
      }
    }
    return null;
  }

  /// Best-effort resolution: signed query param -> existing non-hash name ->
  /// HEAD / Range 0-0 Content-Disposition probe.
  static Future<String?> resolveRemoteFilename(
    String url, {
    String? currentName,
    Map<String, String> headers = const {},
    http.Client? client,
  }) async {
    final fromQuery = extractFromSignedQuery(url);
    if (fromQuery != null && fromQuery.isNotEmpty) return fromQuery;

    if (currentName != null && !isHashLikeWithoutExtension(currentName)) {
      return sanitizeFilename(currentName);
    }

    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return currentName;
    }

    final ownClient = client == null;
    final c = client ?? http.Client();
    try {
      try {
        final rangeRes = await SafeRedirectHttpClient.sendGet(
          c,
          uri,
          headers: {...headers, 'Range': 'bytes=0-0'},
          timeout: const Duration(seconds: 4),
        );
        await rangeRes.stream.drain<void>();
        final cd = rangeRes.headers['content-disposition'];
        final parsed = parseContentDisposition(cd);
        if (parsed != null && parsed.isNotEmpty) return parsed;
      } catch (_) {}
    } finally {
      if (ownClient) c.close();
    }
    return currentName;
  }
}
