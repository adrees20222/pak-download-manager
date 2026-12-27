import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pak_download_manager/services/app_profile.dart';

/// Abstraction over Windows Registry calls so unit tests can verify profile
/// isolation without touching the real HKCU Run key.
abstract class AutostartRegistryAdapter {
  Future<bool> queryValue(String regKey, String valueName);
  Future<bool> setValue(String regKey, String valueName, String data);
  Future<bool> deleteValue(String regKey, String valueName);
}

class _WindowsRegExeAdapter implements AutostartRegistryAdapter {
  const _WindowsRegExeAdapter();

  @override
  Future<bool> queryValue(String regKey, String valueName) async {
    try {
      final res = await Process.run(
        'reg',
        ['query', regKey, '/v', valueName],
        runInShell: false,
      );
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> setValue(String regKey, String valueName, String data) async {
    try {
      final res = await Process.run(
        'reg',
        ['add', regKey, '/v', valueName, '/t', 'REG_SZ', '/d', data, '/f'],
        runInShell: false,
      );
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> deleteValue(String regKey, String valueName) async {
    try {
      final res = await Process.run(
        'reg',
        ['delete', regKey, '/v', valueName, '/f'],
        runInShell: false,
      );
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }
}

/// Manages launching Pak Download Manager automatically on system boot,
/// strictly scoped by [AppRunProfile] so debug/profile builds never touch
/// the production `PakDownloadManager` Run key.
class AutostartService {
  static const String _regKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String productionValueName = 'PakDownloadManager';

  static AutostartRegistryAdapter _adapter = const _WindowsRegExeAdapter();

  static String get valueName => switch (AppProfile.activeProfile) {
        AppRunProfile.debug => 'PakDownloadManager_Debug',
        AppRunProfile.profile => 'PakDownloadManager_Profile',
        AppRunProfile.production => productionValueName,
      };

  static void _assertNotProductionKeyInTestProfile(String targetName) {
    if (AppProfile.isIsolatedTestProfile && targetName == productionValueName) {
      throw StateError(
        'Refusing to touch production autostart key in ${AppProfile.profileTag} profile.',
      );
    }
  }

  static Future<bool> isEnabled({bool bypassPlatformCheckForTest = false}) async {
    if (!bypassPlatformCheckForTest && !Platform.isWindows) return false;
    final target = valueName;
    _assertNotProductionKeyInTestProfile(target);
    return _adapter.queryValue(_regKey, target);
  }

  static Future<bool> setEnabled(
    bool enable, {
    bool bypassPlatformCheckForTest = false,
  }) async {
    if (!bypassPlatformCheckForTest && !Platform.isWindows) return false;
    final target = valueName;
    _assertNotProductionKeyInTestProfile(target);
    if (enable) {
      final exe = Platform.resolvedExecutable;
      return _adapter.setValue(_regKey, target, '"$exe" --minimized');
    }
    return _adapter.deleteValue(_regKey, target);
  }

  @visibleForTesting
  static void setAdapterForTest(AutostartRegistryAdapter? adapter) {
    _adapter = adapter ?? const _WindowsRegExeAdapter();
  }
}
