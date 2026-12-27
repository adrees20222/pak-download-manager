/// Allowlist-first URL sanitization and secret-redaction helpers (P1-A / P1-B).
///
/// Never relies solely on a static token-name denylist: by default, display and
/// diagnostic helpers drop all query parameters except explicitly safe
/// navigation keys with short, non-opaque values, and mask high-entropy path
/// segments so arbitrary site-specific tokens never leak into UI, snackbars,
/// logs, or crash reports.
class UrlSanitizer {
  /// Explicitly safe non-secret navigation query keys preserved in UI/recovery
  /// URLs when their value is short and non-opaque.
  static const Set<String> safeNavigationQueryKeys = {
    'v',
    'list',
    'index',
    't',
    'page',
    'p',
    'lang',
    'hl',
    'tab',
    'sort',
    'category',
    'cat',
    'type',
    'id',
  };

  static const Set<String> _explicitSecretKeys = {
    'x-amz-signature',
    'x-amz-credential',
    'x-amz-security-token',
    'x-amz-algorithm',
    'x-amz-date',
    'x-amz-expires',
    'x-amz-signedheaders',
    'x-goog-signature',
    'x-goog-credential',
    'signature',
    'sig',
    'token',
    'auth',
    'key',
    'access_token',
    'api_key',
    'apikey',
    'session',
    'sess',
    'sid',
    'se',
    'sp',
    'sv',
    'sr',
    'st',
    'hmac',
    'hash',
    'expires',
    'exp',
    'md5',
    'policy',
    'key-pair-id',
  };

  static final RegExp _opaqueTokenRe = RegExp(r'^[A-Za-z0-9_\-~.%]{24,}$');
  static final RegExp _hexOrJwtRe =
      RegExp(r'^(?:[0-9a-fA-F]{24,}|eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)');

  static bool isSecretQueryKey(String key) {
    final low = key.trim().toLowerCase();
    return _explicitSecretKeys.contains(low) ||
        _explicitSecretKeys.any((s) => low.endsWith('_$s') || low.endsWith('-$s'));
  }

  static bool looksOpaqueSecretValue(String value) {
    final v = value.trim();
    if (v.length >= 28) return true;
    if (_hexOrJwtRe.hasMatch(v)) return true;
    // Mixed alphanumeric high-entropy string >= 20 chars
    if (v.length >= 20 &&
        RegExp(r'[A-Za-z]').hasMatch(v) &&
        RegExp(r'[0-9]').hasMatch(v) &&
        _opaqueTokenRe.hasMatch(v)) {
      return true;
    }
    return false;
  }

  /// True when [raw] carries signed cloud storage parameters, bearer/session
  /// query tokens, or high-entropy opaque query/path tokens.
  static bool isLikelySignedOrSensitive(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return false;
    if (uri.userInfo.isNotEmpty) return true;
    for (final entry in uri.queryParameters.entries) {
      if (isSecretQueryKey(entry.key) || looksOpaqueSecretValue(entry.value)) {
        return true;
      }
    }
    for (final seg in uri.pathSegments) {
      if (seg.length >= 40 && _opaqueTokenRe.hasMatch(seg)) {
        return true;
      }
    }
    return false;
  }

  /// Extracts a nominal expiry timestamp hint (e.g. `X-Amz-Date` + `X-Amz-Expires`
  /// or Unix `expires=`). Treated strictly as a UI/diagnostic hint — never used
  /// to terminate an active working transfer.
  static DateTime? extractExpiryHint(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return null;
    final qp = {
      for (final e in uri.queryParameters.entries)
        e.key.toLowerCase(): e.value.trim(),
    };
    final amzDate = qp['x-amz-date'];
    final amzExp = int.tryParse(qp['x-amz-expires'] ?? '');
    if (amzDate != null && amzExp != null && amzExp > 0) {
      final m = RegExp(r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$')
          .firstMatch(amzDate);
      if (m != null) {
        final signedAt = DateTime.utc(
          int.parse(m.group(1)!),
          int.parse(m.group(2)!),
          int.parse(m.group(3)!),
          int.parse(m.group(4)!),
          int.parse(m.group(5)!),
          int.parse(m.group(6)!),
        );
        return signedAt.add(Duration(seconds: amzExp));
      }
    }
    final unixExp = int.tryParse(qp['expires'] ?? qp['exp'] ?? '');
    if (unixExp != null && unixExp > 1577836800 && unixExp < 4102444800) {
      return DateTime.fromMillisecondsSinceEpoch(unixExp * 1000, isUtc: true);
    }
    return null;
  }

  /// Safe display representation: preserves scheme, host, and clean path while
  /// masking high-entropy path tokens and dropping all non-allowlisted query
  /// parameters. Never emits credentials or signed query values.
  static String redactForDisplay(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.endsWith(' [params redacted]') || trimmed == '[redacted url]') {
      return trimmed;
    }
    if (trimmed.toLowerCase().startsWith('magnet:')) {
      final dn = RegExp(r'[?&]dn=([^&]+)').firstMatch(trimmed)?.group(1);
      if (dn != null && dn.isNotEmpty) {
        try {
          return 'magnet: ${Uri.decodeComponent(dn)}';
        } catch (_) {}
      }
      return 'magnet link';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return '[redacted url]';
    }
    final cleanSegments = uri.pathSegments.map((seg) {
      if (seg.length >= 36 && _opaqueTokenRe.hasMatch(seg)) {
        return '[redacted]';
      }
      return seg;
    }).toList();

    final keptQuery = <String, String>{};
    var hadRedactedQuery = false;
    for (final entry in uri.queryParameters.entries) {
      final kl = entry.key.toLowerCase();
      if (safeNavigationQueryKeys.contains(kl) &&
          !isSecretQueryKey(entry.key) &&
          !looksOpaqueSecretValue(entry.value) &&
          entry.value.length <= 24) {
        keptQuery[entry.key] = entry.value;
      } else {
        hadRedactedQuery = true;
      }
    }

    final rebuilt = Uri(
      scheme: uri.scheme.toLowerCase(),
      host: uri.host.toLowerCase(),
      port: uri.hasPort ? uri.port : null,
      pathSegments: cleanSegments,
      queryParameters: keptQuery.isNotEmpty ? keptQuery : null,
    );
    final base = rebuilt.toString();
    return hadRedactedQuery ? '$base [params redacted]' : base;
  }

  /// Compact host + filename summary for download rows and recovery sheets.
  static String safeHost(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.host.isEmpty) return '';
    return uri.host.toLowerCase();
  }

  /// Redacts any embedded `http://` or `https://` URLs inside freeform text
  /// (e.g. error strings or diagnostic messages) before persisting or logging.
  static String redactUrlsInText(String raw) {
    if (raw.isEmpty) return raw;
    return raw.replaceAllMapped(
      RegExp(r'''https?://[^\s"'<>]+''', caseSensitive: false),
      (m) => redactForDisplay(m.group(0)!),
    );
  }

  /// Sanitizes a top-level recovery page URL before persistence:
  /// - Rejects non-HTTP(S) schemes, embedded credentials, and dead signed
  ///   storage/download endpoints.
  /// - Strips explicit secret query keys while preserving required non-secret
  ///   page navigation params.
  static String? sanitizeRecoveryPageUrl(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;

    // Never persist a signed storage/CDN download URL as a recovery page!
    final qpLower = {
      for (final e in uri.queryParameters.entries) e.key.toLowerCase(),
    };
    if (qpLower.contains('x-amz-signature') ||
        qpLower.contains('x-goog-signature') ||
        qpLower.contains('response-content-disposition')) {
      return null;
    }

    final kept = <String, String>{};
    for (final e in uri.queryParameters.entries) {
      if (isSecretQueryKey(e.key) || looksOpaqueSecretValue(e.value)) {
        continue;
      }
      kept[e.key] = e.value;
    }
    return Uri(
      scheme: scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
      queryParameters: kept.isNotEmpty ? kept : null,
    ).toString();
  }
}
