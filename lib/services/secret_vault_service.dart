import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:pak_download_manager/services/app_profile.dart';

// Win32 DATA_BLOB for CryptProtectData / CryptUnprotectData (DPAPI)
final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _CryptProtectNative = Int32 Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Utf16> szDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  Uint32 dwFlags,
  Pointer<_DataBlob> pDataOut,
);
typedef _CryptProtectDart = int Function(
  Pointer<_DataBlob>,
  Pointer<Utf16>,
  Pointer<_DataBlob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_DataBlob>,
);

typedef _CryptUnprotectNative = Int32 Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Pointer<Utf16>> ppszDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  Uint32 dwFlags,
  Pointer<_DataBlob> pDataOut,
);
typedef _CryptUnprotectDart = int Function(
  Pointer<_DataBlob>,
  Pointer<Pointer<Utf16>>,
  Pointer<_DataBlob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_DataBlob>,
);

typedef _LocalFreeNative = Pointer<Void> Function(Pointer<Void>);
typedef _LocalFreeDart = Pointer<Void> Function(Pointer<Void>);

/// Per-profile OS-backed protected storage for sensitive temporary download
/// addresses (signed URLs) that must survive restarts without writing plaintext
/// tokens into JSON, SQLite, WAL, or logs (P1-B).
///
/// - Windows: Win32 DPAPI (`CryptProtectData` / `CryptUnprotectData`) with
///   per-profile entropy (`pakdm_dpapi_<profileTag>`).
/// - Android: Android Keystore `AES/GCM/NoPadding` via `com.pakdm/share`.
/// - Missing/corrupted keys degrade gracefully (`getSecret` returns `null`,
///   preserving partial bytes and prompting the user to refresh the address).
class SecretVaultService {
  static final SecretVaultService shared = SecretVaultService();
  static const _channel = MethodChannel('com.pakdm/share');
  static const int _cryptprotectUiForbidden = 0x01;

  final Map<String, String> _memCache = {};
  Map<String, String>? _diskEntries;

  static DynamicLibrary? _crypt32;
  static DynamicLibrary? _kernel32;
  static _CryptProtectDart? _protectFn;
  static _CryptUnprotectDart? _unprotectFn;
  static _LocalFreeDart? _localFreeFn;

  static void _ensureWin32Loaded() {
    if (!Platform.isWindows || _protectFn != null) return;
    try {
      _crypt32 ??= DynamicLibrary.open('Crypt32.dll');
      _kernel32 ??= DynamicLibrary.open('Kernel32.dll');
      _protectFn = _crypt32!
          .lookupFunction<_CryptProtectNative, _CryptProtectDart>(
              'CryptProtectData');
      _unprotectFn = _crypt32!
          .lookupFunction<_CryptUnprotectNative, _CryptUnprotectDart>(
              'CryptUnprotectData');
      _localFreeFn = _kernel32!
          .lookupFunction<_LocalFreeNative, _LocalFreeDart>('LocalFree');
    } catch (_) {}
  }

  Future<File> _vaultFile() async {
    final dir = await AppProfile.supportDirectory();
    return File('${dir.path}${Platform.pathSeparator}protected_secrets.vault');
  }

  Future<Map<String, String>> _loadDisk() async {
    if (_diskEntries != null) return _diskEntries!;
    try {
      final f = await _vaultFile();
      if (!await f.exists()) {
        _diskEntries = {};
        return _diskEntries!;
      }
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is Map) {
        _diskEntries = {
          for (final e in decoded.entries)
            e.key.toString(): e.value.toString(),
        };
        return _diskEntries!;
      }
    } catch (_) {}
    _diskEntries = {};
    return _diskEntries!;
  }

  Future<void> _saveDisk(Map<String, String> entries) async {
    try {
      final f = await _vaultFile();
      await f.parent.create(recursive: true);
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(jsonEncode(entries), flush: true);
      await tmp.rename(f.path);
    } catch (_) {}
  }

  Uint8List _entropyBytes() =>
      Uint8List.fromList(utf8.encode('pakdm_secret_v1_${AppProfile.profileTag}'));

  String? _dpapiProtect(String plaintext) {
    _ensureWin32Loaded();
    if (_protectFn == null || _localFreeFn == null) return null;
    final plainBytes = Uint8List.fromList(utf8.encode(plaintext));
    final entropy = _entropyBytes();
    final inPtr = calloc<Uint8>(plainBytes.length);
    final entPtr = calloc<Uint8>(entropy.length);
    final inBlob = calloc<_DataBlob>();
    final entBlob = calloc<_DataBlob>();
    final outBlob = calloc<_DataBlob>();
    try {
      inPtr.asTypedList(plainBytes.length).setAll(0, plainBytes);
      entPtr.asTypedList(entropy.length).setAll(0, entropy);
      inBlob.ref.cbData = plainBytes.length;
      inBlob.ref.pbData = inPtr;
      entBlob.ref.cbData = entropy.length;
      entBlob.ref.pbData = entPtr;

      final ok = _protectFn!(
        inBlob,
        nullptr,
        entBlob,
        nullptr,
        nullptr,
        _cryptprotectUiForbidden,
        outBlob,
      );
      if (ok == 0 || outBlob.ref.pbData == nullptr || outBlob.ref.cbData <= 0) {
        return null;
      }
      final cipher =
          Uint8List.fromList(outBlob.ref.pbData.asTypedList(outBlob.ref.cbData));
      _localFreeFn!(outBlob.ref.pbData.cast<Void>());
      return 'dpapi:${base64Encode(cipher)}';
    } finally {
      calloc.free(inPtr);
      calloc.free(entPtr);
      calloc.free(inBlob);
      calloc.free(entBlob);
      calloc.free(outBlob);
    }
  }

  String? _dpapiUnprotect(String encoded) {
    if (!encoded.startsWith('dpapi:')) return null;
    _ensureWin32Loaded();
    if (_unprotectFn == null || _localFreeFn == null) return null;
    Uint8List cipher;
    try {
      cipher = base64Decode(encoded.substring(6));
    } catch (_) {
      return null;
    }
    if (cipher.isEmpty) return null;
    final entropy = _entropyBytes();
    final inPtr = calloc<Uint8>(cipher.length);
    final entPtr = calloc<Uint8>(entropy.length);
    final inBlob = calloc<_DataBlob>();
    final entBlob = calloc<_DataBlob>();
    final outBlob = calloc<_DataBlob>();
    try {
      inPtr.asTypedList(cipher.length).setAll(0, cipher);
      entPtr.asTypedList(entropy.length).setAll(0, entropy);
      inBlob.ref.cbData = cipher.length;
      inBlob.ref.pbData = inPtr;
      entBlob.ref.cbData = entropy.length;
      entBlob.ref.pbData = entPtr;

      final ok = _unprotectFn!(
        inBlob,
        nullptr,
        entBlob,
        nullptr,
        nullptr,
        _cryptprotectUiForbidden,
        outBlob,
      );
      if (ok == 0 || outBlob.ref.pbData == nullptr || outBlob.ref.cbData <= 0) {
        return null;
      }
      final plain =
          Uint8List.fromList(outBlob.ref.pbData.asTypedList(outBlob.ref.cbData));
      _localFreeFn!(outBlob.ref.pbData.cast<Void>());
      return utf8.decode(plain);
    } catch (_) {
      return null;
    } finally {
      calloc.free(inPtr);
      calloc.free(entPtr);
      calloc.free(inBlob);
      calloc.free(entBlob);
      calloc.free(outBlob);
    }
  }

  /// Stores [rawSecret] protected under [taskUuid] and returns opaque reference
  /// key `sec:<taskUuid>`. Never writes raw plaintext to disk.
  Future<String> putSecret(String taskUuid, String rawSecret) async {
    final ref = 'sec:$taskUuid';
    _memCache[ref] = rawSecret;

    String? sealed;
    if (Platform.isWindows) {
      sealed = _dpapiProtect(rawSecret);
    } else if (Platform.isAndroid) {
      try {
        sealed = await _channel.invokeMethod<String>('protectSecret', rawSecret);
      } catch (_) {}
    }

    if (sealed != null && sealed.isNotEmpty) {
      final entries = await _loadDisk();
      entries[ref] = sealed;
      try {
        await _saveDisk(entries);
      } catch (_) {}
    }
    return ref;
  }

  /// Retrieves protected secret by opaque [ref]. Returns `null` cleanly if
  /// unavailable, expired, or OS keystore cannot decrypt (caller preserves
  /// saved partial bytes and asks user to refresh the address).
  Future<String?> getSecret(String? ref) async {
    if (ref == null || !ref.startsWith('sec:')) return null;
    final cached = _memCache[ref];
    if (cached != null) return cached;

    final entries = await _loadDisk();
    final sealed = entries[ref];
    if (sealed == null || sealed.isEmpty) return null;

    String? plain;
    if (Platform.isWindows && sealed.startsWith('dpapi:')) {
      plain = _dpapiUnprotect(sealed);
    } else if (Platform.isAndroid && sealed.startsWith('aks:')) {
      try {
        plain = await _channel.invokeMethod<String>('unprotectSecret', sealed);
      } catch (_) {}
    }
    if (plain != null) {
      _memCache[ref] = plain;
    }
    return plain;
  }

  /// Removes temporary secret on task completion, deletion, or expiry.
  Future<void> deleteSecret(String? ref) async {
    if (ref == null || !ref.startsWith('sec:')) return;
    _memCache.remove(ref);
    final entries = await _loadDisk();
    if (entries.remove(ref) != null) {
      try {
        await _saveDisk(entries);
      } catch (_) {}
    }
  }

  /// Clears in-memory cache (for restart-recovery testing).
  void clearMemoryCacheForTest() {
    _memCache.clear();
    _diskEntries = null;
  }
}
