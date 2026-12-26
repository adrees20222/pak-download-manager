import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/services.dart';

/// Manages native Windows OS tool windows (duplicate prevention, alerts/sounds).
class DesktopWindowService {
  static const _windowChannel = MethodChannel('com.pakdm/window');
  static bool soundAlertsEnabled = true;

  static Future<void> openToolWindow({
    required String toolKey,
    required String title,
    Map<String, dynamic> extra = const {},
  }) async {
    if (!Platform.isWindows) return;

    try {
      final focused = await _windowChannel.invokeMethod<bool>(
        'focusWindowByTitle',
        title,
      );
      if (focused == true) return;
    } catch (_) {}

    final payload = jsonEncode({
      'tool': toolKey,
      'title': title,
      ...extra,
    });
    final win = await WindowController.create(
      WindowConfiguration(
        arguments: payload,
        hiddenAtLaunch: true,
      ),
    );
    await win.show();
  }

  static Future<void> notifyResult({
    required String title,
    required String body,
    required bool isError,
  }) async {
    if (!Platform.isWindows) return;
    try {
      await _windowChannel.invokeMethod('showTrayBalloon', {
        'title': title,
        'body': body,
        'isError': isError,
      });
    } catch (_) {
      if (soundAlertsEnabled) {
        try {
          await _windowChannel.invokeMethod('playAlertSound', {
            'isError': isError,
          });
        } catch (_) {}
      }
    }
  }
}
