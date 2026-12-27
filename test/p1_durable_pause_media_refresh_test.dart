import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('pakdm_p1c_test_');
    AppProfile.setOverridesForTest(isDebug: true, supportDir: tempDir.path);
  });

  tearDown(() async {
    AppProfile.clearOverridesForTest();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  group('P1-C: Media Refresh Safety & Separate Fresh Restart', () {
    test('selectMatchingMediaFormat refuses silent formats.first fallback when representation differs', () {
      final formats = <MediaFormatOption>[
        const MediaFormatOption(
          label: '360p MP4',
          extension: 'mp4',
          directUrl: 'https://video.example.invalid/360.mp4',
          formatSelector: '18',
        ),
        const MediaFormatOption(
          label: '1080p MP4 + Audio',
          extension: 'mp4',
          directUrl: 'https://video.example.invalid/1080.mp4',
          formatSelector: '137+140',
        ),
      ];

      final itemPinned = DownloadItem(
        uiId: 1,
        url: 'https://video.example.invalid/old.mp4',
        filename: 'clip.mp4',
        saveDir: tempDir.path,
        category: DownloadCategory.video,
        taskKind: TaskKind.media,
        mediaFormatId: '137+140',
        mediaQualityLabel: '1080p',
      );
      expect(
        DownloadController.selectMatchingMediaFormat(itemPinned, formats)
            ?.formatSelector,
        '137+140',
      );

      final itemUnavailable = DownloadItem(
        uiId: 2,
        url: 'https://video.example.invalid/old2.mp4',
        filename: 'clip4k.mp4',
        saveDir: tempDir.path,
        category: DownloadCategory.video,
        taskKind: TaskKind.media,
        mediaFormatId: '313+251',
        mediaQualityLabel: '2160p 4K',
      );
      // Must NOT silently downgrade to 360p formats.first!
      expect(
        DownloadController.selectMatchingMediaFormat(itemUnavailable, formats),
        isNull,
      );

      final itemWithSavedBytes = DownloadItem(
        uiId: 3,
        url: 'https://video.example.invalid/old3.mp4',
        filename: 'partial.mp4',
        saveDir: tempDir.path,
        category: DownloadCategory.video,
        taskKind: TaskKind.media,
        downloadedBytes: 5 * 1024 * 1024,
      );
      // Must NOT pick default format when bytes were already committed!
      expect(
        DownloadController.selectMatchingMediaFormat(itemWithSavedBytes, formats),
        isNull,
      );
    });

    test('startFreshInSeparateFile preserves original partial file and creates unique separate file', () async {
      final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
      ctrl.defaultSaveDir = tempDir.path;

      // Create existing partial file & task
      final existingPart = File('${tempDir.path}${Platform.pathSeparator}archive.iso.pak.1.part');
      await existingPart.writeAsBytes([1, 2, 3, 4, 5]);
      final origId = await ctrl.addDownloadDurable(
        url: 'https://cdn.example.invalid/archive.iso',
        filename: 'archive.iso',
        saveDir: tempDir.path,
        startPaused: true,
      );
      final orig = ctrl.findByUiId(origId)!;
      orig.downloadedBytes = 5;

      final freshId = await ctrl.startFreshInSeparateFile(
        orig,
        newUrl: 'https://mirror.example.invalid/archive.iso',
      );
      expect(freshId, greaterThan(0));
      expect(freshId, isNot(origId));

      final fresh = ctrl.findByUiId(freshId)!;
      expect(fresh.taskUuid, isNot(orig.taskUuid));
      expect(fresh.filename, 'archive (1).iso');
      expect(orig.downloadedBytes, 5);
      expect(await existingPart.readAsBytes(), [1, 2, 3, 4, 5]);
    });
  });
}
