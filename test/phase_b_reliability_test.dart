import 'package:pak_download_manager/services/capture_lease.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/offline_bundle_runner.dart';
import 'package:pak_download_manager/widgets/popup_window_app.dart';
import 'package:pak_download_manager/widgets/torrent_picker_dialog.dart';

class _AllowLoopbackHttpOverrides extends HttpOverrides {}

class _FakeTorrentController extends DownloadController {
  final Map<int, Completer<Map<String, dynamic>>> completers = {};
  int pollCallsForId(int id) => _pollCounts[id] ?? 0;
  final Map<int, int> _pollCounts = {};

  @override
  Future<Map<String, dynamic>> inspectTorrent(
    String source, {
    bool? allowPublicTrackers,
    int timeoutSecs = 30,
    int inspectId = 0,
  }) {
    final c = Completer<Map<String, dynamic>>();
    completers[inspectId] = c;
    return c.future;
  }

  @override
  Map<String, dynamic> pollTorrentInspectStatus(int inspectId) {
    _pollCounts[inspectId] = (_pollCounts[inspectId] ?? 0) + 1;
    return {
      'ok': true,
      'status': {
        'stage': 'searching_peers',
        'message': 'Polling inspect #$inspectId',
        'peers': inspectId,
      },
    };
  }

  @override
  bool cancelTorrentInspect(int inspectId) => true;
}

void main() {
  test('failed commit can retry once within the original lease only', () {
    final record = <String,dynamic>{'status':'PENDING_CAPTURE','expiresAt':90};
    expect(CaptureLease.begin(record, 85), isTrue);
    expect(CaptureLease.begin(record, 86), isFalse);
    CaptureLease.saveFailed(record, 88);
    expect(CaptureLease.begin(record, 89), isTrue);
    CaptureLease.saveFailed(record, 91);
    expect(CaptureLease.begin(record, 92), isFalse);
    expect(record['status'], 'EXPIRED');
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    OfflineBundleRunner.allowLoopbackForTest = false;
    AppProfile.clearOverridesForTest();
  });

  testWidgets(
      'INVARIANT #02/#16: PopupWindowApp closes immediately after durable Start (no 2nd progress popup)',
      (tester) async {
    const testToken = '0123456789abcdef0123456789abcdef';
    var closed = false;
    var capturePosts = 0;

    await tester.pumpWidget(
      PopupWindowApp(
        payload: const {
          'kind': 'download',
          'url': 'https://example.org/Ubuntu.iso',
          'filename': 'Ubuntu.iso',
          'fileSize': 10485760,
        },
        ipcTokenOverrideForTest: testToken,
        ipcTransportForTest: (method, path, body) async {
          if (method == 'POST' && path == '/capture') {
            capturePosts++;
            return (
              statusCode: HttpStatus.ok,
              body: <String, dynamic>{
                'ok': true,
                'taskId': '42',
                'mainWindowHidden': true,
              },
            );
          }
          return (statusCode: HttpStatus.notFound, body: <String, dynamic>{});
        },
        onCloseForTest: () => closed = true,
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Start Download'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Must close immediately once durable save is confirmed (zero 2nd progress popup)
    expect(capturePosts, 1);
    expect(closed, isTrue);
    expect(find.text('Download in Background'), findsNothing);
    expect(find.text('Open Main Window'), findsNothing);
  });

  testWidgets(
      'INVARIANT #16: PopupWindowApp stays open with error on durable queue save failure',
      (tester) async {
    const testToken = '0123456789abcdef0123456789abcdef';
    var closed = false;

    await tester.pumpWidget(
      PopupWindowApp(
        payload: const {
          'kind': 'download',
          'url': 'https://example.org/Ubuntu.iso',
          'filename': 'Ubuntu.iso',
          'fileSize': 10485760,
        },
        ipcTokenOverrideForTest: testToken,
        ipcTransportForTest: (method, path, body) async {
          if (method == 'POST' && path == '/capture') {
            return (
              statusCode: HttpStatus.internalServerError,
              body: <String, dynamic>{'ok': false, 'error': 'Disk full'},
            );
          }
          return (statusCode: HttpStatus.notFound, body: <String, dynamic>{});
        },
        onCloseForTest: () => closed = true,
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Start Download'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(closed, isFalse);
    expect(find.textContaining('Failed to queue download'), findsOneWidget);
  });

  testWidgets(
      'INVARIANT #16: Expired browser lease locks both submit buttons',
      (tester) async {
    const testToken = '0123456789abcdef0123456789abcdef';
    var closed = false;

    await tester.pumpWidget(
      PopupWindowApp(
        payload: const {
          'kind': 'download',
          'url': 'https://example.org/Ubuntu.iso',
          'filename': 'Ubuntu.iso',
          'fileSize': 10485760,
        },
        ipcTokenOverrideForTest: testToken,
        ipcTransportForTest: (method, path, body) async {
          if (method == 'POST' && path == '/capture') {
            return (
              statusCode: HttpStatus.conflict,
              body: <String, dynamic>{'ok': false, 'error': 'CAPTURE_EXPIRED'},
            );
          }
          return (statusCode: HttpStatus.notFound, body: <String, dynamic>{});
        },
        onCloseForTest: () => closed = true,
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Start Download'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(closed, isFalse);
    expect(find.textContaining('Capture expired'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton,'Start Download')).onPressed, isNull);
    expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton,'Download Later')).onPressed, isNull);
  });

  test('BUG 07 & BUG 09: Bundle Pause/Resume stays race-free and Retry Failed re-fetches only failed assets',
      () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      OfflineBundleRunner.allowLoopbackForTest = true;
      final tmp = await Directory.systemTemp.createTemp('pakdm_bug07_09_');
      AppProfile.setOverridesForTest(supportDir: tmp.path, configDir: tmp.path);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var failAsset2 = true;
      final hits = <String, int>{};

      server.listen((req) async {
        final p = req.uri.path;
        hits[p] = (hits[p] ?? 0) + 1;
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (p == '/a2.css' && failAsset2) {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..write('payload-for-$p');
        await req.response.close();
      });

      try {
        final base = 'http://127.0.0.1:${server.port}';
        final ctrl = DownloadController();
        ctrl.defaultSaveDir = tmp.path;

        final uiId = await ctrl.addOfflineBundle(
          pageUrl: '$base/article',
          pageTitle: 'Study Notes',
          htmlContent: '<html><body><link rel="stylesheet" href="$base/a1.css"></body></html>',
          assetUrls: ['$base/a1.css', '$base/a2.css'],
        );
        expect(uiId, greaterThan(0));
        final item = ctrl.items.firstWhere((e) => e.uiId == uiId);

        // Rapid Pause -> immediate Resume race test (BUG 07)
        await Future<void>.delayed(const Duration(milliseconds: 15));
        ctrl.pauseOrCancel(item);
        expect(item.status, DownloadItemStatus.paused);
        ctrl.resumeOrRetry(item);
        expect(item.status, DownloadItemStatus.running);

        // Wait until first run completes (1 done, 1 failed)
        for (var i = 0; i < 60 && item.status != DownloadItemStatus.completed; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(item.status, DownloadItemStatus.completed);
        expect(item.bundleAssetsDone, 1);
        expect(item.bundleAssetsFailed, 1);
        final a1HitsAfterFirstRun = hits['/a1.css'] ?? 0;
        expect(a1HitsAfterFirstRun, greaterThanOrEqualTo(1));

        // Now server recovers /a2.css -> invoke Retry Failed (BUG 09)
        failAsset2 = false;
        await ctrl.retryFailedBundleAssets(item);
        for (var i = 0; i < 60 && item.status != DownloadItemStatus.completed; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(item.status, DownloadItemStatus.completed);
        expect(item.bundleAssetsDone, 2);
        expect(item.bundleAssetsFailed, 0);
        // Completed asset /a1.css MUST NOT be re-downloaded during Retry Failed
        expect(hits['/a1.css'], a1HitsAfterFirstRun);
        expect(await ctrl.flushStateNow(), isTrue);
        ctrl.dispose();
      } finally {
        await server.close(force: true);
        if (await tmp.exists()) await tmp.delete(recursive: true);
      }
    }, _AllowLoopbackHttpOverrides());
  });

  test('BUG 08: OfflineBundleRunner recovers completed disk assets after abrupt mid-transfer crash',
      () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      OfflineBundleRunner.allowLoopbackForTest = true;
      final tmp = await Directory.systemTemp.createTemp('pakdm_bug08_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final hits = <String, int>{};

      server.listen((req) async {
        hits[req.uri.path] = (hits[req.uri.path] ?? 0) + 1;
        req.response
          ..statusCode = HttpStatus.ok
          ..write('fresh-body-${req.uri.path}');
        await req.response.close();
      });

      try {
        final base = 'http://127.0.0.1:${server.port}';
        final bundleDir = await OfflineBundleRunner.prepareBundle(
          pageUrl: '$base/page',
          pageTitle: 'Crash Recovery',
          htmlContent: '<html><body>Crash Test</body></html>',
          assetUrls: ['$base/img1.png', '$base/img2.png'],
          saveRootDir: tmp.path,
        );

        // Simulate abrupt crash where asset_0.png was finalized on disk right
        // before manifest checkpoint flushed, and asset_1.png left a stray .tmp
        final assetsDir = '$bundleDir${Platform.pathSeparator}assets';
        await File('$assetsDir${Platform.pathSeparator}asset_0.png')
            .writeAsString('already-downloaded-bytes');
        final strayTmp = File('$assetsDir${Platform.pathSeparator}asset_1.png.tmp');
        await strayTmp.writeAsString('half-written-junk');

        final res = await OfflineBundleRunner.runBundle(
          bundleDirPath: bundleDir,
          token: BundleCancelToken(),
          minRequiredFreeBytes: 0,
        );
        expect(res.completed, isTrue);
        expect(res.assetsDone, 2);
        expect(res.assetsFailed, 0);
        expect(await strayTmp.exists(), isFalse,
            reason: 'Stray .tmp files must be removed on crash recovery');
        expect(hits['/img1.png'], isNull,
            reason: 'Already-finalized asset_0.png must be adopted without re-downloading');
        expect(hits['/img2.png'], 1);
      } finally {
        await server.close(force: true);
        if (await tmp.exists()) await tmp.delete(recursive: true);
      }
    }, _AllowLoopbackHttpOverrides());
  });

  testWidgets('BUG 11: Completing old torrent inspect does not cancel active Retry timer',
      (tester) async {
    final ctrl = _FakeTorrentController();
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TorrentPickerDialog(
            controller: ctrl,
            source: 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
          ),
        ),
      ),
    );
    await tester.pump();
    expect(ctrl.completers.containsKey(1), isTrue);

    // Advance 16s so Retry button appears during slow inspect #1
    await tester.pump(const Duration(seconds: 16));
    expect(find.text('Retry'), findsOneWidget);

    // Tap Retry -> launches inspect #2 while inspect #1 is still pending
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(ctrl.completers.containsKey(2), isTrue);

    // Old inspect #1 finishes late with an error -> MUST NOT cancel inspect #2's timer
    ctrl.completers[1]!.complete({'ok': false, 'error': 'old timeout'});
    await tester.pump();

    final pollsBefore = ctrl.pollCallsForId(2);
    await tester.pump(const Duration(milliseconds: 900));
    final pollsAfter = ctrl.pollCallsForId(2);
    expect(pollsAfter, greaterThan(pollsBefore),
        reason: 'Inspect #2 progress poll timer must stay alive after old #1 resolves');

    // Cleanly complete inspect #2
    ctrl.completers[2]!.complete({
      'ok': true,
      'info': {
        'name': 'Debian.iso',
        'is_private': false,
        'from_cache': false,
        'files': [
          {'index': 0, 'name': 'Debian.iso', 'length': 4096},
        ],
      },
    });
    await tester.pumpAndSettle();
    expect(find.text('Debian.iso'), findsAtLeastNWidgets(1));
  });
}
