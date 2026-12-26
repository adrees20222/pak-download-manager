import 'dart:convert';
import 'dart:io';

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
        createdAt: DateTime.tryParse(j['createdAt']?.toString() ?? '') ??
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
    return File('${dir.path}${Platform.pathSeparator}browser_shield_prefs.json');
  }

  Future<File> _rulesFile() async {
    final dir = await AppProfile.supportDirectory();
    return File('${dir.path}${Platform.pathSeparator}user_cosmetic_rules.json');
  }

  Future<Directory> _adblockCacheDir() async {
    final dir = await AppProfile.supportDirectory();
    final cache = Directory('${dir.path}${Platform.pathSeparator}adblock_cache');
    await cache.create(recursive: true);
    return cache;
  }

  Future<void> init({bool forceReload = false}) async {
    if (_loaded && !forceReload) return;
    _loaded = true;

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
            ..addAll((decoded['disabledHosts'] as List? ?? const [])
                .map((e) => e.toString().trim().toLowerCase())
                .where((e) => e.isNotEmpty));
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
            ..addAll(decoded
                .whereType<Map>()
                .map((m) =>
                    BlockedElementRule.fromJson(Map<String, dynamic>.from(m)))
                .where((r) => r.host.isNotEmpty && r.selector.isNotEmpty));
        }
      }
    } catch (_) {}

    // 3. Initialize native Rust versioned `.dat` cache with user network rules
    await syncEngineCache();
    notifyListeners();
  }

  Future<void> syncEngineCache({bool forceRebuild = false}) async {
    if (!PakEngineFfi.shared.isAvailable) return;
    try {
      final cacheDir = await _adblockCacheDir();
      final extra = buildExtraNetworkRulesText();
      if (forceRebuild) {
        PakEngineFfi.shared.adblockReloadRules(cacheDir.path, extra);
      } else {
        PakEngineFfi.shared.adblockInitCache(cacheDir.path, extra);
      }
    } catch (_) {}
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
      final dup = _permanentRules.any(
        (r) => r.host == cleanHost && r.selector == cleanSel,
      );
      if (!dup) {
        _permanentRules.add(rule);
        await _persistRules();
      }
    }
    if (netRule != null) {
      await syncEngineCache(forceRebuild: true);
    }
    notifyListeners();
    return rule;
  }

  Future<void> removeRule(String id) async {
    await init();
    final hadNet = [..._permanentRules, ..._temporaryRules]
        .any((r) => r.id == id && r.networkRule != null);
    final beforePerm = _permanentRules.length;
    _permanentRules.removeWhere((r) => r.id == id);
    _temporaryRules.removeWhere((r) => r.id == id);
    if (_permanentRules.length != beforePerm) {
      await _persistRules();
    }
    if (hadNet) {
      await syncEngineCache(forceRebuild: true);
    }
    notifyListeners();
  }

  Future<void> resetHostRules(String rawHost) async {
    await init();
    final host = rawHost.trim().toLowerCase();
    if (host.isEmpty) return;
    final hadNet = [..._permanentRules, ..._temporaryRules]
        .any((r) => r.host == host && r.networkRule != null);
    _permanentRules.removeWhere((r) => r.host == host);
    _temporaryRules.removeWhere((r) => r.host == host);
    await _persistRules();
    if (hadNet) {
      await syncEngineCache(forceRebuild: true);
    }
    notifyListeners();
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
    if (s.contains('{') || s.contains('}') || s.contains(';') || s.contains('<') || s.contains('>')) {
      // Allow child combinator '>' only when not part of HTML tag injection
      if (s.contains('{') || s.contains('}') || s.contains(';') || s.contains('<')) {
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

  Future<void> _persistRules() async {
    try {
      final f = await _rulesFile();
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(
          _permanentRules.map((r) => r.toJson()).toList(),
        ),
        flush: true,
      );
      if (await f.exists()) await f.delete();
      await tmp.rename(f.path);
    } catch (_) {}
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
