import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _StartNative = Uint64 Function(Pointer<Utf8>);
typedef _StartDart = int Function(Pointer<Utf8>);

typedef _CancelNative = Bool Function(Uint64);
typedef _CancelDart = bool Function(int);

typedef _PollNative = Pointer<Utf8> Function();
typedef _PollDart = Pointer<Utf8> Function();

typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

typedef _ZipListNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _ZipListDart = Pointer<Utf8> Function(Pointer<Utf8>);

typedef _ZipExtractNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _ZipExtractDart = Pointer<Utf8> Function(Pointer<Utf8>);

typedef _TorrentStartNative = Uint64 Function(Pointer<Utf8>);
typedef _TorrentStartDart = int Function(Pointer<Utf8>);

/// Thin Dart FFI wrapper around `pak_ffi` (`rust/pak-ffi`).
class PakEngineFfi {
  DynamicLibrary? _lib;
  _StartDart? _start;
  _CancelDart? _cancel;
  _PollDart? _poll;
  _FreeDart? _free;
  _ZipListDart? _zipList;
  _ZipExtractDart? _zipExtract;
  _TorrentStartDart? _torrentStart;

  bool get isAvailable => _lib != null;

  PakEngineFfi() {
    _tryLoad();
  }

  void _tryLoad() {
    final candidates = <String>[];
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      candidates.addAll([
        '$exeDir${Platform.pathSeparator}pak_ffi.dll',
        'rust${Platform.pathSeparator}target${Platform.pathSeparator}release${Platform.pathSeparator}pak_ffi.dll',
        'pak_ffi.dll',
      ]);
    } else if (Platform.isAndroid || Platform.isLinux) {
      candidates.add('libpak_ffi.so');
    } else if (Platform.isMacOS) {
      candidates.add('libpak_ffi.dylib');
    }

    for (final path in candidates) {
      try {
        final lib = DynamicLibrary.open(path);
        _start = lib.lookupFunction<_StartNative, _StartDart>('pak_start_download');
        _cancel =
            lib.lookupFunction<_CancelNative, _CancelDart>('pak_cancel_download');
        _poll = lib.lookupFunction<_PollNative, _PollDart>('pak_poll_events');
        _free = lib.lookupFunction<_FreeNative, _FreeDart>('pak_free_string');
        _zipList = lib.lookupFunction<_ZipListNative, _ZipListDart>(
            'pak_list_remote_zip');
        _zipExtract = lib.lookupFunction<_ZipExtractNative, _ZipExtractDart>(
            'pak_extract_remote_zip_entry');
        _torrentStart = lib.lookupFunction<_TorrentStartNative, _TorrentStartDart>(
            'pak_start_torrent');
        _lib = lib;
        return;
      } catch (_) {
        // Try next candidate path.
      }
    }
  }

  int startDownload({
    required String url,
    required String saveDir,
    String? filename,
    int maxConnections = 8,
    int speedLimitBps = 0,
    String? userAgent,
    String? referer,
    String? cookies,
    String? expectedSha256,
  }) {
    if (_start == null) return 0;
    final payload = jsonEncode({
      'url': url,
      'save_dir': saveDir,
      'filename': filename,
      'max_connections': maxConnections,
      'speed_limit_bps': speedLimitBps,
      if (userAgent != null && userAgent.isNotEmpty) 'user_agent': userAgent,
      if (referer != null && referer.isNotEmpty) 'referer': referer,
      if (cookies != null && cookies.isNotEmpty) 'cookies': cookies,
      'expected_sha256': expectedSha256,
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

  Map<String, dynamic> listRemoteZip(String url) {
    if (_zipList == null || _free == null) {
      return {'ok': false, 'error': 'Native engine not loaded.'};
    }
    final urlPtr = url.toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _zipList!(urlPtr);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    } finally {
      malloc.free(urlPtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  Map<String, dynamic> extractRemoteZipEntry({
    required String url,
    required Map<String, dynamic> entry,
    required String saveDir,
  }) {
    if (_zipExtract == null || _free == null) {
      return {'ok': false, 'error': 'Native engine not loaded.'};
    }
    final payloadPtr = jsonEncode({
      'url': url,
      'entry': entry,
      'save_dir': saveDir,
    }).toNativeUtf8();
    Pointer<Utf8>? outPtr;
    try {
      outPtr = _zipExtract!(payloadPtr);
      return jsonDecode(outPtr.toDartString()) as Map<String, dynamic>;
    } catch (e) {
      return {'ok': false, 'error': e.toString()};
    } finally {
      malloc.free(payloadPtr);
      if (outPtr != null && outPtr != nullptr) _free!(outPtr);
    }
  }

  int startTorrent({required String source, required String saveDir}) {
    if (_torrentStart == null) return 0;
    final ptr = jsonEncode({'source': source, 'save_dir': saveDir}).toNativeUtf8();
    try {
      return _torrentStart!(ptr);
    } finally {
      malloc.free(ptr);
    }
  }
}
