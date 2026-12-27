import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
  int generation = 0;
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
        'generation': generation,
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

class _BundleBudgetTracker {
  final int maxTotalBytes;
  int _reservedBytes;
  bool capHit = false;

  _BundleBudgetTracker({
    required this.maxTotalBytes,
    int initialBytes = 0,
  }) : _reservedBytes = initialBytes;

  int get reservedBytes => _reservedBytes;
  int get remainingBytes => (maxTotalBytes - _reservedBytes).clamp(0, maxTotalBytes);

  /// Synchronously reserves [delta] bytes across concurrent Dart workers.
  /// Because Dart isolates are single-threaded per event loop, this check-and-add
  /// is strictly atomic between `await` suspension points.
  bool tryReserve(int delta) {
    if (delta <= 0) return true;
    if (_reservedBytes + delta > maxTotalBytes) {
      capHit = true;
      return false;
    }
    _reservedBytes += delta;
    return true;
  }

  void release(int delta) {
    if (delta <= 0) return;
    _reservedBytes = (_reservedBytes - delta).clamp(0, maxTotalBytes);
  }
}

class _BudgetExceededException implements Exception {
  const _BudgetExceededException();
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

  /// Optional test hook to inject available disk free bytes for a target directory.
  static Future<int?> Function(String dirPath)? freeDiskSpaceProviderForTest;

  static int _effectivePort(Uri uri) {
    if (uri.hasPort && uri.port > 0) return uri.port;
    return uri.scheme.toLowerCase() == 'https' ? 443 : 80;
  }

  /// Strict RFC 6454 origin equality comparing scheme, host, and effective port.
  static bool isSameOrigin(Uri a, Uri b) {
    return a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
        a.host.toLowerCase() == b.host.toLowerCase() &&
        _effectivePort(a) == _effectivePort(b);
  }

  /// Enforces `strict-origin-when-cross-origin` for Referer headers:
  /// - Exact same origin: page URL without fragment
  /// - HTTPS -> HTTP downgrade: null (omitted completely)
  /// - Cross-origin without downgrade: origin only (`scheme://host[:port]/`),
  ///   never leaking path or query string parameters.
  static String? buildSafeReferer(Uri pageUri, Uri targetUri) {
    final pageScheme = pageUri.scheme.toLowerCase();
    final targetScheme = targetUri.scheme.toLowerCase();
    if (pageScheme == 'https' && targetScheme != 'https') {
      return null;
    }
    if (isSameOrigin(pageUri, targetUri)) {
      return pageUri.removeFragment().toString();
    }
    final defaultPort = pageScheme == 'https' ? 443 : 80;
    final port = _effectivePort(pageUri);
    final portSuffix = port == defaultPort ? '' : ':$port';
    return '$pageScheme://${pageUri.host.toLowerCase()}$portSuffix/';
  }

  /// Resets only `failed` assets in the bundle manifest back to `pending` so
  /// the user can retry failed resources without re-downloading completed ones.
  static Future<int> resetFailedAssets(String bundleDirPath) async {
    final manifest = await _loadManifest(bundleDirPath);
    if (manifest == null) return 0;
    var count = 0;
    for (final a in manifest.assets) {
      if (a.status == 'failed') {
        a.status = 'pending';
        a.error = null;
        a.bytes = 0;
        count++;
      }
    }
    if (count > 0) {
      await _saveManifest(bundleDirPath, manifest);
    }
    return count;
  }

  /// Best-effort non-blocking free disk space probe (returns null if unavailable
  /// on the current platform without spawning slow shell processes).
  static Future<int?> _probeFreeDiskBytes(String dirPath) async {
    if (freeDiskSpaceProviderForTest != null) {
      return freeDiskSpaceProviderForTest!(dirPath);
    }
    return null;
  }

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

  /// Safely deletes ONLY PakDM-owned files inside a directory containing
  /// PakDM's bundle ownership marker. User-added files in the same folder are
  /// preserved, and directories are removed only when empty.
  static Future<bool> deleteOwnedBundle(String bundleDirPath) async {
    try {
      final manifestFile =
          File('$bundleDirPath${Platform.pathSeparator}$manifestFilename');
      if (!await manifestFile.exists()) return false;
      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map || decoded['ownerMarker'] != ownerMarker) {
        return false;
      }
      final assetsDir =
          Directory('$bundleDirPath${Platform.pathSeparator}assets');
      final rawAssets = decoded['assets'];
      if (rawAssets is List) {
        for (final entry in rawAssets) {
          if (entry is Map) {
            final localName = entry['localName']?.toString();
            if (localName != null &&
                localName.isNotEmpty &&
                !localName.contains('..') &&
                !localName.contains('/') &&
                !localName.contains(r'\')) {
              final f = File('${assetsDir.path}${Platform.pathSeparator}$localName');
              if (await f.exists()) {
                try {
                  await f.delete();
                } catch (_) {}
              }
            }
          }
        }
      }
      for (final ownedName in [
        manifestFilename,
        '$manifestFilename.tmp',
        '$manifestFilename.bak',
        '.pakdm_raw.html',
        'index.html',
      ]) {
        final f = File('$bundleDirPath${Platform.pathSeparator}$ownedName');
        if (await f.exists()) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
      if (await assetsDir.exists() && await assetsDir.list().isEmpty) {
        await assetsDir.delete();
      }
      final rootDir = Directory(bundleDirPath);
      if (await rootDir.exists() && await rootDir.list().isEmpty) {
        await rootDir.delete();
      }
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
    int minRequiredFreeBytes = 25 * 1024 * 1024,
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

    final freeBytes = await _probeFreeDiskBytes(bundleDirPath);
    if (freeBytes != null && freeBytes < minRequiredFreeBytes) {
      return BundleRunResult(
        completed: false,
        paused: false,
        cancelled: false,
        indexPath: '',
        assetsDone: manifest.assets.where((a) => a.status == 'done').length,
        assetsTotal: manifest.assets.length,
        assetsFailed: manifest.assets.where((a) => a.status == 'failed').length,
        totalBytes: manifest.assets
            .where((a) => a.status == 'done')
            .fold<int>(0, (acc, a) => acc + a.bytes),
        error: 'Insufficient free disk space to save Offline Study Bundle.',
      );
    }

    final assetsDir =
        Directory('$bundleDirPath${Platform.pathSeparator}assets');
    await assetsDir.create(recursive: true);

    // Clean up any stray `.tmp` partial files left behind by an abrupt crash.
    try {
      await for (final entity in assetsDir.list()) {
        if (entity is File && entity.path.endsWith('.tmp')) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}

    // Revalidate existing assets on resume or after force-close recovery:
    // - If marked `done`, confirm the file exists with matching positive size.
    // - If marked `pending` (e.g. crash occurred between atomic file rename and
    //   checkpoint flush), adopt already-finalized non-empty files on disk if
    //   they fit within the budget so we do not needlessly re-download them.
    int initialTotalBytes = 0;
    for (final a in manifest.assets) {
      final f = File('${assetsDir.path}${Platform.pathSeparator}${a.localName}');
      final exists = await f.exists();
      final diskLen = exists ? await f.length() : 0;
      if (a.status == 'done') {
        if (exists && diskLen == a.bytes && a.bytes > 0) {
          initialTotalBytes += a.bytes;
        } else {
          a.status = 'pending';
          a.bytes = 0;
        }
      } else if (a.status == 'pending' &&
          exists &&
          diskLen > 0 &&
          initialTotalBytes + diskLen <= maxTotalBytes) {
        a.status = 'done';
        a.bytes = diskLen;
        a.error = null;
        initialTotalBytes += diskLen;
      }
    }

    final budget = _BundleBudgetTracker(
      maxTotalBytes: maxTotalBytes,
      initialBytes: initialTotalBytes,
    );

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    token.attachClient(client);
    var lastTick = DateTime.now();
    var lastBytes = budget.reservedBytes;
    var completedSinceCheckpoint = 0;
    var lastCheckpointAt = DateTime.now();
    Future<void> manifestSaveChain = Future<void>.value();

    Object? checkpointFailure;
    Future<void> checkpointManifest({bool force = false}) {
      final now = DateTime.now();
      if (!force &&
          completedSinceCheckpoint < 3 &&
          now.difference(lastCheckpointAt).inMilliseconds < 1500) {
        return Future<void>.value();
      }
      completedSinceCheckpoint = 0;
      lastCheckpointAt = now;
      manifestSaveChain = manifestSaveChain.then((_) async {
        try {
          await _saveManifest(bundleDirPath, manifest);
          checkpointFailure = null;
        } catch (error) {
          checkpointFailure = error;
        }
      });
      return manifestSaveChain;
    }

    void emitProgress({bool force = false}) {
      if (onProgress == null) return;
      final now = DateTime.now();
      final ms = now.difference(lastTick).inMilliseconds;
      if (!force && ms < 200) return;
      final curBytes = budget.reservedBytes;
      final speed = ms > 0
          ? (((curBytes - lastBytes) * 1000) / ms).round().clamp(0, 1 << 30)
          : 0;
      lastTick = now;
      lastBytes = curBytes;
      final done = manifest.assets.where((a) => a.status == 'done').length;
      final failed = manifest.assets.where((a) => a.status == 'failed').length;
      onProgress(BundleProgressUpdate(
        assetsDone: done,
        assetsTotal: manifest.assets.length,
        assetsFailed: failed,
        bytesDownloaded: curBytes,
        speedBps: speed,
      ));
    }

    emitProgress(force: true);

    final pending = manifest.assets.where((a) => a.status != 'done').toList();
    var cursor = 0;

    Future<void> worker() async {
      while (!token.isStopped) {
        if (cursor >= pending.length) break;
        final asset = pending[cursor++];
        if (budget.remainingBytes <= 0) {
          budget.capHit = true;
          asset.status = 'failed';
          asset.error = 'Bundle storage cap reached';
          completedSinceCheckpoint++;
          unawaited(checkpointManifest());
          emitProgress();
          continue;
        }
        final outPath =
            '${assetsDir.path}${Platform.pathSeparator}${asset.localName}';
        if (!isPathContained(bundleDirPath, outPath)) {
          asset.status = 'failed';
          asset.error = 'Path outside bundle directory rejected';
          completedSinceCheckpoint++;
          unawaited(checkpointManifest());
          continue;
        }
        try {
          final fetched = await _streamWithValidatedRedirects(
            client: client,
            startUrl: asset.resolvedUrl,
            pageUrl: manifest.pageUrl,
            cookies: cookies,
            token: token,
            outPath: outPath,
            budget: budget,
          );
          if (token.isStopped) break;
          if (fetched != null && fetched.bytesWritten > 0) {
            asset.status = 'done';
            asset.bytes = fetched.bytesWritten;
            asset.etag = fetched.etag;
            asset.error = null;
          } else {
            asset.status = 'failed';
            asset.error = 'Empty or rejected resource';
          }
        } on _BudgetExceededException {
          if (token.isStopped) break;
          asset.status = 'failed';
          asset.error = 'Bundle storage cap reached';
        } catch (e) {
          if (token.isStopped) break;
          asset.status = 'failed';
          asset.error = e.toString();
        }
        completedSinceCheckpoint++;
        unawaited(checkpointManifest());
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

    await manifestSaveChain;
    if (!token.isCancelled) {
      if (checkpointFailure != null) {
        // One final synchronous retry. Propagate failure to the task controller.
        debugPrint('Retrying failed offline checkpoint');
      }
      await _saveManifest(bundleDirPath, manifest);
    }

    final doneCount = manifest.assets.where((a) => a.status == 'done').length;
    final failedCount = manifest.assets.where((a) => a.status == 'failed').length;
    final finalTotalBytes = manifest.assets
        .where((a) => a.status == 'done')
        .fold<int>(0, (acc, a) => acc + a.bytes);
    emitProgress(force: true);

    if (token.isCancelled) {
      return BundleRunResult(
        completed: false,
        paused: false,
        cancelled: true,
        indexPath: '',
        assetsDone: doneCount,
        assetsTotal: manifest.assets.length,
        assetsFailed: failedCount,
        totalBytes: finalTotalBytes,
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
        totalBytes: finalTotalBytes,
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
        totalBytes: finalTotalBytes,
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
      totalBytes: finalTotalBytes,
      error: budget.capHit
          ? 'Completed with storage cap limit ($failedCount skipped).'
          : null,
    );
  }

  /// Streams a remote asset directly to a staging `.tmp` file on disk (no full
  /// RAM buffering), enforcing shared synchronous byte-budget reservations on
  /// every chunk and strict origin/cookie/Referer isolation across redirects.
  static Future<({int bytesWritten, String? etag})?> _streamWithValidatedRedirects({
    required HttpClient client,
    required String startUrl,
    required String pageUrl,
    required String? cookies,
    required BundleCancelToken token,
    required String outPath,
    required _BundleBudgetTracker budget,
  }) async {
    var current = Uri.tryParse(startUrl);
    final originUri = Uri.tryParse(pageUrl);
    var crossedOrigin = false;
    final elapsed = Stopwatch()..start();

    for (var hop = 0; hop < 5; hop++) {
      if (token.isStopped || current == null) return null;
      if (!await isSafeRemoteUri(current)) return null;

      final sameOrigin = originUri != null && isSameOrigin(originUri, current);
      final downgraded = originUri != null &&
          originUri.scheme.toLowerCase() == 'https' &&
          current.scheme.toLowerCase() != 'https';
      if (!sameOrigin || downgraded) {
        crossedOrigin = true;
      }

      final req =
          await client.getUrl(current).timeout(const Duration(seconds: 10));
      req.followRedirects = false;

      if (originUri != null) {
        final safeRef = buildSafeReferer(originUri, current);
        if (safeRef != null && safeRef.isNotEmpty) {
          req.headers.set('referer', safeRef);
        }
      }
      // Strictly forward cookies ONLY on exact same-origin (scheme + host +
      // effective port), with zero HTTPS->HTTP downgrade and zero prior
      // cross-origin redirect hop.
      if (cookies != null &&
          cookies.isNotEmpty &&
          !crossedOrigin &&
          sameOrigin &&
          !downgraded) {
        req.headers.set('cookie', cookies);
      }

      final resp = await req.close().timeout(const Duration(seconds: 12));
      if (resp.isRedirect &&
          resp.headers.value(HttpHeaders.locationHeader) != null) {
        await resp.listen(null).cancel();
        final next =
            current.resolve(resp.headers.value(HttpHeaders.locationHeader)!);
        if (originUri != null && !isSameOrigin(originUri, next)) {
          crossedOrigin = true;
        }
        current = next;
        continue;
      }
      if (resp.statusCode != HttpStatus.ok) {
        await resp.listen(null).cancel();
        return null;
      }

      // Fast-fail if Content-Length already exceeds remaining shared budget.
      if (resp.contentLength > 0 && resp.contentLength > budget.remainingBytes) {
        budget.capHit = true;
        await resp.listen(null).cancel();
        throw const _BudgetExceededException();
      }

      final tmpFile = File('$outPath.tmp');
      IOSink? sink;
      var written = 0;
      var committed = false;
      try {
        sink = tmpFile.openWrite();
        await for (final chunk in resp.timeout(const Duration(seconds: 15))) {
          if (token.isStopped) return null;
          if (elapsed.elapsed > const Duration(minutes: 5)) {
            throw TimeoutException('Offline resource transfer timed out');
          }
          if (!budget.tryReserve(chunk.length)) {
            throw const _BudgetExceededException();
          }
          written += chunk.length;
          sink.add(chunk);
          if (written ~/ 524288 != (written - chunk.length) ~/ 524288) {
            await sink.flush();
          }
        }
        await sink.flush();
        await sink.close();
        sink = null;
        if (token.isStopped || written <= 0) {
          return null;
        }
        final target = File(outPath);
        if (await target.exists()) await target.delete();
        await tmpFile.rename(outPath);
        committed = true;
        return (
          bytesWritten: written,
          etag: resp.headers.value(HttpHeaders.etagHeader),
        );
      } finally {
        if (sink != null) {
          try {
            await sink.close();
          } catch (_) {}
        }
        if (!committed) {
          if (written > 0) {
            budget.release(written);
          }
          try {
            if (await tmpFile.exists()) await tmpFile.delete();
          } catch (_) {}
        }
      }
    }
    return null;
  }

  static Future<void> _saveManifest(
    String bundleDirPath,
    OfflineBundleManifest manifest,
  ) async {
    final file = File('$bundleDirPath${Platform.pathSeparator}$manifestFilename');
    final tmp = File('${file.path}.tmp');
    final generation = manifest.generation + 1;
    final snapshot = jsonEncode({...manifest.toJson(), 'generation': generation});
    await tmp.writeAsString(snapshot, flush: true);
    final staged = await _readCandidate(tmp);
    if (staged == null || staged.generation != generation) {
      throw const FormatException('Invalid offline checkpoint');
    }
    if (await _readCandidate(file) != null) {
      final backup = File('${file.path}.bak');
      await (await file.copy('${backup.path}.tmp')).rename(backup.path);
    }
    // Same-directory replacement. Never unlink the primary first.
    await tmp.rename(file.path);
    manifest.generation = generation;
  }

  static Future<OfflineBundleManifest?> _readCandidate(File file) async {
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) { return null; }
      final data = jsonDecode(await file.readAsString());
      if (data is! Map<String, dynamic> ||
          data['ownerMarker'] != ownerMarker ||
          data['assets'] is! List ||
          data['pageUrl'] is! String) { return null; }
      final result = OfflineBundleManifest.fromJson(data);
      final page = Uri.tryParse(result.pageUrl);
      if (page == null || !page.hasAuthority ||
          !const ['http', 'https'].contains(page.scheme) ||
          result.rawHtmlFile != '.pakdm_raw.html' ||
          result.assets.length != (data['assets'] as List).length) { return null; }
      final names = <String>{};
      for (final asset in result.assets) {
        if (!RegExp(r'^asset_\d+\.[a-zA-Z0-9]{1,8}$').hasMatch(asset.localName) ||
            !names.add(asset.localName) || asset.bytes < 0 ||
            !const ['done','pending','failed'].contains(asset.status)) { return null; }
      }
      result.generation = (data['generation'] ?? 0) as int;
      return result.generation < 0 ? null : result;
    } catch (_) {
      return null;
    }
  }

  static Future<OfflineBundleManifest?> _loadManifest(String bundleDirPath) async {
    final file = File('$bundleDirPath${Platform.pathSeparator}$manifestFilename');
    final primary = await _readCandidate(file);
    var best = primary;
    File? recovery;
    for (final suffix in ['.tmp', '.bak']) {
      final candidate = File('${file.path}$suffix');
      final parsed = await _readCandidate(candidate);
      if (parsed == null) { continue; }
      if (best != null && (parsed.pageUrl != best.pageUrl ||
          parsed.generation <= best.generation)) { continue; }
      best = parsed;
      recovery = candidate;
    }
    if (recovery != null) {
      final copy = await recovery.copy('${file.path}.recover');
      await copy.rename(file.path);
    }
    return best;
  }
}
