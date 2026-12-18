import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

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

class MediaFormatOption {
  final String label;
  final String extension;
  final int? sizeBytes;
  final String directUrl;

  const MediaFormatOption({
    required this.label,
    required this.extension,
    this.sizeBytes,
    required this.directUrl,
  });

  String get sizeLabel {
    if (sizeBytes == null || sizeBytes! <= 0) return 'Unknown size';
    final mb = sizeBytes! / (1024 * 1024);
    if (mb < 1) {
      return '${(sizeBytes! / 1024).toStringAsFixed(0)} KB';
    }
    return '${mb.toStringAsFixed(1)} MB';
  }
}

class PlaylistEntry {
  final String title;
  final String url;
  const PlaylistEntry({required this.title, required this.url});
}

class MediaInspectionResult {
  final String title;
  final bool isPlaylist;
  final List<MediaFormatOption> formats;
  final List<PlaylistEntry> playlistEntries;

  const MediaInspectionResult({
    required this.title,
    this.isPlaylist = false,
    this.formats = const [],
    this.playlistEntries = const [],
  });
}

class MediaToolStatus {
  final String? ytDlpPath;
  final String? ffmpegPath;

  const MediaToolStatus({this.ytDlpPath, this.ffmpegPath});

  bool get hasYtDlp => ytDlpPath != null;
  bool get hasFfmpeg => ffmpegPath != null;
}

/// Media & Playlist resolver for YouTube, TikTok (no watermark), Instagram,
/// Facebook, and 1,000+ sites, with exact pre-download resolution & size info.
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

  static bool isMediaSiteUrl(String rawUrl) {
    final host = Uri.tryParse(rawUrl.trim())?.host.toLowerCase() ?? '';
    return _mediaHosts.any((h) => host == h || host.endsWith('.$h'));
  }

  static String sanitizeTitle(String title) {
    final cleaned = title
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .trim();
    if (cleaned.isEmpty) return 'video';
    return cleaned.length > 90 ? cleaned.substring(0, 90) : cleaned;
  }

  /// Inspects a YouTube, TikTok, Instagram, or Facebook URL and returns
  /// available resolutions with exact file sizes (or playlist items).
  static Future<MediaInspectionResult> inspectUrl(String rawUrl) async {
    final url = rawUrl.trim();
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';

    if (host.contains('youtube.com') || host.contains('youtu.be')) {
      return _inspectYouTube(url);
    }
    if (host.contains('tiktok.com')) {
      return _inspectTikTok(url);
    }
    return _inspectGenericSocial(url);
  }

  static Future<MediaInspectionResult> _inspectYouTube(String url) async {
    final yt = YoutubeExplode();
    try {
      final parsed = Uri.parse(url);
      final isPlaylist = parsed.path.contains('/playlist') ||
          (parsed.queryParameters.containsKey('list') &&
              !parsed.queryParameters.containsKey('v'));

      if (isPlaylist) {
        final playlist = await yt.playlists.get(url);
        final videos = await yt.playlists.getVideos(url).take(50).toList();
        return MediaInspectionResult(
          title: playlist.title,
          isPlaylist: true,
          playlistEntries: videos
              .map((v) => PlaylistEntry(title: v.title, url: v.url))
              .toList(),
        );
      }

      final video = await yt.videos.get(url);
      final manifest = await yt.videos.streams.getManifest(video.id);

      final formats = <MediaFormatOption>[];

      // Muxed streams (video + audio together, directly playable everywhere)
      final muxed = manifest.muxed.toList()
        ..sort((a, b) =>
            b.videoResolution.height.compareTo(a.videoResolution.height));
      for (final s in muxed) {
        formats.add(MediaFormatOption(
          label: '${s.qualityLabel} (${s.container.name.toUpperCase()})',
          extension: s.container.name,
          sizeBytes: s.size.totalBytes,
          directUrl: s.url.toString(),
        ));
      }

      // Highest-bitrate Audio-only stream
      final audioStreams = manifest.audioOnly.toList()
        ..sort((a, b) => b.bitrate.compareTo(a.bitrate));
      if (audioStreams.isNotEmpty) {
        final bestAudio = audioStreams.first;
        formats.add(MediaFormatOption(
          label: 'Audio Only (${bestAudio.container.name.toUpperCase()})',
          extension: bestAudio.container.name == 'mp4' ? 'm4a' : bestAudio.container.name,
          sizeBytes: bestAudio.size.totalBytes,
          directUrl: bestAudio.url.toString(),
        ));
      }

      if (formats.isEmpty) {
        throw Exception('No downloadable streams found for this YouTube video.');
      }

      return MediaInspectionResult(title: video.title, formats: formats);
    } finally {
      yt.close();
    }
  }

  /// Resolves a single YouTube video URL to its best matching direct stream URL
  /// (used when batch-downloading playlists).
  static Future<MediaFormatOption?> resolveBestYouTubeStream(
    String videoUrl, {
    bool audioOnly = false,
  }) async {
    final res = await _inspectYouTube(videoUrl);
    if (res.formats.isEmpty) return null;
    if (audioOnly) {
      return res.formats.last;
    }
    return res.formats.first;
  }

  static Future<MediaInspectionResult> _inspectTikTok(String url) async {
    final apiUri = Uri.parse(
        'https://www.tikwm.com/api/?url=${Uri.encodeComponent(url)}&hd=1');
    final resp = await http.get(apiUri).timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) {
      throw HttpException('TikTok resolver returned HTTP ${resp.statusCode}');
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is! Map<String, dynamic> || decoded['data'] is! Map) {
      throw Exception('Could not extract TikTok video.');
    }
    final data = decoded['data'] as Map<String, dynamic>;
    final title = (data['title'] ?? 'tiktok_video').toString();
    final formats = <MediaFormatOption>[];

    Future<void> addIfValid(String label, String ext, dynamic rawUrl, dynamic sizeHint) async {
      final u = rawUrl?.toString() ?? '';
      if (!u.startsWith('http')) return;
      var size = (sizeHint is num) ? sizeHint.toInt() : null;
      size ??= await _probeContentLength(u);
      formats.add(MediaFormatOption(
        label: label,
        extension: ext,
        sizeBytes: size,
        directUrl: u,
      ));
    }

    await addIfValid('HD No-Watermark (MP4)', 'mp4', data['hdplay'], data['hd_size']);
    await addIfValid('Standard No-Watermark (MP4)', 'mp4', data['play'], data['size']);
    await addIfValid('Audio Only (MP3)', 'mp3', data['music'], null);

    if (formats.isEmpty) {
      throw Exception('No TikTok media streams found.');
    }

    return MediaInspectionResult(title: title, formats: formats);
  }

  static Future<MediaInspectionResult> _inspectGenericSocial(String url) async {
    final resp = await http.get(
      Uri.parse(url),
      headers: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120.0 Safari/537.36',
      },
    ).timeout(const Duration(seconds: 15));

    if (resp.statusCode != 200) {
      throw HttpException('Page returned HTTP ${resp.statusCode}');
    }

    final ogVideo = RegExp(
      r'''<meta[^>]+property=["']og:video(?::secure_url)?["'][^>]+content=["']([^"']+)["']''',
      caseSensitive: false,
    ).firstMatch(resp.body)?.group(1);

    final ogTitle = RegExp(
          r'''<meta[^>]+property=["']og:title["'][^>]+content=["']([^"']+)["']''',
          caseSensitive: false,
        ).firstMatch(resp.body)?.group(1) ??
        'social_video';

    if (ogVideo == null || !ogVideo.startsWith('http')) {
      throw Exception(
        'Could not extract direct stream (private video or login required).',
      );
    }

    final cleanUrl = ogVideo.replaceAll('&amp;', '&');
    final size = await _probeContentLength(cleanUrl);
    return MediaInspectionResult(
      title: ogTitle,
      formats: [
        MediaFormatOption(
          label: 'Video (MP4)',
          extension: 'mp4',
          sizeBytes: size,
          directUrl: cleanUrl,
        ),
      ],
    );
  }

  static Future<int?> _probeContentLength(String url) async {
    try {
      final resp =
          await http.head(Uri.parse(url)).timeout(const Duration(seconds: 6));
      final len = resp.headers['content-length'];
      return len != null ? int.tryParse(len) : null;
    } catch (_) {
      return null;
    }
  }

  // --- Desktop FFmpeg / yt-dlp helpers (Windows / macOS / Linux) ---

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
        final winget = File('$localApp\\Microsoft\\WinGet\\Links\\$name');
        if (await winget.exists()) return winget.path;
      }
    }
    return null;
  }

  static Future<String> installFfmpeg({
    void Function(String status)? onStatus,
  }) async {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        'Converter FFmpeg auto-install is supported on Windows desktop.',
      );
    }
    final dir = await toolsDir();
    final zipFile = File('${dir.path}\\ffmpeg_tmp.zip');
    final target = File('${dir.path}\\ffmpeg.exe');

    onStatus?.call('Downloading FFmpeg...');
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
}
