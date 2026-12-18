import 'dart:io';

/// Manages launching Pak Download Manager automatically on system boot.
class AutostartService {
  static const String _regKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String _valueName = 'PakDownloadManager';

  static Future<bool> isEnabled() async {
    if (!Platform.isWindows) return false;
    try {
      final res = await Process.run(
        'reg',
        ['query', _regKey, '/v', _valueName],
        runInShell: false,
      );
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> setEnabled(bool enable) async {
    if (!Platform.isWindows) return false;
    try {
      if (enable) {
        final exe = Platform.resolvedExecutable;
        final res = await Process.run(
          'reg',
          [
            'add',
            _regKey,
            '/v',
            _valueName,
            '/t',
            'REG_SZ',
            '/d',
            '"$exe" --minimized',
            '/f',
          ],
          runInShell: false,
        );
        return res.exitCode == 0;
      } else {
        final res = await Process.run(
          'reg',
          ['delete', _regKey, '/v', _valueName, '/f'],
          runInShell: false,
        );
        return res.exitCode == 0;
      }
    } catch (_) {
      return false;
    }
  }
}
