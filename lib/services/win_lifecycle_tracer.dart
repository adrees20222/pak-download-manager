import 'dart:collection';
import 'dart:io';

import 'package:pak_download_manager/services/app_profile.dart';

/// Bounded in-memory ring buffer of Windows UI, window, tray, popup, and
/// WebView2 lifecycle transitions for crash/repro diagnostics (W1/W2).
class WinLifecycleTracer {
  WinLifecycleTracer._();
  static final WinLifecycleTracer shared = WinLifecycleTracer._();

  static const int _maxEntries = 200;
  final ListQueue<String> _ring = ListQueue<String>(_maxEntries);

  void record(String category, String detail) {
    final ts = DateTime.now().toIso8601String();
    final safeDetail = detail.length > 240 ? detail.substring(0, 240) : detail;
    if (_ring.length >= _maxEntries) {
      _ring.removeFirst();
    }
    _ring.addLast('$ts [$category] $safeDetail');
  }

  List<String> snapshot() => List<String>.unmodifiable(_ring);

  Future<void> flushToDebugLog() async {
    if (!AppProfile.isIsolatedTestProfile) return;
    try {
      final dir = await AppProfile.supportDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}win_lifecycle_trace.log');
      await f.writeAsString('${_ring.join('\n')}\n', flush: true);
    } catch (_) {}
  }
}
