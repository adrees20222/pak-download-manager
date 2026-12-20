import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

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
  static const String _baseUrl =
      'https://app-updater.adrees-saleem20222.workers.dev/';
  static const String _publicReleasesApi =
      'https://api.github.com/repos/adrees20222/pak-download-manager-releases/releases/tags/';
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

  static String currentPlatformName() {
    if (Platform.isWindows) return 'windows';
    if (Platform.isAndroid) return 'android';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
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
      case 'macos':
        return lower.endsWith('.dmg');
      case 'linux':
        return lower.endsWith('.appimage') || lower.endsWith('.tar.gz');
      default:
        return true;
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

  /// Streams the platform installer (`.exe` on Windows, `.apk` on Android)
  /// into the temporary directory, then launches it in-place.
  static Future<String> downloadAndInstall(
    AppUpdateInfo info, {
    required void Function(int received, int total) onProgress,
  }) async {
    final uri = Uri.parse(info.downloadUrl);
    if (uri.scheme != 'https' && uri.scheme != 'http') {
      throw ArgumentError('Unsupported update URL scheme: ${uri.scheme}');
    }

    final tempDir = await getTemporaryDirectory();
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

    final client = http.Client();
    IOSink? sink;
    try {
      final request = http.Request('GET', uri);
      final streamed = await client.send(request);
      if (streamed.statusCode != 200) {
        throw HttpException('Update download failed: HTTP ${streamed.statusCode}');
      }

      final total = streamed.contentLength ?? info.assetSize;
      var received = 0;

      final partFile = File(partPath);
      sink = partFile.openWrite();

      await for (final chunk in streamed.stream) {
        sink.add(chunk);
        received += chunk.length;
        onProgress(received, total);
      }

      await sink.flush();
      await sink.close();
      sink = null;

      final targetFile = File(filePath);
      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await partFile.rename(filePath);

      if (Platform.isWindows && filePath.toLowerCase().endsWith('.exe')) {
        await Process.start(filePath, [], mode: ProcessStartMode.detached);
        exit(0);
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
    } finally {
      await sink?.close();
      client.close();
    }
  }
}
