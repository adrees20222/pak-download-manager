import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/capture_rules.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/models/sound_policy.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/category_router.dart';
import 'package:pak_download_manager/services/desktop_window_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/hls_remux_service.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/services/torrent_status_formatter.dart';

void main() {
  test('1. Existing user legacy strings migrate cleanly into CaptureRules', () {
    final rules = CaptureRules.fromLegacyStrings(
      captureExtsStr: 'mp4, zip, pdf',
      excludePatternsStr: '*ads.example.com/*, *tracker.test/*',
    );
    expect(rules.enabledExtensions, equals({'mp4', 'zip', 'pdf'}));
    expect(rules.excludedAddressPatterns,
        equals(['*ads.example.com/*', '*tracker.test/*']));
    expect(rules.disabledExtensions.contains('bin'), isTrue);
  });

  test('2. Malformed CaptureRules JSON recovers safely to defaults', () {
    final rules = CaptureRules.fromJsonSafe({'enabledExtensions': 12345});
    expect(rules.enabledExtensions.contains('mp4'), isTrue);
    expect(rules.disabledExtensions.contains('bin'), isTrue);
  });

  test('3. Unknown extension is skipped safely in Stage 1', () {
    final rules = CaptureRules.defaults();
    expect(
      rules.evaluateStage1('https://example.com/page_without_ext'),
      CaptureStage1Decision.skipExtensionNotEnabled,
    );
  });

  test('4. Wildcard split-archive extensions match only when enabled', () {
    final defaults = CaptureRules.defaults();
    expect(defaults.isExtensionEnabled('r01'), isFalse);
    expect(defaults.isExtensionEnabled('r01_custom'), isFalse);

    final enabled = defaults.copyWith(
      enabledExtensions: {...defaults.enabledExtensions, 'r0*'},
    );
    expect(enabled.isExtensionEnabled('r01'), isTrue);
    expect(enabled.isExtensionEnabled('readme'), isFalse);
  });

  test('5. minKb applies at response metadata stage and respects unknown size', () {
    final rules = CaptureRules.defaults().copyWith(
      minSizeKb: 100,
      captureUnknownSize: true,
    );
    expect(rules.evaluateStage2Metadata(contentLengthBytes: null), isTrue);
    expect(rules.evaluateStage2Metadata(contentLengthBytes: 50 * 1024), isFalse);
    expect(rules.evaluateStage2Metadata(contentLengthBytes: 150 * 1024), isTrue);

    final strict = rules.copyWith(captureUnknownSize: false);
    expect(strict.evaluateStage2Metadata(contentLengthBytes: null), isFalse);
  });

  test('6. Twice-canceled rule matches normalized host + type, ignores signed query', () {
    var rules = CaptureRules.defaults();
    final t0 = DateTime(2026, 12, 28, 12, 0);
    final first = rules.recordCancel(
      url: 'https://cdn.example.com/file.mp4?token=abc',
      captureType: 'video',
      now: t0,
    );
    expect(first.shouldSuggestExclude, isFalse);

    final second = first.updated.recordCancel(
      url: 'https://cdn.example.com/other.mp4?token=xyz',
      captureType: 'video',
      now: t0.add(const Duration(minutes: 2)),
    );
    expect(second.shouldSuggestExclude, isTrue);
    expect(second.host, equals('cdn.example.com'));
  });

  test('7. Excluded sites, paused sites, and address patterns stay separate internally', () {
    final rules = CaptureRules.defaults().copyWith(
      excludedSites: ['bad.example.com'],
      pausedSites: {'paused.example.com'},
      excludedAddressPatterns: ['*ads.test/*'],
    );
    expect(
      rules.evaluateStage1('https://paused.example.com/a.zip'),
      CaptureStage1Decision.skipPausedSite,
    );
    expect(
      rules.evaluateStage1('https://bad.example.com/a.zip'),
      CaptureStage1Decision.skipExcludedSite,
    );
    expect(
      rules.evaluateStage1('https://cdn.ads.test/a.zip'),
      CaptureStage1Decision.skipExcludedPattern,
    );
  });

  test('8. Legacy 1.6.3 extension getConfig payload remains backward compatible', () {
    final rules = CaptureRules.defaults().copyWith(
      excludedSites: ['site.test'],
      pausedSites: {'paused.test'},
    );
    final payload = rules.toExtensionConfigPayload();
    expect(payload['captureExts'], isA<List>());
    expect(payload['excludePatterns'], contains('*site.test/*'));
    expect(payload['pausedSites'], contains('paused.test'));
    expect(payload['minKb'], equals(64));
  });

  test('9. New installs default Standard mode; switching modes keeps settings', () {
    final ctrl = DownloadController();
    expect(ctrl.proMode, isFalse);
    final beforeExts = ctrl.captureRules.enabledExtensions.length;
    ctrl.toggleProMode();
    expect(ctrl.proMode, isTrue);
    ctrl.toggleProMode();
    expect(ctrl.proMode, isFalse);
    expect(ctrl.captureRules.enabledExtensions.length, equals(beforeExts));
  });

  test('10. CategoryRouter enforces 5-level precedence', () {
    const router = CategoryRouter(
      customCategoryFolders: {DownloadCategory.video: '/custom/Videos'},
      siteCategoryRules: {'docs.example.com': DownloadCategory.documents},
    );
    // 1. Explicit per-task path wins over everything
    expect(
      router.resolveSaveDirectory(
        defaultRootDir: '/root',
        filename: 'movie.mp4',
        explicitTaskDir: '/explicit/dir',
      ),
      equals('/explicit/dir'),
    );
    // 2. Custom category folder wins over default subfolder
    expect(
      router.resolveSaveDirectory(
        defaultRootDir: '/root',
        filename: 'movie.mp4',
      ),
      equals('/custom/Videos'),
    );
    // 3. Automatic MIME/extension routing (flat PakDM <Category> folders #03)
    final dir = router.resolveSaveDirectory(
      defaultRootDir: '/Users/test/Downloads/PakDM',
      filename: 'archive.zip',
    );
    expect(dir, equals('/Users/test/Downloads${Platform.pathSeparator}PakDM Compressed'));

    // 4. Flat production & isolated debug category names directly under Downloads
    expect(
      router.resolveSaveDirectory(
        defaultRootDir: '/Users/test/Downloads/PakDM',
        filename: 'report.pdf',
      ),
      equals('/Users/test/Downloads${Platform.pathSeparator}PakDM Documents'),
    );
    expect(
      router.resolveSaveDirectory(
        defaultRootDir: '/Users/test/Downloads/PakDM_Debug',
        filename: 'song.mp3',
      ),
      equals('/Users/test/Downloads${Platform.pathSeparator}PakDM_Debug Music'),
    );
    expect(
      CategoryRouter.subfolderName(DownloadCategory.video),
      equals('PakDM Video'),
    );
    expect(
      CategoryRouter.subfolderName(DownloadCategory.general, isTorrent: true),
      equals('PakDM Torrents'),
    );
  });

  test('11 & 12. HLS remux falls back to .ts safely without renaming raw TS to .mp4', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_hls_test_');
    try {
      final seg1 = File('${tmp.path}${Platform.pathSeparator}seg1.ts');
      await seg1.writeAsBytes([0x47, 0x40, 0x00, 0x10]);
      final outMp4 = '${tmp.path}${Platform.pathSeparator}out.mp4';
      final outTs = '${tmp.path}${Platform.pathSeparator}out.ts';

      final res = await HlsRemuxService.remuxToMp4OrFallback(
        kind: HlsContainerKind.mpegTs,
        segmentPaths: [seg1.path],
        targetMp4Path: outMp4,
        fallbackTsPath: outTs,
        ffmpegPath: null,
      );
      expect(res.isMp4, isFalse);
      expect(res.usedFallback, isTrue);
      expect(res.outputPath, equals(outTs));
      expect(await File(outMp4).exists(), isFalse);
      expect(await File(outTs).exists(), isTrue);
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('13. HlsRemuxService builds separate args for MPEG-TS vs fMP4', () {
    final tsArgs = HlsRemuxService.buildMpegTsArgs(
      concatListPath: 'list.txt',
      outputMp4Path: 'out.mp4',
    );
    final fmp4Args = HlsRemuxService.buildFmp4Args(
      combinedFmp4Path: 'combined.mp4',
      outputMp4Path: 'out.mp4',
    );
    expect(tsArgs, contains('concat'));
    expect(tsArgs, contains('aac_adtstoasc'));
    expect(fmp4Args, isNot(contains('concat')));
    expect(fmp4Args, contains('-movflags'));
  });

  test('14. shutdownPc never invokes real shutdown in debug/test mode', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_v17_fin_');
    addTearDown(() async {
      AppProfile.clearOverridesForTest();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.defaultSaveDir = tmp.path;
    ctrl.onFinishAction = OnFinishAction.shutdownPc;
    final result = await ctrl.executeFinishActionIfReady(
      installerIdle: true,
      userConfirmedBatch: true,
      userConfirmedShutdown: true,
    );
    expect(result, equals('mock_shutdown_pc'));
    ctrl.dispose();
  });

  test('15. SoundPolicy defaults completionSound to Off & TorrentStatusFormatter avoids expiry text', () {
    const policy = SoundPolicy();
    expect(policy.showNotifications, isTrue);
    expect(policy.completionSound, isFalse);
    expect(policy.shouldPlaySound(isError: false), isFalse);
    expect(DesktopWindowService.soundPolicy.completionSound, isFalse);

    final msg = TorrentStatusFormatter.formatError(
      rawError: 'HTTP 403',
      peers: 0,
      isPrivate: true,
    );
    expect(msg.toLowerCase(), isNot(contains('expired')));
    expect(msg, contains('Waiting for active seeds'));
  });
}
