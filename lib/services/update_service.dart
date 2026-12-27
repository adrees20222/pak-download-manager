import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

/// Metadata returned by the central Cloudflare Worker update proxy.
class AppUpdateInfo {
  final String tagName;
  final String name;
  final String body;
  final String assetName;
  final int assetSize;
  final String downloadUrl;

  const AppUpdateInfo({
    required this.tagName,
    required this.name,
    required this.body,
    this.assetName = '',
    required this.assetSize,
    required this.downloadUrl,
  });

  factory AppUpdateInfo.fromJson(Map<String, dynamic> json) {
    return AppUpdateInfo(
      tagName: (json['tag_name'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      body: (json['body'] ?? '').toString(),
      assetName: (json['asset_name'] ?? '').toString(),
      assetSize: (json['asset_size'] is num)
          ? (json['asset_size'] as num).toInt()
          : int.tryParse('${json['asset_size'] ?? 0}') ?? 0,
      downloadUrl: (json['download_url'] ?? '').toString(),
    );
  }
}

/// Central Cloudflare Worker update service (zero hardcoded credentials).
/// Automatically selects the Windows `.exe` installer on Windows and the
/// matching CPU ABI `.apk` (`arm64-v8a`, `armeabi-v7a`, `x86_64`) on Android.
class UpdateService {
  static const String appCode = 'pakdm';
  static const String releasePublicKeyHex =
      '99991d761f3d04112f2c346cf4f04354624178419ccbe6a49579ab9a2f123929';
  static const String _releaseDownloadBase =
      'https://github.com/adrees20222/pak-download-manager/releases/download/';
  static const String _baseUrl =
      'https://app-updater.adrees-saleem20222.workers.dev/';
  static const String _publicReleasesApi =
      'https://api.github.com/repos/adrees20222/pak-download-manager/releases/tags/';
  static const _channel = MethodChannel('com.pakdm/share');

  static Future<String> detectTargetArch() async {
    if (Platform.isWindows) return 'x64';
    if (Platform.isAndroid) {
      try {
        final abi = await _channel.invokeMethod<String>('getDeviceAbi');
        if (abi != null && abi.isNotEmpty) return abi;
      } catch (_) {}
      return 'arm64-v8a';
    }
    return 'x64';
  }

  /// Classifies the installed Android distribution track from its `versionCode`
  /// (`v1.6.3` shipped `v7a=1040`, `arm64=2040`, `x86_64=4040`, `universal=40`)
  /// so OTA updates stay strictly on a monotonically compatible track and NEVER
  /// fall back from a split ABI APK to a lower-versionCode universal APK.
  static String detectInstalledAndroidTrack(int versionCode) {
    if (versionCode >= 4000) return 'x86_64';
    if (versionCode >= 2000) return 'arm64-v8a';
    if (versionCode >= 1000) return 'armeabi-v7a';
    return 'universal';
  }

  /// Validates that an Android candidate APK is upgrade-compatible with the
  /// installed [installedVersionCode] and [deviceAbi] without requiring
  /// uninstall or triggering `INSTALL_FAILED_VERSION_DOWNGRADE`.
  static ({bool ok, String? reason}) validateAndroidUpgradeCandidate({
    required int installedVersionCode,
    required String deviceAbi,
    required String candidateAssetName,
    int? candidateVersionCode,
  }) {
    final lower = candidateAssetName.toLowerCase();
    if (!lower.endsWith('.apk')) {
      return (ok: false, reason: 'Candidate asset is not an Android APK.');
    }
    final installedTrack = detectInstalledAndroidTrack(installedVersionCode);
    final isUniversalAsset = lower.contains('universal') ||
        (!lower.contains('arm64-v8a') &&
            !lower.contains('armeabi-v7a') &&
            !lower.contains('x86_64'));

    if (installedTrack != 'universal') {
      if (isUniversalAsset) {
        if (candidateVersionCode == null ||
            candidateVersionCode <= installedVersionCode) {
          return (
            ok: false,
            reason:
                'Blocked split ($installedTrack, code $installedVersionCode) -> universal downgrade fallback.',
          );
        }
      } else if (!lower.contains(installedTrack.toLowerCase())) {
        return (
          ok: false,
          reason:
              'Blocked mismatched Android ABI track ($candidateAssetName for installed $installedTrack).',
        );
      }
    } else if (!isUniversalAsset && !lower.contains(deviceAbi.toLowerCase())) {
      return (
        ok: false,
        reason:
            'Candidate split APK ($candidateAssetName) does not match device ABI ($deviceAbi).',
      );
    }

    if (candidateVersionCode != null &&
        candidateVersionCode <= installedVersionCode) {
      return (
        ok: false,
        reason:
            'Candidate Android versionCode ($candidateVersionCode) is not newer than installed ($installedVersionCode).',
      );
    }
    return (ok: true, reason: null);
  }

  static String currentPlatformName() {
    if (Platform.isWindows) return 'windows';
    if (Platform.isAndroid) return 'android';
    return 'unknown';
  }

  static Uri buildUpdateEndpoint({String? platform, String? arch}) {
    final p = platform ?? currentPlatformName();
    final a = arch ?? (p == 'android' ? 'arm64-v8a' : 'x64');
    return Uri.parse('$_baseUrl?app=$appCode&platform=$p&arch=$a');
  }

  /// Checks the central Cloudflare Worker for a newer release matching this OS/ABI.
  static Future<AppUpdateInfo?> checkForUpdate({
    http.Client? client,
    String? currentVersionOverride,
    String? platformOverride,
    String? archOverride,
  }) async {
    final httpClient = client ?? http.Client();
    final shouldClose = client == null;
    try {
      final platform = platformOverride ?? currentPlatformName();
      final arch = archOverride ?? await detectTargetArch();
      final endpoint = buildUpdateEndpoint(platform: platform, arch: arch);

      final response = await httpClient
          .get(endpoint)
          .timeout(const Duration(seconds: 15));

      if (response.statusCode != 200) {
        return null;
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }

      var info = AppUpdateInfo.fromJson(decoded);
      if (info.tagName.isEmpty || info.downloadUrl.isEmpty) {
        return null;
      }

      final currentVersion = currentVersionOverride ??
          (await PackageInfo.fromPlatform()).version;

      if (!isNewerVersion(info.tagName, currentVersion)) {
        return null;
      }

      // If the worker returned an asset for a different OS or ABI, resolve the
      // exact matching asset from the release's assets list (or public tag API).
      final targetToCheck =
          info.assetName.isNotEmpty ? info.assetName : info.downloadUrl;
      if (!matchesTarget(targetToCheck, platform: platform, arch: arch)) {
        final assetsList = decoded['assets'];
        AppUpdateInfo? matched;
        if (assetsList is List) {
          matched = pickMatchingAsset(
            baseInfo: info,
            assets: assetsList.whereType<Map<String, dynamic>>().toList(),
            platform: platform,
            arch: arch,
          );
        }
        matched ??= await _resolveFromPublicRelease(
          httpClient,
          info,
          platform: platform,
          arch: arch,
        );
        if (matched != null) {
          info = matched;
        }
      }

      return info;
    } finally {
      if (shouldClose) {
        httpClient.close();
      }
    }
  }

  /// Returns `true` if [downloadUrl] matches the expected OS installer or Android ABI.
  static bool matchesTarget(
    String downloadUrl, {
    required String platform,
    required String arch,
  }) {
    final lower = downloadUrl.toLowerCase();
    switch (platform) {
      case 'windows':
        return lower.endsWith('.exe') || lower.endsWith('.msi');
      case 'android':
        return lower.endsWith('.apk') && lower.contains(arch.toLowerCase());
      default:
        return false;
    }
  }

  /// Selects the best matching asset from a GitHub release `assets` JSON array.
  static AppUpdateInfo? pickMatchingAsset({
    required AppUpdateInfo baseInfo,
    required List<Map<String, dynamic>> assets,
    required String platform,
    required String arch,
  }) {
    for (final asset in assets) {
      final url = (asset['browser_download_url'] ?? asset['download_url'] ?? '')
          .toString();
      if (url.isEmpty) continue;
      if (matchesTarget(url, platform: platform, arch: arch)) {
        final size = (asset['size'] is num)
            ? (asset['size'] as num).toInt()
            : baseInfo.assetSize;
        return AppUpdateInfo(
          tagName: baseInfo.tagName,
          name: baseInfo.name,
          body: baseInfo.body,
          assetSize: size,
          downloadUrl: url,
        );
      }
    }
    return null;
  }

  static Future<AppUpdateInfo?> _resolveFromPublicRelease(
    http.Client client,
    AppUpdateInfo baseInfo, {
    required String platform,
    required String arch,
  }) async {
    try {
      final uri = Uri.parse('$_publicReleasesApi${baseInfo.tagName}');
      final resp = await client.get(uri).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return null;
      final data = jsonDecode(resp.body);
      if (data is! Map<String, dynamic> || data['assets'] is! List) return null;
      return pickMatchingAsset(
        baseInfo: baseInfo,
        assets: (data['assets'] as List).whereType<Map<String, dynamic>>().toList(),
        platform: platform,
        arch: arch,
      );
    } catch (_) {
      return null;
    }
  }

  /// Compares two semantic version strings (ignoring leading `v` or `+build`).
  static bool isNewerVersion(String remoteTag, String currentVersion) {
    final remoteParts = _parseSemver(remoteTag);
    final currentParts = _parseSemver(currentVersion);

    for (var i = 0; i < 3; i++) {
      if (remoteParts[i] > currentParts[i]) return true;
      if (remoteParts[i] < currentParts[i]) return false;
    }
    return false;
  }

  static List<int> _parseSemver(String raw) {
    var cleaned = raw.trim();
    if (cleaned.startsWith('v') || cleaned.startsWith('V')) {
      cleaned = cleaned.substring(1);
    }
    final withoutBuild = cleaned.split('+').first.split('-').first;
    final segments = withoutBuild.split('.');
    return List<int>.generate(3, (i) {
      if (i >= segments.length) return 0;
      return int.tryParse(segments[i].trim()) ?? 0;
    });
  }

  /// Constant-time string comparison for cryptographic digests.
  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length || a.isEmpty) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// Pure-Dart RFC 6234 SHA-256 digest over a byte buffer (zero extra dependencies).
  static String sha256Hex(List<int> data) {
    const k = <int>[
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
      0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
      0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
      0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
      0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
      0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
      0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
      0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
      0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
      0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
      0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    int rotr(int x, int n) => ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);

    var h0 = 0x6a09e667;
    var h1 = 0xbb67ae85;
    var h2 = 0x3c6ef372;
    var h3 = 0xa54ff53a;
    var h4 = 0x510e527f;
    var h5 = 0x9b05688c;
    var h6 = 0x1f83d9ab;
    var h7 = 0x5be0cd19;

    final bitLen = data.length * 8;
    final rem = (data.length + 9) % 64;
    final padLen = rem == 0 ? 0 : 64 - rem;
    final padded = Uint8List(data.length + 1 + padLen + 8);
    padded.setRange(0, data.length, data);
    padded[data.length] = 0x80;
    final bd = ByteData.sublistView(padded);
    bd.setUint32(padded.length - 8, (bitLen ~/ 0x100000000) & 0xffffffff);
    bd.setUint32(padded.length - 4, bitLen & 0xffffffff);

    final w = Uint32List(64);
    for (var offset = 0; offset < padded.length; offset += 64) {
      for (var i = 0; i < 16; i++) {
        w[i] = bd.getUint32(offset + i * 4);
      }
      for (var i = 16; i < 64; i++) {
        final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
      }
      var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (var i = 0; i < 64; i++) {
        final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        final ch = (e & f) ^ ((~e & 0xffffffff) & g);
        final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
        final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final temp2 = (s0 + maj) & 0xffffffff;
        h = g;
        g = f;
        f = e;
        e = (d + temp1) & 0xffffffff;
        d = c;
        c = b;
        b = a;
        a = (temp1 + temp2) & 0xffffffff;
      }
      h0 = (h0 + a) & 0xffffffff;
      h1 = (h1 + b) & 0xffffffff;
      h2 = (h2 + c) & 0xffffffff;
      h3 = (h3 + d) & 0xffffffff;
      h4 = (h4 + e) & 0xffffffff;
      h5 = (h5 + f) & 0xffffffff;
      h6 = (h6 + g) & 0xffffffff;
      h7 = (h7 + h) & 0xffffffff;
    }

    String hex32(int v) => (v & 0xffffffff).toRadixString(16).padLeft(8, '0');
    return '${hex32(h0)}${hex32(h1)}${hex32(h2)}${hex32(h3)}'
        '${hex32(h4)}${hex32(h5)}${hex32(h6)}${hex32(h7)}';
  }

  /// Computes the SHA-256 hex digest of [file] via Rust FFI when loaded,
  /// falling back to pure-Dart SHA-256 when native FFI is unavailable.
  static Future<String> computeFileSha256(File file) async {
    if (PakEngineFfi.shared.isAvailable) {
      final res = PakEngineFfi.shared.verifyFile(file.path);
      final sha = res['sha256']?.toString();
      if (res['ok'] == true && sha != null && sha.length == 64) {
        return sha.toLowerCase();
      }
    }
    final bytes = await file.readAsBytes();
    return sha256Hex(bytes);
  }

  /// Streams the platform installer (`.exe` on Windows, `.apk` on Android)
  /// into the temporary directory, cryptographically authenticates the release
  /// manifest via Ed25519 + exact size + SHA-256, and launches it safely.
  static Future<String> downloadAndInstall(
    AppUpdateInfo info, {
    required void Function(int received, int total) onProgress,
    http.Client? client,
    String? currentVersionOverride,
    int? currentBuildNumberOverride,
    String? deviceAbiOverride,
    Directory? tempDirOverride,
    String? manifestUrlOverride,
    String? signatureUrlOverride,
    bool Function(String pubKeyHex, String message, String sigHex)?
        verifyEd25519Override,
    Future<void> Function(String filePath)? launchInstallerOverride,
    bool allowLoopbackHttpForTest = false,
  }) async {
    final uri = Uri.parse(info.downloadUrl);
    final isLoopback = uri.host == '127.0.0.1' || uri.host == 'localhost';
    if (uri.scheme != 'https' &&
        !(allowLoopbackHttpForTest && uri.scheme == 'http' && isLoopback)) {
      throw ArgumentError(
        'Refusing insecure update URL scheme "${uri.scheme}" (HTTPS required).',
      );
    }

    final currentVersion = currentVersionOverride ??
        (await PackageInfo.fromPlatform()).version;
    if (!isNewerVersion(info.tagName, currentVersion)) {
      throw StateError(
        'Update rollback/replay rejected (${info.tagName} is not newer than $currentVersion).',
      );
    }

    final tempDir = tempDirOverride ?? await getTemporaryDirectory();
    final rawName = info.assetName.isNotEmpty
        ? info.assetName
        : (uri.pathSegments.isNotEmpty && uri.pathSegments.last.contains('.')
            ? uri.pathSegments.last
            : (Platform.isWindows
                ? 'PakDownloadManager-Setup-${info.tagName}.exe'
                : 'pakdm-${info.tagName}.apk'));
    final safeName = rawName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final filePath = '${tempDir.path}${Platform.pathSeparator}$safeName';
    final partPath = '$filePath.part';

    final httpClient = client ?? http.Client();
    final shouldClose = client == null;
    IOSink? sink;
    final partFile = File(partPath);
    try {
      // 1. Fetch & cryptographically verify signed release manifest (Ed25519).
      final manifestUri = Uri.parse(
        manifestUrlOverride ??
            '$_releaseDownloadBase${info.tagName}/update-manifest.json',
      );
      final sigUri = Uri.parse(
        signatureUrlOverride ??
            '$_releaseDownloadBase${info.tagName}/update-manifest.json.sig',
      );
      final manifestResp =
          await httpClient.get(manifestUri).timeout(const Duration(seconds: 15));
      final sigResp =
          await httpClient.get(sigUri).timeout(const Duration(seconds: 15));
      if (manifestResp.statusCode != 200 || sigResp.statusCode != 200) {
        throw HttpException(
          'Signed release manifest unavailable for ${info.tagName}. '
          'Please download manually from GitHub Releases.',
        );
      }
      if (manifestResp.bodyBytes.length > 512 * 1024 ||
          sigResp.bodyBytes.length > 4096) {
        throw const HttpException(
          'Signed update manifest or signature exceeded maximum allowed size.',
        );
      }

      final manifestBody = manifestResp.body;
      final sigHex = sigResp.body.trim();
      final verifier = verifyEd25519Override ??
          ((pk, msg, sig) => PakEngineFfi.shared.verifyEd25519(
                publicKeyHex: pk,
                message: msg,
                signatureHex: sig,
              ));
      if (!verifier(releasePublicKeyHex, manifestBody, sigHex)) {
        throw const FormatException(
          'Update manifest Ed25519 signature verification failed — update aborted.',
        );
      }

      final decodedManifest = jsonDecode(manifestBody);
      if (decodedManifest is! Map<String, dynamic>) {
        throw const FormatException('Invalid signed update manifest JSON.');
      }
      final manifestVersion = (decodedManifest['version'] ?? '').toString();
      if (manifestVersion != info.tagName ||
          !isNewerVersion(manifestVersion, currentVersion)) {
        throw StateError(
          'Signed manifest version mismatch or rollback ($manifestVersion vs ${info.tagName}).',
        );
      }
      final assetsObj = decodedManifest['assets'];
      if (assetsObj is! Map<String, dynamic> || assetsObj[safeName] is! Map) {
        throw StateError(
          'Asset "$safeName" not listed in signed release manifest.',
        );
      }
      final assetEntry = Map<String, dynamic>.from(assetsObj[safeName] as Map);
      final expectedSize = (assetEntry['size'] as num?)?.toInt() ?? 0;
      final expectedSha256 =
          (assetEntry['sha256'] ?? '').toString().trim().toLowerCase();
      if (expectedSize <= 0 || expectedSha256.length != 64) {
        throw const FormatException(
          'Signed manifest missing valid size or SHA-256 digest.',
        );
      }

      // P4-D: Enforce Android versionCode & ABI track compatibility before download.
      if (safeName.toLowerCase().endsWith('.apk')) {
        final installedCode = currentBuildNumberOverride ??
            int.tryParse((await PackageInfo.fromPlatform()).buildNumber) ??
            0;
        if (installedCode > 0) {
          final abi = deviceAbiOverride ?? await detectTargetArch();
          final candCode = (assetEntry['version_code'] as num?)?.toInt();
          final trackCheck = validateAndroidUpgradeCandidate(
            installedVersionCode: installedCode,
            deviceAbi: abi,
            candidateAssetName: safeName,
            candidateVersionCode: candCode,
          );
          if (!trackCheck.ok) {
            throw StateError(
              trackCheck.reason ?? 'Incompatible Android update track.',
            );
          }
        }
      }

      // 2. Stream download to temporary `.part` file.
      final request = http.Request('GET', uri);
      final streamed = await httpClient.send(request);
      if (streamed.statusCode != 200) {
        throw HttpException(
            'Update download failed: HTTP ${streamed.statusCode}');
      }

      final total = streamed.contentLength ?? expectedSize;
      if (streamed.contentLength != null &&
          streamed.contentLength! > expectedSize) {
        throw HttpException(
          'Oversized update stream rejected early: advertised ${streamed.contentLength} bytes, expected $expectedSize bytes.',
        );
      }
      var received = 0;

      sink = partFile.openWrite();
      await for (final chunk in streamed.stream) {
        received += chunk.length;
        if (received > expectedSize) {
          throw HttpException(
            'Oversized update stream rejected early after $received bytes (expected $expectedSize bytes).',
          );
        }
        sink.add(chunk);
        onProgress(received, total > 0 ? total : expectedSize);
      }
      await sink.flush();
      await sink.close();
      sink = null;

      // 3. Enforce exact byte count (reject truncated/partial downloads).
      if (received != expectedSize) {
        throw HttpException(
          'Truncated update download: received $received bytes, expected $expectedSize bytes.',
        );
      }

      // 4. Enforce SHA-256 integrity against the Ed25519-signed manifest.
      final actualSha256 = (await computeFileSha256(partFile)).toLowerCase();
      if (!_constantTimeEquals(actualSha256, expectedSha256)) {
        throw const FormatException(
          'Update SHA-256 checksum mismatch — corrupted download rejected.',
        );
      }

      // 5. Safe atomic rename preserving any previous installer if rename fails.
      final targetFile = File(filePath);
      File? backupFile;
      if (await targetFile.exists()) {
        backupFile = File('$filePath.prev_backup');
        try {
          if (await backupFile.exists()) await backupFile.delete();
          await targetFile.rename(backupFile.path);
        } catch (_) {
          // If backup rename fails (e.g. target locked), fail before overwriting.
          throw FileSystemException(
            'Could not safely replace existing installer.',
            filePath,
          );
        }
      }
      try {
        await partFile.rename(filePath);
        if (backupFile != null && await backupFile.exists()) {
          try {
            await backupFile.delete();
          } catch (_) {}
        }
      } catch (_) {
        if (backupFile != null && await backupFile.exists()) {
          try {
            await backupFile.rename(filePath);
          } catch (_) {}
        }
        rethrow;
      }

      if (launchInstallerOverride != null) {
        await launchInstallerOverride(filePath);
      } else if (Platform.isWindows && filePath.toLowerCase().endsWith('.exe')) {
        final proc =
            await Process.start(filePath, [], mode: ProcessStartMode.detached);
        if (proc.pid > 0) {
          exit(0);
        }
        throw const FileSystemException('Installer process failed to start.');
      } else {
        final openRes = await OpenFilex.open(
          filePath,
          type: filePath.toLowerCase().endsWith('.apk')
              ? 'application/vnd.android.package-archive'
              : null,
        );
        if (openRes.type != ResultType.done) {
          throw Exception(
            'Could not launch installer (${openRes.message}). Please allow "Install unknown apps" for Pak Download Manager.',
          );
        }
      }
      return filePath;
    } catch (_) {
      await sink?.close();
      sink = null;
      try {
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
      rethrow;
    } finally {
      await sink?.close();
      if (shouldClose) {
        httpClient.close();
      }
    }
  }
}
