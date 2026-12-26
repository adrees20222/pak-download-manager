import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

class BundleAssetRecord {
  final String rawUrl;
  final String resolvedUrl;
  final String localName;
  String status; // pending, done, failed
  int bytes;
  String? etag;
  String? error;

  BundleAssetRecord({
    required this.rawUrl,
    required this.resolvedUrl,
    required this.localName,
    this.status = 'pending',
    this.bytes = 0,
    this.etag,
    this.error,
  });

  Map<String, dynamic> toJson() => {
        'rawUrl': rawUrl,
        'resolvedUrl': resolvedUrl,
        'localName': localName,
        'status': status,
        'bytes': bytes,
        'etag': etag,
        'error': error,
      };

  factory BundleAssetRecord.fromJson(Map<String, dynamic> j) =>
      BundleAssetRecord(
        rawUrl: (j['rawUrl'] ?? '').toString(),
        resolvedUrl: (j['resolvedUrl'] ?? '').toString(),
        localName: (j['localName'] ?? '').toString(),
        status: (j['status'] ?? 'pending').toString(),
        bytes: (j['bytes'] as num?)?.toInt() ?? 0,
        etag: j['etag']?.toString(),
        error: j['error']?.toString(),
      );
}

class OfflineBundleManifest {
  final String ownerMarker;
  final String pageUrl;
  final String pageTitle;
  final String rawHtmlFile;
  final List<BundleAssetRecord> assets;

  OfflineBundleManifest({
    this.ownerMarker = 'pakdm-offline-study-bundle-v1',
    required this.pageUrl,
    required this.pageTitle,
    this.rawHtmlFile = '.pakdm_raw.html',
    required this.assets,
  });

  Map<String, dynamic> toJson() => {
        'ownerMarker': ownerMarker,
        'pageUrl': pageUrl,
        'pageTitle': pageTitle,
        'rawHtmlFile': rawHtmlFile,
        'assets': assets.map((a) => a.toJson()).toList(),
      };

  factory OfflineBundleManifest.fromJson(Map<String, dynamic> j) =>
      OfflineBundleManifest(
        ownerMarker: (j['ownerMarker'] ?? '').toString(),
        pageUrl: (j['pageUrl'] ?? '').toString(),
        pageTitle: (j['pageTitle'] ?? '').toString(),
        rawHtmlFile: (j['rawHtmlFile'] ?? '.pakdm_raw.html').toString(),
        assets: (j['assets'] as List? ?? const [])
            .whereType<Map>()
            .map((e) =>
                BundleAssetRecord.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
      );
}

class BundleProgressUpdate {
  final int assetsDone;
  final int assetsTotal;
  final int assetsFailed;
  final int bytesDownloaded;
  final int speedBps;

  const BundleProgressUpdate({
    required this.assetsDone,
    required this.assetsTotal,
    required this.assetsFailed,
    required this.bytesDownloaded,
    required this.speedBps,
  });
}

class BundleRunResult {
  final bool completed;
  final bool paused;
  final bool cancelled;
  final String indexPath;
  final int assetsDone;
  final int assetsTotal;
  final int assetsFailed;
  final int totalBytes;
  final String? error;

  const BundleRunResult({
    required this.completed,
    required this.paused,
    required this.cancelled,
    required this.indexPath,
    required this.assetsDone,
    required this.assetsTotal,
    required this.assetsFailed,
    required this.totalBytes,
    this.error,
  });
}

class BundleCancelToken {
  bool _paused = false;
  bool _cancelled = false;
  HttpClient? _activeClient;

  bool get isPaused => _paused;
  bool get isCancelled => _cancelled;
  bool get isStopped => _paused || _cancelled;

  void attachClient(HttpClient client) => _activeClient = client;

  void pause() {
    _paused = true;
    _activeClient?.close(force: true);
  }

  void cancel() {
    _cancelled = true;
    _activeClient?.close(force: true);
  }
}

/// Hardened, pausable, resumable, crash-recoverable Offline Study Bundle runner.
///
/// Security guarantees:
/// - Strict canonical path containment (prevents directory traversal writes)
/// - Validates initial URL and EVERY HTTP redirect against `http`/`https` and
///   SSRF private/loopback IP ranges (unless `allowLoopbackForTest` is set)
/// - Rejects `file://`, `javascript:`, `blob:`, `data:` asset fetches
/// - Bounded concurrency (4), asset cap (250), and total storage cap (200 MB)
/// - Sanitizes saved offline `index.html`: strips `<script>` and inline `on*=`
///   handlers and adds strict CSP (`script-src 'none'; connect-src 'none'`) so
///   saved pages never fire background external requests or run local scripts
/// - Cancel removes ONLY the owned bundle directory verified by manifest marker
class OfflineBundleRunner {
  static const String manifestFilename = '.pakdm_bundle_manifest.json';
  static const String ownerMarker = 'pakdm-offline-study-bundle-v1';
  static const int defaultMaxAssets = 250;
  static const int defaultMaxTotalBytes = 200 * 1024 * 1024; // 200 MiB
  static const int defaultConcurrency = 4;

  static bool allowLoopbackForTest = false;

  /// Validates that [candidatePath] resolves strictly inside [rootDir].
  static bool isPathContained(String rootDir, String candidatePath) {
    final normRoot = _normalizePath(Directory(rootDir).absolute.path);
    final normCand = _normalizePath(File(candidatePath).absolute.path);
    if (normCand == normRoot) return true;
    final prefix = normRoot.endsWith('/') ? normRoot : '$normRoot/';
    return normCand.startsWith(prefix);
  }

  static String _normalizePath(String p) {
    final parts = p.replaceAll('\\', '/').split('/');
    final out = <String>[];
    for (final seg in parts) {
      if (seg.isEmpty && out.isNotEmpty) continue;
      if (seg == '.') continue;
      if (seg == '..') {
        if (out.length > 1) out.removeLast();
        continue;
      }
      out.add(seg);
    }
    final joined = out.join('/');
    return Platform.isWindows ? joined.toLowerCase() : joined;
  }

  /// Validates scheme (`http`/`https`) and resolves DNS to block private,
  /// loopback, link-local, and metadata IPs (SSRF defense).
  static Future<bool> isSafeRemoteUri(Uri uri) async {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    final host = uri.host.trim().toLowerCase();
    if (host.isEmpty) return false;

    if (!allowLoopbackForTest) {
      if (host == 'localhost' ||
          host.endsWith('.local') ||
          host.endsWith('.internal')) {
        return false;
      }
      final literalIp = InternetAddress.tryParse(host);
      if (literalIp != null) {
        return !_isPrivateOrLoopback(literalIp);
      }
      try {
        final addrs = await InternetAddress.lookup(host)
            .timeout(const Duration(seconds: 4));
        if (addrs.isEmpty) return false;
        for (final addr in addrs) {
          if (_isPrivateOrLoopback(addr)) return false;
        }
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  static bool _isPrivateOrLoopback(InternetAddress addr) {
    if (addr.isLoopback || addr.isLinkLocal || addr.isMulticast) return true;
    if (addr.type == InternetAddressType.IPv4) {
      final b = addr.rawAddress;
      if (b.length == 4) {
        if (b[0] == 10) return true; // 10.0.0.0/8
        if (b[0] == 127) return true; // 127.0.0.0/8
        if (b[0] == 169 && b[1] == 254) return true; // 169.254.0.0/16
        if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true; // 172.16/12
        if (b[0] == 192 && b[1] == 168) return true; // 192.168/16
        if (b[0] == 0) return true; // 0.0.0.0/8
        if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return true; // CGNAT
      }
    } else if (addr.type == InternetAddressType.IPv6) {
      final b = addr.rawAddress;
      if (b.length == 16) {
        if ((b[0] & 0xfe) == 0xfc) return true; // fc00::/7 ULA
        if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) return true; // fe80::/10
      }
    }
    return false;
  }

  /// Prepares an owned bundle directory and persists its initial manifest so
  /// the task is immediately crash-recoverable and resumable.
  static Future<String> prepareBundle({
    required String pageUrl,
    required String pageTitle,
    required String htmlContent,
    required List<String> assetUrls,
    required String saveRootDir,
    int maxAssets = defaultMaxAssets,
  }) async {
    final safeTitle = pageTitle
        .replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final baseFolder = safeTitle.isEmpty
        ? 'Offline_Bundle_${DateTime.now().millisecondsSinceEpoch}'
        : '${safeTitle}_Offline';
    var bundleDir =
        Directory('$saveRootDir${Platform.pathSeparator}$baseFolder');
    var suffix = 1;
    while (await bundleDir.exists()) {
      bundleDir = Directory(
        '$saveRootDir${Platform.pathSeparator}${baseFolder}_$suffix',
      );
      suffix++;
    }
    final assetsDir =
        Directory('${bundleDir.path}${Platform.pathSeparator}assets');
    await assetsDir.create(recursive: true);

    final baseUri = Uri.tryParse(pageUrl);
    final seenResolved = <String>{};
    final assets = <BundleAssetRecord>[];

    for (final raw in assetUrls) {
      if (assets.length >= maxAssets) break;
      final trimmed = raw.trim();
      if (trimmed.isEmpty ||
          trimmed.startsWith('blob:') ||
          trimmed.startsWith('data:') ||
          trimmed.startsWith('file:') ||
          trimmed.startsWith('javascript:')) {
        continue;
      }
      final resolved = baseUri?.resolve(trimmed);
      if (resolved == null ||
          (resolved.scheme.toLowerCase() != 'http' &&
              resolved.scheme.toLowerCase() != 'https')) {
        continue;
      }
      final key = resolved.toString();
      if (!seenResolved.add(key)) continue;

      final seg = resolved.pathSegments.isNotEmpty
          ? resolved.pathSegments.last
          : '';
      final rawExt = seg.contains('.')
          ? seg.split('.').last.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')
          : '';
      final safeExt =
          (rawExt.isNotEmpty && rawExt.length <= 8) ? rawExt.toLowerCase() : 'bin';
      final localName = 'asset_${assets.length}.$safeExt';
      assets.add(BundleAssetRecord(
        rawUrl: trimmed,
        resolvedUrl: key,
        localName: localName,
      ));
    }

    final rawHtmlFile =
        File('${bundleDir.path}${Platform.pathSeparator}.pakdm_raw.html');
    await rawHtmlFile.writeAsString(htmlContent, encoding: utf8, flush: true);

    final manifest = OfflineBundleManifest(
      pageUrl: pageUrl,
      pageTitle: pageTitle,
      assets: assets,
    );
    await _saveManifest(bundleDir.path, manifest);
    return bundleDir.path;
  }

  /// Safely deletes ONLY a directory containing PakDM's bundle ownership marker.
  static Future<bool> deleteOwnedBundle(String bundleDirPath) async {
    try {
      final manifestFile =
          File('$bundleDirPath${Platform.pathSeparator}$manifestFilename');
      if (!await manifestFile.exists()) return false;
      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map || decoded['ownerMarker'] != ownerMarker) {
        return false;
      }
      await Directory(bundleDirPath).delete(recursive: true);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Sanitizes saved offline HTML: strips active `<script>` blocks, removes
  /// inline `on*=` JS handlers, blocks external fetches via strict CSP, and
  /// rewrites saved asset links to relative `assets/...` files.
  static String buildSafeOfflineHtml(
    String rawHtml,
    List<BundleAssetRecord> assets,
  ) {
    var html = rawHtml;
    for (final a in assets) {
      if (a.status == 'done') {
        html = html.replaceAll(a.rawUrl, 'assets/${a.localName}');
        if (a.resolvedUrl != a.rawUrl) {
          html = html.replaceAll(a.resolvedUrl, 'assets/${a.localName}');
        }
      }
    }
    // Strip executable scripts and inline event handlers so saved offline
    // study pages cannot execute scripts or fire hidden trackers.
    html = html.replaceAll(
      RegExp(r'<script\b[^>]*>[\s\S]*?</script>', caseSensitive: false),
      '',
    );
    html = html.replaceAll(
      RegExp(r'''\son[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)''',
          caseSensitive: false),
      '',
    );
    html = html.replaceAll(
      RegExp(r'''href\s*=\s*["']\s*javascript:[^"']*["']''',
          caseSensitive: false),
      'href="#"',
    );
    const cspTag =
        '<meta http-equiv="Content-Security-Policy" content="default-src \'self\' data:; img-src \'self\' data:; style-src \'self\' \'unsafe-inline\' data:; font-src \'self\' data:; script-src \'none\'; connect-src \'none\'; frame-src \'none\';">';
    if (RegExp(r'<head\b[^>]*>', caseSensitive: false).hasMatch(html)) {
      html = html.replaceFirstMapped(
        RegExp(r'(<head\b[^>]*>)', caseSensitive: false),
        (m) => '${m.group(1)}\n  $cspTag',
      );
    } else {
      html = '<!DOCTYPE html><html><head>$cspTag</head><body>$html</body></html>';
    }
    return html;
  }

  /// Runs or resumes an Offline Study Bundle download from its manifest.
  static Future<BundleRunResult> runBundle({
    required String bundleDirPath,
    required BundleCancelToken token,
    String? cookies,
    int maxTotalBytes = defaultMaxTotalBytes,
    int concurrency = defaultConcurrency,
    ValueChanged<BundleProgressUpdate>? onProgress,
  }) async {
    final manifest = await _loadManifest(bundleDirPath);
    if (manifest == null) {
      return BundleRunResult(
        completed: false,
        paused: false,
        cancelled: false,
        indexPath: '',
        assetsDone: 0,
        assetsTotal: 0,
        assetsFailed: 0,
        totalBytes: 0,
        error: 'Offline bundle manifest missing or corrupted.',
      );
    }

    final assetsDir =
        Directory('$bundleDirPath${Platform.pathSeparator}assets');
    await assetsDir.create(recursive: true);

    // Revalidate previously-done assets on resume: if file is missing or size
    // differs from recorded bytes, mark pending so it is safely re-fetched.
    int totalBytes = 0;
    for (final a in manifest.assets) {
      if (a.status == 'done') {
        final f = File('${assetsDir.path}${Platform.pathSeparator}${a.localName}');
        if (await f.exists() && await f.length() == a.bytes && a.bytes > 0) {
          totalBytes += a.bytes;
        } else {
          a.status = 'pending';
          a.bytes = 0;
        }
      }
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    token.attachClient(client);
    var lastTick = DateTime.now();
    var lastBytes = totalBytes;

    void emitProgress({bool force = false}) {
      if (onProgress == null) return;
      final now = DateTime.now();
      final ms = now.difference(lastTick).inMilliseconds;
      if (!force && ms < 200) return;
      final speed = ms > 0 ? (((totalBytes - lastBytes) * 1000) / ms).round().clamp(0, 1 << 30) : 0;
      lastTick = now;
      lastBytes = totalBytes;
      final done = manifest.assets.where((a) => a.status == 'done').length;
      final failed = manifest.assets.where((a) => a.status == 'failed').length;
      onProgress(BundleProgressUpdate(
        assetsDone: done,
        assetsTotal: manifest.assets.length,
        assetsFailed: failed,
        bytesDownloaded: totalBytes,
        speedBps: speed,
      ));
    }

    emitProgress(force: true);

    final pending = manifest.assets
        .where((a) => a.status != 'done')
        .toList();
    var cursor = 0;
    bool hitStorageCap = false;

    Future<void> worker() async {
      while (!token.isStopped) {
        if (cursor >= pending.length) break;
        final asset = pending[cursor++];
        if (totalBytes >= maxTotalBytes) {
          hitStorageCap = true;
          asset.status = 'failed';
          asset.error = 'Bundle storage cap reached';
          continue;
        }
        final outPath =
            '${assetsDir.path}${Platform.pathSeparator}${asset.localName}';
        if (!isPathContained(bundleDirPath, outPath)) {
          asset.status = 'failed';
          asset.error = 'Path outside bundle directory rejected';
          continue;
        }
        try {
          final fetched = await _fetchWithValidatedRedirects(
            client: client,
            startUrl: asset.resolvedUrl,
            referer: manifest.pageUrl,
            cookies: cookies,
            token: token,
            remainingBudgetBytes: maxTotalBytes - totalBytes,
          );
          if (token.isStopped) break;
          if (fetched != null && fetched.bytes.isNotEmpty) {
            final tmpOut = File('$outPath.tmp');
            await tmpOut.writeAsBytes(fetched.bytes, flush: true);
            final target = File(outPath);
            if (await target.exists()) await target.delete();
            await tmpOut.rename(outPath);
            asset.status = 'done';
            asset.bytes = fetched.bytes.length;
            asset.etag = fetched.etag;
            asset.error = null;
            totalBytes += fetched.bytes.length;
          } else {
            asset.status = 'failed';
            asset.error = 'Empty or rejected resource';
          }
        } catch (e) {
          if (token.isStopped) break;
          asset.status = 'failed';
          asset.error = e.toString();
        }
        emitProgress();
      }
    }

    try {
      final workers = List.generate(
        concurrency.clamp(1, 4),
        (_) => worker(),
      );
      await Future.wait(workers);
    } finally {
      client.close(force: true);
    }

    await _saveManifest(bundleDirPath, manifest);

    final doneCount = manifest.assets.where((a) => a.status == 'done').length;
    final failedCount = manifest.assets.where((a) => a.status == 'failed').length;
    emitProgress(force: true);

    if (token.isCancelled) {
      await deleteOwnedBundle(bundleDirPath);
      return BundleRunResult(
        completed: false,
        paused: false,
        cancelled: true,
        indexPath: '',
        assetsDone: doneCount,
        assetsTotal: manifest.assets.length,
        assetsFailed: failedCount,
        totalBytes: totalBytes,
      );
    }

    if (token.isPaused) {
      return BundleRunResult(
        completed: false,
        paused: true,
        cancelled: false,
        indexPath: '',
        assetsDone: doneCount,
        assetsTotal: manifest.assets.length,
        assetsFailed: failedCount,
        totalBytes: totalBytes,
      );
    }

    // Write sanitized final offline index.html
    final rawFile =
        File('$bundleDirPath${Platform.pathSeparator}${manifest.rawHtmlFile}');
    final rawHtml = await rawFile.exists()
        ? await rawFile.readAsString(encoding: utf8)
        : '<html><body></body></html>';
    final safeHtml = buildSafeOfflineHtml(rawHtml, manifest.assets);
    final indexPath = '$bundleDirPath${Platform.pathSeparator}index.html';
    if (!isPathContained(bundleDirPath, indexPath)) {
      return BundleRunResult(
        completed: false,
        paused: false,
        cancelled: false,
        indexPath: '',
        assetsDone: doneCount,
        assetsTotal: manifest.assets.length,
        assetsFailed: failedCount,
        totalBytes: totalBytes,
        error: 'Invalid bundle output path.',
      );
    }
    await File(indexPath).writeAsString(safeHtml, encoding: utf8, flush: true);

    return BundleRunResult(
      completed: true,
      paused: false,
      cancelled: false,
      indexPath: indexPath,
      assetsDone: doneCount,
      assetsTotal: manifest.assets.length,
      assetsFailed: failedCount,
      totalBytes: totalBytes,
      error: hitStorageCap
          ? 'Completed with storage cap limit ($failedCount skipped).'
          : null,
    );
  }

  static Future<({Uint8List bytes, String? etag})?> _fetchWithValidatedRedirects({
    required HttpClient client,
    required String startUrl,
    required String referer,
    required String? cookies,
    required BundleCancelToken token,
    required int remainingBudgetBytes,
  }) async {
    var current = Uri.tryParse(startUrl);
    final originHost = Uri.tryParse(referer)?.host.toLowerCase() ?? '';
    for (var hop = 0; hop < 5; hop++) {
      if (token.isStopped || current == null) return null;
      if (!await isSafeRemoteUri(current)) return null;

      final req = await client.getUrl(current).timeout(const Duration(seconds: 10));
      req.followRedirects = false;
      req.headers.set('referer', referer);
      // Only send cookies to same-origin hosts (never leak session cookies across domains)
      if (cookies != null &&
          cookies.isNotEmpty &&
          originHost.isNotEmpty &&
          current.host.toLowerCase() == originHost) {
        req.headers.set('cookie', cookies);
      }
      final resp = await req.close().timeout(const Duration(seconds: 12));
      if (resp.isRedirect &&
          resp.headers.value(HttpHeaders.locationHeader) != null) {
        await resp.drain<void>();
        final next = current.resolve(resp.headers.value(HttpHeaders.locationHeader)!);
        current = next;
        continue;
      }
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        return null;
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(const Duration(seconds: 15))) {
        if (token.isStopped) return null;
        if (builder.length + chunk.length > remainingBudgetBytes) {
          return null;
        }
        builder.add(chunk);
      }
      return (
        bytes: builder.takeBytes(),
        etag: resp.headers.value(HttpHeaders.etagHeader),
      );
    }
    return null;
  }

  static Future<void> _saveManifest(
    String bundleDirPath,
    OfflineBundleManifest manifest,
  ) async {
    final file = File('$bundleDirPath${Platform.pathSeparator}$manifestFilename');
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(manifest.toJson()), flush: true);
    if (await file.exists()) {
      try {
        await file.delete();
      } catch (_) {}
    }
    await tmp.rename(file.path);
  }

  static Future<OfflineBundleManifest?> _loadManifest(String bundleDirPath) async {
    try {
      final file = File('$bundleDirPath${Platform.pathSeparator}$manifestFilename');
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, dynamic> &&
          decoded['ownerMarker'] == ownerMarker) {
        return OfflineBundleManifest.fromJson(decoded);
      }
    } catch (_) {}
    return null;
  }
}
