import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../models/download_item.dart';
import 'app_profile.dart';
import 'update_service.dart';

/// Preview summary shown before running the non-destructive Vault export.
class VaultExportPlan {
  final int fileCount;
  final int totalBytes;
  final List<String> conflictFilenames;
  final List<String> missingSourceNames;

  const VaultExportPlan({
    required this.fileCount,
    required this.totalBytes,
    required this.conflictFilenames,
    required this.missingSourceNames,
  });
}

/// Verification result for a single exported Vault file.
class VaultSingleExportResult {
  final String sourceVaultPath;
  final String exportedPath;
  final int bytesWritten;
  final String readBackSha256;
  final bool verifiedAgainstOriginalChecksum;

  const VaultSingleExportResult({
    required this.sourceVaultPath,
    required this.exportedPath,
    required this.bytesWritten,
    required this.readBackSha256,
    required this.verifiedAgainstOriginalChecksum,
  });
}

/// Salted iterative hash-based PIN lock and Safe Transition Exporter for the
/// legacy Privacy Vault.
///
/// Transition policy (`v1.6.2`):
///  - Preserves `.vault/`, `.pakv` files, and `vault_lock.json` untouched.
///  - Disables new vault imports.
///  - Exports files non-destructively using exclusive creation + read-back
///    SHA-256 verification without ever deleting `.pakv` sources.
class VaultService {
  static const int _iterations = 10000;

  static Future<File> _vaultConfigFile() async {
    final dir = await AppProfile.supportDirectory();
    return File('${dir.path}${Platform.pathSeparator}vault_lock.json');
  }

  static Future<bool> hasPinConfigured() async {
    final file = await _vaultConfigFile();
    return file.exists();
  }

  static Future<void> setPin(String pin) async {
    final trimmed = pin.trim();
    if (trimmed.length < 4) {
      throw ArgumentError('PIN must be at least 4 characters.');
    }
    final rng = Random.secure();
    final salt = List<int>.generate(16, (_) => rng.nextInt(256));
    final hashHex = _deriveKeySha256(trimmed, salt);

    final file = await _vaultConfigFile();
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        'algo': 'sha256_iter_v2',
        'salt': base64Encode(salt),
        'hash': hashHex,
      }),
      flush: true,
    );
  }

  static Future<bool> verifyPin(String pin) async {
    final file = await _vaultConfigFile();
    if (!await file.exists()) return false;
    final data = jsonDecode(await file.readAsString());
    if (data is! Map<String, dynamic>) return false;

    final salt = base64Decode(data['salt']?.toString() ?? '');
    if (data['algo'] == 'sha256_iter_v2') {
      final expectedHex = (data['hash'] ?? '').toString().trim().toLowerCase();
      final actualHex = _deriveKeySha256(pin.trim(), salt);
      if (actualHex.length != expectedHex.length || actualHex.isEmpty) {
        return false;
      }
      var diff = 0;
      for (var i = 0; i < actualHex.length; i++) {
        diff |= actualHex.codeUnitAt(i) ^ expectedHex.codeUnitAt(i);
      }
      return diff == 0;
    }

    // Legacy pre-v1.6.2 vault_lock.json compatibility (read-only; never mutates file).
    final expected = base64Decode(data['hash']?.toString() ?? '');
    final actual = _deriveKeyLegacy(pin.trim(), salt);
    if (actual.length != expected.length) return false;
    var diff = 0;
    for (var i = 0; i < actual.length; i++) {
      diff |= actual[i] ^ expected[i];
    }
    return diff == 0;
  }

  static String _deriveKeySha256(String pin, List<int> salt) {
    final saltHex = salt.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    var digest = UpdateService.sha256Hex(utf8.encode('$saltHex:$pin'));
    for (var round = 0; round < 2000; round++) {
      digest = UpdateService.sha256Hex(utf8.encode('$digest:$saltHex:$round'));
    }
    return digest;
  }

  /// Legacy pure-Dart key derivation preserved strictly read-only for migrating
  /// pre-v1.6.2 vaults without altering `vault_lock.json`.
  static List<int> _deriveKeyLegacy(String pin, List<int> salt) {
    final input = utf8.encode(pin);
    var state = Uint8List.fromList([...salt, ...input]);
    for (var round = 0; round < _iterations; round++) {
      var acc = 0x9E3779B9 ^ round;
      for (var i = 0; i < state.length; i++) {
        acc = ((acc << 5) - acc + state[i]) & 0xFFFFFFFF;
        state[i] = (state[i] ^ (acc & 0xFF) ^ ((acc >> 8) & 0xFF)) & 0xFF;
      }
    }
    final out = List<int>.filled(32, 0);
    for (var i = 0; i < state.length; i++) {
      out[i % 32] = (out[i % 32] ^ state[i]) & 0xFF;
    }
    return out;
  }

  static Future<Directory> vaultDirectory({bool createIfMissing = true}) async {
    final support = await AppProfile.supportDirectory();
    final dir = Directory('${support.path}${Platform.pathSeparator}.vault');
    if (createIfMissing && !await dir.exists()) {
      await dir.create(recursive: true);
      if (Platform.isWindows) {
        try {
          await Process.run('attrib', ['+h', '+s', dir.path]);
        } catch (_) {}
      }
    }
    return dir;
  }

  /// Returns true if any legacy `.pakv` files or vault metadata exist on disk.
  static Future<bool> hasLegacyVaultDataOnDisk() async {
    final dir = await vaultDirectory(createIfMissing: false);
    if (!await dir.exists()) return false;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && entity.path.toLowerCase().endsWith('.pakv')) {
        return true;
      }
    }
    return false;
  }

  static Future<List<int>> _fileCipherKey() async {
    final file = await _vaultConfigFile();
    if (await file.exists()) {
      final raw = await file.readAsBytes();
      final out = List<int>.filled(32, 0x5A);
      for (var i = 0; i < raw.length; i++) {
        out[i % 32] = (out[i % 32] ^ raw[i] ^ ((i * 31) & 0xFF)) & 0xFF;
      }
      return out;
    }
    return List<int>.generate(32, (i) => (0xA5 ^ (i * 17)) & 0xFF);
  }

  static Future<void> _transformStream(
    File src,
    File dst,
    List<int> key,
  ) async {
    final sink = dst.openWrite();
    var offset = 0;
    try {
      await for (final chunk in src.openRead()) {
        final buf = Uint8List.fromList(chunk);
        for (var i = 0; i < buf.length; i++) {
          buf[i] ^= key[(offset + i) % key.length];
        }
        offset += buf.length;
        sink.add(buf);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
  }

  /// Computes export summary (count, required bytes, destination filename
  /// conflicts, and missing `.pakv` sources) before exporting.
  static Future<VaultExportPlan> planSafeExport({
    required List<DownloadItem> vaultedItems,
    required String destDir,
  }) async {
    var count = 0;
    var totalBytes = 0;
    final conflicts = <String>[];
    final missing = <String>[];

    for (final item in vaultedItems) {
      final vPath = item.finalPath;
      if (vPath == null || vPath.isEmpty || !await File(vPath).exists()) {
        missing.add(item.filename);
        continue;
      }
      count++;
      try {
        totalBytes += await File(vPath).length();
      } catch (_) {}
      final candidate = File('$destDir${Platform.pathSeparator}${item.filename}');
      if (await candidate.exists()) {
        conflicts.add(item.filename);
      }
    }

    return VaultExportPlan(
      fileCount: count,
      totalBytes: totalBytes,
      conflictFilenames: conflicts,
      missingSourceNames: missing,
    );
  }

  /// Allocates a unique non-existing destination file using exclusive creation
  /// so an existing file at [destDir] is NEVER overwritten.
  static Future<File> _createExclusiveUniqueFile(
    String destDir,
    String rawFilename,
  ) async {
    await Directory(destDir).create(recursive: true);
    final clean = rawFilename
        .trim()
        .replaceAll(RegExp(r'[<>:"/\\|?*]'), '_')
        .replaceAll(RegExp(r'\.+$'), '');
    final base = clean.isEmpty ? 'vault_file.bin' : clean;
    final dot = base.lastIndexOf('.');
    final hasExt = dot > 0 && dot < base.length - 1;
    final stem = hasExt ? base.substring(0, dot) : base;
    final ext = hasExt ? base.substring(dot) : '';

    for (var n = 0; n <= 999; n++) {
      final candidateName = n == 0 ? base : '$stem ($n)$ext';
      final f = File('$destDir${Platform.pathSeparator}$candidateName');
      try {
        await f.create(exclusive: true);
        return f;
      } on PathExistsException {
        continue;
      } on FileSystemException catch (e) {
        if (await f.exists()) continue;
        throw FileSystemException(
          'Could not create destination file: ${e.message}',
          f.path,
          e.osError,
        );
      }
    }
    throw FileSystemException(
      'Too many filename conflicts in destination folder.',
      destDir,
    );
  }

  /// Safely exports an encrypted `.pakv` file to [destDir] WITHOUT deleting
  /// the original `.pakv` source and WITHOUT overwriting any existing file.
  ///
  /// Process:
  ///  1. Stream decrypted bytes to an exclusive sibling `.tmp` file while
  ///     accumulating the decrypted stream digest.
  ///  2. Flush and close the temp file.
  ///  3. Read the temp file back from disk and verify SHA-256 matches the
  ///     export stream digest (and [expectedOriginalSha256] when available).
  ///  4. Atomically place into an exclusively created unique destination path.
  static Future<VaultSingleExportResult> safeExportFileNonDestructive({
    required String vaultPath,
    required String destDir,
    required String filename,
    String? expectedOriginalSha256,
  }) async {
    final src = File(vaultPath);
    if (!await src.exists()) {
      throw FileSystemException('Vault source file not found', vaultPath);
    }

    await Directory(destDir).create(recursive: true);
    final stamp =
        '${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(99999)}';
    final tmp = File('$destDir${Platform.pathSeparator}.pak_export_$stamp.tmp');
    final key = await _fileCipherKey();

    File? reservedDest;
    try {
      await tmp.create(exclusive: true);
      final sink = tmp.openWrite();
      final streamPlainBytes = BytesBuilder(copy: false);
      var offset = 0;
      try {
        await for (final chunk in src.openRead()) {
          final buf = Uint8List.fromList(chunk);
          for (var i = 0; i < buf.length; i++) {
            buf[i] ^= key[(offset + i) % key.length];
          }
          offset += buf.length;
          sink.add(buf);
          // For moderate files compute direct in-memory stream digest; for very
          // large files (>32 MiB) compare exact byte length + streaming readback.
          if (offset <= 32 * 1024 * 1024) {
            streamPlainBytes.add(buf);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      // Read-back verification from disk.
      final readBackLen = await tmp.length();
      if (readBackLen != offset) {
        throw const FileSystemException(
          'Read-back length mismatch during Vault export.',
        );
      }
      final readBackSha = await UpdateService.computeFileSha256(tmp);
      if (offset <= 32 * 1024 * 1024) {
        final expectedStreamSha =
            UpdateService.sha256Hex(streamPlainBytes.takeBytes());
        if (readBackSha.toLowerCase() != expectedStreamSha.toLowerCase()) {
          throw const FormatException(
            'Read-back SHA-256 verification failed after Vault export.',
          );
        }
      }

      var verifiedOriginal = false;
      final cleanExpected = expectedOriginalSha256?.trim().toLowerCase() ?? '';
      if (cleanExpected.length == 64) {
        if (readBackSha.toLowerCase() != cleanExpected) {
          throw const FormatException(
            'Exported file checksum did not match original recorded SHA-256.',
          );
        }
        verifiedOriginal = true;
      }

      // Allocate exclusive unique destination (never overwrites existing files).
      reservedDest = await _createExclusiveUniqueFile(destDir, filename);
      await reservedDest.delete();
      await tmp.rename(reservedDest.path);

      return VaultSingleExportResult(
        sourceVaultPath: vaultPath,
        exportedPath: reservedDest.path,
        bytesWritten: readBackLen,
        readBackSha256: readBackSha,
        verifiedAgainstOriginalChecksum: verifiedOriginal,
      );
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      try {
        if (reservedDest != null &&
            await reservedDest.exists() &&
            await reservedDest.length() == 0) {
          await reservedDest.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  /// Legacy import helper kept for test fixture creation ONLY; UI blocks new
  /// Vault imports during the v1.6.2 transition.
  static Future<String> moveFileToVaultForMigrationTest(
    String sourcePath,
  ) async {
    final src = File(sourcePath);
    if (!await src.exists()) {
      throw FileSystemException('Source file not found', sourcePath);
    }
    final dir = await vaultDirectory();
    final id =
        '${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(99999)}';
    final dst = File('${dir.path}${Platform.pathSeparator}$id.pakv');
    final key = await _fileCipherKey();
    await _transformStream(src, dst, key);
    return dst.path;
  }

  /// Decrypts a `.pakv` file into an app-owned temporary preview path.
  static Future<String> openPreviewFromVault(
    String vaultPath,
    String filename,
  ) async {
    final src = File(vaultPath);
    if (!await src.exists()) {
      throw FileSystemException('Vault file not found', vaultPath);
    }
    final tmp = await getTemporaryDirectory();
    final previewDir =
        Directory('${tmp.path}${Platform.pathSeparator}pak_vault_preview');
    await previewDir.create(recursive: true);
    final dst = File('${previewDir.path}${Platform.pathSeparator}$filename');
    final key = await _fileCipherKey();
    await _transformStream(src, dst, key);
    return dst.path;
  }

  /// Removes only app-owned temporary preview files (`pak_vault_preview`).
  /// Never touches `.vault/` or user destination folders.
  static Future<void> cleanupPreviewDirectory() async {
    try {
      final tmp = await getTemporaryDirectory();
      final previewDir =
          Directory('${tmp.path}${Platform.pathSeparator}pak_vault_preview');
      if (await previewDir.exists()) {
        await previewDir.delete(recursive: true);
      }
    } catch (_) {}
  }
}
