import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  tearDown(() {
    AppProfile.clearOverridesForTest();
  });

  test('All settings and scheduler options persist across controller restart', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_p4_set_');
    addTearDown(() async {
      try {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      } catch (_) {}
    });
    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: tmp.path,
      configDir: tmp.path,
    );

    final c1 = DownloadController(ffi: PakEngineFfi.unavailable());
    await c1.init();
    c1.updateSettings(
      maxConnections: 12,
      maxParallel: 5,
      queueOnly: true,
      globalLimitKbps: 2048,
      saveDir: tmp.path,
      wifiOnly: true,
      batteryGuard: false,
      clipboardDetect: false,
      trayMinimize: false,
      confirmDel: true,
      doh: true,
      dupRule: 'overwrite',
      pMode: 'manual',
      pHost: '127.0.0.1',
      pPort: 9090,
      pixeldrainMirror: true,
      torrentPublicTrackers: true,
    );
    c1.updateScheduler(
      enabled: true,
      startHour: 22,
      startMinute: 30,
      stopHour: 6,
      stopMinute: 15,
      onFinish: OnFinishAction.exitApp,
    );
    expect(await c1.flushStateNow(), isTrue);
    c1.dispose();

    final c2 = DownloadController(ffi: PakEngineFfi.unavailable());
    await c2.init();
    expect(c2.defaultMaxConnections, 12);
    expect(c2.maxParallelDownloads, 5);
    expect(c2.queueOnlyMode, isTrue);
    expect(c2.globalSpeedLimitKbps, 2048);
    expect(c2.wifiOnlyMode, isTrue);
    expect(c2.batteryGuardEnabled, isFalse);
    expect(c2.clipboardAutoDetect, isFalse);
    expect(c2.minimizeToTray, isFalse);
    expect(c2.confirmDelete, isTrue);
    expect(c2.useDoh, isTrue);
    expect(c2.duplicateRule, 'overwrite');
    expect(c2.proxyMode, 'manual');
    expect(c2.proxyHost, '127.0.0.1');
    expect(c2.proxyPort, 9090);
    expect(c2.schedulerEnabled, isTrue);
    expect(c2.scheduleStartHour, 22);
    expect(c2.scheduleStartMinute, 30);
    expect(c2.scheduleStopHour, 6);
    expect(c2.scheduleStopMinute, 15);
    expect(c2.onFinishAction, OnFinishAction.exitApp);
    c2.dispose();
  });

  test('resumeOrRetry enforces maxParallelDownloads cap and exportUrlsText skips signed URLs', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_p4_q_');
    addTearDown(() async {
      try {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      } catch (_) {}
    });
    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.maxParallelDownloads = 1;
    ctrl.defaultSaveDir = tmp.path;
    final id1 = ctrl.addDownload(
      url: 'https://example.com/public.zip',
      filename: 'public.zip',
      saveDir: tmp.path,
      startPaused: true,
    );
    final id2 = ctrl.addDownload(
      url: 'https://cdn.example.com/secret.bin?X-Amz-Signature=deadbeef',
      filename: 'secret.bin',
      saveDir: tmp.path,
      startPaused: true,
    );
    final running = ctrl.findByUiId(id1)!;
    final pausedSigned = ctrl.findByUiId(id2)!;
    running.status = DownloadItemStatus.running;
    pausedSigned.status = DownloadItemStatus.paused;

    ctrl.resumeOrRetry(pausedSigned);
    expect(pausedSigned.status, DownloadItemStatus.queued);

    final exported = ctrl.exportUrlsText();
    expect(exported, contains('https://example.com/public.zip'));
    expect(exported, isNot(contains('X-Amz-Signature')));
    ctrl.dispose();
  });
}
