import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Central runtime profile isolation so debug builds never collide with or
/// mutate an installed production Pak Download Manager instance.
class AppProfile {
  static const buildCommit = String.fromEnvironment('PAKDM_GIT_SHA', defaultValue: 'local');
  static const buildMilestone = String.fromEnvironment('PAKDM_DEBUG_MILESTONE', defaultValue: 'v1.6.3-debug');
  static String get debugLabel => isDebugProfile ? ' [$buildMilestone @ $buildCommit]' : '';
  static bool? _debugOverrideForTest;
  static String? _supportDirOverrideForTest;
  static String? _configDirOverrideForTest;

  /// True when running in Flutter debug mode or when `PAKDM_DEBUG_PROFILE=1`
  /// is set in the environment.
  static bool get isDebugProfile {
    if (_debugOverrideForTest != null) return _debugOverrideForTest!;
    if (kDebugMode) return true;
    final env = Platform.environment['PAKDM_DEBUG_PROFILE']?.trim().toLowerCase();
    return env == '1' || env == 'true';
  }

  /// Dedicated loopback IPC port (`41789` in debug, `41788` in production).
  static int get ipcPort {
    final envPort = int.tryParse(Platform.environment['PAKDM_IPC_PORT'] ?? '');
    if (envPort != null && envPort > 0 && envPort <= 65535) return envPort;
    return isDebugProfile ? 41789 : 41788;
  }

  /// Dedicated Native Messaging host name (`com.pakdm.host.debug` in debug).
  static String get nativeHostName =>
      isDebugProfile ? 'com.pakdm.host.debug' : 'com.pakdm.host';

  /// Subdirectory inside `%APPDATA%` / `~/.local/share` for IPC token & native
  /// messaging host manifests.
  static String get configSubdirName =>
      isDebugProfile ? 'pak_download_manager_debug' : 'pak_download_manager';

  /// Default Downloads subfolder (`PakDM_Debug` in debug, `PakDM` in production).
  static String get defaultDownloadFolderName =>
      isDebugProfile ? 'PakDM_Debug' : 'PakDM';

  /// Returns an isolated support directory for `downloads_ui.json`, SQLite DB,
  /// and legacy vault files. On Windows/desktop debug builds this uses a
  /// dedicated `debug_profile` subdirectory; on Android the `.debug`
  /// `applicationIdSuffix` already provides OS-level app-private isolation.
  static Future<Directory> supportDirectory() async {
    final envOverride = Platform.environment['PAKDM_DATA_DIR']?.trim();
    if (_supportDirOverrideForTest != null &&
        _supportDirOverrideForTest!.isNotEmpty) {
      final d = Directory(_supportDirOverrideForTest!);
      await d.create(recursive: true);
      return d;
    }
    if (envOverride != null && envOverride.isNotEmpty) {
      final d = Directory(envOverride);
      await d.create(recursive: true);
      return d;
    }
    final base = await getApplicationSupportDirectory();
    if (!Platform.isAndroid && isDebugProfile) {
      final isolated =
          Directory('${base.path}${Platform.pathSeparator}debug_profile');
      await isolated.create(recursive: true);
      return isolated;
    }
    await base.create(recursive: true);
    return base;
  }

  /// Returns the directory holding `ipc_token` and native messaging manifests.
  static Future<Directory> configDirectory() async {
    if (_configDirOverrideForTest != null &&
        _configDirOverrideForTest!.isNotEmpty) {
      final d = Directory(_configDirOverrideForTest!);
      await d.create(recursive: true);
      return d;
    }
    final String base;
    if (Platform.isWindows) {
      base = Platform.environment['APPDATA'] ?? Directory.current.path;
    } else {
      final home = Platform.environment['HOME'] ?? Directory.current.path;
      base = '$home/.local/share';
    }
    final dir = Directory('$base${Platform.pathSeparator}$configSubdirName');
    await dir.create(recursive: true);
    return dir;
  }

  @visibleForTesting
  static void setOverridesForTest({
    bool? isDebug,
    String? supportDir,
    String? configDir,
  }) {
    _debugOverrideForTest = isDebug;
    _supportDirOverrideForTest = supportDir;
    _configDirOverrideForTest = configDir;
  }

  @visibleForTesting
  static void clearOverridesForTest() {
    _debugOverrideForTest = null;
    _supportDirOverrideForTest = null;
    _configDirOverrideForTest = null;
  }
}
