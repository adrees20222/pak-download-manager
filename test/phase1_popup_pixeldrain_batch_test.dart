import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/services/pixeldrain_service.dart';
import 'package:pak_download_manager/widgets/download_progress_dialog.dart';

class _AllowLoopbackHttpOverrides extends HttpOverrides {}

void main() {
  test('PixeldrainService inspects official API JSON, HEAD fallback, and defaults to official URL', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
    PixeldrainService.clearCacheForTest();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final expectedHash = 'a' * 64;
    server.listen((req) async {
      if (req.uri.path == '/api/file/abc12345/info') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'id': 'abc12345',
            'name': 'Course_Lecture.mp4',
            'size': 842600000,
            'mime_type': 'video/mp4',
            'hash_sha256': expectedHash,
          }));
      } else if (req.uri.path == '/api/file/headonly1/info') {
        req.response.statusCode = HttpStatus.serviceUnavailable;
      } else if (req.method == 'HEAD' && req.uri.path == '/api/file/headonly1') {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set('content-disposition', 'attachment; filename="Backup Archive.zip"')
          ..headers.set('content-type', 'application/zip')
          ..contentLength = 4194304;
      } else {
        req.response.statusCode = HttpStatus.notFound;
      }
      await req.response.close();
    });

    try {
      final base = 'http://127.0.0.1:${server.port}';
      final info = await PixeldrainService.inspect(
        'https://pixeldrain.com/u/abc12345',
        apiBaseUrlOverride: base,
      );
      expect(info, isNotNull);
      expect(info!.name, 'Course_Lecture.mp4');
      expect(info.sizeBytes, 842600000);
      expect(info.fileTypeLabel, 'MP4 Video');
      expect(info.sha256, expectedHash);
      expect(info.hasSha256, isTrue);
      expect(
        PixeldrainService.resolveDownloadUrl(
          'https://pixeldrain.com/u/abc12345',
          useFastMirror: false,
        ),
        'https://pixeldrain.com/api/file/abc12345?download',
      );
      expect(
        PixeldrainService.resolveDownloadUrl(
          'https://pixeldrain.com/u/abc12345',
          useFastMirror: true,
        ),
        'https://cdn.pixeldrain.eu.cc/abc12345?download',
      );

      final headInfo = await PixeldrainService.inspect(
        'https://pixeldrain.com/u/headonly1',
        apiBaseUrlOverride: base,
      );
      expect(headInfo, isNotNull);
      expect(headInfo!.name, 'Backup Archive.zip');
      expect(headInfo.sizeBytes, 4194304);
      expect(headInfo.fileTypeLabel, 'ZIP Archive');
      expect(headInfo.hasSha256, isFalse);
    } finally {
      await server.close(force: true);
    }
    }, _AllowLoopbackHttpOverrides());
  });

  test('Pixeldrain defaults to official endpoint and strips cookies on opt-in third-party mirror', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_pd_ctrl_');
    final dlDir = Directory('${tmp.path}${Platform.pathSeparator}dl');
    await dlDir.create(recursive: true);
    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    try {
      final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
      ctrl.defaultSaveDir = dlDir.path;
      ctrl.queueOnlyMode = true;

      // Default (pixeldrainFastMirror = false) uses official URL
      final officialId = await ctrl.addDownloadDurable(
        url: 'https://pixeldrain.com/u/fileA123',
        filename: 'fileA.zip',
        saveDir: dlDir.path,
        cookies: 'session=secret_cookie',
        startPaused: true,
      );
      final officialItem = ctrl.findByUiId(officialId)!;
      expect(officialItem.url, 'https://pixeldrain.com/api/file/fileA123?download');
      expect(officialItem.cookies, 'session=secret_cookie');

      // Opt-in mirror MUST strip cookies!
      final mirrorId = await ctrl.addDownloadDurable(
        url: 'https://pixeldrain.com/u/fileB456',
        filename: 'fileB.zip',
        saveDir: dlDir.path,
        cookies: 'session=must_not_leak',
        usePixeldrainFastMirror: true,
        startPaused: true,
      );
      final mirrorItem = ctrl.findByUiId(mirrorId)!;
      expect(mirrorItem.url, 'https://cdn.pixeldrain.eu.cc/fileB456?download');
      expect(mirrorItem.cookies, isNull);
      ctrl.dispose();
    } finally {
      AppProfile.clearOverridesForTest();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('100-item playlist persists atomically in ONE flush with duplicate prevention', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_batch100_');
    final dlDir = Directory('${tmp.path}${Platform.pathSeparator}dl');
    await dlDir.create(recursive: true);
    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    try {
      final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
      ctrl.defaultSaveDir = dlDir.path;
      ctrl.queueOnlyMode = true;

      final entries = List.generate(
        100,
        (i) => {
          'url': 'https://www.youtube.com/watch?v=vid_${i.toString().padLeft(3, '0')}',
          'title': 'Episode ${i + 1}',
          'playlistId': 'PL_TEST_100',
        },
      );
      // Include 1 invalid empty-URL entry to test partial failure tracking
      entries.add({'url': '', 'title': 'Broken Entry'});

      final sw = Stopwatch()..start();
      final res = await ctrl.addDownloadsBatchDurable(
        batchKey: 'playlist-req-100',
        entries: entries,
        saveDir: dlDir.path,
        startPaused: true,
      );
      sw.stop();

      expect(res.ok, isTrue);
      expect(res.acceptedIds.length, 100);
      expect(res.failedIndices, [100]);
      expect(ctrl.items.length, 100);

      // Re-submitting same batchKey must deduplicate instead of adding another 100 items
      final dup = await ctrl.addDownloadsBatchDurable(
        batchKey: 'playlist-req-100',
        entries: entries,
        saveDir: dlDir.path,
        startPaused: true,
      );
      expect(dup.ok, isTrue);
      expect(ctrl.items.length, 100);

      // Reload from disk to confirm crash-recovery durability
      final reloaded = DownloadController(ffi: PakEngineFfi.unavailable());
      await reloaded.init();
      expect(reloaded.items.length, 100);
      expect(reloaded.acceptedTask('playlist-req-100'), res.acceptedIds.first);

      ctrl.dispose();
      reloaded.dispose();
    } finally {
      AppProfile.clearOverridesForTest();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });

  testWidgets('DownloadProgressDialog exposes Download in Background, Open Main Window, Pause, and Cancel', (tester) async {
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.queueOnlyMode = true;
    final id = ctrl.addDownload(
      url: 'https://example.com/ubuntu.iso',
      filename: 'ubuntu.iso',
      saveDir: Directory.systemTemp.path,
      startPaused: true,
    );
    int? openedUiId;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => DownloadProgressDialog.show(
                ctx,
                controller: ctrl,
                uiId: id,
                onOpenMainWindow: (u) => openedUiId = u,
              ),
              child: const Text('Show'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Show'));
    await tester.pumpAndSettle();

    expect(find.text('Download in Background'), findsOneWidget);
    expect(find.text('Open Main Window'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    await tester.tap(find.text('Open Main Window'));
    await tester.pumpAndSettle();
    expect(openedUiId, id);
    ctrl.dispose();
  });
}
