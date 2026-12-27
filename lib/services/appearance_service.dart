import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pak_download_manager/services/app_profile.dart';

/// Profile-scoped appearance preference. Missing or invalid values follow OS.
class AppearanceService extends ChangeNotifier {
  AppearanceService._();

  static final AppearanceService shared = AppearanceService._();

  ThemeMode _themeMode = ThemeMode.system;
  ThemeMode get themeMode => _themeMode;

  Future<void> load() async {
    final previous = _themeMode;
    ThemeMode loaded = ThemeMode.system;
    try {
      final dir = await AppProfile.supportDirectory();
      final file = File('${dir.path}${Platform.pathSeparator}appearance.json');
      if (await file.exists()) {
        final value = jsonDecode(await file.readAsString());
        final raw = value is Map ? value['themeMode'] : null;
        loaded = switch (raw) {
          'light' => ThemeMode.light,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.system,
        };
      }
    } catch (_) {
      loaded = ThemeMode.system;
    }
    _themeMode = loaded;
    if (_themeMode != previous) {
      notifyListeners();
    }
  }

  Future<void> setThemeMode(ThemeMode value) async {
    if (_themeMode == value) return;
    _themeMode = value;
    notifyListeners();
    try {
      final dir = await AppProfile.supportDirectory();
      await dir.create(recursive: true);
      final file = File('${dir.path}${Platform.pathSeparator}appearance.json');
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(
        jsonEncode({
          'themeMode': switch (value) {
            ThemeMode.light => 'light',
            ThemeMode.dark => 'dark',
            _ => 'system',
          },
        }),
        flush: true,
      );
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
    } catch (_) {
      // Keep the active in-memory selection. System remains the safe default.
    }
  }
}
