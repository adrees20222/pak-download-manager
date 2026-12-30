import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

enum BrowserShieldMode {
  aggressive('Aggressive'),
  off('Off');

  final String label;
  const BrowserShieldMode(this.label);

  /// Migrates legacy `standard` or `strict` values safely to `aggressive`,
  /// while preserving explicit `off` preferences.
  static BrowserShieldMode fromPersisted(String? raw) {
    final lower = (raw ?? '').trim().toLowerCase();
    if (lower == 'off') return BrowserShieldMode.off;
    return BrowserShieldMode.aggressive;
  }
}

class BlockedElementRule {
  final String id;
  final String host;
  final String selector;
  final String? networkRule;
  final bool temporary;
  final DateTime createdAt;

  BlockedElementRule({
    required this.id,
    required this.host,
    required this.selector,
    this.networkRule,
    this.temporary = false,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {
    'id': id,
    'host': host,
    'selector': selector,
    'networkRule': networkRule,
    'createdAt': createdAt.toIso8601String(),
  };

  factory BlockedElementRule.fromJson(Map<String, dynamic> j) =>
      BlockedElementRule(
        id: (j['id'] ?? '').toString(),
        host: (j['host'] ?? '').toString().toLowerCase(),
        selector: (j['selector'] ?? '').toString(),
        networkRule: j['networkRule']?.toString(),
        temporary: false,
        createdAt:
            DateTime.tryParse(j['createdAt']?.toString() ?? '') ??
            DateTime.now(),
      );
}

/// Manages global Aggressive/Off Shield state, per-site allowlist, custom
/// permanent & temporary Element Picker rules, and Rust `.dat` cache syncing.
class ElementRulesService extends ChangeNotifier {
  static final ElementRulesService shared = ElementRulesService();

  BrowserShieldMode _globalMode = BrowserShieldMode.aggressive;
  final Set<String> _disabledHosts = <String>{};
  final List<BlockedElementRule> _permanentRules = <BlockedElementRule>[];
  final List<BlockedElementRule> _temporaryRules = <BlockedElementRule>[];
  bool _loaded = false;

  BrowserShieldMode get globalMode => _globalMode;
  Set<String> get disabledHosts => Set.unmodifiable(_disabledHosts);
  List<BlockedElementRule> get permanentRules =>
      List.unmodifiable(_permanentRules);
  List<BlockedElementRule> get temporaryRules =>
      List.unmodifiable(_temporaryRules);

  List<BlockedElementRule> allRulesForHost(String rawHost) {
    final host = rawHost.trim().toLowerCase();
    if (host.isEmpty) return const [];
    return [
      ..._permanentRules.where((r) => _hostMatches(host, r.host)),
      ..._temporaryRules.where((r) => _hostMatches(host, r.host)),
    ];
  }

  static bool _hostMatches(String pageHost, String ruleHost) {
    return pageHost == ruleHost || pageHost.endsWith('.$ruleHost');
  }

  bool isHostDisabled(String rawHost) {
    final host = rawHost.trim().toLowerCase();
    return host.isNotEmpty && _disabledHosts.contains(host);
  }

  BrowserShieldMode effectiveModeForUrl(String pageUrl) {
    final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
    if (host.isNotEmpty && _disabledHosts.contains(host)) {
      return BrowserShieldMode.off;
    }
    return _globalMode;
  }

  Future<File> _prefsFile() async {
    final dir = await AppProfile.supportDirectory();
    return File(
      '${dir.path}${Platform.pathSeparator}browser_shield_prefs.json',
    );
  }

  Future<File> _rulesFile() async {
    final dir = await AppProfile.supportDirectory();
    return File('${dir.path}${Platform.pathSeparator}user_cosmetic_rules.json');
  }

  Future<Directory> _adblockCacheDir() async {
    final dir = await AppProfile.supportDirectory();
    final cache = Directory(
      '${dir.path}${Platform.pathSeparator}adblock_cache',
    );
    await cache.create(recursive: true);
    return cache;
  }

  Future<void>? _initializing;
  Future<void> init({bool forceReload = false}) {
    final pending = _initializing;
    if (pending != null) return pending;
    if (_loaded && !forceReload) return Future.value();
    return _initializing = _load().whenComplete(() => _initializing = null);
  }

  Future<void> _load() async {
    // 1. Load shield prefs (with automatic standard -> aggressive migration)
    try {
      final pf = await _prefsFile();
      if (await pf.exists()) {
        final decoded = jsonDecode(await pf.readAsString());
        if (decoded is Map<String, dynamic>) {
          final rawMode = decoded['mode']?.toString();
          _globalMode = BrowserShieldMode.fromPersisted(rawMode);
          _disabledHosts
            ..clear()
            ..addAll(
              (decoded['disabledHosts'] as List? ?? const [])
                  .map((e) => e.toString().trim().toLowerCase())
                  .where((e) => e.isNotEmpty),
            );
          // Persist migrated value if legacy `standard` was stored.
          if (rawMode != null &&
              rawMode.toLowerCase() != _globalMode.name.toLowerCase()) {
            await _persistPrefs();
          }
        }
      }
    } catch (_) {
      _globalMode = BrowserShieldMode.aggressive;
    }

    // 2. Load persistent user element rules
    try {
      final rf = await _rulesFile();
      if (await rf.exists()) {
        final decoded = jsonDecode(await rf.readAsString());
        if (decoded is List) {
          _permanentRules
            ..clear()
            ..addAll(
              decoded
                  .whereType<Map>()
                  .map(
                    (m) => BlockedElementRule.fromJson(
                      Map<String, dynamic>.from(m),
                    ),
                  )
                  .where((r) => r.host.isNotEmpty && r.selector.isNotEmpty),
            );
        }
      }
    } catch (_) {}

    // 3. Initialize native Rust versioned `.dat` cache with user network rules
    await syncEngineCache();
    _loaded = true;
    notifyListeners();
  }

  String _lastSyncState =
      'unavailable'; // native active | Dart fallback | unavailable | error
  String? _lastSyncError;
  String? _lastCompiledHash;

  String get lastSyncState => _lastSyncState;
  String? get lastSyncError => _lastSyncError;
  String? get lastCompiledHash => _lastCompiledHash;

  Future<void> _writer = Future<void>.value();

  Future<T> withCacheWriter<T>(Future<T> Function() action) {
    final task = _writer.then((_) => action());
    _writer = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return task;
  }

  Future<bool> syncEngineCache({bool forceRebuild = false}) =>
      withCacheWriter(() => syncWhileLocked(forceRebuild: forceRebuild));

  // Called inside the same transaction as the remote text replacement.
  Future<bool> syncWhileLocked({bool forceRebuild = false}) async {
    if (!PakEngineFfi.shared.isAvailable ||
        !PakEngineFfi.shared.hasCacheAdblockSupport) {
      _lastSyncState = 'Dart fallback';
      _lastSyncError = null;
      return false;
    }
    try {
      final cacheDir = await _adblockCacheDir();
      final userExtra = buildExtraNetworkRulesText();
      final remoteFile = File(
        '${cacheDir.path}${Platform.pathSeparator}adblock_remote_rules.txt',
      );
      final remoteText = await remoteFile.exists()
          ? await remoteFile.readAsString()
          : '';
      final combinedExtra = remoteText.isEmpty
          ? userExtra
          : (userExtra.isEmpty ? remoteText : '$remoteText\n$userExtra');
      final dirPath = cacheDir.path;
      final Map<String, dynamic> res;
      if (forceRebuild) {
        if (combinedExtra.length > 4096) {
          res = await Isolate.run(
            () =>
                PakEngineFfi.shared.adblockReloadRules(dirPath, combinedExtra),
          );
        } else {
          res = PakEngineFfi.shared.adblockReloadRules(dirPath, combinedExtra);
        }
      } else {
        if (combinedExtra.length > 4096) {
          res = await Isolate.run(
            () => PakEngineFfi.shared.adblockInitCache(dirPath, combinedExtra),
          );
        } else {
          res = PakEngineFfi.shared.adblockInitCache(dirPath, combinedExtra);
        }
      }
      final status = res['status'];
      if (!forceRebuild && status is Map && status['loaded_from'] == 'backup') {
        return await syncWhileLocked(forceRebuild: true);
      }
      final ok =
          res['ok'] == true &&
          res['error'] == null &&
          status is Map &&
          status['rules_hash'] is String &&
          (status['rules_hash'] as String).length == 64 &&
          status['loaded_from'] != 'error';
      if (ok) {
        _lastSyncState = 'native active';
        _lastSyncError = null;
        _lastCompiledHash = status['rules_hash'] as String;
        return true;
      }
      _lastSyncState = 'error';
      _lastSyncError = res['error']?.toString() ?? 'Native cache sync failed';
      return false;
    } catch (e) {
      _lastSyncState = 'error';
      _lastSyncError = e.toString();
      return false;
    }
  }

  String buildExtraNetworkRulesText() {
    final lines = <String>[];
    for (final r in [..._permanentRules, ..._temporaryRules]) {
      final net = r.networkRule?.trim();
      if (net != null && net.isNotEmpty) {
        lines.add(net);
      }
    }
    return lines.join('\n');
  }

  Future<void> setGlobalMode(BrowserShieldMode mode) async {
    await init();
    _globalMode = mode;
    await _persistPrefs();
    notifyListeners();
  }

  Future<void> toggleHostDisabled(String rawHost) async {
    await init();
    final host = rawHost.trim().toLowerCase();
    if (host.isEmpty) return;
    if (!_disabledHosts.remove(host)) {
      _disabledHosts.add(host);
    }
    await _persistPrefs();
    notifyListeners();
  }

  Future<BlockedElementRule?> addElementRule({
    required String host,
    required String selector,
    String? networkSourceUrl,
    bool temporary = false,
  }) async {
    await init();
    final cleanHost = host.trim().toLowerCase();
    final cleanSel = sanitizeCssSelector(selector);
    if (cleanHost.isEmpty || cleanSel == null) return null;

    return withCacheWriter(() async {
      final netRule = buildNetworkRuleFromUrl(networkSourceUrl);
      final rule = BlockedElementRule(
        id: 'el_${DateTime.now().microsecondsSinceEpoch}',
        host: cleanHost,
        selector: cleanSel,
        networkRule: netRule,
        temporary: temporary,
      );

      if (temporary) {
        _temporaryRules.add(rule);
      } else {
        for (final existing in _permanentRules) {
          if (existing.host == cleanHost && existing.selector == cleanSel) {
            return existing;
          }
        }
        _permanentRules.add(rule);
        if (!await _persistRules()) {
          _permanentRules.remove(rule);
          return null;
        }
      }
      if (netRule != null) {
        await syncWhileLocked(forceRebuild: true);
      }
      notifyListeners();
      return rule;
    });
  }

  Future<void> removeRule(String id) => _removeMatching((r) => r.id == id);

  Future<void> resetHostRules(String rawHost) {
    final host = rawHost.trim().toLowerCase();
    if (host.isEmpty) return Future.value();
    return _removeMatching((r) => r.host == host);
  }

  Future<void> _removeMatching(bool Function(BlockedElementRule) match) async {
    await init();
    await withCacheWriter(() async {
      final previous = List.of(_permanentRules);
      final hadNet = [
        ...previous,
        ..._temporaryRules,
      ].any((r) => match(r) && r.networkRule != null);
      _permanentRules.removeWhere(match);
      if (_permanentRules.length != previous.length && !await _persistRules()) {
        _permanentRules
          ..clear()
          ..addAll(previous);
        _lastSyncError = 'Unable to save element rules.';
        notifyListeners();
        return;
      }
      _temporaryRules.removeWhere(match);
      if (hadNet) await syncWhileLocked(forceRebuild: true);
      notifyListeners();
    });
  }

  /// Generates combined CSS hiding code for custom Element Picker rules on [pageUrl].
  String customCosmeticCssForUrl(String pageUrl) {
    final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return '';
    final rules = allRulesForHost(host);
    if (rules.isEmpty) return '';
    final selectors = rules.map((r) => r.selector).toSet().toList();
    return '${selectors.join(', ')} { display: none !important; visibility: hidden !important; pointer-events: none !important; }';
  }

  /// Validates CSS selector so injected CSS cannot escape rule block syntax.
  static String? sanitizeCssSelector(String raw) {
    final s = raw.trim();
    if (s.isEmpty || s.length > 300) return null;
    if (s.contains('{') ||
        s.contains('}') ||
        s.contains(';') ||
        s.contains('<') ||
        s.contains('>')) {
      // Allow child combinator '>' only when not part of HTML tag injection
      if (s.contains('{') ||
          s.contains('}') ||
          s.contains(';') ||
          s.contains('<')) {
        return null;
      }
    }
    return s;
  }

  /// Builds a clean ABP network block rule (`||host/path^`) from an element's `src` URL.
  static String? buildNetworkRuleFromUrl(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) return null;
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.trim().isEmpty) {
      return null;
    }
    final path = uri.path.trim();
    if (path.isNotEmpty && path != '/') {
      return '||${uri.host.toLowerCase()}$path^';
    }
    return '||${uri.host.toLowerCase()}^';
  }

  Future<void> _persistPrefs() async {
    try {
      final f = await _prefsFile();
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'mode': _globalMode.name,
          'disabledHosts': _disabledHosts.toList()..sort(),
        }),
        flush: true,
      );
      if (await f.exists()) await f.delete();
      await tmp.rename(f.path);
    } catch (_) {}
  }

  Future<bool> _persistRules() async {
    try {
      final f = await _rulesFile();
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(
        const JsonEncoder.withIndent(
          '  ',
        ).convert(_permanentRules.map((r) => r.toJson()).toList()),
        flush: true,
      );
      await tmp.rename(f.path);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  @visibleForTesting
  void resetForTest() {
    _loaded = false;
    _globalMode = BrowserShieldMode.aggressive;
    _disabledHosts.clear();
    _permanentRules.clear();
    _temporaryRules.clear();
  }
}
