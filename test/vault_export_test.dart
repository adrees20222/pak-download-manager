import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/update_service.dart';
import 'package:pak_download_manager/services/vault_service.dart';

void main() {
  test('Safe non-destructive Vault exporter verifies read-back SHA-256 and preserves original .pakv & conflicts', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_vault_export_');
    final srcDir = Directory('${tmp.path}${Platform.pathSeparator}src');
    final destDir = Directory('${tmp.path}${Platform.pathSeparator}export');
    await srcDir.create(recursive: true);
    await destDir.create(recursive: true);
    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: tmp.path,
      configDir: tmp.path,
    );

    try {
      // 1. Create synthetic legacy vault with PIN + encrypted `.pakv` file
      await VaultService.setPin('4829');
      expect(await VaultService.verifyPin('0000'), isFalse);
      expect(await VaultService.verifyPin('4829'), isTrue);

      final plainBytes = List<int>.generate(128 * 1024, (i) => (i * 37) & 0xFF);
      final plainSha = UpdateService.sha256Hex(plainBytes);
      final origFile = File('${srcDir.path}${Platform.pathSeparator}secret_doc.pdf');
      await origFile.writeAsBytes(plainBytes, flush: true);

      final vaultPath = await VaultService.moveFileToVaultForMigrationTest(origFile.path);
      expect(File(vaultPath).existsSync(), isTrue);

      // Put a pre-existing file at destination to verify non-overwriting exclusive creation!
      final existingConflict =
          File('${destDir.path}${Platform.pathSeparator}secret_doc.pdf');
      await existingConflict.writeAsString('DO_NOT_OVERWRITE_ME', flush: true);

      final item = DownloadItem(
        uiId: 7,
        url: 'https://example.com/secret_doc.pdf',
        filename: 'secret_doc.pdf',
        saveDir: srcDir.path,
        category: DownloadCategory.documents,
        status: DownloadItemStatus.completed,
        finalPath: vaultPath,
        isVaulted: true,
        expectedSha256: plainSha,
      );

      // 2. Plan reports file count, bytes, and conflict accurately
      final plan = await VaultService.planSafeExport(
        vaultedItems: [item],
        destDir: destDir.path,
      );
      expect(plan.fileCount, 1);
      expect(plan.totalBytes, plainBytes.length);
      expect(plan.conflictFilenames, ['secret_doc.pdf']);
      expect(plan.missingSourceNames, isEmpty);

      // 3. Export safely -> unique file created, read-back SHA-256 verified, original .pakv & conflict preserved!
      final result = await VaultService.safeExportFileNonDestructive(
        vaultPath: vaultPath,
        destDir: destDir.path,
        filename: 'secret_doc.pdf',
        expectedOriginalSha256: plainSha,
      );
      expect(result.exportedPath, isNot(existingConflict.path));
      expect(result.bytesWritten, plainBytes.length);
      expect(result.readBackSha256, plainSha);
      expect(result.verifiedAgainstOriginalChecksum, isTrue);
      expect(await File(result.exportedPath).readAsBytes(), plainBytes);
      expect(await existingConflict.readAsString(), 'DO_NOT_OVERWRITE_ME');
      expect(File(vaultPath).existsSync(), isTrue, reason: 'Original .pakv must NEVER be deleted');
      expect(await VaultService.verifyPin('4829'), isTrue, reason: 'Legacy PIN must remain unchanged');

      // 4. Checksum mismatch rejects export and cleans up temp without touching .pakv
      await expectLater(
        VaultService.safeExportFileNonDestructive(
          vaultPath: vaultPath,
          destDir: destDir.path,
          filename: 'bad.pdf',
          expectedOriginalSha256: '0' * 64,
        ),
        throwsA(isA<FormatException>()),
      );
      expect(File(vaultPath).existsSync(), isTrue);
      final strayTemps = destDir
          .listSync()
          .where((e) => e.path.endsWith('.tmp'))
          .toList();
      expect(strayTemps, isEmpty);
    } finally {
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    }
  });
}
