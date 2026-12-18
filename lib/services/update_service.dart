import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

/// Metadata returned by the central Cloudflare Worker update proxy.
class AppUpdateInfo {
  final String tagName;
  final String name;
  final String body;
  final int assetSize;
  final String downloadUrl;

  const AppUpdateInfo({
    required this.tagName,
    required this.name,
    required this.body,
    required this.assetSize,
    required this.downloadUrl,
  });

  factory AppUpdateInfo.fromJson(Map<String, dynamic> json) {
    return AppUpdateInfo(
      tagName: (json['tag_name'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      body: (json['body'] ?? '').toString(),
      assetSize: (json['asset_size'] is num)
          ? (json['asset_size'] as num).toInt()
          : int.tryParse('${json['asset_size'] ?? 0}') ?? 0,
      downloadUrl: (json['download_url'] ?? '').toString(),
    );
  }
}

/// Central Cloudflare Worker update service (zero hardcoded credentials).
class UpdateService {
  static const String appCode = 'pakdm';
  static const String _baseUrl =
      'https://app-updater.adrees-saleem20222.workers.dev/';

  static Uri get updateEndpoint =>
      Uri.parse('$_baseUrl?app=$appCode');

  /// Checks the central Cloudflare Worker for a newer release.
  /// Returns [AppUpdateInfo] if an update is available, or `null` otherwise.
  static Future<AppUpdateInfo?> checkForUpdate({
    http.Client? client,
    String? currentVersionOverride,
  }) async {
    final httpClient = client ?? http.Client();
    final shouldClose = client == null;
    try {
      final response = await httpClient
          .get(updateEndpoint)
          .timeout(const Duration(seconds: 15));

      if (response.statusCode != 200) {
        return null;
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }

      final info = AppUpdateInfo.fromJson(decoded);
      if (info.tagName.isEmpty || info.downloadUrl.isEmpty) {
        return null;
      }

      final currentVersion = currentVersionOverride ??
          (await PackageInfo.fromPlatform()).version;

      if (isNewerVersion(info.tagName, currentVersion)) {
        return info;
      }
      return null;
    } finally {
      if (shouldClose) {
        httpClient.close();
      }
    }
  }

  /// Compares two semantic version strings (ignoring leading `v` or `+build`).
  /// Returns `true` when [remoteTag] is strictly newer than [currentVersion].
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

  /// Streams the APK from [downloadUrl] into the temporary directory,
  /// reporting `(receivedBytes, totalBytes)` progress, then opens the installer.
  static Future<String> downloadAndInstall(
    AppUpdateInfo info, {
    required void Function(int received, int total) onProgress,
  }) async {
    final uri = Uri.parse(info.downloadUrl);
    if (uri.scheme != 'https' && uri.scheme != 'http') {
      throw ArgumentError('Unsupported update URL scheme: ${uri.scheme}');
    }

    final tempDir = await getTemporaryDirectory();
    final safeTag = info.tagName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final filePath = '${tempDir.path}${Platform.pathSeparator}pakdm_$safeTag.apk';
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

      await OpenFilex.open(filePath);
      return filePath;
    } finally {
      await sink?.close();
      client.close();
    }
  }
}
