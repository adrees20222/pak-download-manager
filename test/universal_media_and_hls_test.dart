import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/hls_pipeline_service.dart';
import 'package:pak_download_manager/services/media_stream_ranker.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => Directory.systemTemp.path,
    );
  });
  test('MediaStreamRanker uses multi-signal ranking and keeps genuine <15s clips', () {
    final adDomain = DetectedMediaCandidate(
      url: 'https://doubleclick.net/video/preroll.mp4',
      pageUrl: 'https://example.com/watch',
      title: 'Ad',
      mediaKind: 'mp4',
      durationSeconds: 10,
      isMuted: true,
      isAutoplay: true,
    );
    final genuineShort = DetectedMediaCandidate(
      url: 'https://cdn.example.com/clips/intro.mp4',
      pageUrl: 'https://example.com/watch',
      referer: 'https://example.com/watch',
      title: 'Short Clip',
      mediaKind: 'mp4',
      durationSeconds: 10,
      isMuted: false,
      isAutoplay: false,
      isPlayerVisible: true,
    );
    final mainFeature = DetectedMediaCandidate(
      url: 'https://cdn.example.com/hls/master.m3u8',
      pageUrl: 'https://example.com/watch',
      referer: 'https://example.com/watch',
      title: 'Main Video',
      mediaKind: 'hls',
      durationSeconds: 600,
      isMuted: false,
      isPlayerVisible: true,
    );

    expect(MediaStreamRanker.scoreCandidate(adDomain).isLikelyAd, isTrue);
    expect(MediaStreamRanker.scoreCandidate(genuineShort).isLikelyAd, isFalse);

    final ranked = MediaStreamRanker.rankAndFilter([
      adDomain,
      genuineShort,
      mainFeature,
    ]);
    expect(ranked.length, 2);
    expect(ranked.first.url, mainFeature.url);
    expect(ranked.last.url, genuineShort.url);
  });

  test('DRM classification returns explicit states for Widevine/SAMPLE-AES vs AES-128 vs unencrypted', () {
    const drmBody = '''#EXTM3U
#EXT-X-VERSION:5
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://fairplay.example.com/key"
#EXTINF:6.0,
seg0.ts
#EXT-X-ENDLIST
''';
    const customBody = '''#EXTM3U
#EXT-X-KEY:METHOD=PROPRIETARY-XOR,URI="https://example.com/k"
#EXTINF:6.0,
seg0.ts
#EXT-X-ENDLIST
''';
    const clearBody = '''#EXTM3U
#EXTINF:6.0,
seg0.ts
#EXT-X-ENDLIST
''';

    expect(
      MediaStreamRanker.classifyHlsEncryption(drmBody).state,
      StreamDrmState.drmProtected,
    );
    expect(
      MediaStreamRanker.classifyHlsEncryption(customBody).state,
      StreamDrmState.unsupportedEncryption,
    );
    expect(
      MediaStreamRanker.classifyHlsEncryption(clearBody).state,
      StreamDrmState.authorizedUnencryptedStream,
    );
  });

  test('HlsPlaylistParser parses Master variants, relative segments, EXT-X-MAP, discontinuity & Live/VOD', () {
    const master = '''#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",URI="audio/en.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=1280x720,AUDIO="aud"
720p/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=450000,RESOLUTION=640x360
360p/index.m3u8
''';
    final parsedMaster = HlsPlaylistParser.parse(
      master,
      Uri.parse('https://cdn.example.com/v1/master.m3u8'),
    );
    expect(parsedMaster.isMaster, isTrue);
    expect(parsedMaster.variants.length, 2);
    expect(parsedMaster.variants.first.resolution, '1280x720');
    expect(
      parsedMaster.variants.first.uri.toString(),
      'https://cdn.example.com/v1/720p/index.m3u8',
    );
    expect(parsedMaster.mediaTracks.first.language, 'en');

    const mediaVod = '''#EXTM3U
#EXT-X-MAP:URI="init.mp4"
#EXTINF:4.0,
seg0.ts
#EXT-X-DISCONTINUITY
#EXTINF:4.0,
seg1.ts
#EXT-X-ENDLIST
''';
    final parsedVod = HlsPlaylistParser.parse(
      mediaVod,
      Uri.parse('https://cdn.example.com/v1/720p/index.m3u8'),
    );
    expect(parsedVod.isMaster, isFalse);
    expect(parsedVod.isLive, isFalse);
    expect(parsedVod.segments.length, 2);
    expect(parsedVod.segments[1].discontinuity, isTrue);
    expect(
      parsedVod.segments[0].initMapUri.toString(),
      'https://cdn.example.com/v1/720p/init.mp4',
    );
  });

  test('HlsDownloadPipeline resumes from last verified segment and detects 403 expiry', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_hls_test_');
    var seg0Hits = 0;
    var expireSeg2 = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      if (req.uri.path == '/seg0.ts') {
        seg0Hits++;
        req.response
          ..statusCode = 200
          ..add([1, 2, 3, 4]);
      } else if (req.uri.path == '/seg1.ts') {
        req.response
          ..statusCode = 200
          ..add([5, 6, 7, 8]);
      } else if (req.uri.path == '/seg2.ts') {
        if (expireSeg2) {
          req.response.statusCode = 403;
        } else {
          req.response
            ..statusCode = 200
            ..add([9, 10, 11, 12]);
        }
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final client = http.Client();
    try {
      final base = 'http://127.0.0.1:${server.port}';
      final segs = [
        HlsSegment(index: 0, uri: Uri.parse('$base/seg0.ts'), duration: 4),
        HlsSegment(index: 1, uri: Uri.parse('$base/seg1.ts'), duration: 4),
        HlsSegment(index: 2, uri: Uri.parse('$base/seg2.ts'), duration: 4),
      ];
      final cpFile = File('${tmp.path}${Platform.pathSeparator}hls_cp.json');

      // Pause right after seg0 completes
      var cancelAfterFirst = false;
      final r1 = await HlsDownloadPipeline.downloadSegments(
        client: client,
        segments: segs,
        workDir: tmp,
        checkpointFile: cpFile,
        playlistUrl: '$base/index.m3u8',
        headers: const {},
        isCancelled: () => cancelAfterFirst,
        onProgress: (done, _, __) {
          if (done >= 1) cancelAfterFirst = true;
        },
      );
      expect(r1.completed, isFalse);
      expect(seg0Hits, 1);

      // Resume -> seg0 must NOT be re-requested; seg2 returns 403 -> expired=true
      expireSeg2 = true;
      final r2 = await HlsDownloadPipeline.downloadSegments(
        client: client,
        segments: segs,
        workDir: tmp,
        checkpointFile: cpFile,
        playlistUrl: '$base/index.m3u8',
        headers: const {},
        isCancelled: () => false,
      );
      expect(seg0Hits, 1);
      expect(r2.expired, isTrue);

      // Refresh & complete seg2
      expireSeg2 = false;
      final r3 = await HlsDownloadPipeline.downloadSegments(
        client: client,
        segments: segs,
        workDir: tmp,
        checkpointFile: cpFile,
        playlistUrl: '$base/index.m3u8',
        headers: const {},
        isCancelled: () => false,
      );
      expect(r3.completed, isTrue);
      expect(r3.bytesWritten, 12);
    } finally {
      client.close();
      await server.close(force: true);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    }
  });

  test('DownloadController end-to-end executes HlsDownloadPipeline for master.m3u8', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_ctrl_hls_');
    final hits = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      hits.add(req.uri.path);
      if (req.uri.path == '/master.m3u8') {
        req.response
          ..statusCode = 200
          ..write('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=1280x720\nmedia.m3u8\n');
      } else if (req.uri.path == '/media.m3u8') {
        req.response
          ..statusCode = 200
          ..write('#EXTM3U\n#EXTINF:2.0,\nseg0.ts\n#EXTINF:2.0,\nseg1.ts\n#EXT-X-ENDLIST\n');
      } else if (req.uri.path == '/seg0.ts') {
        req.response
          ..statusCode = 200
          ..add([1, 2, 3, 4, 5]);
      } else if (req.uri.path == '/seg1.ts') {
        req.response
          ..statusCode = 200
          ..add([6, 7, 8, 9, 10]);
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.defaultSaveDir = tmp.path;
    try {
      final id = ctrl.addDownload(
        url: 'http://127.0.0.1:${server.port}/master.m3u8',
        filename: 'stream.mp4',
        saveDir: tmp.path,
      );
      final item = ctrl.findByUiId(id)!;
      for (var i = 0; i < 120 && item.status == DownloadItemStatus.running; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(item.status, DownloadItemStatus.completed,
          reason: 'bytes=${item.downloadedBytes} hits=$hits err=${item.error}');
      expect(item.finalPath, isNotNull);
      final outBytes = await File(item.finalPath!).readAsBytes();
      expect(outBytes, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
    } finally {
      ctrl.dispose();
      AppProfile.clearOverridesForTest();
      await server.close(force: true);
      try {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });
}
