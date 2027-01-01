import 'dart:convert';
import 'dart:io';

import 'app_profile.dart';

/// Manages browser-specific Native Messaging host manifests (`com.pakdm.host`
/// in production, `com.pakdm.host.debug` in isolated debug mode)
/// for Chrome, Microsoft Edge, Brave, and Mozilla Firefox.
class NativeHostService {
  static String get hostName => AppProfile.nativeHostName;
  static const String firefoxAddonId = 'pakdm@madreesdigipro.com';
  static const String firefoxDebugAddonId = 'pakdm-debug@madreesdigipro.com';

  /// COMPATIBILITY (#19): Debug/profile native hosts (`com.pakdm.host.debug`)
  /// allow ONLY the isolated Firefox debug add-on ID so debug testing never
  /// touches production Firefox AMO profiles.
  static String get activeFirefoxAddonId =>
      AppProfile.isIsolatedTestProfile ? firefoxDebugAddonId : firefoxAddonId;

  /// Permanent deterministic Full/Bundled Chromium Extension ID (derived from
  /// RSA public key in `extension/manifest.json`) + official Store IDs.
  static const String bundledChromiumExtId = 'kcjjckkgkokekimlblhlkkenahlifnpk';
  static const String chromeStoreExtId = 'bcpicljackaecniooofmfemkpndmodkb';
  static const String edgeStoreExtId = 'nfedpliaohoipmcjbbfmokdbkjljgckl';

  static const String chromeStoreUrl =
      'https://chromewebstore.google.com/detail/$chromeStoreExtId';
  static const String edgeStoreUrl =
      'https://microsoftedge.microsoft.com/addons/detail/$edgeStoreExtId';
  static const String firefoxAddonUrl =
      'https://addons.mozilla.org/en-US/firefox/addon/pak-download-manager/';

  static const List<String> officialChromiumStoreIds = <String>[
    bundledChromiumExtId,
    chromeStoreExtId,
    edgeStoreExtId,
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
    final isProf = AppProfile.isProfileBuild;
    const binName = 'pak-nmhost.exe';
    const dbgName = 'pak-nmhost-debug.exe';
    const profName = 'pak-nmhost-profile.exe';
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      if (isDbg) '$exeDir${Platform.pathSeparator}$dbgName',
      if (isProf) '$exeDir${Platform.pathSeparator}$profName',
      '$exeDir${Platform.pathSeparator}$binName',
      if (isDbg)
        '${Directory.current.path}${Platform.pathSeparator}rust${Platform.pathSeparator}target${Platform.pathSeparator}debug${Platform.pathSeparator}$binName',
      if (!isDbg)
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
    // In debug/profile modes, copy the binary under a profile-tagged filename
    // inside the isolated config directory so `pak-nmhost` switches to the
    // dedicated port (41789 / 41790) & token without touching production `com.pakdm.host`.
    var effectiveHostExe = hostExe;
    if (AppProfile.isIsolatedTestProfile) {
      final tag = AppProfile.profileTag;
      if (!hostExe.toLowerCase().contains(tag)) {
        final taggedCopy = File(
          '${dir.path}${Platform.pathSeparator}${Platform.isWindows ? 'pak-nmhost-$tag.exe' : 'pak-nmhost-$tag'}',
        );
        try {
          await File(hostExe).copy(taggedCopy.path);
          effectiveHostExe = taggedCopy.path;
        } catch (_) {}
      }
    }

    final idsFile =
        File('${dir.path}${Platform.pathSeparator}paired_extension_ids.json');
    await idsFile.writeAsString(jsonEncode(ids.toList()), flush: true);

    final activeHost = hostName;
    final tagSuffix = AppProfile.isIsolatedTestProfile
        ? ' [${AppProfile.profileTag.toUpperCase()}]'
        : '';
    final firefoxManifestPath =
        '${dir.path}${Platform.pathSeparator}$activeHost.firefox.json';
    final firefoxJson = const JsonEncoder.withIndent('  ').convert({
      'name': activeHost,
      'description':
          'Pak Download Manager Native Messaging Host$tagSuffix (Firefox)',
      'path': effectiveHostExe,
      'type': 'stdio',
      'allowed_extensions': [activeFirefoxAddonId],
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
        'description':
            'Pak Download Manager Native Messaging Host$tagSuffix (Chromium)',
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

    // Migration is per-user. Never run a legacy uninstaller from elevated setup.
    if (Platform.isWindows && !AppProfile.isIsolatedTestProfile) {
      final oldExe = File('${Platform.environment['LOCALAPPDATA']}\\Programs\\Pak Download Manager\\pak_download_manager.exe');
      final helper = File('${File(Platform.resolvedExecutable).parent.path}\\retire_legacy.ps1');
      if (await oldExe.exists() && await helper.exists()) {
        try {
          await Process.run(
            '${Platform.environment['SystemRoot']}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
            ['-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-File', helper.path],
          );
        } on ProcessException {
          // If local policy prevents migration, keep the legacy install intact.
        }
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
