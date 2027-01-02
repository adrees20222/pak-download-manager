import 'dart:convert';

enum CaptureStage1Decision {
  capture,
  skipExcludedSite,
  skipExcludedPattern,
  skipPausedSite,
  skipTorrentDisabled,
  skipMagnetDisabled,
  skipExtensionNotEnabled,
}

/// Typed, structured download-interception rules shared across the app,
/// built-in browser, and backward-compatible `getConfig()` extension RPC.
class CaptureRules {
  static const List<String> defaultEnabledExtensions = [
    // Archives
    'zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'tbz2', 'xz', 'txz', 'zst',
    'tzst', 'cab', 'ace', 'arj', 'lz', 'lz4', 'lzma', 'zipx',
    // Installers & Packages
    'exe', 'msi', 'msix', 'msixbundle', 'appx', 'apk', 'apks', 'apkm', 'xapk',
    'ipa', 'dmg', 'deb', 'rpm', 'appimage', 'flatpak', 'snap', 'iso', 'whl',
    'nupkg', 'vsix', 'jar',
    // Video
    'mp4', 'mkv', 'webm', 'avi', 'mov', 'flv', 'f4v', 'wmv', 'm4v', 'mpg',
    'mpeg', 'ts', 'm2ts', '3gp', 'vob', 'ogv',
    // Audio
    'mp3', 'flac', 'aac', 'm4a', 'm4b', 'opus', 'ogg', 'wav', 'wma', 'aif',
    'aiff', 'ape',
    // Documents & eBooks
    'pdf', 'doc', 'docx', 'xls', 'xlsx', 'xlsm', 'ppt', 'pptx', 'odt', 'ods',
    'odp', 'rtf', 'epub', 'mobi', 'azw3', 'djvu', 'cbr', 'cbz',
    // AI / 3D / Dev / Disk Images
    'gguf', 'safetensors', 'onnx', 'parquet', 'sqlite', 'sqlite3', 'blend',
    'fbx', 'glb', 'gltf', 'stl', 'step', 'psd', 'ai', 'vmdk', 'qcow2', 'vhdx',
    // Torrents
    'torrent',
  ];

  /// Present in the searchable catalog, but OFF by default to prevent false captures.
  static const List<String> defaultDisabledExtensions = [
    'bin', 'img', 'dat', 'bak', '00*', 'r0*', 'r1*', 'r2*', 'r3*', 'r4*',
    'r5*', 'r6*', 'r7*', 'r8*', 'r9*', 'z0*',
  ];

  static const List<String> defaultExcludedAddressPatterns = [
    '*gstatic.com/*/sounds/*',
    '*doubleclick.net/*',
    '*google-analytics.com/*',
  ];

  final Set<String> enabledExtensions;
  final Set<String> disabledExtensions;
  final List<String> excludedSites;
  final List<String> excludedAddressPatterns;
  final Set<String> pausedSites;
  final int minSizeKb;
  final bool captureUnknownSize;
  final bool captureTorrents;
  final bool captureMagnets;
  final Map<String, List<int>> twiceCanceledHistory;

  const CaptureRules({
    required this.enabledExtensions,
    required this.disabledExtensions,
    required this.excludedSites,
    required this.excludedAddressPatterns,
    required this.pausedSites,
    this.minSizeKb = 64,
    this.captureUnknownSize = true,
    this.captureTorrents = true,
    this.captureMagnets = true,
    this.twiceCanceledHistory = const {},
  });

  factory CaptureRules.defaults() {
    return CaptureRules(
      enabledExtensions: Set<String>.from(defaultEnabledExtensions),
      disabledExtensions: Set<String>.from(defaultDisabledExtensions),
      excludedSites: const [],
      excludedAddressPatterns: List<String>.from(defaultExcludedAddressPatterns),
      pausedSites: const <String>{},
      minSizeKb: 64,
      captureUnknownSize: true,
      captureTorrents: true,
      captureMagnets: true,
    );
  }

  /// Safe migration from legacy comma-separated strings.
  factory CaptureRules.fromLegacyStrings({
    required String captureExtsStr,
    required String excludePatternsStr,
  }) {
    final defaults = CaptureRules.defaults();
    final parsedExts = captureExtsStr
        .split(RegExp(r'[\s,;]+'))
        .map((e) => e.trim().replaceFirst('.', '').toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet();
    final parsedExcludes = excludePatternsStr
        .split(RegExp(r'[\r\n,;]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    final enabled = parsedExts.isEmpty
        ? defaults.enabledExtensions
        : {...parsedExts};
    final disabled = {
      ...defaults.disabledExtensions.where((e) => !enabled.contains(e)),
      ...defaults.enabledExtensions.where((e) => !enabled.contains(e)),
    };
    return CaptureRules(
      enabledExtensions: enabled,
      disabledExtensions: disabled,
      excludedSites: const [],
      excludedAddressPatterns:
          parsedExcludes.isEmpty ? defaults.excludedAddressPatterns : parsedExcludes,
      pausedSites: const <String>{},
      minSizeKb: 64,
      captureUnknownSize: true,
      captureTorrents: true,
      captureMagnets: true,
    );
  }

  factory CaptureRules.fromJsonSafe(dynamic raw) {
    if (raw is! Map) return CaptureRules.defaults();
    try {
      final map = Map<String, dynamic>.from(raw);
      final en = (map['enabledExtensions'] as List?)
              ?.map((e) => e.toString().trim().toLowerCase())
              .where((e) => e.isNotEmpty)
              .toSet() ??
          Set<String>.from(defaultEnabledExtensions);
      final dis = (map['disabledExtensions'] as List?)
              ?.map((e) => e.toString().trim().toLowerCase())
              .where((e) => e.isNotEmpty && !en.contains(e))
              .toSet() ??
          Set<String>.from(
            defaultDisabledExtensions.where((e) => !en.contains(e)),
          );
      final exSites = (map['excludedSites'] as List?)
              ?.map((e) => normalizeHost(e.toString()))
              .where((e) => e.isNotEmpty)
              .toSet()
              .toList() ??
          const <String>[];
      final exPatterns = (map['excludedAddressPatterns'] as List?)
              ?.map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList() ??
          List<String>.from(defaultExcludedAddressPatterns);
      final paused = (map['pausedSites'] as List?)
              ?.map((e) => normalizeHost(e.toString()))
              .where((e) => e.isNotEmpty)
              .toSet() ??
          const <String>{};
      final minKb = ((map['minSizeKb'] as num?)?.toInt() ?? 64).clamp(0, 1048576);
      final unknownOk = map['captureUnknownSize'] as bool? ?? true;
      final torrents = map['captureTorrents'] as bool? ?? true;
      final magnets = map['captureMagnets'] as bool? ?? true;
      return CaptureRules(
        enabledExtensions: en,
        disabledExtensions: dis,
        excludedSites: exSites,
        excludedAddressPatterns: exPatterns,
        pausedSites: paused,
        minSizeKb: minKb,
        captureUnknownSize: unknownOk,
        captureTorrents: torrents,
        captureMagnets: magnets,
      );
    } catch (_) {
      return CaptureRules.defaults();
    }
  }

  Map<String, dynamic> toJson() => {
        'enabledExtensions': enabledExtensions.toList()..sort(),
        'disabledExtensions': disabledExtensions.toList()..sort(),
        'excludedSites': excludedSites,
        'excludedAddressPatterns': excludedAddressPatterns,
        'pausedSites': pausedSites.toList()..sort(),
        'minSizeKb': minSizeKb,
        'captureUnknownSize': captureUnknownSize,
        'captureTorrents': captureTorrents,
        'captureMagnets': captureMagnets,
      };

  String toExportJson() => const JsonEncoder.withIndent('  ').convert(toJson());

  CaptureRules copyWith({
    Set<String>? enabledExtensions,
    Set<String>? disabledExtensions,
    List<String>? excludedSites,
    List<String>? excludedAddressPatterns,
    Set<String>? pausedSites,
    int? minSizeKb,
    bool? captureUnknownSize,
    bool? captureTorrents,
    bool? captureMagnets,
    Map<String, List<int>>? twiceCanceledHistory,
  }) {
    return CaptureRules(
      enabledExtensions: enabledExtensions ?? this.enabledExtensions,
      disabledExtensions: disabledExtensions ?? this.disabledExtensions,
      excludedSites: excludedSites ?? this.excludedSites,
      excludedAddressPatterns:
          excludedAddressPatterns ?? this.excludedAddressPatterns,
      pausedSites: pausedSites ?? this.pausedSites,
      minSizeKb: minSizeKb ?? this.minSizeKb,
      captureUnknownSize: captureUnknownSize ?? this.captureUnknownSize,
      captureTorrents: captureTorrents ?? this.captureTorrents,
      captureMagnets: captureMagnets ?? this.captureMagnets,
      twiceCanceledHistory: twiceCanceledHistory ?? this.twiceCanceledHistory,
    );
  }

  static String normalizeHost(String raw) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(
      trimmed.contains('://') ? trimmed : 'https://$trimmed',
    );
    var host = (uri?.host ?? trimmed).toLowerCase();
    if (host.startsWith('www.')) host = host.substring(4);
    return host;
  }

  static String extractExtension(String url, {String? filename}) {
    final candidate = (filename != null && filename.trim().isNotEmpty)
        ? filename.trim()
        : (Uri.tryParse(url)?.pathSegments.lastOrNull ?? '');
    final clean = candidate.split('?').first.split('#').first;
    final dot = clean.lastIndexOf('.');
    if (dot <= 0 || dot == clean.length - 1) return '';
    return clean.substring(dot + 1).toLowerCase();
  }

  static bool matchesWildcard(String value, String pattern) {
    final escaped = RegExp.escape(pattern.toLowerCase()).replaceAll(r'\*', '.*');
    return RegExp('^$escaped\$', caseSensitive: false).hasMatch(value.toLowerCase());
  }

  bool isExtensionEnabled(String ext) {
    final clean = ext.trim().replaceFirst('.', '').toLowerCase();
    if (clean.isEmpty) return false;
    for (final rule in enabledExtensions) {
      if (rule == clean) return true;
      if (rule.contains('*') && matchesWildcard(clean, rule)) {
        return true;
      }
    }
    return false;
  }

  bool isHostMatch(String host, String ruleHost) {
    final h = normalizeHost(host);
    final r = normalizeHost(ruleHost);
    if (h.isEmpty || r.isEmpty) return false;
    return h == r || h.endsWith('.$r');
  }

  /// Stage 1: URL / site / extension evaluation before download starts.
  CaptureStage1Decision evaluateStage1(String url, {String? filename}) {
    final lower = url.trim().toLowerCase();
    if (lower.startsWith('magnet:')) {
      return captureMagnets
          ? CaptureStage1Decision.capture
          : CaptureStage1Decision.skipMagnetDisabled;
    }

    final host = normalizeHost(url);
    for (final s in pausedSites) {
      if (isHostMatch(host, s)) return CaptureStage1Decision.skipPausedSite;
    }
    for (final s in excludedSites) {
      if (isHostMatch(host, s)) return CaptureStage1Decision.skipExcludedSite;
    }
    for (final pat in excludedAddressPatterns) {
      if (matchesWildcard(url, pat)) {
        return CaptureStage1Decision.skipExcludedPattern;
      }
    }

    final ext = extractExtension(url, filename: filename);
    if (ext == 'torrent') {
      return captureTorrents
          ? CaptureStage1Decision.capture
          : CaptureStage1Decision.skipTorrentDisabled;
    }
    if (ext.isEmpty) {
      return CaptureStage1Decision.skipExtensionNotEnabled;
    }
    return isExtensionEnabled(ext)
        ? CaptureStage1Decision.capture
        : CaptureStage1Decision.skipExtensionNotEnabled;
  }

  /// Stage 2: Size threshold applied only after response metadata is known.
  bool evaluateStage2Metadata({required int? contentLengthBytes}) {
    if (contentLengthBytes == null || contentLengthBytes < 0) {
      return captureUnknownSize;
    }
    return contentLengthBytes >= minSizeKb * 1024;
  }

  /// Conservative twice-canceled check keyed on normalizedHost + captureType.
  /// Never matches raw signed URLs.
  ({CaptureRules updated, bool shouldSuggestExclude, String host})
      recordCancel({
    required String url,
    required String captureType,
    DateTime? now,
  }) {
    final host = normalizeHost(url);
    if (host.isEmpty) {
      return (updated: this, shouldSuggestExclude: false, host: '');
    }
    final ts = (now ?? DateTime.now()).millisecondsSinceEpoch;
    const windowMs = 10 * 60 * 1000;
    final key = '$host|$captureType';
    final existing = (twiceCanceledHistory[key] ?? const <int>[])
        .where((t) => ts - t <= windowMs)
        .toList()
      ..add(ts);
    final nextMap = Map<String, List<int>>.from(twiceCanceledHistory)
      ..[key] = existing;
    return (
      updated: copyWith(twiceCanceledHistory: nextMap),
      shouldSuggestExclude: existing.length >= 2,
      host: host,
    );
  }

  /// Backward-compatible payload for `1.6.3`/`1.7.4` extension `getConfig()` + future fields.
  ///
  /// COMPATIBILITY (Protocol v3): Always include legacy `captureExts` and
  /// `excludePatterns` keys so older extensions continue working unchanged, while
  /// newer extensions inspect `capabilities` and structured fields (`pausedSites`,
  /// `minKb`, `captureUnknownSize`, `captureTorrents`, `captureMagnets`).
  Map<String, dynamic> toExtensionConfigPayload() {
    final flattenedExcludes = <String>[
      ...excludedAddressPatterns,
      for (final s in excludedSites) '*$s/*',
    ];
    return {
      'captureExts': enabledExtensions.toList()..sort(),
      'excludePatterns': flattenedExcludes,
      // Optional fields ignored by older extensions, used by built-in browser / v1.7.5+ extension:
      'excludedSites': excludedSites,
      'pausedSites': pausedSites.toList()..sort(),
      'minKb': minSizeKb,
      'captureUnknownSize': captureUnknownSize,
      'captureTorrents': captureTorrents,
      'captureMagnets': captureMagnets,
      'capabilities': {
        'protocolVersion': 3,
        'emptyCaptureExtsOff': true,
        'singleOwnerCapture': true,
        'filenameReservation': true,
        'normalizedMediaSchema': true,
        'durableQueueAck': true,
      },
    };
  }
}
