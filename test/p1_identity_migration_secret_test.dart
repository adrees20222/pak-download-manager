import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/services/secret_vault_service.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('pakdm_p1b_test_');
    AppProfile.setOverridesForTest(isDebug: true, supportDir: tempDir.path);
    SecretVaultService.shared.clearMemoryCacheForTest();
  });

  tearDown(() async {
    AppProfile.clearOverridesForTest();
    SecretVaultService.shared.clearMemoryCacheForTest();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  group('P1-B: Task UUID, Migration & Authoritative SQLite Reconciliation', () {
    test('generates unique valid RFC 4122 UUIDv4 per task', () {
      final uuids = List<String>.generate(64, (_) => generateTaskUuid());
      expect(uuids.toSet().length, 64);
      final uuidRe = RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      );
      for (final u in uuids) {
        expect(uuidRe.hasMatch(u), isTrue, reason: 'Invalid UUIDv4: $u');
      }
    });

    test('migrates synthetic v1.6.2/v1.6.3 JSON idempotently while segregating vaulted items', () async {
      final stateFile = File('${tempDir.path}${Platform.pathSeparator}downloads_ui.json');
      final legacyPayload = {
        'schemaVersion': 1,
        'items': [
          {
            'uiId': 4,
            'url': 'https://cdn.example.org/releases/ubuntu.iso',
            'filename': 'ubuntu.iso',
            'saveDir': tempDir.path,
            'category': 'programs',
            'downloadedBytes': 1024 * 1024,
            'totalBytes': 4 * 1024 * 1024,
            'status': 'paused',
            'segments': [
              {'id': 0, 'start': 0, 'pos': 1024 * 1024, 'end': 4 * 1024 * 1024},
            ],
          },
          {
            'uiId': 5,
            'url': 'https://private.example.org/vault.bin',
            'filename': 'vault.bin',
            'saveDir': tempDir.path,
            'category': 'general',
            'status': 'completed',
            'isVaulted': true,
          },
        ],
      };
      await stateFile.writeAsString(jsonEncode(legacyPayload), flush: true);

      final ctrl1 = DownloadController(ffi: PakEngineFfi.unavailable());
      await ctrl1.loadStateForTest();
      expect(ctrl1.items.length, 1);
      expect(ctrl1.legacyVaultItemCount, 1);
      final migratedUuid = ctrl1.items.first.taskUuid;
      expect(migratedUuid.length, 36);
      expect(ctrl1.items.first.downloadedBytes, 1024 * 1024);

      // Re-loading the migrated state must keep the EXACT same UUID (idempotent).
      final ctrl2 = DownloadController(ffi: PakEngineFfi.unavailable());
      await ctrl2.loadStateForTest();
      expect(ctrl2.items.length, 1);
      expect(ctrl2.items.first.taskUuid, migratedUuid);
      expect(ctrl2.legacyVaultItemCount, 1);
    });

    test('SQLite 5.0 GiB rev 14 beats stale JSON 4.8 GiB rev 12 AND clamps inflated JSON 5.2 GiB', () {
      const gib = 1024 * 1024 * 1024;
      const total8GiB = 8 * gib;
      const bytes5GiB = 5 * gib;
      const bytes4_8GiB = (48 * gib) ~/ 10;
      const bytes5_2GiB = (52 * gib) ~/ 10;

      final staleItem = DownloadItem(
        uiId: 10,
        taskUuid: '11111111-1111-4111-8111-111111111111',
        url: 'https://storage.example.net/big.bin',
        filename: 'big.bin',
        saveDir: tempDir.path,
        category: DownloadCategory.general,
        downloadedBytes: bytes4_8GiB,
        totalBytes: total8GiB,
        checkpointRevision: 12,
        status: DownloadItemStatus.paused,
      );

      final inflatedItem = DownloadItem(
        uiId: 11,
        taskUuid: '22222222-2222-4222-8222-222222222222',
        url: 'https://storage.example.net/big2.bin',
        filename: 'big2.bin',
        saveDir: tempDir.path,
        category: DownloadCategory.general,
        downloadedBytes: bytes5_2GiB,
        totalBytes: total8GiB,
        checkpointRevision: 15, // Higher stale UI rev trying to inflate bytes
        status: DownloadItemStatus.paused,
      );

      final corruptItem = DownloadItem(
        uiId: 12,
        taskUuid: '33333333-3333-4333-8333-333333333333',
        url: 'https://storage.example.net/corrupt.bin',
        filename: 'corrupt.bin',
        saveDir: tempDir.path,
        category: DownloadCategory.general,
        downloadedBytes: 1000,
        totalBytes: total8GiB,
        checkpointRevision: 1,
        status: DownloadItemStatus.paused,
      );

      final nativeTasks = <Map<String, dynamic>>[
        {
          'id': 10,
          'task_uuid': staleItem.taskUuid,
          'filename': 'big.bin',
          'locked_filename': 'big.bin',
          'save_dir': tempDir.path,
          'total_size': total8GiB,
          'downloaded': bytes5GiB,
          'checkpoint_revision': 14,
          'generation': 3,
          'etag': '"strong-etag-8g"',
          'status': 'paused',
          'segments': [
            {'id': 0, 'start': 0, 'pos': bytes5GiB, 'end': total8GiB},
          ],
        },
        {
          'id': 11,
          'task_uuid': inflatedItem.taskUuid,
          'filename': 'big2.bin',
          'locked_filename': 'big2.bin',
          'save_dir': tempDir.path,
          'total_size': total8GiB,
          'downloaded': bytes5GiB,
          'checkpoint_revision': 14,
          'generation': 2,
          'status': 'paused',
          'segments': [
            {'id': 0, 'start': 0, 'pos': bytes5GiB, 'end': total8GiB},
          ],
        },
        {
          'id': 12,
          'task_uuid': corruptItem.taskUuid,
          'filename': 'corrupt.bin',
          'locked_filename': 'corrupt.bin',
          'save_dir': tempDir.path,
          'total_size': total8GiB,
          'downloaded': bytes5GiB,
          'checkpoint_revision': 5,
          'status': 'paused',
          // Overlapping invalid segments!
          'segments': [
            {'id': 0, 'start': 0, 'pos': 5000, 'end': 10000},
            {'id': 1, 'start': 4000, 'pos': 6000, 'end': 12000},
          ],
        },
      ];

      final changed = DownloadController.reconcileWithNativeTasks(
        [staleItem, inflatedItem, corruptItem],
        nativeTasks,
      );
      expect(changed, isTrue);

      // 1. SQLite 5.0 GiB rev 14 restored over stale JSON 4.8 GiB rev 12
      expect(staleItem.downloadedBytes, bytes5GiB);
      expect(staleItem.checkpointRevision, 14);
      expect(staleItem.generation, 3);
      expect(staleItem.etag, '"strong-etag-8g"');

      // 2. Display JSON 5.2 GiB clamped to authoritative SQLite 5.0 GiB
      expect(inflatedItem.downloadedBytes, bytes5GiB);
      expect(inflatedItem.checkpointRevision, 14);

      // 3. Corrupt overlapping segments rejected cleanly without inventing bytes
      expect(corruptItem.downloadedBytes, 1000);
      expect(corruptItem.recoveryState, 'needs_review');
    });
  });

  group('P1-B: SecretVaultService & Zero Plaintext Canary Persistence', () {
    test('protects signed URL via OS vault, leaves zero plaintext canaries on disk, survives restart & lost-key fallback', () async {
      const sigCanary = 'CANARY_AMZ_SIG_9876543210ABCDEF99';
      const customCanary = 'CANARY_CUSTOM_TOKEN_XYZ78901234567890';
      const cookieCanary = 'CANARY_COOKIE_SECRET_ZZZ111222333';
      const signedUrl =
          'https://r2.example.invalid/bucket/game.iso?X-Amz-Signature=$sigCanary&custom_tok=$customCanary&X-Amz-Expires=21600';

      final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
      ctrl.defaultSaveDir = tempDir.path;

      final id = await ctrl.addDownloadDurable(
        url: signedUrl,
        filename: 'game.iso',
        saveDir: tempDir.path,
        cookies: 'session=$cookieCanary',
        referer: 'https://dl.example.invalid/gen?token=$customCanary',
        startPaused: true,
      );
      expect(id, greaterThan(0));
      final item = ctrl.findByUiId(id)!;
      expect(item.protectedUrlRef, 'sec:${item.taskUuid}');
      expect(item.url, signedUrl); // Raw bytes kept exact in memory!

      // Simulate committed partial bytes saved before restart.
      item.downloadedBytes = 12345678;
      item.totalBytes = 50000000;
      await ctrl.flushStateNow();

      // Scan EVERY file in the support directory for plaintext canaries!
      for (final entity in tempDir.listSync(recursive: true)) {
        if (entity is File) {
          final rawBytes = await entity.readAsBytes();
          final rawText = utf8.decode(rawBytes, allowMalformed: true);
          expect(rawText.contains(sigCanary), isFalse,
              reason: 'Plaintext sigCanary leaked in ${entity.path}');
          expect(rawText.contains(customCanary), isFalse,
              reason: 'Plaintext customCanary leaked in ${entity.path}');
          expect(rawText.contains(cookieCanary), isFalse,
              reason: 'Plaintext cookieCanary leaked in ${entity.path}');
        }
      }

      // Simulate app restart (clear in-memory cache and reload from disk + DPAPI).
      SecretVaultService.shared.clearMemoryCacheForTest();
      final restarted = DownloadController(ffi: PakEngineFfi.unavailable());
      await restarted.loadStateForTest();
      expect(restarted.items.length, 1);
      final reloaded = restarted.items.first;
      expect(reloaded.taskUuid, item.taskUuid);
      expect(reloaded.downloadedBytes, 12345678);
      if (Platform.isWindows) {
        // Real Win32 DPAPI decrypts exact raw signed URL back into memory!
        expect(reloaded.url, signedUrl);
        expect(reloaded.recoveryState, isNull);
      }

      // Simulate lost/corrupted OS vault file: partial bytes MUST be preserved!
      final vaultFile =
          File('${tempDir.path}${Platform.pathSeparator}protected_secrets.vault');
      if (await vaultFile.exists()) {
        await vaultFile.writeAsString('{"sec:${item.taskUuid}":"dpapi:CORRUPTED=="}');
      }
      SecretVaultService.shared.clearMemoryCacheForTest();
      final afterKeyLoss = DownloadController(ffi: PakEngineFfi.unavailable());
      await afterKeyLoss.loadStateForTest();
      expect(afterKeyLoss.items.length, 1);
      expect(afterKeyLoss.items.first.downloadedBytes, 12345678);
      expect(afterKeyLoss.items.first.status, DownloadItemStatus.paused);
      expect(afterKeyLoss.items.first.recoveryState, 'lost_secret');

      // Deleting task removes vault reference cleanly.
      afterKeyLoss.removeItem(afterKeyLoss.items.first);
      await afterKeyLoss.flushStateNow();
      expect(await SecretVaultService.shared.getSecret('sec:${item.taskUuid}'), isNull);
    });
  });
}
