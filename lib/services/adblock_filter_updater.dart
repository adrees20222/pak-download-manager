import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/element_rules_service.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

class _RollbackFailure implements Exception {
  const _RollbackFailure();
}

class AdblockFilterSource {
  final String id;
  final String name;
  final String url;
  final String license;
  final int maxBytes;
  final bool optional;
  const AdblockFilterSource({
    required this.id,
    required this.name,
    required this.url,
    required this.license,
    this.maxBytes = 10 * 1024 * 1024,
    this.optional = false,
  });
}

class AdblockUpdateStatus {
  final DateTime? lastUpdated;
  final int ruleCount;
  final int rejectedCount;
  final int duplicateCount;
  final int compileMs;
  final int datBytes;
  final String? sourceSha256;
  final bool abpindoEnabled;
  final bool abpindoApplied;
  final String? error;
  final bool nativeActive;

  const AdblockUpdateStatus({
    this.lastUpdated,
    this.ruleCount = 0,
    this.rejectedCount = 0,
    this.duplicateCount = 0,
    this.compileMs = 0,
    this.datBytes = 0,
    this.sourceSha256,
    this.abpindoEnabled = false,
    this.abpindoApplied = false,
    this.error,
    this.nativeActive = false,
  });

  Map<String, dynamic> toJson() => {
    if (lastUpdated != null) 'lastUpdated': lastUpdated!.toIso8601String(),
    'ruleCount': ruleCount,
    'rejectedCount': rejectedCount,
    'duplicateCount': duplicateCount,
    'compileMs': compileMs,
    'datBytes': datBytes,
    if (sourceSha256 != null) 'sourceSha256': sourceSha256,
    'abpindoEnabled': abpindoEnabled,
    'abpindoApplied': abpindoApplied,
    if (error != null) 'error': error,
  };

  factory AdblockUpdateStatus.fromJson(
    Map<String, dynamic> j, {
    bool nativeActive = false,
  }) => AdblockUpdateStatus(
    lastUpdated: DateTime.tryParse(j['lastUpdated']?.toString() ?? ''),
    ruleCount: (j['ruleCount'] as num?)?.toInt() ?? 0,
    rejectedCount: (j['rejectedCount'] as num?)?.toInt() ?? 0,
    duplicateCount: (j['duplicateCount'] as num?)?.toInt() ?? 0,
    compileMs: (j['compileMs'] as num?)?.toInt() ?? 0,
    datBytes: (j['datBytes'] as num?)?.toInt() ?? 0,
    sourceSha256: j['sourceSha256']?.toString(),
    abpindoEnabled: j['abpindoEnabled'] == true,
    abpindoApplied: j['abpindoApplied'] == true,
    error: j['error']?.toString(),
    nativeActive: nativeActive,
  );
}

/// Safe, cancellable, background-isolate EasyList, uBO & optional ABPindo
/// filter updater. Contacts only hardcoded HTTPS allowlisted filter URLs with
/// zero cookies, zero Referer, and zero telemetry.
class AdblockFilterUpdater extends ChangeNotifier {
  static final AdblockFilterUpdater shared = AdblockFilterUpdater();

  static const List<AdblockFilterSource> allowlistedSources = [
    AdblockFilterSource(
      id: 'easylist',
      name: 'EasyList',
      url: 'https://easylist.to/easylist/easylist.txt',
      license: 'GPLv3 / CC BY-SA 3.0+',
      maxBytes: 10 * 1024 * 1024,
    ),
    AdblockFilterSource(
      id: 'ubo_filters',
      name: 'uBlock Origin Filters',
      url:
          'https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/filters.txt',
      license: 'GPLv3',
      maxBytes: 10 * 1024 * 1024,
    ),
    AdblockFilterSource(
      id: 'abpindo',
      name: 'ABPindo (Indonesian Regional)',
      url:
          'https://raw.githubusercontent.com/ABPindo/indonesianadblockrules/master/subscriptions/abpindo.txt',
      license: 'GPLv3 / CC BY-SA 3.0+',
      maxBytes: 5 * 1024 * 1024,
      optional: true,
    ),
  ];

  static const int minRulesPerList = 100;
  static const int maxTotalLines = 250000;
  static const int maxLineLength = 2048;

  bool _updating = false;
  bool _committing = false;
  bool _cancelled = false;
  bool _abpindoEnabled = false;
  bool _pendingReloadPrompt = false;
  int _activeJobId = 0;
  String _progressText = '';
  http.Client? _activeClient;
  AdblockUpdateStatus _status = const AdblockUpdateStatus();

  bool get updating => _updating;
  bool get committing => _committing;
  bool get abpindoEnabled => _abpindoEnabled;
  bool get hasActivatedOnce => _status.lastUpdated != null;
  bool get pendingReloadPrompt => _pendingReloadPrompt;
  String get progressText => _progressText;
  AdblockUpdateStatus get status => _status;

  void dismissReloadPrompt() {
    if (!_pendingReloadPrompt) return;
    _pendingReloadPrompt = false;
    notifyListeners();
  }

  static Future<Directory> _cacheDir() async {
    final sup = await AppProfile.supportDirectory();
    final d = Directory('${sup.path}${Platform.pathSeparator}adblock_cache');
    await d.create(recursive: true);
    return d;
  }

  static Future<File> remoteRulesFile() async {
    final dir = await _cacheDir();
    return File('${dir.path}${Platform.pathSeparator}adblock_remote_rules.txt');
  }

  static Future<File> _metaFile() async {
    final dir = await _cacheDir();
    return File('${dir.path}${Platform.pathSeparator}adblock_remote_meta.json');
  }

  Future<void> setAbpindoEnabled(bool enabled) async {
    if (_updating) return;
    final next = AdblockUpdateStatus.fromJson({
      ..._status.toJson(),
      'abpindoEnabled': enabled,
    }, nativeActive: _status.nativeActive);
    // Do not persist a switch half way through a cache commit.
    _abpindoEnabled = enabled;
    _status = next;
    try {
      await ElementRulesService.shared.withCacheWriter(() => _saveStatus(next));
    } on FileSystemException {
      _progressText = 'Could not save filter preferences.';
    }
    notifyListeners();
  }

  static Future<void> _saveStatus(AdblockUpdateStatus status) async {
    final meta = await _metaFile();
    final tmp = File('${meta.path}.tmp');
    await tmp.writeAsString(jsonEncode(status.toJson()), flush: true);
    await tmp.rename(meta.path);
  }

  Future<void> loadSavedStatus() async {
    if (_updating) return;
    final before = _status;
    final engine = ElementRulesService.shared;
    try {
      final loaded = await engine.withCacheWriter(() async {
        final meta = await _metaFile();
        if (!await meta.exists()) return null;
        final decoded = jsonDecode(await meta.readAsString());
        if (decoded is! Map<String, dynamic>) throw const FormatException();
        final dat = File(
          '${meta.parent.path}${Platform.pathSeparator}adblock_rules.dat',
        );
        final len = await dat.exists() ? await dat.length() : 0;
        final text = await remoteRulesFile();
        if (decoded['lastUpdated'] != null) {
          final digest = await text.exists()
              ? await sha256.bind(text.openRead()).first
              : null;
          if (digest == null ||
              digest.toString() != decoded['sourceSha256'] ||
              len == 0) {
            return AdblockUpdateStatus(
              abpindoEnabled: decoded['abpindoEnabled'] == true,
              error:
                  'Filter data changed. Update filters to verify the installed lists.',
            );
          }
        }
        return AdblockUpdateStatus.fromJson({
          ...decoded,
          'datBytes': len,
        }, nativeActive: len > 0 && engine.lastSyncState == 'native active');
      });
      if (_updating || !identical(before, _status) || loaded == null) return;
      _status = loaded;
      _abpindoEnabled = loaded.abpindoEnabled;
      if (loaded.error != null) _progressText = loaded.error!;
      notifyListeners();
    } on Object {
      if (_updating || !identical(before, _status)) return;
      _status = AdblockUpdateStatus(
        abpindoEnabled: _abpindoEnabled,
        error: 'Unable to verify saved filter data.',
      );
      _progressText = _status.error!;
      notifyListeners();
    }
  }

  void cancelUpdate() {
    if (!_updating || _committing) return;
    _cancelled = true;
    try {
      _activeClient?.close();
    } catch (_) {}
    _progressText = 'Cancelling update...';
    notifyListeners();
  }

  Future<void> maybeAutoRefresh() async {
    if (_updating) return;
    await loadSavedStatus();
    final last = _status.lastUpdated;
    if (last != null && DateTime.now().difference(last).inDays < 7) {
      return;
    }
    if (last == null) return;
    unawaited(updateFilters());
  }

  static bool acceptsDestination(Uri source, Uri target) =>
      target.scheme == 'https' &&
      target.userInfo.isEmpty &&
      target.port == 443 &&
      target.host == source.host &&
      target.path == source.path &&
      !target.hasQuery &&
      !target.hasFragment;

  static Future<http.StreamedResponse> _sendHttpsValidated(
    http.Client client,
    Uri initialUri,
  ) async {
    var current = initialUri;
    for (var hop = 0; hop < 4; hop++) {
      if (!acceptsDestination(initialUri, current)) {
        throw const HttpException('Unapproved filter redirect');
      }
      final req = http.Request('GET', current)..followRedirects = false;
      req.headers['User-Agent'] = 'PakDM-FilterUpdater/1.0';
      final resp = await client.send(req).timeout(const Duration(seconds: 15));
      if (resp.statusCode < 300 || resp.statusCode >= 400) return resp;
      final loc = resp.headers['location'];
      await resp.stream
          .listen(null)
          .cancel()
          .timeout(const Duration(seconds: 3));
      if (loc == null || loc.isEmpty) {
        throw const HttpException('Missing redirect location');
      }
      current = current.resolve(loc);
    }
    throw const HttpException('Too many redirects');
  }

  // A closure in the request method can capture the HTTP client, notifier
  // listeners and the tab's pending Futures. Send only plain filter text.
  static String _selectIncludes(String text) =>
      _conditional(text, includes: true);

  Future<String> _readSource(
    http.Client client,
    AdblockFilterSource src,
    int job,
  ) async {
    var used = 0;
    final deadline = Stopwatch()..start();
    Future<String> read(Uri uri) async {
      if (job != _activeJobId || _cancelled) throw StateError('Cancelled');
      final response = await _sendHttpsValidated(client, uri);
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode} from ${src.name}');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 15),
      )) {
        if (job != _activeJobId || _cancelled) throw StateError('Cancelled');
        used += chunk.length;
        if (used > src.maxBytes) {
          throw StateError('Filter source exceeds size limit');
        }
        if (deadline.elapsed > const Duration(seconds: 45)) {
          throw TimeoutException('Filter deadline');
        }
        bytes.add(chunk);
      }
      final text = utf8.decode(bytes.takeBytes(), allowMalformed: false);
      if (text.isEmpty ||
          RegExp(
            r'<(?:!doctype|html|head>|body>)',
            caseSensitive: false,
          ).hasMatch(text.substring(0, text.length.clamp(0, 1024)))) {
        throw const FormatException('Invalid filter response');
      }
      return text;
    }

    final uri = Uri.parse(src.url);
    final root = await read(uri);
    if (src.id != 'ubo_filters') return root;
    final base = await compute(_selectIncludes, root);
    final links = RegExp(
      r'^!#include ([^\n]+)$',
      multiLine: true,
    ).allMatches(base);
    final parts = <String, String>{};
    for (final match in links) {
      final name = match[1]!;
      // Never resolve arbitrary URLs, paths or nested downloads from a list.
      if (!RegExp(
            r'^(filters-(20[0-9]{2}|general|mobile)|ubo-link-shorteners)\.txt$',
          ).hasMatch(name) ||
          parts.length >= 16) {
        throw const FormatException('Unknown filter include');
      }
      if (!parts.containsKey(name)) parts[name] = await read(uri.resolve(name));
    }
    return base.replaceAllMapped(
      RegExp(r'^!#include ([^\n]+)$', multiLine: true),
      (m) => parts.remove(m[1]) ?? '',
    );
  }

  Future<AdblockUpdateStatus> updateFilters() async {
    if (_updating) return _status;
    final jobId = ++_activeJobId;
    _updating = true;
    _committing = false;
    _cancelled = false;
    _progressText = 'Downloading filter lists...';
    notifyListeners();

    final client = http.Client();
    _activeClient = client;

    try {
      final activeSources = allowlistedSources
          .where((s) => !s.optional || _abpindoEnabled)
          .toList();
      final rawTexts = <String>[];

      for (final src in activeSources) {
        if (_cancelled) throw StateError('Cancelled');
        _progressText = 'Downloading ${src.name}...';
        notifyListeners();

        rawTexts.add(
          await _readSource(client, src, jobId).timeout(
            const Duration(seconds: 45),
            onTimeout: () {
              client.close();
              throw TimeoutException('Filter transfer deadline');
            },
          ),
        );
      }

      if (_cancelled) throw StateError('Cancelled');
      _progressText = 'Validating & deduplicating rules...';
      notifyListeners();

      final validated = await compute(validateAndDeduplicateLists, rawTexts);
      if (!validated.ok) {
        throw StateError(validated.error ?? 'Filter validation failed');
      }
      if (_cancelled) throw StateError('Cancelled');

      _committing = true;
      final target = await remoteRulesFile();
      final dir = await _cacheDir();
      final datFile = File(
        '${dir.path}${Platform.pathSeparator}adblock_rules.dat',
      );

      _progressText = 'Compiling native .dat cache...';
      notifyListeners();

      final sw = Stopwatch()..start();
      final nativeExpected =
          PakEngineFfi.shared.isAvailable &&
          PakEngineFfi.shared.hasCacheAdblockSupport;
      if (!nativeExpected) throw StateError('Native filter engine unavailable');
      final engine = ElementRulesService.shared;
      final committed = await engine.withCacheWriter(
        () => commitRulesAtomically(
          target: target,
          datFile: datFile,
          newRulesText: validated.text,
          onCompile: () => engine.syncWhileLocked(forceRebuild: true),
        ),
      );
      sw.stop();

      if (!committed) {
        throw StateError('Native .dat compilation failed');
      }

      final datLen = await datFile.exists() ? await datFile.length() : 0;
      final nativeOk =
          nativeExpected &&
          ElementRulesService.shared.lastSyncState == 'native active';

      final nextStatus = AdblockUpdateStatus(
        lastUpdated: DateTime.now(),
        ruleCount: validated.accepted,
        rejectedCount: validated.rejected,
        duplicateCount: validated.duplicates,
        compileMs: sw.elapsedMilliseconds,
        datBytes: datLen,
        sourceSha256: validated.sha256,
        abpindoEnabled: _abpindoEnabled,
        abpindoApplied: nativeOk && _abpindoEnabled,
        nativeActive: nativeOk,
      );
      _status = nextStatus;
      _pendingReloadPrompt = nativeOk;
      try {
        await engine.withCacheWriter(() => _saveStatus(nextStatus));
      } on FileSystemException {
        _progressText = 'Filters active. Could not persist update information.';
        return nextStatus;
      }
      _progressText =
          'Updated ${validated.accepted} rules (${sw.elapsedMilliseconds} ms).';
      return nextStatus;
    } catch (e) {
      final reason = switch (e) {
        TimeoutException() => 'Download timed out.',
        HttpException() => e.message,
        FormatException() => 'Invalid or unsupported filter list.',
        StateError() => e.message,
        SocketException() || http.ClientException() => 'Network unavailable.',
        FileSystemException() => 'Unable to save filters.',
        _ => 'Unable to process filters.',
      };
      final errMsg = e is _RollbackFailure
          ? 'Filter recovery incomplete. Restart and retry the update.'
          : _cancelled
          ? 'Update cancelled (previous rules preserved).'
          : 'Filter update failed (previous rules preserved): $reason';
      _progressText = errMsg;
      _status = AdblockUpdateStatus(
        lastUpdated: _status.lastUpdated,
        ruleCount: _status.ruleCount,
        rejectedCount: _status.rejectedCount,
        duplicateCount: _status.duplicateCount,
        compileMs: _status.compileMs,
        datBytes: _status.datBytes,
        sourceSha256: _status.sourceSha256,
        abpindoEnabled: _abpindoEnabled,
        abpindoApplied: _status.abpindoApplied,
        error: errMsg,
        nativeActive: e is! _RollbackFailure && _status.nativeActive,
      );
      return _status;
    } finally {
      if (jobId == _activeJobId) {
        _activeClient = null;
        _committing = false;
        _updating = false;
        notifyListeners();
      }
      try {
        client.close();
      } catch (_) {}
    }
  }

  /// Atomically swaps [target] with [newRulesText], backing up both [target]
  /// and [datFile] first, and rolling back both if [onCompile] fails or throws.
  static Future<bool> commitRulesAtomically({
    required File target,
    required File datFile,
    required String newRulesText,
    required Future<bool> Function() onCompile,
    bool requireCompileSuccess = true,
  }) async {
    final meta = File(
      '${datFile.parent.path}${Platform.pathSeparator}adblock_meta.json',
    );
    final snapshots = <File, File?>{};
    // Rust owns .dat.bak and .json.bak as a matched pair. A failed
    // backup must never restore stale data from a previous transaction.
    for (final file in [target, datFile, meta]) {
      if (!await file.exists()) {
        snapshots[file] = null;
        continue;
      }
      final backup = File(
        '${file.path}${file == target ? '.bak' : '.rollback'}',
      );
      final temp = await file.copy('${backup.path}.tmp');
      snapshots[file] = await temp.rename(backup.path);
    }
    final tmp = File('${target.path}.tmp');
    var swapped = false;
    var committed = false;
    try {
      await tmp.writeAsString(newRulesText, encoding: utf8, flush: true);
      await tmp.rename(target.path);
      swapped = true;
      final ok = await onCompile();
      committed = ok || !requireCompileSuccess;
      return committed;
    } finally {
      if (swapped && !committed) {
        var failed = false;
        for (final entry in snapshots.entries) {
          final file = entry.key;
          final backup = entry.value;
          try {
            if (backup == null) {
              if (await file.exists()) await file.delete();
            } else {
              final restore = await backup.copy('${file.path}.restore.tmp');
              await restore.rename(file.path);
            }
          } on FileSystemException {
            failed = true;
          }
        }
        if (failed) throw const _RollbackFailure();
      }
      if (!swapped) {
        try {
          if (await tmp.exists()) await tmp.delete();
        } on FileSystemException {
          // A leftover staging file cannot be loaded as an active snapshot.
        }
      }
    }
  }

  // Resolve only this engine's capabilities. Unknown syntax must not activate
  // two opposing branches or silently erase a working list.
  static String _conditional(String raw, {bool includes = false}) {
    final stack = <({bool parent, bool matched, bool inElse})>[];
    final out = StringBuffer();
    var active = true;
    for (final line in LineSplitter.split(raw)) {
      final t = line.trim();
      if (t.startsWith('!#if ')) {
        if (stack.length >= 32) {
          throw const FormatException('Directive nesting limit');
        }
        final cond = t.substring(5).trim();
        final negated = cond.startsWith('!');
        final flag = negated ? cond.substring(1) : cond;
        final value = switch (flag) {
          'env_chromium' || 'true' => true,
          'env_mobile' => Platform.isAndroid,
          'env_firefox' ||
          'env_safari' ||
          'ext_ubol' ||
          'cap_html_filtering' ||
          'cap_ipaddress' ||
          'false' => false,
          _ => throw const FormatException('Unsupported filter condition'),
        };
        final matched = negated != value;
        stack.add((parent: active, matched: matched, inElse: false));
        active = active && matched;
      } else if (t == '!#else') {
        if (stack.isEmpty || stack.last.inElse) {
          throw const FormatException('Invalid else');
        }
        final top = stack.removeLast();
        active = top.parent && !top.matched;
        stack.add((parent: top.parent, matched: top.matched, inElse: true));
      } else if (t == '!#endif') {
        if (stack.isEmpty) throw const FormatException('Unexpected endif');
        active = stack.removeLast().parent;
      } else if (active) {
        if (t.startsWith('!#') && !(includes && t.startsWith('!#include '))) {
          throw const FormatException('Unsupported filter directive');
        }
        out.writeln(t);
      }
    }
    if (stack.isNotEmpty) {
      throw const FormatException('Unclosed filter condition');
    }
    return out.toString();
  }

  /// Strict content validator & deduplicator (safe to call from Isolate.run or tests).
  static ({
    bool ok,
    String? error,
    String text,
    int accepted,
    int rejected,
    int duplicates,
    String sha256,
  })
  validateAndDeduplicateLists(List<String> rawLists) {
    final seen = <String>{};
    final out = <String>[];
    var rejected = 0;
    var duplicates = 0;

    for (final raw in rawLists) {
      final head = raw
          .substring(0, raw.length > 1024 ? 1024 : raw.length)
          .trimLeft()
          .toLowerCase();
      if (head.startsWith('<!doctype') ||
          head.startsWith('<html') ||
          head.contains('<head>') ||
          head.contains('<body>')) {
        return (
          ok: false,
          error: 'HTML/error page rejected instead of filter list',
          text: '',
          accepted: 0,
          rejected: 0,
          duplicates: 0,
          sha256: '',
        );
      }

      final sourceRules = <String>{};
      String normalized;
      try {
        normalized = _conditional(raw);
      } on FormatException catch (e) {
        return (
          ok: false,
          error: e.message,
          text: '',
          accepted: 0,
          rejected: rejected,
          duplicates: duplicates,
          sha256: '',
        );
      }
      for (final line in LineSplitter.split(normalized)) {
        final t = line.trim();
        if (t.isEmpty || t.startsWith('!') || t.startsWith('[')) continue;
        if (t.length > maxLineLength) {
          rejected++;
          continue;
        }
        if (out.length >= maxTotalLines) {
          rejected++;
          continue;
        }
        sourceRules.add(t);
        if (seen.add(t)) {
          out.add(t);
        } else {
          duplicates++;
        }
      }
      final perListActive = sourceRules.length;
      if (perListActive < minRulesPerList) {
        return (
          ok: false,
          error:
              'Filter list rejected: only $perListActive active rules (min $minRulesPerList)',
          text: '',
          accepted: 0,
          rejected: rejected,
          duplicates: duplicates,
          sha256: '',
        );
      }
    }
    final joined = out.join('\n');
    final digest = sha256.convert(utf8.encode(joined)).toString();
    return (
      ok: true,
      error: null,
      text: joined,
      accepted: out.length,
      rejected: rejected,
      duplicates: duplicates,
      sha256: digest,
    );
  }
}
