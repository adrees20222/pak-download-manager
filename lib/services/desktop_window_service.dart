import 'dart:io';

import 'package:flutter/services.dart';

import '../models/sound_policy.dart';

/// Manages native Windows OS notifications and alert sounds.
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
