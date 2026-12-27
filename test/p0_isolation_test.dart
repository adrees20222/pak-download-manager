import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/ipc_server.dart';

void main() {
  tearDown(() => AppProfile.clearOverridesForTest());

  test('P0-A: Debug, Profile, and Production profiles are strictly disjoint',
      () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_p0a_iso_');
    try {
      // 1. Production defaults
      AppProfile.setOverridesForTest(profile: AppRunProfile.production);
      expect(AppProfile.activeProfile, AppRunProfile.production);
      expect(AppProfile.isDebugProfile, isFalse);
      expect(AppProfile.isProfileBuild, isFalse);
      expect(AppProfile.isIsolatedTestProfile, isFalse);
      expect(AppProfile.allowLiveOtaUpdates, isTrue);
      expect(AppProfile.ipcPort, 41788);
      expect(AppProfile.nativeHostName, 'com.pakdm.host');
      expect(AppProfile.configSubdirName, 'pak_download_manager');
      expect(AppProfile.defaultDownloadFolderName, 'PakDM');
      expect(AppProfile.debugLabel, isEmpty);

      // 2. Debug isolation
      final dbgSup = '${tmp.path}${Platform.pathSeparator}sup_dbg';
      final dbgCfg = '${tmp.path}${Platform.pathSeparator}cfg_dbg';
      AppProfile.setOverridesForTest(
        profile: AppRunProfile.debug,
        supportDir: dbgSup,
        configDir: dbgCfg,
      );
      expect(AppProfile.activeProfile, AppRunProfile.debug);
      expect(AppProfile.isDebugProfile, isTrue);
      expect(AppProfile.isProfileBuild, isFalse);
      expect(AppProfile.isIsolatedTestProfile, isTrue);
      expect(AppProfile.allowLiveOtaUpdates, isFalse);
      expect(AppProfile.ipcPort, 41789);
      expect(AppProfile.nativeHostName, 'com.pakdm.host.debug');
      expect(AppProfile.configSubdirName, 'pak_download_manager_debug');
      expect(AppProfile.defaultDownloadFolderName, 'PakDM_Debug');
      await AppProfile.assertIsolationBoundaries();
      expect(
        File('$dbgSup${Platform.pathSeparator}.profile_sentinel')
            .readAsStringSync()
            .trim(),
        'debug',
      );

      // 3. Profile isolation (must NEVER collide with debug or production!)
      final profSup = '${tmp.path}${Platform.pathSeparator}sup_prof';
      final profCfg = '${tmp.path}${Platform.pathSeparator}cfg_prof';
      AppProfile.setOverridesForTest(
        profile: AppRunProfile.profile,
        supportDir: profSup,
        configDir: profCfg,
      );
      expect(AppProfile.activeProfile, AppRunProfile.profile);
      expect(AppProfile.isDebugProfile, isFalse);
      expect(AppProfile.isProfileBuild, isTrue);
      expect(AppProfile.isIsolatedTestProfile, isTrue);
      expect(AppProfile.allowLiveOtaUpdates, isFalse);
      expect(AppProfile.ipcPort, 41790);
      expect(AppProfile.nativeHostName, 'com.pakdm.host.profile');
      expect(AppProfile.configSubdirName, 'pak_download_manager_profile');
      expect(AppProfile.defaultDownloadFolderName, 'PakDM_Profile');
      expect(AppProfile.debugLabel, contains('[PROFILE @'));
      await AppProfile.assertIsolationBoundaries();
      expect(
        File('$profSup${Platform.pathSeparator}.profile_sentinel')
            .readAsStringSync()
            .trim(),
        'profile',
      );

      // Token paths are strictly distinct
      final profToken = await LocalIpcServer.tokenFile();
      expect(profToken.path, startsWith(profCfg));

      // Verify sentinel & config directory never collide with production name
      expect(
        dbgCfg.toLowerCase().endsWith('${Platform.pathSeparator}pak_download_manager'),
        isFalse,
      );
      expect(
        profCfg.toLowerCase().endsWith('${Platform.pathSeparator}pak_download_manager'),
        isFalse,
      );
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });
}
