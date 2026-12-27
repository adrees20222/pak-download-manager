import 'dart:io';

import 'package:http/http.dart' as http;

/// Shared Dart redirect & credential privacy policy matching `pak-core`'s
/// `send_download_get` (P0-C):
/// - Disables implicit redirects (`followRedirects = false`), max 10 hops.
/// - Normalizes `(scheme, host, effectivePort)` across every hop.
/// - Permanently strips `Cookie`, `Authorization`, `Referer`, and auth headers
///   on any cross-origin hop (never restored on `A -> B -> A` bounces).
/// - Blocks `https:// -> http://` downgrades for credentialed or signed URLs
///   before opening a connection to the cleartext target.
/// - Detects redirect loops and rejects unsupported schemes or embedded userinfo.
class SafeRedirectHttpClient {
  static const int maxHops = 10;

  static const Set<String> _secretQueryKeys = {
    'x-amz-signature',
    'x-amz-credential',
    'x-amz-security-token',
    'x-goog-signature',
    'signature',
    'sig',
    'token',
    'auth',
    'key',
    'access_token',
    'api_key',
    'apikey',
    'session',
    'se',
    'sp',
    'sv',
    'sr',
    'hmac',
    'hash',
  };

  static Uri validateUri(Uri raw) {
    final scheme = raw.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw ArgumentError('Unsupported URL scheme: $scheme');
    }
    if (raw.userInfo.isNotEmpty) {
      throw ArgumentError('Embedded URL credentials are not permitted.');
    }
    if (raw.host.isEmpty) {
      throw ArgumentError('Malformed download URL: missing host.');
    }
    return raw;
  }

  static String normalizedOrigin(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    var host = uri.host.toLowerCase();
    while (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    final port = uri.hasPort
        ? uri.port
        : (scheme == 'https' ? 443 : 80);
    return '$scheme://$host:$port';
  }

  static bool urlCarriesSecretParams(Uri uri) {
    for (final entry in uri.queryParameters.entries) {
      final kl = entry.key.toLowerCase();
      if (_secretQueryKeys.contains(kl) ||
          _secretQueryKeys.any((s) => kl.endsWith('_$s'))) {
        return true;
      }
      if (entry.value.length >= 32) {
        return true;
      }
    }
    return false;
  }

  static bool _hasSensitiveHeaders(Map<String, String> headers) {
    for (final key in headers.keys) {
      final low = key.toLowerCase();
      if (low == 'cookie' ||
          low == 'authorization' ||
          low == 'proxy-authorization' ||
          low == 'x-auth-token' ||
          low == 'x-api-key') {
        return true;
      }
    }
    return false;
  }

  static void _stripSensitiveHeaders(Map<String, String> headers) {
    headers.removeWhere((k, _) {
      final low = k.toLowerCase();
      return low == 'cookie' ||
          low == 'referer' ||
          low == 'authorization' ||
          low == 'proxy-authorization' ||
          low == 'x-auth-token' ||
          low == 'x-api-key';
    });
  }

  /// Sends a `GET` request through [client] following at most [maxHops] safe
  /// redirects while enforcing cross-origin stripping and downgrade blocking.
  static Future<http.StreamedResponse> sendGet(
    http.Client client,
    Uri initialUri, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 25),
    Uri? sourceOriginUri,
  }) async {
    final src = validateUri(sourceOriginUri ?? initialUri);
    var current = validateUri(initialUri);
    final initialOrigin = normalizedOrigin(src);
    final activeHeaders = Map<String, String>.from(headers);
    var sensitiveTainted =
        _hasSensitiveHeaders(activeHeaders) || urlCarriesSecretParams(src);

    if (src.scheme.toLowerCase() == 'https' &&
        current.scheme.toLowerCase() == 'http' &&
        (sensitiveTainted || urlCarriesSecretParams(current))) {
      throw const HttpException(
        'Blocked insecure HTTPS-to-HTTP redirect for credentialed or signed request.',
      );
    }

    final visited = <String>{current.toString()};
    var strippedOnce = false;

    for (var hop = 0; hop <= maxHops; hop++) {
      final curOrigin = normalizedOrigin(current);
      if (strippedOnce || curOrigin != initialOrigin) {
        _stripSensitiveHeaders(activeHeaders);
        strippedOnce = true;
      }

      final req = http.Request('GET', current)
        ..followRedirects = false
        ..headers.addAll(activeHeaders);
      final resp = await client.send(req).timeout(timeout);

      final code = resp.statusCode;
      final isRedirect =
          code == 301 || code == 302 || code == 303 || code == 307 || code == 308;
      if (!isRedirect) {
        return resp;
      }

      final location = resp.headers['location'];
      if (location == null || location.trim().isEmpty) {
        return resp;
      }

      // Always dispose redirect response body promptly.
      try {
        await resp.stream.drain<void>().timeout(const Duration(seconds: 3));
      } catch (_) {}

      if (hop == maxHops) {
        throw const HttpException('Too many download redirects.');
      }

      final next = validateUri(current.resolve(location.trim()));
      if (urlCarriesSecretParams(next)) {
        sensitiveTainted = true;
      }
      if (current.scheme.toLowerCase() == 'https' &&
          next.scheme.toLowerCase() == 'http' &&
          sensitiveTainted) {
        throw const HttpException(
          'Blocked insecure HTTPS-to-HTTP redirect for credentialed or signed request.',
        );
      }
      if (normalizedOrigin(next) != curOrigin ||
          normalizedOrigin(next) != initialOrigin) {
        _stripSensitiveHeaders(activeHeaders);
        strippedOnce = true;
      }
      if (!visited.add(next.toString())) {
        throw const HttpException('Redirect loop detected.');
      }
      current = next;
    }

    throw const HttpException('Too many download redirects.');
  }

  /// Convenience helper returning full buffered [http.Response] (for small
  /// playlists/probes) through the same safe redirect policy.
  static Future<http.Response> getBytes(
    http.Client client,
    Uri initialUri, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 20),
    int maxBytes = 16 * 1024 * 1024,
  }) async {
    final streamed = await sendGet(
      client,
      initialUri,
      headers: headers,
      timeout: timeout,
    );
    final chunks = <int>[];
    await for (final chunk in streamed.stream.timeout(timeout)) {
      chunks.addAll(chunk);
      if (chunks.length > maxBytes) {
        throw const HttpException('Response exceeded maximum allowed size.');
      }
    }
    return http.Response.bytes(
      chunks,
      streamed.statusCode,
      headers: streamed.headers,
      request: streamed.request,
      reasonPhrase: streamed.reasonPhrase,
    );
  }
}
