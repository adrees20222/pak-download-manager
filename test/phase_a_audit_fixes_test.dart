import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/bookmarks_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/offline_bundle_runner.dart';
import 'package:pak_download_manager/services/pixeldrain_service.dart';
import 'package:pak_download_manager/widgets/add_download_dialog.dart';
import 'package:pak_download_manager/widgets/browser_tab_view.dart';

class _AllowLoopbackHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    OfflineBundleRunner.allowLoopbackForTest = false;
    OfflineBundleRunner.freeDiskSpaceProviderForTest = null;
    PixeldrainService.clearCacheForTest();
    AppProfile.clearOverridesForTest();
    BrowserTabView.platformSupportedOverrideForTest = null;
  });

  testWidgets('BUG 01: BrowserTabView renders with zero overflow on 360x800 mobile',
      (tester) async {
    BrowserTabView.platformSupportedOverrideForTest = true;
    final tmp = Directory.systemTemp.createTempSync('pakdm_bug01_');
    AppProfile.setOverridesForTest(supportDir: tmp.path, configDir: tmp.path);
    final errors = <FlutterErrorDetails>[];
    final prevOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      errors.add(details);
    };
    try {
      tester.view.physicalSize = const Size(720, 1604);
      tester.view.devicePixelRatio = 2.0; // 360 x 802 logical dp (CPH2711)
      addTearDown(tester.view.reset);

      final ctrl = DownloadController();
      ctrl.defaultSaveDir = tmp.path;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserTabView(controller: ctrl),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final overflowErrors = errors
          .where((e) => e.toString().toLowerCase().contains('overflowed'))
          .toList();
      expect(overflowErrors, isEmpty,
          reason: 'Mobile toolbar must not overflow at 360dp width');
      expect(find.byTooltip('More browser actions'), findsOneWidget);
      final urlFieldSize = tester.getSize(find.byType(TextField).first);
      expect(urlFieldSize.width, greaterThanOrEqualTo(120),
          reason: 'URL TextField must remain usable on 360dp screen');

      ctrl.dispose();
    } finally {
      FlutterError.onError = prevOnError;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });

  test('fresh store is empty and migration removes exact seeds only',
      () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_quick_access_');
    AppProfile.setOverridesForTest(supportDir: tmp.path, configDir: tmp.path);
    try {
      final svc = BookmarksService();
      await svc.init(forceReload: true);
      expect(svc.bookmarks, isEmpty);

      // Remove the exact untouched seed, preserve an edited seed and custom
      // user bookmark.
      final file = File('${tmp.path}${Platform.pathSeparator}browser_bookmarks.json');
      await file.writeAsString(jsonEncode({
        'show_bar': true,
        'folders': [
          {'id': 'default', 'name': 'Favorites', 'sort_order': 0},
          {'id': 'tools', 'name': 'Research', 'sort_order': 2},
        ],
        'bookmarks': [
          {
            'id': 'bm_seed_0',
            'title': 'YouTube',
            'url': 'https://m.youtube.com',
            'folder_id': 'media',
            'sort_order': 0,
          },
          {
            'id': 'bm_seed_1',
            'title': 'My Instagram',
            'url': 'https://www.instagram.com',
            'folder_id': 'media',
            'sort_order': 1,
          },
          {
            'id': 'bm_seed_6',
            'title': 'GitHub',
            'url': 'https://github.com',
            'folder_id': 'tools',
            'sort_order': 6,
          },
          {
            'id': 'bm_custom_1',
            'title': 'My Docs',
            'url': 'https://example.org/docs',
            'folder_id': 'default',
            'sort_order': 7,
          },
        ],
      }));
      final migratedSvc = BookmarksService();
      await migratedSvc.init(forceReload: true);
      expect(migratedSvc.bookmarks.any((b) => b.id == 'bm_seed_0'), isFalse);
      expect(migratedSvc.bookmarks.firstWhere((b) => b.id == 'bm_seed_1').title,
          'My Instagram');
      expect(migratedSvc.bookmarks.any((b) => b.id == 'bm_seed_6'), isFalse);
      expect(
        migratedSvc.bookmarks.firstWhere((b) => b.id == 'bm_custom_1').url,
        'https://example.org/docs',
      );
    } finally {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    }
  });

  test('BUG 02: OfflineBundleRunner strictly enforces shared byte budget under concurrency',
      () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      OfflineBundleRunner.allowLoopbackForTest = true;
      final tmp = await Directory.systemTemp.createTemp('pakdm_bug02_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = List<int>.filled(768, 65); // 768 bytes each
      server.listen((req) async {
        // Small artificial delay so all 4 workers run concurrently
        await Future<void>.delayed(const Duration(milliseconds: 25));
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload);
        await req.response.close();
      });

      try {
        final base = 'http://127.0.0.1:${server.port}';
        final bundleDir = await OfflineBundleRunner.prepareBundle(
          pageUrl: '$base/page',
          pageTitle: 'Budget Test',
          htmlContent: '<html><body>Test</body></html>',
          assetUrls: [
            '$base/a1.bin',
            '$base/a2.bin',
            '$base/a3.bin',
            '$base/a4.bin',
          ],
          saveRootDir: tmp.path,
        );

        final res = await OfflineBundleRunner.runBundle(
          bundleDirPath: bundleDir,
          token: BundleCancelToken(),
          maxTotalBytes: 1024,
          concurrency: 4,
          minRequiredFreeBytes: 0,
        );

        expect(res.completed, isTrue);
        expect(res.totalBytes, lessThanOrEqualTo(1024),
            reason: 'Concurrent workers must NEVER exceed shared maxTotalBytes');
        expect(res.assetsDone, 1);
        expect(res.assetsFailed, 3);

        // Verify actual bytes on disk inside assets/ match cap with zero stray .tmp files
        final assetsDir =
            Directory('$bundleDir${Platform.pathSeparator}assets');
        var diskTotal = 0;
        var tmpCount = 0;
        await for (final f in assetsDir.list()) {
          if (f is File) {
            if (f.path.endsWith('.tmp')) tmpCount++;
            diskTotal += await f.length();
          }
        }
        expect(tmpCount, 0);
        expect(diskTotal, lessThanOrEqualTo(1024));

        // Free-space pre-check test
        OfflineBundleRunner.freeDiskSpaceProviderForTest = (_) async => 100;
        final lowDiskRes = await OfflineBundleRunner.runBundle(
          bundleDirPath: bundleDir,
          token: BundleCancelToken(),
          minRequiredFreeBytes: 1024 * 1024,
        );
        expect(lowDiskRes.completed, isFalse);
        expect(lowDiskRes.error, contains('Insufficient free disk space'));
      } finally {
        await server.close(force: true);
        if (await tmp.exists()) await tmp.delete(recursive: true);
      }
    }, _AllowLoopbackHttpOverrides());
  });

  test('BUG 03: OfflineBundleRunner isolates cookies and Referer across ports/origins/downgrades',
      () async {
    // Unit-level HTTPS -> HTTP downgrade checks
    expect(
      OfflineBundleRunner.buildSafeReferer(
        Uri.parse('https://example.com/private?token=abc'),
        Uri.parse('http://example.com/img.png'),
      ),
      isNull,
    );
    expect(
      OfflineBundleRunner.buildSafeReferer(
        Uri.parse('https://example.com/private?token=abc'),
        Uri.parse('https://cdn.other.com/img.png'),
      ),
      'https://example.com/',
    );
    expect(
      OfflineBundleRunner.isSameOrigin(
        Uri.parse('http://127.0.0.1:8080/a'),
        Uri.parse('http://127.0.0.1:8081/b'),
      ),
      isFalse,
    );

    await HttpOverrides.runWithHttpOverrides(() async {
      OfflineBundleRunner.allowLoopbackForTest = true;
      final tmp = await Directory.systemTemp.createTemp('pakdm_bug03_');
      final serverA = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serverB = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

      String? cookieOnA;
      String? refererOnA;
      String? cookieOnB;
      String? refererOnB;

      serverA.listen((req) async {
        cookieOnA = req.headers.value('cookie');
        refererOnA = req.headers.value('referer');
        req.response
          ..statusCode = HttpStatus.ok
          ..write('same-origin-ok');
        await req.response.close();
      });
      serverB.listen((req) async {
        cookieOnB = req.headers.value('cookie');
        refererOnB = req.headers.value('referer');
        req.response
          ..statusCode = HttpStatus.ok
          ..write('other-port-ok');
        await req.response.close();
      });

      try {
        final pageUrl = 'http://127.0.0.1:${serverA.port}/page?secret=sample';
        final bundleDir = await OfflineBundleRunner.prepareBundle(
          pageUrl: pageUrl,
          pageTitle: 'Origin Privacy Test',
          htmlContent: '<html><body>Test</body></html>',
          assetUrls: [
            'http://127.0.0.1:${serverA.port}/same.css',
            'http://127.0.0.1:${serverB.port}/cross.css',
          ],
          saveRootDir: tmp.path,
        );

        final res = await OfflineBundleRunner.runBundle(
          bundleDirPath: bundleDir,
          token: BundleCancelToken(),
          cookies: 'session=secret_cookie',
          minRequiredFreeBytes: 0,
        );
        expect(res.completed, isTrue);
        expect(cookieOnA, 'session=secret_cookie');
        expect(refererOnA, pageUrl);
        expect(cookieOnB, isNull,
            reason: 'Cookies MUST NOT be sent to a different port on the same host');
        expect(refererOnB, 'http://127.0.0.1:${serverA.port}/',
            reason: 'Cross-origin Referer MUST NOT leak path or query string');
      } finally {
        await serverA.close(force: true);
        await serverB.close(force: true);
        if (await tmp.exists()) await tmp.delete(recursive: true);
      }
    }, _AllowLoopbackHttpOverrides());
  });

  test('BUG 04: Centralized Pixeldrain preparation runs on direct durable/silent capture paths',
      () async {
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
            ..write(jsonEncode({
              'success': true,
              'id': 'TestId99',
              'name': 'Ubuntu_Study_Pack.zip',
              'size': 12345678,
              'mime_type': 'application/zip',
              'hash_sha256': expectedSha,
            }));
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
          usePixeldrainFastMirror: true,
          startPaused: true,
        );
        final mirrorItem = ctrl.items.firstWhere((i) => i.uiId == mirrorUiId);
        expect(mirrorItem.url, 'https://cdn.pixeldrain.eu.cc/TestId99?download');
        expect(mirrorItem.cookies, isNull);
        expect(mirrorItem.expectedSha256, expectedSha);
        ctrl.dispose();
      } finally {
        await server.close(force: true);
        if (await tmp.exists()) await tmp.delete(recursive: true);
      }
    }, _AllowLoopbackHttpOverrides());
  });

  testWidgets('BUG 05: AddDownloadDialog resets stale Pixeldrain filename and SHA-256 on URL switch',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('pakdm_bug05_');
    AppProfile.setOverridesForTest(supportDir: tmp.path, configDir: tmp.path);
    const shaA =
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const shaB =
        'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

    PixeldrainService.inspectOverrideForTest = (url) async {
      final id = PixeldrainService.extractFileId(url);
      if (id == 'FileA111') {
        return const PixeldrainFileInfo(
          fileId: 'FileA111',
          name: 'Archive_A.zip',
          sizeBytes: 2048,
          mimeType: 'application/zip',
          sha256: shaA,
          fromOfficialApi: true,
        );
      }
      if (id == 'FileB222') {
        return const PixeldrainFileInfo(
          fileId: 'FileB222',
          name: 'Video_B.mp4',
          sizeBytes: 4096,
          mimeType: 'video/mp4',
          sha256: shaB,
          fromOfficialApi: true,
        );
      }
      return null;
    };

    try {
      final ctrl = DownloadController();
      ctrl.defaultSaveDir = tmp.path;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AddDownloadDialog(controller: ctrl)),
        ),
      );
      await tester.pump();

      // Expand Advanced options so the Expected SHA-256 TextField is mounted (#09)
      await tester.tap(find.textContaining('Advanced options'));
      await tester.pumpAndSettle();

      final urlField = find.byType(TextField).at(0);
      final nameField = find.byType(TextField).at(1);
      final shaField = find.byType(TextField).at(3);

      // 1. Enter Pixeldrain File A
      await tester.enterText(urlField, 'https://pixeldrain.com/u/FileA111');
      await tester.pump();
      await tester.pump();

      expect(
        tester.widget<TextField>(nameField).controller?.text,
        'Archive_A.zip',
      );
      expect(
        tester.widget<TextField>(shaField).controller?.text,
        shaA,
      );

      // 2. Replace URL with Pixeldrain File B -> MUST NOT keep stale File A name/hash
      await tester.enterText(urlField, 'https://pixeldrain.com/u/FileB222');
      await tester.pump();
      await tester.pump();

      expect(
        tester.widget<TextField>(nameField).controller?.text,
        'Video_B.mp4',
      );
      expect(
        tester.widget<TextField>(shaField).controller?.text,
        shaB,
      );

      // 3. Switch to non-Pixeldrain URL -> MUST clear auto-filled SHA-256 & name
      await tester.enterText(urlField, 'https://example.org/plain.iso');
      await tester.pump();
      await tester.pump();
      expect(tester.widget<TextField>(nameField).controller?.text, isEmpty);
      expect(tester.widget<TextField>(shaField).controller?.text, isEmpty);

      ctrl.dispose();
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });
}
