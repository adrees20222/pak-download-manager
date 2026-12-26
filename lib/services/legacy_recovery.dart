import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'app_profile.dart';
import 'update_service.dart';

/// Read-only compatibility with the transition build (15712dc).
/// No lock creation, imports or changes to the original directory.
class LegacyRecovery {
  static const int _iterations = 10000;

  static Future<File> _vaultConfigFile() async {
    final dir = await AppProfile.supportDirectory();
    return File('${dir.path}${Platform.pathSeparator}vault_lock.json');
  }
  static Future<bool> verifyPin(String pin) async {
    final file = await _vaultConfigFile();
    if (!await file.exists()) return false;
    final data = jsonDecode(await file.readAsString());
    if (data is! Map<String, dynamic>) return false;

    if (pin.trim().isEmpty || ![null,'sha256_iter_v2'].contains(data['algo'])) return false;
    final salt = base64Decode(data['salt']?.toString() ?? '');
    if (salt.length != 16) return false;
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
    throw const FormatException('Missing legacy configuration');
  }

  static Future<List<File>> sources() async {
    final dir=Directory('${(await AppProfile.supportDirectory()).path}/.vault');
    if(!await dir.exists()) return [];
    return dir.list(followLinks:false).where((f)=> f is File && f.path.endsWith('.pakv')).cast<File>().toList();
  }

  static String _sanitizeExportName(String raw, String fallback) {
    final base = raw.split(RegExp(r'[/\\]')).last.trim();
    final cleaned = base
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'^\.+'), '')
        .trim();
    return cleaned.isEmpty ? fallback : cleaned;
  }

  static Future<File> _allocateExclusiveOutput(
    Directory folder,
    String desiredName,
  ) async {
    final dot = desiredName.lastIndexOf('.');
    final hasExt = dot > 0 && dot < desiredName.length - 1;
    final stem = hasExt ? desiredName.substring(0, dot) : desiredName;
    final ext = hasExt ? desiredName.substring(dot) : '';
    for (var n = 0; n < 1000; n++) {
      final candidateName = n == 0 ? desiredName : '$stem ($n)$ext';
      final candidate = File('${folder.path}${Platform.pathSeparator}$candidateName');
      try {
        await candidate.create(exclusive: true);
        return candidate;
      } on FileSystemException {
        continue;
      }
    }
    throw const FileSystemException('Could not allocate unique export file');
  }

  static Future<int> export(
    String pin,
    Directory destination, {
    List<Map<String, dynamic>> legacyItems = const [],
  }) async {
    if(!kDebugMode || !AppProfile.isDebugProfile || !await verifyPin(pin)){
      throw const FormatException('Recovery unavailable or incorrect PIN.');
    }
    final files=await sources();
    final key=await _fileCipherKey();
    if(files.isEmpty) return 0;

    // Map known legacy vault source filenames (by finalPath basename) to safe original names.
    final nameBySource = <String, String>{};
    for (final entry in legacyItems) {
      final srcPath = entry['finalPath']?.toString() ?? '';
      final origName = entry['filename']?.toString() ?? '';
      if (srcPath.isNotEmpty && origName.isNotEmpty) {
        final srcBase = srcPath.split(RegExp(r'[/\\]')).last.toLowerCase();
        nameBySource[srcBase] = origName;
      }
    }

    await destination.create(recursive:true);
    final folder=await destination.createTemp('recovered-');
    final receiptEntries = <Map<String, dynamic>>[];
    var count=0;
    for(final file in files){
      final srcBase = file.path.split(RegExp(r'[/\\]')).last.toLowerCase();
      final mapped = nameBySource[srcBase];
      final desiredName = mapped != null
          ? _sanitizeExportName(mapped, 'file-${count+1}.bin')
          : 'file-${count+1}.bin';
      final output = await _allocateExclusiveOutput(folder, desiredName);
      try {
        final sink=output.openWrite();
        var offset=0;
        late String readBackHex;
        try {
          final plaintext=file.openRead().map((chunk){
            final buf=Uint8List.fromList(chunk);
            for(var i=0;i<buf.length;i++) {
              buf[i]^=key[(offset+i)%key.length];
            }
            offset+=buf.length;
            return buf;
          });
          final expected=await sha256.bind(plaintext.asyncMap((b) async {
            sink.add(b);
            await sink.flush();
            return b;
          })).single;
          await sink.flush();
          await sink.close();
          final actual = await sha256.bind(output.openRead()).single;
          if(await output.length()!=offset || actual!=expected){
            throw const FormatException('Read-back verification failed');
          }
          readBackHex = actual.toString();
        } finally {await sink.close();}
        receiptEntries.add({
          'outputName': output.path.split(RegExp(r'[/\\]')).last,
          'bytes': offset,
          'readBackSha256': readBackHex,
          'filenameFromMetadata': mapped != null,
        });
        count++;
      } catch (_) {
        if(await output.exists()) await output.delete();
        rethrow;
      }
    }

    // Write sanitized non-secret export receipt.
    final receipt = File('${folder.path}${Platform.pathSeparator}recovery_receipt.json');
    await receipt.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'exportedAt': DateTime.now().toUtc().toIso8601String(),
        'exportedCount': count,
        'originalsUntouched': true,
        'files': receiptEntries,
      }),
      flush: true,
    );
    return count;
  }
}
