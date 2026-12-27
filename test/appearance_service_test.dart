import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/appearance_service.dart';
import 'package:pak_download_manager/services/app_profile.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('appearance defaults to system and persists explicit choices', () async {
    final dir = await Directory.systemTemp.createTemp('pakdm_appearance_');
    AppProfile.setOverridesForTest(supportDir: dir.path, configDir: dir.path);
    addTearDown(() async {
      AppProfile.clearOverridesForTest();
      await dir.delete(recursive: true);
    });

    final service = AppearanceService.shared;
    await service.setThemeMode(ThemeMode.system);
    await service.load();
    expect(service.themeMode, ThemeMode.system);

    await service.setThemeMode(ThemeMode.dark);
    expect(service.themeMode, ThemeMode.dark);

    final restored = AppearanceService.shared;
    await restored.load();
    expect(restored.themeMode, ThemeMode.dark);

    await restored.setThemeMode(ThemeMode.light);
    await restored.load();
    expect(restored.themeMode, ThemeMode.light);

    await restored.setThemeMode(ThemeMode.system);
    await restored.load();
    expect(restored.themeMode, ThemeMode.system);

    var notifications = 0;
    void onChange() => notifications++;
    restored.addListener(onChange);
    try {
      await restored.load();
      expect(notifications, 0);
    } finally {
      restored.removeListener(onChange);
    }
  });
}
