import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

/// Salted iterative hash-based PIN lock for the Privacy Vault.
/// Never stores plaintext PINs on disk.
class VaultService {
  static const int _iterations = 10000;

  static Future<File> _vaultConfigFile() async {
    final dir = await getApplicationSupportDirectory();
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
    final hash = _deriveKey(trimmed, salt);

    final file = await _vaultConfigFile();
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        'salt': base64Encode(salt),
        'hash': base64Encode(hash),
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
    final expected = base64Decode(data['hash']?.toString() ?? '');
    final actual = _deriveKey(pin.trim(), salt);

    if (actual.length != expected.length) return false;
    var diff = 0;
    for (var i = 0; i < actual.length; i++) {
      diff |= actual[i] ^ expected[i];
    }
    return diff == 0;
  }

  /// Pure-Dart key stretching (no external native-asset crypto dependency).
  static List<int> _deriveKey(String pin, List<int> salt) {
    final input = utf8.encode(pin);
    var state = Uint8List.fromList([...salt, ...input]);
    for (var round = 0; round < _iterations; round++) {
      var acc = 0x9E3779B9 ^ round;
      for (var i = 0; i < state.length; i++) {
        acc = ((acc << 5) - acc + state[i]) & 0xFFFFFFFF;
        state[i] = (state[i] ^ (acc & 0xFF) ^ ((acc >> 8) & 0xFF)) & 0xFF;
      }
    }
    // Fold into 32 bytes.
    final out = List<int>.filled(32, 0);
    for (var i = 0; i < state.length; i++) {
      out[i % 32] = (out[i % 32] ^ state[i]) & 0xFF;
    }
    return out;
  }

  static Future<Directory> vaultDirectory() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}${Platform.pathSeparator}.vault');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
      if (Platform.isWindows) {
        try {
          await Process.run('attrib', ['+h', '+s', dir.path]);
        } catch (_) {}
      }
    }
    return dir;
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

  /// Moves [sourcePath] into the hidden private vault directory and obfuscates
  /// its bytes so it cannot be accessed or played from File Manager / Gallery.
  static Future<String> moveFileToVault(String sourcePath) async {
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
    await src.delete();
    return dst.path;
  }

  /// Restores an encrypted `.pakv` file back to [destDir]/[filename].
  static Future<String> restoreFileFromVault(
    String vaultPath,
    String destDir,
    String filename,
  ) async {
    final src = File(vaultPath);
    if (!await src.exists()) {
      throw FileSystemException('Vault file not found', vaultPath);
    }
    await Directory(destDir).create(recursive: true);
    final dst = File('$destDir${Platform.pathSeparator}$filename');
    final key = await _fileCipherKey();
    await _transformStream(src, dst, key);
    await src.delete();
    return dst.path;
  }

  /// Decrypts a `.pakv` file into a temporary preview path for viewing while unlocked.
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
}
