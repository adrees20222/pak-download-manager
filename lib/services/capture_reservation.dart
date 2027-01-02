import 'dart:convert';
import 'dart:io';

import 'app_profile.dart';

/// Short-lived crash recovery for plain HTTP GETs only. Never persist
/// authorization, headers, referring pages, signed queries or URL fragments.
class CaptureReservation {
  static bool _validId(String id) =>
      RegExp(r'^[a-zA-Z0-9_-]{12,80}$').hasMatch(id);
  static Future<Directory> _directory() async {
    final root = await AppProfile.supportDirectory();
    return Directory(
      '${root.path}${Platform.pathSeparator}capture_pending',
    ).create(recursive: true);
  }

  static Future<bool> prepare(String id, Map<String, dynamic> body) async {
    final uri = Uri.tryParse(body['url']?.toString() ?? '');
    if (!_validId(id) ||
        uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.userInfo.isNotEmpty ||
        uri.host.isEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        body['method'] != 'GET')
      return false;
    final root = await _directory();
    final now = DateTime.now();
    var count = 0;
    await for (final file in root.list(followLinks: false)) {
      if (file is! File || !file.path.endsWith('.json')) continue;
      if (now.difference(await file.lastModified()) >
          const Duration(minutes: 3)) {
        await file.delete();
      } else {
        count++;
      }
    }
    if (count >= 128) return false;
    final out = File('${root.path}${Platform.pathSeparator}$id.json');
    await out.create(exclusive: true);
    await out.writeAsString(
      jsonEncode({
        'url': uri.toString(),
        'kind': body['kind'] == 'torrent' ? 'torrent' : 'download',
        'filename': uri.pathSegments.isEmpty
            ? ''
            : uri.pathSegments.last.replaceAll(
                RegExp(r'[/\\:*?"<>|\x00-\x1f]'),
                '_',
              ),
        'fileSize': body['fileSize'],
        'expiresAt': now.millisecondsSinceEpoch + 90000,
        'source': 'auto_capture',
      }),
      flush: true,
    );
    return true;
  }

  static Future<Map<String, dynamic>?> read(String id) async {
    if (!_validId(id)) return null;
    final root = await _directory();
    final file = File('${root.path}${Platform.pathSeparator}$id.json');
    if (!await file.exists()) return null;
    final record =
        jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if ((record['expiresAt'] as int) <= DateTime.now().millisecondsSinceEpoch) {
      await file.delete();
      return null;
    }
    return record;
  }

  static Future<void> discard(String id) async {
    if (!_validId(id)) return;
    try {
      final root = await _directory();
      await File('${root.path}${Platform.pathSeparator}$id.json').delete();
    } catch (_) {}
  }
}
