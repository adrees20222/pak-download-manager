import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

typedef _StartNative = Uint64 Function(Pointer<Utf8>);
typedef _StartDart = int Function(Pointer<Utf8>);

typedef _CancelNative = Bool Function(Uint64);
typedef _CancelDart = bool Function(int);

typedef _SetGlobalSpeedNative = Void Function(Uint64);
typedef _SetGlobalSpeedDart = void Function(int);

typedef _PollNative = Pointer<Utf8> Function();
typedef _PollDart = Pointer<Utf8> Function();

typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

typedef _TorrentStartNative = Uint64 Function(Pointer<Utf8>);
typedef _TorrentStartDart = int Function(Pointer<Utf8>);

typedef _TorrentInspectNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _TorrentInspectDart = Pointer<Utf8> Function(Pointer<Utf8>);

typedef _TorrentInspectCancelNative = Bool Function(Uint64);
typedef _TorrentInspectCancelDart = bool Function(int);

typedef _TorrentInspectStatusNative = Pointer<Utf8> Function(Uint64);
typedef _TorrentInspectStatusDart = Pointer<Utf8> Function(int);

typedef _InitDbNative = Bool Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _InitDbDart = bool Function(Pointer<Utf8>, Pointer<Utf8>);

typedef _DeleteTaskNative = Bool Function(Uint64);
typedef _DeleteTaskDart = bool Function(int);

typedef _ListTasksNative = Pointer<Utf8> Function(Pointer<Utf8>, Uint32, Uint32);
typedef _ListTasksDart = Pointer<Utf8> Function(Pointer<Utf8>, int, int);

typedef _GetDiagNative = Pointer<Utf8> Function(Uint64);
typedef _GetDiagDart = Pointer<Utf8> Function(int);

typedef _VerifyFileNative = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _VerifyFileDart = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);

typedef _SafeExtractZipNative = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _SafeExtractZipDart = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);

typedef _AdblockShouldBlockNative = Bool Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _AdblockShouldBlockDart = bool Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);

typedef _AdblockCheckKindNative = Int32 Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _AdblockCheckKindDart = int Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);

typedef _AdblockCacheOpNative = Pointer<Utf8> Function(
    Pointer<Utf8>, Pointer<Utf8>);
typedef _AdblockCacheOpDart = Pointer<Utf8> Function(
    Pointer<Utf8>, Pointer<Utf8>);

typedef _AdblockCosmeticCssNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _AdblockCosmeticCssDart = Pointer<Utf8> Function(Pointer<Utf8>);

typedef _AdblockHiddenClassIdNative = Pointer<Utf8> Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _AdblockHiddenClassIdDart = Pointer<Utf8> Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);

typedef _VerifyEd25519Native = Bool Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _VerifyEd25519Dart = bool Function(
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);

typedef _ProbeCandidateNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _ProbeCandidateDart = Pointer<Utf8> Function(Pointer<Utf8>);

/// Thin Dart FFI wrapper around `pak_ffi` (`rust/pak-ffi`).
class PakEngineFfi {
  static final PakEngineFfi shared = PakEngineFfi();
  DynamicLibrary? _lib;
  _StartDart? _start;
  _CancelDart? _cancel;
  _SetGlobalSpeedDart? _setGlobalSpeed;
  _PollDart? _poll;
  _FreeDart? _free;
  _TorrentStartDart? _torrentStart;
  _TorrentInspectDart? _torrentInspect;
  _TorrentInspectCancelDart? _torrentInspectCancel;
  _TorrentInspectStatusDart? _torrentInspectStatus;
  _InitDbDart? _initDb;
  _DeleteTaskDart? _deleteTask;
  _ListTasksDart? _listTasks;
  _GetDiagDart? _getDiag;
  _VerifyFileDart? _verifyFile;
  _SafeExtractZipDart? _safeExtractZip;
  _AdblockShouldBlockDart? _adblockShouldBlock;
  _AdblockCheckKindDart? _adblockCheckKind;
  _AdblockCheckKindDart? _adblockCheckDetail;
  _AdblockCacheOpDart? _adblockInitCache;
  _AdblockCacheOpDart? _adblockReloadRules;
  _AdblockCosmeticCssDart? _adblockCosmeticCss;
  _AdblockCosmeticCssDart? _adblockScriptletJs;
  _AdblockHiddenClassIdDart? _adblockHiddenClassIdCss;
  _VerifyEd25519Dart? _verifyEd25519;
  _ProbeCandidateDart? _probeCandidate;

  String? _loadedPath;
  String? _cachedSha256;
  final List<String> _missingExports = [];

  bool get isAvailable => _lib != null;
  bool get hasCandidateProbeSupport => _probeCandidate != null;
  bool get hasNetworkAdblockSupport =>
      _adblockCheckDetail != null || _adblockCheckKind != null;
  bool get hasCacheAdblockSupport =>
      _adblockInitCache != null && _adblockReloadRules != null;
  bool get hasCosmeticSupport => _adblockCosmeticCss != null;
  bool get hasScriptletSupport => _adblockScriptletJs != null;
  bool get hasHiddenClassIdSupport => _adblockHiddenClassIdCss != null;
  String? get loadedModulePath => _loadedPath;
  List<String> get missingExports => List.unmodifiable(_missingExports);
  bool get hasAllExpectedExports => isAvailable && _missingExports.isEmpty;

  /// Lazily computes the SHA-256 digest of the actually loaded Windows DLL
  /// for local diagnostics without blocking startup.
  Future<String?> loadedModuleSha256() async {
    if (_cachedSha256 != null) return _cachedSha256;
    final p = _loadedPath;
    if (p == null || !Platform.isWindows) return null;
    final f = File(p);
    if (!await f.exists()) return null;
    final digest = await sha256.bind(f.openRead()).first;
    _cachedSha256 = digest.toString().toUpperCase();
    return _cachedSha256;
  }

  T? _tryBind<T>(String symbol, T Function() binder) {
    try {
      return binder();
    } catch (_) {
      _missingExports.add(symbol);
      return null;
    }
  }

  PakEngineFfi() {
    _tryLoad();
  }

  /// Creates an unavailable FFI handle for hermetic Dart unit tests that should
  /// not load native DLLs or lock temp SQLite files inside the test VM.
  @visibleForTesting
  PakEngineFfi.unavailable();

  void _tryLoad() {
    final candidates = <String>[];
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      candidates.addAll([
        '$exeDir${Platform.pathSeparator}pak_ffi.dll',
      ]);
    } else if (Platform.isAndroid) {
      candidates.add('libpak_ffi.so');
    }

    for (final path in candidates) {
      try {
        _missingExports.clear();
        final lib = DynamicLibrary.open(path);
        _start = lib.lookupFunction<_StartNative, _StartDart>('pak_start_download');
        _cancel =
            lib.lookupFunction<_CancelNative, _CancelDart>('pak_cancel_download');
        _setGlobalSpeed = _tryBind(
          'pak_set_global_speed_limit',
          () => lib.lookupFunction<_SetGlobalSpeedNative, _SetGlobalSpeedDart>(
              'pak_set_global_speed_limit'),
        );
        _poll = lib.lookupFunction<_PollNative, _PollDart>('pak_poll_events');
        _free = lib.lookupFunction<_FreeNative, _FreeDart>('pak_free_string');
        _torrentStart = lib.lookupFunction<_TorrentStartNative, _TorrentStartDart>(
            'pak_start_torrent');
        _torrentInspect = _tryBind(
          'pak_inspect_torrent',
          () => lib.lookupFunction<_TorrentInspectNative, _TorrentInspectDart>(
              'pak_inspect_torrent'),
        );
        _torrentInspectCancel = _tryBind(
          'pak_cancel_torrent_inspect',
          () => lib.lookupFunction<_TorrentInspectCancelNative,
              _TorrentInspectCancelDart>('pak_cancel_torrent_inspect'),
        );
        _torrentInspectStatus = _tryBind(
          'pak_inspect_torrent_status',
          () => lib.lookupFunction<_TorrentInspectStatusNative,
              _TorrentInspectStatusDart>('pak_inspect_torrent_status'),
        );
        _initDb = lib.lookupFunction<_InitDbNative, _InitDbDart>('pak_init_db');
        _deleteTask = _tryBind(
          'pak_delete_task',
          () => lib.lookupFunction<_DeleteTaskNative, _DeleteTaskDart>(
              'pak_delete_task'),
        );
        _listTasks =
            lib.lookupFunction<_ListTasksNative, _ListTasksDart>('pak_list_tasks');
        _getDiag =
            lib.lookupFunction<_GetDiagNative, _GetDiagDart>('pak_get_diagnostics');
        _verifyFile = lib.lookupFunction<_VerifyFileNative, _VerifyFileDart>(
            'pak_verify_file');
        _safeExtractZip =
            lib.lookupFunction<_SafeExtractZipNative, _SafeExtractZipDart>(
                'pak_safe_extract_zip');
        _adblockShouldBlock = _tryBind(
          'pak_adblock_should_block',
          () => lib.lookupFunction<_AdblockShouldBlockNative,
              _AdblockShouldBlockDart>('pak_adblock_should_block'),
        );
        _adblockCosmeticCss = _tryBind(
          'pak_adblock_cosmetic_css',
          () => lib.lookupFunction<_AdblockCosmeticCssNative,
              _AdblockCosmeticCssDart>('pak_adblock_cosmetic_css'),
        );
        _adblockScriptletJs = _tryBind(
          'pak_adblock_scriptlet_js',
          () => lib.lookupFunction<_AdblockCosmeticCssNative,
              _AdblockCosmeticCssDart>('pak_adblock_scriptlet_js'),
        );
        _adblockCheckKind = _tryBind(
          'pak_adblock_check_kind',
          () => lib.lookupFunction<_AdblockCheckKindNative,
              _AdblockCheckKindDart>('pak_adblock_check_kind'),
        );
        _adblockCheckDetail = _tryBind(
          'pak_adblock_check_detail',
          () => lib.lookupFunction<_AdblockCheckKindNative,
              _AdblockCheckKindDart>('pak_adblock_check_detail'),
        );
        _adblockHiddenClassIdCss = _tryBind(
          'pak_adblock_hidden_class_id_css',
          () => lib.lookupFunction<_AdblockHiddenClassIdNative,
              _AdblockHiddenClassIdDart>('pak_adblock_hidden_class_id_css'),
        );
        _adblockInitCache = _tryBind(
          'pak_adblock_init_cache',
          () => lib.lookupFunction<_AdblockCacheOpNative, _AdblockCacheOpDart>(
              'pak_adblock_init_cache'),
        );
        _adblockReloadRules = _tryBind(
          'pak_adblock_reload_rules',
          () => lib.lookupFunction<_AdblockCacheOpNative, _AdblockCacheOpDart>(
              'pak_adblock_reload_rules'),
        );
        _verifyEd25519 = _tryBind(
          'pak_verify_ed25519',
          () => lib.lookupFunction<_VerifyEd25519Native, _VerifyEd25519Dart>(
              'pak_verify_ed25519'),
        );
        _probeCandidate = _tryBind(
          'pak_probe_candidate',
          () => lib.lookupFunction<_ProbeCandidateNative, _ProbeCandidateDart>(
              'pak_probe_candidate'),
        );
        _lib = lib;
        _loadedPath = path;
        return;
      } catch (_) {
        // Try next candidate path.
      }
    }
  }

  int startDownload({
    int? taskId,
    String? taskUuid,
    int? generation,
    int? checkpointRevision,
    String? lockedFilename,
    required String url,
    required String saveDir,
    String? filename,
    int maxConnections = 8,
    int speedLimitBps = 0,
    String? userAgent,
    String? referer,
    String? cookies,
    String? expectedSha256,
    String? proxyUrl,
    int? outputFd,
    List<Map<String, dynamic>>? savedSegments,
    Map<String, dynamic>? expectedIdentity,
    int? heldStreamId,
  }) {
    if (_start == null) return 0;
    final payload = jsonEncode({
      if (taskId != null && taskId > 0) 'task_id': taskId,
      if (taskUuid != null && taskUuid.isNotEmpty) 'task_uuid': taskUuid,
      if (generation != null && generation > 0) 'generation': generation,
      if (checkpointRevision != null && checkpointRevision > 0)
        'checkpoint_revision': checkpointRevision,
      if (lockedFilename != null && lockedFilename.isNotEmpty)
        'locked_filename': lockedFilename,
      'url': url,
      'save_dir': saveDir,
      'filename': filename,
      'max_connections': maxConnections,
      'speed_limit_bps': speedLimitBps,
      if (userAgent != null && userAgent.isNotEmpty) 'user_agent': userAgent,
      if (referer != null && referer.isNotEmpty) 'referer': referer,
      if (cookies != null && cookies.isNotEmpty) 'cookies': cookies,
      'expected_sha256': expectedSha256,
      if (proxyUrl != null && proxyUrl.isNotEmpty) 'proxy_url': proxyUrl,
      if (outputFd != null && outputFd >= 0) 'output_fd': outputFd,
      'saved_segments': ?savedSegments,
      'expected_identity': ?expectedIdentity,
      if (heldStreamId != null && heldStreamId > 0)
        'held_stream_id': heldStreamId,
    });
    final ptr = payload.toNativeUtf8();
    try {
      return _start!(ptr);
    } finally {
      malloc.free(ptr);
    }
  }

  bool cancelDownload(int engineId) {
    if (_cancel == null) return false;
    return _cancel!(engineId);
  }

  /// Updates the process-wide shared aggregate bandwidth cap (bytes/sec, `0` = unlimited).
  void setGlobalSpeedLimit(int bytesPerSecond) {
    _setGlobalSpeed?.call(bytesPerSecond < 0 ? 0 : bytesPerSecond);
  }

  List<Map<String, dynamic>> pollEvents() {
    if (_poll == null || _free == null) return const [];
    final ptr = _poll!();
    if (ptr == nullptr) return const [];
    try {
      final raw = ptr.toDartString();
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.whereType<Map<String, dynamic>>().toList();
      }
      return const [];
    } catch (_) {
      return const [];
    } finally {
      _free!(ptr);
    }
  }

  Map<String, dynamic> inspectTorrent({
    required String source,
    required String saveDir,
    bool allowPublicTrackers = false,
    int timeoutSecs = 30,
    int inspectId = 0,
  }) {
    if (_torrentInspect == null || _free == null) {
      return {'ok': false, 'error': 'Native torrent inspector not loaded.'};
    }
    final ptr = jsonEncode({
      'source': source,
      'save_dir': saveDir,
      'allow_public_trackers': allowPublicTrackers,
      'timeout_secs': timeoutSecs,
      if (inspectId > 0) 'inspect_id': inspectId,
    }).toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _torrentInspect!(ptr);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    } finally {
      malloc.free(ptr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  bool cancelTorrentInspect(int inspectId) {
    if (_torrentInspectCancel == null || inspectId <= 0) return false;
    return _torrentInspectCancel!(inspectId);
  }

  Map<String, dynamic> pollTorrentInspectStatus(int inspectId) {
    if (_torrentInspectStatus == null || _free == null || inspectId <= 0) {
      return const {'ok': false};
    }
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _torrentInspectStatus!(inspectId);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (_) {
      return const {'ok': false};
    } finally {
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  int startTorrent({
    required String source,
    required String saveDir,
    List<int>? onlyFiles,
    double seedRatioLimit = 0.0,
    bool allowPublicTrackers = false,
  }) {
    if (_torrentStart == null) return 0;
    final payload = <String, dynamic>{
      'source': source,
      'save_dir': saveDir,
      'seed_ratio_limit': seedRatioLimit,
      'allow_public_trackers': allowPublicTrackers,
      'only_files': ?onlyFiles,
    };
    final ptr = jsonEncode(payload).toNativeUtf8();
    try {
      return _torrentStart!(ptr);
    } finally {
      malloc.free(ptr);
    }
  }

  bool initDb({required String dbPath, String? legacyJsonPath}) {
    if (_initDb == null) return false;
    final dbPtr = dbPath.toNativeUtf8();
    final legacyPtr = (legacyJsonPath ?? '').toNativeUtf8();
    try {
      return _initDb!(dbPtr, legacyPtr);
    } finally {
      malloc.free(dbPtr);
      malloc.free(legacyPtr);
    }
  }

  bool deleteTask(int taskId) {
    if (_deleteTask == null || taskId <= 0) return false;
    return _deleteTask!(taskId);
  }

  Map<String, dynamic> listTasks({String query = '', int limit = 100, int offset = 0}) {
    if (_listTasks == null || _free == null) {
      return {'ok': false, 'error': 'Native engine not loaded.'};
    }
    final qPtr = query.toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _listTasks!(qPtr, limit, offset);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    } finally {
      malloc.free(qPtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  Map<String, dynamic> getDiagnostics(int taskId) {
    if (_getDiag == null || _free == null) {
      return {'ok': false, 'error': 'Native engine not loaded.'};
    }
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _getDiag!(taskId);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    } finally {
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  Map<String, dynamic> verifyFile(String path, {String? expectedDigest}) {
    if (_verifyFile == null || _free == null) {
      return {'ok': false, 'error': 'Native engine not loaded.'};
    }
    final pPtr = path.toNativeUtf8();
    final ePtr = (expectedDigest ?? '').toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _verifyFile!(pPtr, ePtr);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    } finally {
      malloc.free(pPtr);
      malloc.free(ePtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  Map<String, dynamic> safeExtractZip(String zipPath, String destDir) {
    if (_safeExtractZip == null || _free == null) {
      return {'ok': false, 'error': 'Native engine not loaded.'};
    }
    final zPtr = zipPath.toNativeUtf8();
    final dPtr = destDir.toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _safeExtractZip!(zPtr, dPtr);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    } finally {
      malloc.free(zPtr);
      malloc.free(dPtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  int adblockCheckKind(
    String url, {
    String sourceUrl = '',
    String requestType = 'other',
  }) {
    if (_adblockCheckKind != null) {
      final uPtr = url.toNativeUtf8();
      final sPtr = sourceUrl.toNativeUtf8();
      final tPtr = requestType.toNativeUtf8();
      try {
        return _adblockCheckKind!(uPtr, sPtr, tPtr);
      } catch (_) {
        return 0;
      } finally {
        malloc.free(uPtr);
        malloc.free(sPtr);
        malloc.free(tPtr);
      }
    }
    return adblockShouldBlock(url, sourceUrl: sourceUrl, requestType: requestType)
        ? 1
        : 0;
  }

  Map<String, dynamic> adblockInitCache(String cacheDir, String extraRules) {
    if (_adblockInitCache == null || _free == null) {
      return const {'ok': false};
    }
    final dPtr = cacheDir.toNativeUtf8();
    final rPtr = extraRules.toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _adblockInitCache!(dPtr, rPtr);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (_) {
      return const {'ok': false};
    } finally {
      malloc.free(dPtr);
      malloc.free(rPtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  Map<String, dynamic> adblockReloadRules(String cacheDir, String extraRules) {
    if (_adblockReloadRules == null || _free == null) {
      return const {'ok': false};
    }
    final dPtr = cacheDir.toNativeUtf8();
    final rPtr = extraRules.toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _adblockReloadRules!(dPtr, rPtr);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (_) {
      return const {'ok': false};
    } finally {
      malloc.free(dPtr);
      malloc.free(rPtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  bool adblockShouldBlock(
    String url, {
    String sourceUrl = '',
    String requestType = 'other',
  }) {
    if (_adblockShouldBlock == null) return false;
    final uPtr = url.toNativeUtf8();
    final sPtr = sourceUrl.toNativeUtf8();
    final tPtr = requestType.toNativeUtf8();
    try {
      return _adblockShouldBlock!(uPtr, sPtr, tPtr);
    } catch (_) {
      return false;
    } finally {
      malloc.free(uPtr);
      malloc.free(sPtr);
      malloc.free(tPtr);
    }
  }

  int adblockCheckDetail(
    String url, {
    String sourceUrl = '',
    String requestType = 'other',
  }) {
    if (_adblockCheckDetail != null) {
      final uPtr = url.toNativeUtf8();
      final sPtr = sourceUrl.toNativeUtf8();
      final tPtr = requestType.toNativeUtf8();
      try {
        return _adblockCheckDetail!(uPtr, sPtr, tPtr);
      } catch (_) {
        return 0;
      } finally {
        malloc.free(uPtr);
        malloc.free(sPtr);
        malloc.free(tPtr);
      }
    }
    return adblockCheckKind(url, sourceUrl: sourceUrl, requestType: requestType);
  }

  String adblockCosmeticCss(String url) {
    if (_adblockCosmeticCss == null || _free == null) return '';
    final uPtr = url.toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _adblockCosmeticCss!(uPtr);
      return outPtr.toDartString();
    } catch (_) {
      return '';
    } finally {
      malloc.free(uPtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  String adblockScriptletJs(String url) {
    if (_adblockScriptletJs == null || _free == null) return '';
    final uPtr = url.toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _adblockScriptletJs!(uPtr);
      return outPtr.toDartString();
    } catch (_) {
      return '';
    } finally {
      malloc.free(uPtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  String adblockHiddenClassIdCss(
    String url, {
    required List<String> classes,
    required List<String> ids,
    List<String> exceptions = const [],
  }) {
    if (_adblockHiddenClassIdCss == null || _free == null) return '';
    if (classes.isEmpty && ids.isEmpty) return '';
    final uPtr = url.toNativeUtf8();
    final cPtr = jsonEncode(classes).toNativeUtf8();
    final iPtr = jsonEncode(ids).toNativeUtf8();
    final ePtr = jsonEncode(exceptions).toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _adblockHiddenClassIdCss!(uPtr, cPtr, iPtr, ePtr);
      return outPtr.toDartString();
    } catch (_) {
      return '';
    } finally {
      malloc.free(uPtr);
      malloc.free(cPtr);
      malloc.free(iPtr);
      malloc.free(ePtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  bool verifyEd25519({
    required String publicKeyHex,
    required String message,
    required String signatureHex,
  }) {
    if (_verifyEd25519 == null) return false;
    final pkPtr = publicKeyHex.toNativeUtf8();
    final msgPtr = message.toNativeUtf8();
    final sigPtr = signatureHex.toNativeUtf8();
    try {
      return _verifyEd25519!(pkPtr, msgPtr, sigPtr);
    } finally {
      malloc.free(pkPtr);
      malloc.free(msgPtr);
      malloc.free(sigPtr);
    }
  }

  /// Strict RFC 9110 candidate verifier, single-use stream holder, and
  /// consented existing-partial verifier (`pak_probe_candidate`).
  Map<String, dynamic> probeCandidate(Map<String, dynamic> request) {
    if (_probeCandidate == null || _free == null) {
      return const {
        'ok': false,
        'error': 'Candidate verifier export unavailable in loaded native module.',
      };
    }
    final ptr = jsonEncode(request).toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _probeCandidate!(ptr);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    } finally {
      malloc.free(ptr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }
}
