import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/services.dart';

import '../models/sound_policy.dart';

/// Manages native Windows OS tool windows (duplicate prevention, alerts/sounds).
class DesktopWindowService {
  static const _windowChannel = MethodChannel('com.pakdm/window');
  static SoundPolicy soundPolicy = const SoundPolicy();
  static bool get soundAlertsEnabled =>
      soundPolicy.completionSound || soundPolicy.errorSound;
  static set soundAlertsEnabled(bool value) {
    soundPolicy = soundPolicy.copyWith(
      completionSound: value,
      errorSound: value,
    );
  }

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
    bool isSeeding = false,
  }) async {
    if (!Platform.isWindows) return;
    if (!soundPolicy.showNotifications) return;
    final playSound = soundPolicy.shouldPlaySound(
      isError: isError,
      isSeeding: isSeeding,
    );
    try {
      await _windowChannel.invokeMethod('showTrayBalloon', {
        'title': title,
        'body': body,
        'isError': isError,
        'playSound': playSound,
      });
    } catch (_) {
      if (playSound) {
        try {
          await _windowChannel.invokeMethod('playAlertSound', {
            'isError': isError,
          });
        } catch (_) {}
      }
    }
  }
}
