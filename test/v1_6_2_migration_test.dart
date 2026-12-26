import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';

void main() {
  test('Phase 0: Debug isolation separates ports, hosts, folders, and config dirs', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_phase0_iso_');
    try {
      AppProfile.setOverridesForTest(
        isDebug: true,
        supportDir: '${tmp.path}${Platform.pathSeparator}dbg_support',
        configDir: '${tmp.path}${Platform.pathSeparator}dbg_config',
      );
      expect(AppProfile.isDebugProfile, isTrue);
      expect(AppProfile.ipcPort, 41789);
      expect(AppProfile.nativeHostName, 'com.pakdm.host.debug');
      expect(AppProfile.configSubdirName, 'pak_download_manager_debug');
      expect(AppProfile.defaultDownloadFolderName, 'PakDM_Debug');

      AppProfile.setOverridesForTest(isDebug: false);
      expect(AppProfile.isDebugProfile, isFalse);
      expect(AppProfile.ipcPort, 41788);
      expect(AppProfile.nativeHostName, 'com.pakdm.host');
      expect(AppProfile.configSubdirName, 'pak_download_manager');
      expect(AppProfile.defaultDownloadFolderName, 'PakDM');
    } finally {
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    }
  });

  test('Phase 0: Sanitized v1.6.2 downloads_ui.json fixture migrates with zero data loss', () async {
    final fixture = File('test/fixtures/v1_6_2/downloads_ui.json');
    expect(await fixture.exists(), isTrue);

    final tmp = await Directory.systemTemp.createTemp('pakdm_v162_mig_');
    final dlDir = Directory('${tmp.path}${Platform.pathSeparator}downloads');
    await dlDir.create(recursive: true);
    await fixture.copy('${tmp.path}${Platform.pathSeparator}downloads_ui.json');

    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    try {
      final ctrl = DownloadController();
      await ctrl.init();

      expect(ctrl.items.length, 3);
      expect(ctrl.acceptedTask('req-v162-sample-001'), 101);
      expect(ctrl.globalSpeedLimitKbps, 2048);
      expect(ctrl.maxParallelDownloads, 3);
      expect(ctrl.duplicateRule, 'rename');

      final completed = ctrl.findByUiId(101);
      expect(completed, isNotNull);
      expect(completed!.status, DownloadItemStatus.completed);
      expect(completed.etag, '"v162-etag-strong"');

      // Running item in persisted state must restore cleanly as paused with segments intact.
      final resumed = ctrl.findByUiId(102);
      expect(resumed, isNotNull);
      expect(resumed!.status, DownloadItemStatus.paused);
      expect(resumed.segments.length, 2);
      expect(resumed.segments[0].pos, 6291456);

      final torrent = ctrl.findByUiId(103);
      expect(torrent, isNotNull);
      expect(torrent!.taskKind, TaskKind.torrent);
      expect(torrent.torrentOnlyFiles, [0, 2]);

      // Saving back after migration must succeed without losing any fields.
      final flushed = await ctrl.flushStateNow();
      expect(flushed, isTrue);
      ctrl.dispose();
    } finally {
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    }
  });
}
