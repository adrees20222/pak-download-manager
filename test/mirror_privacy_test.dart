import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/offline_bundle_runner.dart';
import 'package:pak_download_manager/services/pixeldrain_service.dart';

class _AllowLoopbackHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    OfflineBundleRunner.allowLoopbackForTest = false;
    OfflineBundleRunner.freeDiskSpaceProviderForTest = null;
    PixeldrainService.clearCacheForTest();
    AppProfile.clearOverridesForTest();
  });
  test('Mirror task strips original cookies and private Referer', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_bug04_');
      AppProfile.setOverridesForTest(supportDir: tmp.path, configDir: tmp.path);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      const expectedSha =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      server.listen((req) async {
        if (req.uri.path == '/api/file/TestId99/info') {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'success': true,
                'id': 'TestId99',
                'name': 'Ubuntu_Study_Pack.zip',
                'size': 12345678,
                'mime_type': 'application/zip',
                'hash_sha256': expectedSha,
              }),
            );
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      try {
        PixeldrainService.apiBaseUrlOverrideForTest =
            'http://127.0.0.1:${server.port}';
        final ctrl = DownloadController();
        ctrl.defaultSaveDir = tmp.path;
        final uiId = await ctrl.addDownloadDurable(
          url: 'https://pixeldrain.com/u/TestId99',
          cookies: 'session=abc',
          startPaused: true,
        );
        expect(uiId, greaterThan(0));
        final item = ctrl.items.firstWhere((i) => i.uiId == uiId);
        expect(item.filename, 'Ubuntu_Study_Pack.zip');
        expect(item.totalBytes, 12345678);
        expect(item.expectedSha256, expectedSha);
        expect(item.url, 'https://pixeldrain.com/api/file/TestId99?download');

        // Opt-in mirror strips cookies while keeping official SHA-256
        final mirrorUiId = await ctrl.addDownloadDurable(
          url: 'https://pixeldrain.com/u/TestId99',
          cookies: 'session=secret',
          referer: 'https://pixeldrain.com/u/TestId99?session=fixture',
          usePixeldrainFastMirror: true,
          startPaused: true,
        );
        final mirrorItem = ctrl.items.firstWhere((i) => i.uiId == mirrorUiId);
        expect(
          mirrorItem.url,
          'https://cdn.pixeldrain.eu.cc/TestId99?download',
        );
        expect(mirrorItem.cookies, isNull);
        expect(mirrorItem.expectedSha256, expectedSha);
        final progress = ctrl.taskProgress(uiId)!;
        expect(progress.containsKey('url'), isFalse);
        expect(progress.containsKey('cookies'), isFalse);
        ctrl.duplicateRule = 'skip';
        CaptureOutcome? outcome;
        final skipped = await ctrl.addDownloadDurable(
          url: 'https://pixeldrain.com/u/TestId99',
          startPaused: true,
          onOutcome: (v) => outcome = v,
        );
        expect(skipped, -1);
        expect(outcome, CaptureOutcome.duplicateSkipped);
        ctrl.dispose();
        expect(mirrorItem.referer, isNull);
      } finally {
        await server.close(force: true);
        if (await tmp.exists()) await tmp.delete(recursive: true);
      }
    }, _AllowLoopbackHttpOverrides());
  });
}
