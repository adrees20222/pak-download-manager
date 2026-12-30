import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/adblock_diagnostics.dart';
import 'package:pak_download_manager/services/adblock_filter_updater.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/browser_sniffer_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';
import 'package:pak_download_manager/services/media_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('1. DownloadLaunchPolicy enforces 1st details dialog & zero 2nd popup', () {
    expect(DownloadLaunchPolicy.shouldShowProgressDialogAfterStart, isFalse);
    expect(
      DownloadLaunchPolicy.shouldShowDetailsDialog(DownloadLaunchSource.manualAdd),
      isTrue,
    );
    expect(
      DownloadLaunchPolicy.shouldShowDetailsDialog(DownloadLaunchSource.retry),
      isTrue,
    );
    expect(
      DownloadLaunchPolicy.shouldShowDetailsDialog(
        DownloadLaunchSource.extensionCapture,
      ),
      isTrue,
    );
    expect(
      DownloadLaunchPolicy.shouldShowDetailsDialog(
        DownloadLaunchSource.androidShare,
      ),
      isTrue,
    );
    expect(
      DownloadLaunchPolicy.shouldShowDetailsDialog(
        DownloadLaunchSource.playlistBatch,
      ),
      isFalse,
    );
  });

  test('2. detectAvailableCookieBrowser never assumes missing Edge DB', () async {
    final none = await DownloadLaunchPolicy.detectAvailableCookieBrowser(
      envOverride: {'LOCALAPPDATA': r'C:\NonExistent', 'APPDATA': ''},
      existsCheck: (_) async => false,
    );
    expect(none, isNull);

    final chrome = await DownloadLaunchPolicy.detectAvailableCookieBrowser(
      envOverride: {'LOCALAPPDATA': r'C:\MockLocal', 'APPDATA': ''},
      existsCheck: (p) async => p.contains('Google\\Chrome'),
    );
    expect(chrome, 'chrome');
  });

  test('3. cleanupOrphanMediaStages preserves active/paused/queued stages', () async {
    final tmpSupport = await Directory.systemTemp.createTemp('pakdm_stage_test_');
    AppProfile.setOverridesForTest(isDebug: true, supportDir: tmpSupport.path);
    try {
      final liveDir = await DownloadLaunchPolicy.createTaskStageDir('task_paused_1');
      final orphanDir = await DownloadLaunchPolicy.createTaskStageDir('task_orphan_9');
      final liveFile = File('${liveDir.path}${Platform.pathSeparator}part.ts')
        ..writeAsStringSync('keep');
      File('${orphanDir.path}${Platform.pathSeparator}junk.ts')
          .writeAsStringSync('drop');

      final removed = await DownloadLaunchPolicy.cleanupOrphanMediaStages({
        'task_paused_1',
      });
      expect(removed, greaterThanOrEqualTo(1));
      expect(await liveDir.exists(), isTrue);
      expect(await liveFile.exists(), isTrue);
      expect(await orphanDir.exists(), isFalse);
      await DownloadLaunchPolicy.deleteTaskStageDir('task_paused_1');
    } finally {
      AppProfile.clearOverridesForTest();
      try {
        await tmpSupport.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('4. MediaFormatOption labels estimated sizes with Approx.', () {
    const approxFmt = MediaFormatOption(
      label: '1080p HD (MP4)',
      extension: 'mp4',
      sizeBytes: 25 * 1024 * 1024,
      isApproximateSize: true,
      directUrl: 'https://example.com/1080p.mp4',
    );
    expect(approxFmt.sizeLabel, '~25.0 MB (Approx.)');

    const exactFmt = MediaFormatOption(
      label: '720p HD (MP4)',
      extension: 'mp4',
      sizeBytes: 15 * 1024 * 1024,
      directUrl: 'https://example.com/720p.mp4',
    );
    expect(exactFmt.sizeLabel, '15.0 MB');
  });

  test('5. retryFailedItems & deleteCompleted preserve files by default', () async {
    final tmpDir = await Directory.systemTemp.createTemp('pakdm_v173_test_');
    try {
      final ctrl = DownloadController();
      await ctrl.init();
      ctrl.deleteAll(deleteFiles: false);

      final doneFile = File('${tmpDir.path}${Platform.pathSeparator}done.mp4')
        ..writeAsStringSync('video-bytes');
      final doneId = ctrl.addDownload(
        url: 'https://example.com/done.mp4',
        filename: 'done.mp4',
        saveDir: tmpDir.path,
        startPaused: true,
      );
      final doneItem = ctrl.items.firstWhere((e) => e.uiId == doneId);
      doneItem.status = DownloadItemStatus.completed;
      doneItem.finalPath = doneFile.path;

      final failId = ctrl.addDownload(
        url: 'https://example.com/fail.mp4',
        filename: 'fail.mp4',
        saveDir: tmpDir.path,
        startPaused: true,
      );
      final failItem = ctrl.items.firstWhere((e) => e.uiId == failId);
      failItem.status = DownloadItemStatus.failed;
      failItem.error = 'Transient network error';

      ctrl.deleteCompleted(deleteFiles: false);
      expect(await doneFile.exists(), isTrue);
      expect(ctrl.items.any((e) => e.uiId == doneId), isFalse);

      ctrl.retryFailedItems([failItem]);
      expect(failItem.error, isNull);
      expect(failItem.status, isNot(DownloadItemStatus.failed));

      ctrl.deleteAll(deleteFiles: false);
      ctrl.dispose();
    } finally {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('6. selectMatchingMediaFormat maps 720p selector to nearest resolution', () {
    final item720 = DownloadItem(
      uiId: 1,
      url: 'https://www.youtube.com/watch?v=test',
      filename: 'test.mp4',
      saveDir: 'C:\\tmp',
      category: DownloadCategory.video,
      ytDlpFormat: 'bestvideo[height<=720]+bestaudio/best[height<=720]',
    );
    const formats = [
      MediaFormatOption(
        label: '1080p HD (MP4)',
        extension: 'mp4',
        directUrl: 'https://cdn/1080.mp4',
      ),
      MediaFormatOption(
        label: '480p Video + Audio (MP4)',
        extension: 'mp4',
        directUrl: 'https://cdn/480.mp4',
      ),
      MediaFormatOption(
        label: 'Audio Only (M4A)',
        extension: 'm4a',
        directUrl: 'https://cdn/audio.m4a',
      ),
    ];
    final picked = DownloadController.selectMatchingMediaFormat(item720, formats);
    expect(picked?.label, contains('480p'));

    final itemAudio = DownloadItem(
      uiId: 2,
      url: 'https://www.youtube.com/watch?v=test',
      filename: 'test.m4a',
      saveDir: 'C:\\tmp',
      category: DownloadCategory.music,
      ytDlpFormat: 'bestaudio[ext=m4a]/bestaudio',
    );
    final pickedAudio =
        DownloadController.selectMatchingMediaFormat(itemAudio, formats);
    expect(pickedAudio?.extension, 'm4a');
  });

  test('7. AdblockFilterUpdater rejects HTML/short lists and deduplicates valid rules', () {
    final htmlRes = AdblockFilterUpdater.validateAndDeduplicateLists(
      ['<!DOCTYPE html><html><body>502 Bad Gateway</body></html>'],
    );
    expect(htmlRes.ok, isFalse);

    final shortRes = AdblockFilterUpdater.validateAndDeduplicateLists(
      ['||ad1.example^\n||ad2.example^'],
    );
    expect(shortRes.ok, isFalse);

    final validRules = List.generate(110, (i) => '||ad$i.example^').join('\n');
    final dupRules = '||ad0.example^\n||ad1.example^';
    final okRes = AdblockFilterUpdater.validateAndDeduplicateLists(
      [validRules, '$validRules\n$dupRules'],
    );
    expect(okRes.ok, isTrue);
    expect(okRes.accepted, 110);
    expect(okRes.duplicates, 112);
    expect(okRes.sha256.length, 64);
  });

  test('8. AdblockFilterUpdater rolls back both rules text and .dat on compile failure', () async {
    final tmpDir = await Directory.systemTemp.createTemp('pakdm_adblock_rb_');
    try {
      final target = File('${tmpDir.path}${Platform.pathSeparator}adblock_remote_rules.txt');
      final datFile = File('${tmpDir.path}${Platform.pathSeparator}adblock_rules.dat');
      await target.writeAsString('||old-ad.example^\n');
      await datFile.writeAsBytes(<int>[1, 2, 3, 4]);

      final committed = await AdblockFilterUpdater.commitRulesAtomically(
        target: target,
        datFile: datFile,
        newRulesText: '||new-ad.example^\n',
        onCompile: () async {
          await datFile.writeAsBytes(<int>[9, 9, 9]);
          return false;
        },
      );
      expect(committed, isFalse);
      expect(await target.readAsString(), '||old-ad.example^\n');
      expect(await datFile.readAsBytes(), <int>[1, 2, 3, 4]);

      // Also verify exception rollback when no prior files existed
      final freshTarget = File('${tmpDir.path}${Platform.pathSeparator}fresh_rules.txt');
      final freshDat = File('${tmpDir.path}${Platform.pathSeparator}fresh_rules.dat');
      await expectLater(
        AdblockFilterUpdater.commitRulesAtomically(
          target: freshTarget,
          datFile: freshDat,
          newRulesText: '||new-ad.example^\n',
          onCompile: () async {
            await freshDat.writeAsBytes(<int>[7, 8]);
            throw StateError('boom');
          },
        ),
        throwsStateError,
      );
      expect(await freshTarget.exists(), isFalse);
      expect(await freshDat.exists(), isFalse);
    } finally {
      await tmpDir.delete(recursive: true);
    }
  });

  test('9. AdblockTabDiagnostics caps at 20 hosts and strips URLs/tokens/IPs', () {
    final diag = AdblockTabDiagnostics();
    for (var i = 0; i < 25; i++) {
      diag.recordRequest(
        rawUrl: 'https://cdn$i.example.com/path/secret?token=abc$i&sig=xyz',
        requestType: 'script',
        blocked: i.isEven,
      );
    }
    diag.recordRequest(
      rawUrl: 'http://192.168.1.50/secret?k=1',
      requestType: 'other',
      blocked: false,
    );
    expect(diag.observed, 26);
    expect(diag.unknownType, 1);
    expect(diag.lastHosts.length, AdblockTabDiagnostics.maxHostTraces);
    for (final h in diag.lastHosts) {
      expect(h.hostname.contains('token='), isFalse);
      expect(h.hostname.contains('?'), isFalse);
      expect(h.hostname.contains('/'), isFalse);
    }
    expect(diag.lastHosts.last.hostname, '<ip-host>');
    diag.resetForNavigation();
    expect(diag.observed, 0);
    expect(diag.lastHosts, isEmpty);
  });

  test('10. Multi-signal request classifier, strict OAuth allowlist, and media guard', () {
    expect(
      BrowserSnifferService.classifyRequestType(
        'https://ads.example/loader?id=1',
        headers: {'Sec-Fetch-Dest': 'script'},
      ),
      'script',
    );
    expect(
      BrowserSnifferService.classifyRequestType(
        'https://ads.example/frame',
        headers: {'sec-fetch-dest': 'iframe'},
      ),
      'subdocument',
    );
    expect(
      BrowserSnifferService.classifyRequestType('https://cdn.example/video.m3u8'),
      'media',
    );
    expect(
      BrowserSnifferService.classifyRequestType('https://api.example/endpoint'),
      'other',
    );

    expect(
      BrowserSnifferService.isApprovedOAuthOrAuthUrl(
        'https://accounts.google.com/o/oauth2/v2/auth',
      ),
      isTrue,
    );
    expect(
      BrowserSnifferService.isApprovedOAuthOrAuthUrl(
        'https://accounts.google.com.evil.test/login',
      ),
      isFalse,
    );
    expect(
      BrowserSnifferService.shouldAllowMediaRequest(
        'https://popads.net/promo.mp4',
        sourceUrl: 'https://example.com/',
      ),
      isFalse,
    );
    expect(
      BrowserSnifferService.shouldAllowMediaRequest(
        'https://cdn.example.com/movie.m3u8',
        sourceUrl: 'https://example.com/',
      ),
      isTrue,
    );
  });
}
