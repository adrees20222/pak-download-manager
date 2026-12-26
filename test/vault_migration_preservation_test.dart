import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  test(
    'Skipped upgrade (v1.6.1 -> v1.6.3) segregates legacy isVaulted items, preserves metadata on save, and never touches .vault/ files on disk',
    () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_vault_mig_');
      final dlDir = Directory('${tmp.path}${Platform.pathSeparator}downloads');
      final vaultDir = Directory('${tmp.path}${Platform.pathSeparator}.vault');
      await dlDir.create(recursive: true);
      await vaultDir.create(recursive: true);

      final pakvFile =
          File('${vaultDir.path}${Platform.pathSeparator}doc_secret.pakv');
      final lockFile =
          File('${tmp.path}${Platform.pathSeparator}vault_lock.json');
      const pakvBytes = <int>[0x50, 0x41, 0x4B, 0x56, 0x01, 0xDE, 0xAD, 0xBE, 0xEF];
      const lockJson = '{"salt":"abc","hash":"deadbeef","scheme":"sha256_iter_v2"}';
      await pakvFile.writeAsBytes(pakvBytes, flush: true);
      await lockFile.writeAsString(lockJson, flush: true);

      // Synthetic v1.6.1 downloads_ui.json containing 1 ordinary completed item
      // and 1 legacy vaulted item (`isVaulted: true`).
      final stateFile =
          File('${tmp.path}${Platform.pathSeparator}downloads_ui.json');
      await stateFile.writeAsString(
        jsonEncode({
          'proMode': true,
          'defaultMaxConnections': 8,
          'items': [
            {
              'uiId': 1,
              'url': 'https://example.com/public.zip',
              'filename': 'public.zip',
              'saveDir': dlDir.path,
              'category': 'compressed',
              'status': 'completed',
              'totalBytes': 1024,
              'downloadedBytes': 1024,
              'isVaulted': false,
            },
            {
              'uiId': 10,
              'url': 'https://example.com/private.pdf',
              'filename': 'private.pdf',
              'saveDir': vaultDir.path,
              'finalPath': pakvFile.path,
              'category': 'documents',
              'status': 'completed',
              'totalBytes': 4096,
              'downloadedBytes': 4096,
              'isVaulted': true,
            },
          ],
        }),
        flush: true,
      );

      AppProfile.setOverridesForTest(
        isDebug: true,
        supportDir: tmp.path,
        configDir: tmp.path,
      );

      try {
        final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
        ctrl.defaultSaveDir = dlDir.path;
        ctrl.queueOnlyMode = true;
        await ctrl.loadStateForTest();

        // Active download list must ONLY show ordinary items.
        expect(ctrl.items.length, 1);
        expect(ctrl.items.first.filename, 'public.zip');
        expect(ctrl.legacyVaultItemCount, 1);

        // Adding a new download and saving state must preserve legacyVaultItems
        // and never allocate an overlapping uiId.
        final newId = await ctrl.addDownloadDurable(
          url: 'https://example.com/fresh.bin',
          filename: 'fresh.bin',
          saveDir: dlDir.path,
          startPaused: true,
        );
        expect(newId, greaterThan(10));
        expect(await ctrl.flushStateNow(), isTrue);

        // Verify JSON on disk preserves legacyVaultItems verbatim.
        final persisted =
            jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
        expect((persisted['items'] as List).length, 2);
        final legacyList = persisted['legacyVaultItems'] as List?;
        expect(legacyList, isNotNull);
        expect(legacyList!.length, 1);
        expect((legacyList.first as Map)['filename'], 'private.pdf');
        expect((legacyList.first as Map)['isVaulted'], isTrue);

        ctrl.dispose();

        // Reloading a fresh controller (second startup) must keep segregating it.
        final ctrl2 = DownloadController(ffi: PakEngineFfi.unavailable());
        ctrl2.defaultSaveDir = dlDir.path;
        ctrl2.queueOnlyMode = true;
        await ctrl2.loadStateForTest();
        expect(ctrl2.items.length, 2);
        expect(
          ctrl2.items.any((i) => i.filename == 'private.pdf'),
          isFalse,
        );
        expect(ctrl2.legacyVaultItemCount, 1);
        ctrl2.dispose();

        // Disk files inside `.vault/` and `vault_lock.json` must be completely untouched.
        expect(await pakvFile.exists(), isTrue);
        expect(await pakvFile.readAsBytes(), pakvBytes);
        expect(await lockFile.exists(), isTrue);
        expect(await lockFile.readAsString(), lockJson);
      } finally {
        AppProfile.clearOverridesForTest();
        await tmp.delete(recursive: true);
      }
    },
  );

  test(
    'Normal transition upgrade (v1.6.1 -> v1.6.2 exported -> v1.6.3) loads cleanly with zero legacy vault warnings',
    () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_vault_clean_');
      final dlDir = Directory('${tmp.path}${Platform.pathSeparator}downloads');
      await dlDir.create(recursive: true);

      final stateFile =
          File('${tmp.path}${Platform.pathSeparator}downloads_ui.json');
      await stateFile.writeAsString(
        jsonEncode({
          'schemaVersion': 2,
          'items': [
            {
              'uiId': 3,
              'url': 'https://example.com/exported.mp4',
              'filename': 'exported.mp4',
              'saveDir': dlDir.path,
              'category': 'video',
              'status': 'completed',
              'totalBytes': 2048,
              'downloadedBytes': 2048,
            },
          ],
        }),
        flush: true,
      );

      AppProfile.setOverridesForTest(
        isDebug: true,
        supportDir: tmp.path,
        configDir: tmp.path,
      );
      try {
        final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
        ctrl.defaultSaveDir = dlDir.path;
        ctrl.queueOnlyMode = true;
        await ctrl.loadStateForTest();

        expect(ctrl.items.length, 1);
        expect(ctrl.items.first.category, DownloadCategory.video);
        expect(ctrl.legacyVaultItemCount, 0);
        ctrl.dispose();
      } finally {
        AppProfile.clearOverridesForTest();
        await tmp.delete(recursive: true);
      }
    },
  );
}
