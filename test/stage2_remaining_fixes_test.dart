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

  test('Atomic reserveRefreshSlot respects queueOnlyMode and maxParallelDownloads', () {
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.maxParallelDownloads = 2;

    expect(ctrl.reserveRefreshSlot('uuid-1'), isTrue);
    expect(ctrl.reserveRefreshSlot('uuid-1'), isTrue); // idempotent per task
    expect(ctrl.reservedSlotsCount, 1);

    expect(ctrl.reserveRefreshSlot('uuid-2'), isTrue);
    expect(ctrl.reservedSlotsCount, 2);

    // 3rd slot blocked atomically before any consuming GET starts
    expect(ctrl.reserveRefreshSlot('uuid-3'), isFalse);

    ctrl.releaseRefreshSlot('uuid-1');
    expect(ctrl.reserveRefreshSlot('uuid-3'), isTrue);

    ctrl.queueOnlyMode = true;
    expect(ctrl.reserveRefreshSlot('uuid-4'), isFalse);
    ctrl.dispose();
  });

  test('applyEnvironmentPolicies separates user_paused from wifi/battery policy pauses', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_s2_pol_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: tmp.path,
      configDir: tmp.path,
    );

    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.defaultSaveDir = tmp.path;
    ctrl.wifiOnlyMode = true;
    ctrl.batteryGuardEnabled = true;

    final idUser = ctrl.addDownload(
      url: 'https://example.com/u.bin',
      filename: 'u.bin',
      saveDir: tmp.path,
      startPaused: true,
    );
    final idPolicy = ctrl.addDownload(
      url: 'https://example.com/p.bin',
      filename: 'p.bin',
      saveDir: tmp.path,
      startPaused: true,
    );
    final userItem = ctrl.findByUiId(idUser)!;
    final policyItem = ctrl.findByUiId(idPolicy)!;

    // User manually paused u.bin; p.bin is running
    ctrl.pauseOrCancel(userItem);
    expect(userItem.recoveryState, 'user_paused');
    policyItem.status = DownloadItemStatus.running;

    // Cellular only -> p.bin pauses with wifi_policy_paused
    ctrl.applyEnvironmentPolicies(
      isWifiConnected: false,
      batteryPercent: 80,
      isCharging: false,
    );
    expect(policyItem.status, DownloadItemStatus.paused);
    expect(policyItem.recoveryState, 'wifi_policy_paused');
    expect(userItem.recoveryState, 'user_paused');

    // Wi-Fi restored -> only policyItem resumes, userItem stays paused!
    ctrl.applyEnvironmentPolicies(
      isWifiConnected: true,
      batteryPercent: 80,
      isCharging: false,
    );
    expect(userItem.status, DownloadItemStatus.paused);
    expect(userItem.recoveryState, 'user_paused');
    expect(policyItem.status, DownloadItemStatus.running);

    // Battery < 15% not charging -> pauses with battery_policy_paused
    ctrl.applyEnvironmentPolicies(
      isWifiConnected: true,
      batteryPercent: 10,
      isCharging: false,
    );
    expect(policyItem.status, DownloadItemStatus.paused);
    expect(policyItem.recoveryState, 'battery_policy_paused');

    // Charging starts, BUT Wi-Fi is disconnected -> must NOT resume while wifiOnlyMode=true
    ctrl.applyEnvironmentPolicies(
      isWifiConnected: false,
      batteryPercent: 10,
      isCharging: true,
    );
    expect(policyItem.status, DownloadItemStatus.paused);
    expect(policyItem.recoveryState, 'battery_policy_paused');
    ctrl.dispose();
  });

  test('executeFinishActionIfReady enforces safety gates and mocks shutdown in debug', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_s2_fin_');
    addTearDown(() async {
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

    final id = ctrl.addDownload(
      url: 'https://example.com/a.bin',
      filename: 'a.bin',
      saveDir: tmp.path,
      startPaused: true,
    );
    final item = ctrl.findByUiId(id)!;
    item.status = DownloadItemStatus.running;
    expect(ctrl.canExecuteFinishAction(), isFalse);

    item.status = DownloadItemStatus.completed;
    item.recoveryState = 'merging';
    expect(ctrl.canExecuteFinishAction(), isFalse);

    item.recoveryState = null;
    expect(ctrl.canExecuteFinishAction(installerIdle: false), isFalse);
    expect(ctrl.canExecuteFinishAction(installerIdle: true), isTrue);

    final res = await ctrl.executeFinishActionIfReady();
    expect(res, 'mock_shutdown_pc');
    expect(ctrl.lastMockFinishAction, 'mock_shutdown_pc');
    ctrl.dispose();
  });
}
