import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/address_refresh_session.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  tearDown(() {
    AppProfile.clearOverridesForTest();
    AddressRefreshCoordinator.shared.onFeatureSwitchDisabled();
  });

  test('commitVerifiedRefreshAddress preserves metadata when queueOnlyMode blocks heldStreamId', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_p2_ref_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: tmp.path,
      configDir: tmp.path,
    );

    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.queueOnlyMode = true;
    final item = DownloadItem(
      uiId: 101,
      url: 'https://cdn.example.com/old.bin',
      filename: 'file.bin',
      saveDir: tmp.path,
      category: DownloadCategory.general,
      status: DownloadItemStatus.failed,
      etag: '"v1"',
      totalBytes: 1024,
      downloadedBytes: 512,
      recoveryState: 'needs_refresh',
      sourcePageUrl: 'https://example.com/download',
    );
    ctrl.items.add(item);

    final session = AddressRefreshCoordinator.shared.startSession(item);
    final ok = await ctrl.commitVerifiedRefreshAddress(
      sessionToken: session.sessionToken,
      item: item,
      newUrl: 'https://cdn.example.com/single-use-new.bin',
      heldStreamId: 77,
    );

    expect(ok, isFalse);
    expect(item.url, 'https://cdn.example.com/old.bin');
    expect(item.etag, '"v1"');
    expect(item.recoveryState, 'needs_refresh');
    expect(item.error, contains('Queue is full'));
    ctrl.dispose();
  });

  test('pauseOrCancel blocks immediate resume while isPausing is true', () {
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    final item = DownloadItem(
      uiId: 202,
      url: 'https://cdn.example.com/a.bin',
      filename: 'a.bin',
      saveDir: '.',
      category: DownloadCategory.general,
      status: DownloadItemStatus.running,
    );
    item.isPausing = true;
    ctrl.items.add(item);

    // Must not dispatch duplicate writer while isPausing is true
    ctrl.resumeOrRetry(item);
    expect(item.isPausing, isTrue);
    expect(item.status, DownloadItemStatus.running);
    ctrl.dispose();
  });
}
