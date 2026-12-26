import 'dart:convert';
import 'dart:io';

/// Manages browser-specific Native Messaging host manifests (`com.pakdm.host`)
/// for Chrome, Microsoft Edge, Brave, and Mozilla Firefox.
class NativeHostService {
  static const String hostName = 'com.pakdm.host';
  static const String firefoxAddonId = 'pakdm@madreesdigipro.com';

  /// Permanent deterministic Full/Bundled Chromium Extension ID (derived from
  /// RSA public key in `extension/manifest.json`) + published Chrome/Edge Store IDs.
  static const String bundledChromiumExtId = 'kcjjckkgkokekimlblhlkkenahlifnpk';

  static const List<String> officialChromiumStoreIds = <String>[
    bundledChromiumExtId,
  ];

  static final RegExp _chromiumIdRe = RegExp(r'^[a-p]{32}$');

  static bool isValidChromiumExtensionId(String raw) =>
      _chromiumIdRe.hasMatch(raw.trim().toLowerCase());

  static Future<Directory> configDir() async {
    final String base;
    if (Platform.isWindows) {
      base = Platform.environment['APPDATA'] ?? Directory.current.path;
    } else {
      final home = Platform.environment['HOME'] ?? Directory.current.path;
      base = '$home/.local/share';
    }
    final dir = Directory('$base${Platform.pathSeparator}pak_download_manager');
    await dir.create(recursive: true);
    return dir;
  }

  static String? resolveHostBinaryPath() {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      return null;
    }
    final binName = Platform.isWindows ? 'pak-nmhost.exe' : 'pak-nmhost';
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      '$exeDir${Platform.pathSeparator}$binName',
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
    final idsFile =
        File('${dir.path}${Platform.pathSeparator}paired_extension_ids.json');
    await idsFile.writeAsString(jsonEncode(ids.toList()), flush: true);

    final firefoxManifestPath =
        '${dir.path}${Platform.pathSeparator}com.pakdm.host.firefox.json';
    final firefoxJson = const JsonEncoder.withIndent('  ').convert({
      'name': hostName,
      'description': 'Pak Download Manager Native Messaging Host (Firefox)',
      'path': hostExe,
      'type': 'stdio',
      'allowed_extensions': [firefoxAddonId],
    });
    await File(firefoxManifestPath).writeAsString('$firefoxJson\n', flush: true);
    await _regSetDefault(
      r'HKCU\Software\Mozilla\NativeMessagingHosts\com.pakdm.host',
      firefoxManifestPath,
    );

    if (ids.isNotEmpty) {
      final chromiumManifestPath =
          '${dir.path}${Platform.pathSeparator}com.pakdm.host.chromium.json';
      final chromiumJson = const JsonEncoder.withIndent('  ').convert({
        'name': hostName,
        'description': 'Pak Download Manager Native Messaging Host (Chromium)',
        'path': hostExe,
        'type': 'stdio',
        'allowed_origins': ids.map((id) => 'chrome-extension://$id/').toList(),
      });
      await File(chromiumManifestPath)
          .writeAsString('$chromiumJson\n', flush: true);

      for (final regKey in [
        r'HKCU\Software\Google\Chrome\NativeMessagingHosts\com.pakdm.host',
        r'HKCU\Software\Microsoft\Edge\NativeMessagingHosts\com.pakdm.host',
        r'HKCU\Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\com.pakdm.host',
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
