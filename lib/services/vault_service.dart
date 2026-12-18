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
}
