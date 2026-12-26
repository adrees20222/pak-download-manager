import 'dart:convert';
import 'dart:io';

import 'app_profile.dart';

/// Manages browser-specific Native Messaging host manifests (`com.pakdm.host`
/// in production, `com.pakdm.host.debug` in isolated debug mode)
/// for Chrome, Microsoft Edge, Brave, and Mozilla Firefox.
class NativeHostService {
  static String get hostName => AppProfile.nativeHostName;
  static const String firefoxAddonId = 'pakdm@madreesdigipro.com';

  /// Permanent deterministic Full/Bundled Chromium Extension ID (derived from
  /// RSA public key in `extension/manifest.json`) + official Store IDs.
  static const String bundledChromiumExtId = 'kcjjckkgkokekimlblhlkkenahlifnpk';
  static const String chromeStoreExtId = 'bcpicljackaecniooofmfemkpndmodkb';

  static const String chromeStoreUrl =
      'https://chromewebstore.google.com/detail/$chromeStoreExtId';
  static const String firefoxAddonUrl =
      'https://addons.mozilla.org/en-US/firefox/addon/pak-download-manager/';

  static const List<String> officialChromiumStoreIds = <String>[
    bundledChromiumExtId,
    chromeStoreExtId,
  ];

  static final RegExp _chromiumIdRe = RegExp(r'^[a-p]{32}$');

  static bool isValidChromiumExtensionId(String raw) =>
      _chromiumIdRe.hasMatch(raw.trim().toLowerCase());

  static Future<Directory> configDir() => AppProfile.configDirectory();

  static String? resolveHostBinaryPath() {
    if (!Platform.isWindows) {
      return null;
    }
    final isDbg = AppProfile.isDebugProfile;
    const binName = 'pak-nmhost.exe';
    const dbgName = 'pak-nmhost-debug.exe';
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      if (isDbg) '$exeDir${Platform.pathSeparator}$dbgName',
      '$exeDir${Platform.pathSeparator}$binName',
      if (isDbg)
        '${Directory.current.path}${Platform.pathSeparator}rust${Platform.pathSeparator}target${Platform.pathSeparator}debug${Platform.pathSeparator}$binName',
      '${Directory.current.path}${Platform.pathSeparator}rust${Platform.pathSeparator}target${Platform.pathSeparator}release${Platform.pathSeparator}$binName',
    ];
    for (final p in candidates) {
      if (File(p).existsSync()) return File(p).absolute.path;
    }
    return null;
  }

  static Future<List<String>> loadPairedChromiumIds() async {
    try {
      final dir = await configDir();
      final f = File('${dir.path}${Platform.pathSeparator}paired_extension_ids.json');
      if (!await f.exists()) return List<String>.from(officialChromiumStoreIds);
      final decoded = jsonDecode(await f.readAsString());
      final ids = <String>{...officialChromiumStoreIds};
      if (decoded is List) {
        for (final item in decoded) {
          final id = item.toString().trim().toLowerCase();
          if (isValidChromiumExtensionId(id)) ids.add(id);
        }
      }
      return ids.toList();
    } catch (_) {
      return List<String>.from(officialChromiumStoreIds);
    }
  }

  /// Writes browser-specific Native Messaging host manifests with the exact
  /// absolute path to `pak-nmhost` and updates HKCU registry entries on Windows.
  static Future<({bool ok, String message})> syncManifestsAndRegistry({
    String? addChromiumExtensionId,
  }) async {
    if (!Platform.isWindows) {
      return (ok: false, message: 'Windows registry sync only runs on Windows.');
    }

    final hostExe = resolveHostBinaryPath();
    if (hostExe == null) {
      return (
        ok: false,
        message: 'pak-nmhost.exe was not found next to PakDM executable.',
      );
    }

    final ids = <String>{...(await loadPairedChromiumIds())};
    if (addChromiumExtensionId != null &&
        addChromiumExtensionId.trim().isNotEmpty) {
      final clean = addChromiumExtensionId.trim().toLowerCase();
      if (!isValidChromiumExtensionId(clean)) {
        return (
          ok: false,
          message:
              'Invalid Extension ID (expected 32 lowercase letters a-p from chrome://extensions).',
        );
      }
      ids.add(clean);
    }

    final dir = await configDir();
    // In debug profile, copy the binary under a `-debug` filename inside the
    // isolated debug config directory so `pak-nmhost` automatically switches
    // to debug port 41789 + debug token without touching production `com.pakdm.host`.
    var effectiveHostExe = hostExe;
    if (AppProfile.isDebugProfile &&
        !hostExe.toLowerCase().contains('debug')) {
      final dbgCopy = File(
        '${dir.path}${Platform.pathSeparator}${Platform.isWindows ? 'pak-nmhost-debug.exe' : 'pak-nmhost-debug'}',
      );
      try {
        await File(hostExe).copy(dbgCopy.path);
        effectiveHostExe = dbgCopy.path;
      } catch (_) {}
    }

    final idsFile =
        File('${dir.path}${Platform.pathSeparator}paired_extension_ids.json');
    await idsFile.writeAsString(jsonEncode(ids.toList()), flush: true);

    final activeHost = hostName;
    final firefoxManifestPath =
        '${dir.path}${Platform.pathSeparator}$activeHost.firefox.json';
    final firefoxJson = const JsonEncoder.withIndent('  ').convert({
      'name': activeHost,
      'description': AppProfile.isDebugProfile
          ? 'Pak Download Manager Native Messaging Host [DEBUG] (Firefox)'
          : 'Pak Download Manager Native Messaging Host (Firefox)',
      'path': effectiveHostExe,
      'type': 'stdio',
      'allowed_extensions': [firefoxAddonId],
    });
    await File(firefoxManifestPath).writeAsString('$firefoxJson\n', flush: true);
    await _regSetDefault(
      'HKCU\\Software\\Mozilla\\NativeMessagingHosts\\$activeHost',
      firefoxManifestPath,
    );

    if (ids.isNotEmpty) {
      final chromiumManifestPath =
          '${dir.path}${Platform.pathSeparator}$activeHost.chromium.json';
      final chromiumJson = const JsonEncoder.withIndent('  ').convert({
        'name': activeHost,
        'description': AppProfile.isDebugProfile
            ? 'Pak Download Manager Native Messaging Host [DEBUG] (Chromium)'
            : 'Pak Download Manager Native Messaging Host (Chromium)',
        'path': effectiveHostExe,
        'type': 'stdio',
        'allowed_origins': ids.map((id) => 'chrome-extension://$id/').toList(),
      });
      await File(chromiumManifestPath)
          .writeAsString('$chromiumJson\n', flush: true);

      for (final regKey in [
        'HKCU\\Software\\Google\\Chrome\\NativeMessagingHosts\\$activeHost',
        'HKCU\\Software\\Microsoft\\Edge\\NativeMessagingHosts\\$activeHost',
        'HKCU\\Software\\BraveSoftware\\Brave-Browser\\NativeMessagingHosts\\$activeHost',
      ]) {
        await _regSetDefault(regKey, chromiumManifestPath);
      }
    }

    return (
      ok: true,
      message: ids.isNotEmpty
          ? 'Paired ${ids.length} Chromium ID(s) + Firefox ($firefoxAddonId). Re-open the extension popup to connect.'
          : 'Registered Firefox Native Messaging host ($firefoxAddonId).',
    );
  }

  static Future<void> _regSetDefault(String key, String value) async {
    await Process.run('reg', [
      'add',
      key,
      '/ve',
      '/t',
      'REG_SZ',
      '/d',
      value,
      '/f',
    ]);
  }
}
