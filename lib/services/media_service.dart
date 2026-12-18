import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

enum MediaQuality {
  best('Best Available (Auto)', 'bv*+ba/b'),
  p2160('2160p (4K UHD)', 'bv*[height<=2160]+ba/b[height<=2160]'),
  p1440('1440p (2K QHD)', 'bv*[height<=1440]+ba/b[height<=1440]'),
  p1080('1080p (Full HD)', 'bv*[height<=1080]+ba/b[height<=1080]'),
  p720('720p (HD)', 'bv*[height<=720]+ba/b[height<=720]'),
  p480('480p (SD)', 'bv*[height<=480]+ba/b[height<=480]'),
  p360('360p (Low Data)', 'bv*[height<=360]+ba/b[height<=360]'),
  audioMp3('Audio Only (MP3 320kbps)', 'ba/b'),
  audioM4a('Audio Only (M4A)', 'ba/b');

  final String label;
  final String formatSelector;
  const MediaQuality(this.label, this.formatSelector);

  bool get isAudioOnly =>
      this == MediaQuality.audioMp3 || this == MediaQuality.audioM4a;
}

class MediaToolStatus {
  final String? ytDlpPath;
  final String? ffmpegPath;

  const MediaToolStatus({this.ytDlpPath, this.ffmpegPath});

  bool get hasYtDlp => ytDlpPath != null;
  bool get hasFfmpeg => ffmpegPath != null;
}

/// Manages local `yt-dlp` and `ffmpeg` execution for 100% offline
/// TikTok (no-watermark), Facebook, Instagram, and YouTube playlist/video downloads.
class MediaService {
  static const _mediaHosts = [
    'youtube.com',
    'youtu.be',
    'tiktok.com',
    'instagram.com',
    'facebook.com',
    'fb.watch',
    'twitter.com',
    'x.com',
    'vimeo.com',
    'dailymotion.com',
    'twitch.tv',
    'soundcloud.com',
  ];

  /// Returns `true` if [rawUrl] belongs to a supported social/video platform.
  static bool isMediaSiteUrl(String rawUrl) {
    final host = Uri.tryParse(rawUrl.trim())?.host.toLowerCase() ?? '';
    return _mediaHosts.any((h) => host == h || host.endsWith('.$h'));
  }

  /// Downloads official `ffmpeg` build into `tools/` on Windows.
  static Future<String> installFfmpeg({
    void Function(String status)? onStatus,
  }) async {
    if (!Platform.isWindows) {
      throw UnsupportedError('Install ffmpeg using your system package manager.');
    }
    final dir = await toolsDir();
    final zipFile = File('${dir.path}\\ffmpeg_tmp.zip');
    final target = File('${dir.path}\\ffmpeg.exe');

    onStatus?.call('Downloading FFmpeg archive...');
    final uri = Uri.parse(
        'https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip');
    final client = http.Client();
    IOSink? sink;
    try {
      final streamed = await client.send(http.Request('GET', uri));
      if (streamed.statusCode != 200) {
        throw HttpException('Failed to download ffmpeg: HTTP ${streamed.statusCode}');
      }
      var got = 0;
      sink = zipFile.openWrite();
      await for (final chunk in streamed.stream) {
        sink.add(chunk);
        got += chunk.length;
        onStatus?.call('Downloading FFmpeg: ${(got / (1024 * 1024)).toStringAsFixed(1)} MB');
      }
      await sink.flush();
      await sink.close();
      sink = null;

      onStatus?.call('Extracting ffmpeg.exe...');
      final res = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        "Expand-Archive -Path '${zipFile.path}' -DestinationPath '${dir.path}\\ff_ext' -Force; "
            "Get-ChildItem -Recurse -Filter ffmpeg.exe '${dir.path}\\ff_ext' | Select-Object -First 1 | Copy-Item -Destination '${target.path}' -Force; "
            "Remove-Item -Recurse -Force '${dir.path}\\ff_ext', '${zipFile.path}'",
      ]);
      if (res.exitCode != 0 || !await target.exists()) {
        throw Exception('Failed to extract ffmpeg.exe');
      }
      return target.path;
    } finally {
      await sink?.close();
      client.close();
    }
  }
  static Future<Directory> toolsDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}${Platform.pathSeparator}tools');
    await dir.create(recursive: true);
    return dir;
  }

  static Future<MediaToolStatus> detectTools() async {
    final tools = await toolsDir();
    final ytName = Platform.isWindows ? 'yt-dlp.exe' : 'yt-dlp';
    final ffName = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';

    return MediaToolStatus(
      ytDlpPath: await _findBinary(ytName, tools),
      ffmpegPath: await _findBinary(ffName, tools),
    );
  }

  static Future<String?> _findBinary(String name, Directory tools) async {
    final local = File('${tools.path}${Platform.pathSeparator}$name');
    if (await local.exists()) return local.path;

    final pathEnv = Platform.environment['PATH'] ?? '';
    final sep = Platform.isWindows ? ';' : ':';
    for (final dir in pathEnv.split(sep)) {
      if (dir.trim().isEmpty) continue;
      final candidate = File('${dir.trim()}${Platform.pathSeparator}$name');
      if (await candidate.exists()) return candidate.path;
    }

    if (Platform.isWindows) {
      final localApp = Platform.environment['LOCALAPPDATA'] ?? '';
      if (localApp.isNotEmpty) {
        final winget = File(
            '$localApp\\Microsoft\\WinGet\\Links\\$name');
        if (await winget.exists()) return winget.path;
      }
    }
    return null;
  }

  /// Downloads the official `yt-dlp` binary from GitHub Releases directly
  /// into the local `tools/` directory (no server needed).
  static Future<String> installOrUpdateYtDlp({
    void Function(int received, int total)? onProgress,
  }) async {
    final dir = await toolsDir();
    final assetName = Platform.isWindows
        ? 'yt-dlp.exe'
        : Platform.isMacOS
            ? 'yt-dlp_macos'
            : 'yt-dlp';
    final targetName = Platform.isWindows ? 'yt-dlp.exe' : 'yt-dlp';
    final target = File('${dir.path}${Platform.pathSeparator}$targetName');
    final part = File('${target.path}.part');

    final uri = Uri.parse(
        'https://github.com/yt-dlp/yt-dlp/releases/latest/download/$assetName');
    final client = http.Client();
    IOSink? sink;
    try {
      final streamed = await client.send(http.Request('GET', uri));
      if (streamed.statusCode != 200) {
        throw HttpException('Failed to download yt-dlp: HTTP ${streamed.statusCode}');
      }
      final total = streamed.contentLength ?? 0;
      var received = 0;
      sink = part.openWrite();
      await for (final chunk in streamed.stream) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
      await sink.close();
      sink = null;

      if (await target.exists()) await target.delete();
      await part.rename(target.path);

      if (!Platform.isWindows) {
        await Process.run('chmod', ['+x', target.path]);
      }
      return target.path;
    } finally {
      await sink?.close();
      client.close();
    }
  }

  /// Builds safe `yt-dlp` arguments with `--ignore-config` to prevent arbitrary
  /// user config injection.
  static List<String> buildArguments({
    required String url,
    required String saveDir,
    required MediaQuality quality,
    required bool allowPlaylist,
    required bool embedSubtitles,
    required bool skipSponsors,
    String? ffmpegPath,
  }) {
    final args = <String>[
      '--ignore-config',
      '--newline',
      '--encoding',
      'utf-8',
      '-P',
      saveDir,
      '-o',
      allowPlaylist
          ? '%(playlist_title,uploader)s/%(title)s.%(ext)s'
          : '%(title)s.%(ext)s',
      '-f',
      quality.formatSelector,
      if (!allowPlaylist) '--no-playlist' else '--yes-playlist',
    ];

    if (ffmpegPath != null) {
      args.addAll(['--ffmpeg-location', ffmpegPath]);
    }

    if (quality == MediaQuality.audioMp3) {
      args.addAll(['-x', '--audio-format', 'mp3', '--embed-thumbnail', '--add-metadata']);
    } else if (quality == MediaQuality.audioM4a) {
      args.addAll(['-x', '--audio-format', 'm4a', '--embed-thumbnail', '--add-metadata']);
    } else {
      args.addAll(['--merge-output-format', 'mp4']);
    }

    if (embedSubtitles && !quality.isAudioOnly) {
      args.addAll(['--write-subs', '--write-auto-subs', '--embed-subs']);
    }
    if (skipSponsors) {
      args.addAll(['--sponsorblock-remove', 'sponsor']);
    }

    args.add(url);
    return args;
  }

  /// Runs a media/playlist download locally via `yt-dlp`, streaming status lines.
  static Future<int> downloadMedia({
    required String ytDlpPath,
    required String url,
    required String saveDir,
    required MediaQuality quality,
    required bool allowPlaylist,
    required bool embedSubtitles,
    required bool skipSponsors,
    String? ffmpegPath,
    required void Function(String line) onOutput,
  }) async {
    final args = buildArguments(
      url: url,
      saveDir: saveDir,
      quality: quality,
      allowPlaylist: allowPlaylist,
      embedSubtitles: embedSubtitles,
      skipSponsors: skipSponsors,
      ffmpegPath: ffmpegPath,
    );

    final proc = await Process.start(
      ytDlpPath,
      args,
      environment: {'PYTHONIOENCODING': 'utf-8'},
    );

    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(onOutput);
    proc.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(onOutput);

    return proc.exitCode;
  }
}
