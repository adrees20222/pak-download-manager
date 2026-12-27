import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/autostart_service.dart';

class _FakeAutostartAdapter implements AutostartRegistryAdapter {
  final List<String> touchedValues = [];
  final Map<String, String> values = {};

  @override
  Future<bool> deleteValue(String regKey, String valueName) async {
    touchedValues.add('delete:$valueName');
    values.remove(valueName);
    return true;
  }

  @override
  Future<bool> queryValue(String regKey, String valueName) async {
    touchedValues.add('query:$valueName');
    return values.containsKey(valueName);
  }

  @override
  Future<bool> setValue(String regKey, String valueName, String data) async {
    touchedValues.add('set:$valueName');
    values[valueName] = data;
    return true;
  }
}

void main() {
  tearDown(() {
    AppProfile.clearOverridesForTest();
    AutostartService.setAdapterForTest(null);
  });

  test('AppProfile.assertIsolationBoundaries rejects production dir collision', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_p0_iso_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final prodCollision = Directory('${tmp.path}${Platform.pathSeparator}pak_download_manager');
    await prodCollision.create(recursive: true);

    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: '${tmp.path}${Platform.pathSeparator}debug_sup',
      configDir: prodCollision.path,
    );

    await expectLater(
      AppProfile.assertIsolationBoundaries(),
      throwsA(isA<StateError>()),
    );
  });

  test('AppProfile.assertIsolationBoundaries succeeds on isolated debug dirs', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_p0_ok_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: '${tmp.path}${Platform.pathSeparator}debug_sup',
      configDir: '${tmp.path}${Platform.pathSeparator}pak_download_manager_debug',
    );

    await AppProfile.assertIsolationBoundaries();
    final sentinel = File('${tmp.path}${Platform.pathSeparator}debug_sup${Platform.pathSeparator}.profile_sentinel');
    expect(await sentinel.exists(), isTrue);
    expect((await sentinel.readAsString()).trim(), 'debug');
  });

  test('AutostartService never touches production Run key in debug or profile mode', () async {
    final fake = _FakeAutostartAdapter();
    AutostartService.setAdapterForTest(fake);

    AppProfile.setOverridesForTest(profile: AppRunProfile.debug);
    expect(AutostartService.valueName, 'PakDownloadManager_Debug');
    await AutostartService.setEnabled(true, bypassPlatformCheckForTest: true);
    await AutostartService.isEnabled(bypassPlatformCheckForTest: true);
    await AutostartService.setEnabled(false, bypassPlatformCheckForTest: true);

    AppProfile.setOverridesForTest(profile: AppRunProfile.profile);
    expect(AutostartService.valueName, 'PakDownloadManager_Profile');
    await AutostartService.setEnabled(true, bypassPlatformCheckForTest: true);

    expect(
      fake.touchedValues.any((e) => e.endsWith(':${AutostartService.productionValueName}')),
      isFalse,
    );
    expect(fake.touchedValues, contains('set:PakDownloadManager_Debug'));
    expect(fake.touchedValues, contains('delete:PakDownloadManager_Debug'));
    expect(fake.touchedValues, contains('set:PakDownloadManager_Profile'));
  });
}
