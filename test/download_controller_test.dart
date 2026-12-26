import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';

void main() {
  test('DownloadCategory detects common file extensions', () {
    expect(DownloadCategory.fromFilename('movie.mp4'), DownloadCategory.video);
    expect(DownloadCategory.fromFilename('song.mp3'), DownloadCategory.music);
    expect(DownloadCategory.fromFilename('report.pdf'), DownloadCategory.documents);
    expect(DownloadCategory.fromFilename('archive.zip'), DownloadCategory.compressed);
    expect(DownloadCategory.fromFilename('installer.apk'), DownloadCategory.programs);
    expect(DownloadCategory.fromFilename('readme'), DownloadCategory.general);
  });

  test('DownloadItem formats bytes cleanly', () {
    expect(DownloadItem.formatBytes(500), '500 B');
    expect(DownloadItem.formatBytes(2048), '2.0 KB');
    expect(DownloadItem.formatBytes(5 * 1024 * 1024), '5.00 MB');
  });

  test('DownloadController.resolveUniqueFilename avoids disk & active collisions', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_uniq_test_');
    try {
      await File('${tmp.path}${Platform.pathSeparator}video.mp4').writeAsString('a');
      await File('${tmp.path}${Platform.pathSeparator}video (1).mp4').writeAsString('b');

      expect(
        DownloadController.resolveUniqueFilename(tmp.path, 'fresh.mp4'),
        'fresh.mp4',
      );
      expect(
        DownloadController.resolveUniqueFilename(tmp.path, 'video.mp4'),
        'video (2).mp4',
      );
      expect(
        DownloadController.resolveUniqueFilename(
          tmp.path,
          'video.mp4',
          reservedNames: {'video (2).mp4'},
        ),
        'video (3).mp4',
      );
      expect(
        DownloadController.resolveUniqueFilename(
          tmp.path,
          'noext',
          reservedNames: {'NOEXT'},
        ),
        'noext (1)',
      );
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('DownloadController.buildPakDmDir appends PakDM subfolder cleanly', () {
    final sep = Platform.pathSeparator;
    expect(
      DownloadController.buildPakDmDir('C:${sep}Users${sep}Test${sep}Downloads'),
      'C:${sep}Users${sep}Test${sep}Downloads${sep}PakDM',
    );
    expect(
      DownloadController.buildPakDmDir('C:${sep}Users${sep}Test${sep}Downloads${sep}PakDM'),
      'C:${sep}Users${sep}Test${sep}Downloads${sep}PakDM',
    );
  });

  test('DownloadController.stripId3v2Prefix removes ID3 header from HLS AAC', () {
    // ID3v2 header (10 bytes) + 4 bytes payload tag + 4 bytes ADTS frame
    final raw = Uint8List.fromList([
      0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04,
      0x50, 0x52, 0x49, 0x56, // 4-byte ID3 body
      0xFF, 0xF1, 0x50, 0x80, // ADTS AAC sync word
    ]);
    final stripped = DownloadController.stripId3v2Prefix(raw);
    expect(stripped, Uint8List.fromList([0xFF, 0xF1, 0x50, 0x80]));

    final plain = Uint8List.fromList([0xFF, 0xF1, 0x50, 0x80]);
    expect(DownloadController.stripId3v2Prefix(plain), plain);
  });

  test('DownloadItem persists TaskKind, segments, ETag, and torrentOnlyFiles', () {
    final original = DownloadItem(
      uiId: 42,
      url: 'magnet:?xt=urn:btih:abcdef',
      filename: 'Sample.mkv',
      saveDir: '/tmp',
      category: DownloadCategory.video,
      taskKind: TaskKind.torrent,
      etag: '"v1-strong"',
      lastModified: 'Sat, 26 Dec 2026 10:00:00 GMT',
      isWeakEtag: false,
      torrentOnlyFiles: const [0, 2],
      seedRatioLimit: 0.5,
      interruptionReason: 'network_lost',
      segments: const [
        SegmentInfo(id: 0, start: 0, pos: 512, end: 1024),
        SegmentInfo(id: 1, start: 1024, pos: 1500, end: 2048),
      ],
      status: DownloadItemStatus.running,
    );

    final restored = DownloadItem.fromJson(original.toJson());
    expect(restored.taskKind, TaskKind.torrent);
    expect(restored.status, DownloadItemStatus.paused); // running resumes as paused
    expect(restored.etag, '"v1-strong"');
    expect(restored.lastModified, 'Sat, 26 Dec 2026 10:00:00 GMT');
    expect(restored.torrentOnlyFiles, [0, 2]);
    expect(restored.seedRatioLimit, 0.5);
    expect(restored.interruptionReason, 'network_lost');
    expect(restored.segments.length, 2);
    expect(restored.segments[0].pos, 512);
    expect(restored.segments[1].pos, 1500);
  });

  test('Single ordered state writer handles 50 concurrent enqueues & 100 rapid pause/resume cleanly', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_state_writer_');
    final dlDir = Directory('${tmp.path}${Platform.pathSeparator}downloads');
    await dlDir.create(recursive: true);
    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    try {
      final ctrl = DownloadController();
      ctrl.defaultSaveDir = dlDir.path;
      ctrl.queueOnlyMode = true;

      // 50 concurrent durable enqueues (queued mode -> no network I/O)
      final futures = List.generate(
        50,
        (i) => ctrl.addDownloadDurable(
          url: 'https://example.com/file_$i.bin',
          filename: 'file_$i.bin',
          saveDir: dlDir.path,
          startPaused: true,
        ),
      );
      final ids = await Future.wait(futures);
      expect(ids.every((id) => id > 0), isTrue);

      // 100 rapid pause/resume state mutations on first item
      final first = ctrl.findByUiId(ids.first)!;
      for (var i = 0; i < 100; i++) {
        first.status = i.isEven
            ? DownloadItemStatus.queued
            : DownloadItemStatus.paused;
        ctrl.flushStateNow(); // intentionally unawaited burst
      }
      final ok = await ctrl.flushStateNow();
      expect(ok, isTrue);

      // Zero stale `.tmp` files left behind
      final leftovers = tmp
          .listSync()
          .where((e) => e.path.endsWith('.tmp'))
          .toList();
      expect(leftovers, isEmpty);

      // Valid JSON persisted containing all 50 unique tasks
      final stateFile = File('${tmp.path}${Platform.pathSeparator}downloads_ui.json');
      expect(await stateFile.exists(), isTrue);
      final decoded = jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
      expect((decoded['items'] as List).length, 50);

      ctrl.dispose();
    } finally {
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    }
  });

  test('addDownloadDurable rolls back in-memory item and preserves previous state on write failure', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_state_fail_');
    final dlDir = Directory('${tmp.path}${Platform.pathSeparator}downloads');
    await dlDir.create(recursive: true);
    // Point supportDir at an existing regular FILE so creating a child file fails deterministically!
    final blocker = File('${tmp.path}${Platform.pathSeparator}not_a_dir');
    await blocker.writeAsString('locked');
    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: blocker.path,
      configDir: tmp.path,
    );
    try {
      final ctrl = DownloadController();
      ctrl.defaultSaveDir = dlDir.path;
      ctrl.queueOnlyMode = true;

      ctrl.duplicateRule = 'overwrite';
      final original = File('${dlDir.path}/secret.bin');
      await original.writeAsString('original');
      final id = await ctrl.addDownloadDurable(
        url: 'https://example.com/secret.bin?token=do_not_log_me',
        filename: 'secret.bin',
        saveDir: dlDir.path,
        startPaused: true,
      );
      expect(id, -1);
      expect(await original.readAsString(), 'original');
      expect(ctrl.items, isEmpty);
      expect(ctrl.lastStorageError, isNotNull);
      expect(ctrl.lastStorageError!.contains('do_not_log_me'), isFalse);
      ctrl.dispose();
    } finally {
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    }
  });
}
