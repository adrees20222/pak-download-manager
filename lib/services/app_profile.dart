import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Strict 3-way runtime profile separation so neither Debug nor local Profile
/// benchmarking builds can ever collide with or mutate Production user data.
enum AppRunProfile {
  production,
  debug,
  profile,
}

/// Central runtime profile isolation across Windows and Android.
class AppProfile {
  static const buildCommit =
      String.fromEnvironment('PAKDM_GIT_SHA', defaultValue: 'local');
  static const buildMilestone =
      String.fromEnvironment('PAKDM_DEBUG_MILESTONE', defaultValue: 'v1.6.4-dev');

  static const int productionIpcPort = 41788;
  static const int debugIpcPort = 41789;
  static const int profileIpcPort = 41790;

  static AppRunProfile? _profileOverrideForTest;
  static String? _supportDirOverrideForTest;
  static String? _configDirOverrideForTest;

  static AppRunProfile get activeProfile {
    if (_profileOverrideForTest != null) return _profileOverrideForTest!;
    final explicit = Platform.environment['PAKDM_PROFILE']?.trim().toLowerCase();
    if (explicit == 'debug') return AppRunProfile.debug;
    if (explicit == 'profile') return AppRunProfile.profile;
    if (explicit == 'production' && kReleaseMode) {
      return AppRunProfile.production;
    }
    final dbgEnv =
        Platform.environment['PAKDM_DEBUG_PROFILE']?.trim().toLowerCase();
    if (dbgEnv == '1' || dbgEnv == 'true') return AppRunProfile.debug;
    if (kDebugMode) return AppRunProfile.debug;
    if (kProfileMode) return AppRunProfile.profile;
    return AppRunProfile.production;
  }

  static bool get isDebugProfile => activeProfile == AppRunProfile.debug;
  static bool get isProfileBuild => activeProfile == AppRunProfile.profile;
  static bool get isIsolatedTestProfile =>
      activeProfile != AppRunProfile.production;

  /// Live OTA updater checks are disabled in debug and local profile builds so
  /// test binaries never fetch or launch production installers.
  static bool get allowLiveOtaUpdates => !isIsolatedTestProfile;

  static String get profileTag => switch (activeProfile) {
        AppRunProfile.debug => 'debug',
        AppRunProfile.profile => 'profile',
        AppRunProfile.production => 'production',
      };

  static String get debugLabel => switch (activeProfile) {
        AppRunProfile.debug => ' [$buildMilestone @ $buildCommit]',
        AppRunProfile.profile => ' [PROFILE @ $buildCommit]',
        AppRunProfile.production => '',
      };

  /// Dedicated loopback IPC port:
  /// - `41788` Production (reserved — test profiles refuse to bind it)
  /// - `41789` Debug
  /// - `41790` Local Profile
  static int get ipcPort {
    final envPort = int.tryParse(Platform.environment['PAKDM_IPC_PORT'] ?? '');
    if (envPort != null && envPort > 0 && envPort <= 65535) {
      if (isIsolatedTestProfile && envPort == productionIpcPort) {
        throw StateError(
          'Refusing to bind production IPC port $productionIpcPort in $profileTag profile.',
        );
      }
      return envPort;
    }
    return switch (activeProfile) {
      AppRunProfile.debug => debugIpcPort,
      AppRunProfile.profile => profileIpcPort,
      AppRunProfile.production => productionIpcPort,
    };
  }

  /// Dedicated Native Messaging host name (`com.pakdm.host.{debug|profile}`).
  static String get nativeHostName => switch (activeProfile) {
        AppRunProfile.debug => 'com.pakdm.host.debug',
        AppRunProfile.profile => 'com.pakdm.host.profile',
        AppRunProfile.production => 'com.pakdm.host',
      };

  /// Subdirectory inside `%APPDATA%` / `~/.local/share` for IPC token & native
  /// messaging host manifests.
  static String get configSubdirName => switch (activeProfile) {
        AppRunProfile.debug => 'pak_download_manager_debug',
        AppRunProfile.profile => 'pak_download_manager_profile',
        AppRunProfile.production => 'pak_download_manager',
      };

  /// Default Downloads subfolder (`PakDM_Debug`, `PakDM_Profile`, `PakDM`).
  static String get defaultDownloadFolderName => switch (activeProfile) {
        AppRunProfile.debug => 'PakDM_Debug',
        AppRunProfile.profile => 'PakDM_Profile',
        AppRunProfile.production => 'PakDM',
      };

  /// Returns an isolated support directory for `downloads_ui.json`, SQLite DB,
  /// and secrets. On Android, `.debug` and `.profile` `applicationIdSuffix`
  /// already provide OS-level app-private isolation.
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
    if (!Platform.isAndroid && isIsolatedTestProfile) {
      final sub =
          isProfileBuild ? 'profile_bench' : 'debug_profile';
      final isolated = Directory('${base.path}${Platform.pathSeparator}$sub');
      await isolated.create(recursive: true);
      return isolated;
    }
    await base.create(recursive: true);
    return base;
  }

  /// WebView2's Win32 default is beside the EXE (read-only in Program Files).
  /// Never fall back to a shared production profile from debug or profile.
  static Future<Directory?> webViewUserDataDirectory() async {
    if (!Platform.isWindows) return null;
    final local = Platform.environment['LOCALAPPDATA'];
    final override = _supportDirOverrideForTest ?? Platform.environment['PAKDM_DATA_DIR'];
    final isolated = isIsolatedTestProfile;
    final root = !isolated && local != null && local.isNotEmpty &&
            (override == null || override.trim().isEmpty)
        ? Directory('$local\\com.pakdm\\pak_download_manager')
        : await supportDirectory();
    final name = isolated ? 'webview2_$profileTag' : 'webview2';
    return Directory('${root.path}${Platform.pathSeparator}$name')
        .create(recursive: true);
  }

  /// Returns the directory holding `ipc_token` and native messaging manifests.
  static Future<Directory> configDirectory() async {
    if (_configDirOverrideForTest != null &&
        _configDirOverrideForTest!.isNotEmpty) {
      final d = Directory(_configDirOverrideForTest!);
      await d.create(recursive: true);
      return d;
    }
    if (Platform.isAndroid) {
      // Android has no writable `$HOME/.local/share`; keep config state inside
      // the OS-isolated application support directory (`com.madreesdigipro.pakdm.{debug|profile}`).
      final sup = await supportDirectory();
      final dir = Directory('${sup.path}${Platform.pathSeparator}$configSubdirName');
      await dir.create(recursive: true);
      return dir;
    }
    final String base;
    if (Platform.isWindows) {
      base = Platform.environment['APPDATA'] ?? Directory.current.path;
    } else {
      final home = Platform.environment['HOME'];
      base = (home != null && home.isNotEmpty)
          ? '$home/.local/share'
          : (await supportDirectory()).path;
    }
    final dir = Directory('$base${Platform.pathSeparator}$configSubdirName');
    await dir.create(recursive: true);
    return dir;
  }

  /// Verifies at startup that isolated profiles never resolve to production
  /// ports, host names, or directories (throws [StateError] on any overlap).
  static Future<void> assertIsolationBoundaries() async {
    if (!isIsolatedTestProfile) return;
    if (ipcPort == productionIpcPort) {
      throw StateError('Isolated profile resolved to production IPC port.');
    }
    if (nativeHostName == 'com.pakdm.host') {
      throw StateError('Isolated profile resolved to production Native Host.');
    }
    if (configSubdirName == 'pak_download_manager') {
      throw StateError('Isolated profile resolved to production config subdir.');
    }
    if (defaultDownloadFolderName == 'PakDM') {
      throw StateError('Isolated profile resolved to production Downloads dir.');
    }
    final sup = await supportDirectory();
    final cfg = await configDirectory();
    final supLower = sup.path.toLowerCase();
    final cfgLower = cfg.path.toLowerCase();
    if (!Platform.isAndroid) {
      if (supLower.endsWith('${Platform.pathSeparator}pak_download_manager') ||
          supLower.endsWith('${Platform.pathSeparator}pakdm')) {
        throw StateError('Isolated support directory collided with production: ${sup.path}');
      }
      if (cfgLower.endsWith('${Platform.pathSeparator}pak_download_manager')) {
        throw StateError('Isolated config directory collided with production: ${cfg.path}');
      }
      if (Platform.isWindows) {
        final wv = await webViewUserDataDirectory();
        if (wv == null ||
            !wv.path.toLowerCase().contains('webview2_$profileTag')) {
          throw StateError('Isolated WebView2 directory invalid: ${wv?.path}');
        }
      }
    } else {
      final expectedSuffix = isProfileBuild ? '.profile' : '.debug';
      if (!supLower.contains(expectedSuffix)) {
        throw StateError(
          'Android isolated support directory missing $expectedSuffix: ${sup.path}',
        );
      }
    }
    final sentinel = File('${sup.path}${Platform.pathSeparator}.profile_sentinel');
    await sentinel.writeAsString('$profileTag\n', flush: true);
  }

  @visibleForTesting
  static void setOverridesForTest({
    bool? isDebug,
    AppRunProfile? profile,
    String? supportDir,
    String? configDir,
  }) {
    if (profile != null) {
      _profileOverrideForTest = profile;
    } else if (isDebug != null) {
      _profileOverrideForTest =
          isDebug ? AppRunProfile.debug : AppRunProfile.production;
    }
    _supportDirOverrideForTest = supportDir;
    _configDirOverrideForTest = configDir;
  }

  @visibleForTesting
  static void clearOverridesForTest() {
    _profileOverrideForTest = null;
    _supportDirOverrideForTest = null;
    _configDirOverrideForTest = null;
  }
}
