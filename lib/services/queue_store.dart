import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

/// Only the serialized controller writer may commit to this store.
class QueueStore {
  bool blocked = false;
  String? notice;

  static Map<String, dynamic> validate(String text) {
    final value = jsonDecode(text);
    if (value is! Map<String, dynamic> ||
        (value['schemaVersion'] ?? 1) is! int ||
        (value['schemaVersion'] ?? 1) > 2 ||
        value['items'] is! List ||
        (value['items'] as List).any((e) => e is! Map<String, dynamic>) ||
        (value.containsKey('legacyVaultItems') &&
            value['legacyVaultItems'] is! List)) {
      throw const FormatException('Invalid queue');
    }
    return value;
  }

  static Future<void> replace(File staged, String path) async {
    for (var attempt = 0;; attempt++) {
      try {
        await staged.rename(path);
        return;
      } on FileSystemException {
        if (attempt == 2) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }
  }

  static Future<void> _stage(File target, String text) async {
    final temp = File('${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
    await temp.create(exclusive: true);
    try {
      await temp.writeAsString(text, flush: true);
      if (await temp.readAsString() != text) {
        throw const FormatException('Incomplete queue write');
      }
      await replace(temp, target.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<Map<String, dynamic>?> load(File file) async {
    final backup = File('${file.path}.bak');
    if (!await file.exists() && !await backup.exists()) return null;
    blocked = true;
    try {
      final value = validate(await file.readAsString());
      blocked = false;
      return value;
    } catch (_) {
      final text = await backup.readAsString();
      final value = validate(text);
      if (await file.exists()) {
        await file.copy('${file.path}.corrupt.${DateTime.now().microsecondsSinceEpoch}');
        await _pruneCorruptDiagnostics(file);
      }
      await _stage(file, text);
      notice = 'Recovered download history from backup.';
      blocked = false;
      return value;
    }
  }

  static Future<void> _pruneCorruptDiagnostics(File primary, {int keep = 5}) async {
    try {
      final base = '${primary.uri.pathSegments.last}.corrupt.';
      final found = <File>[];
      await for (final entity in primary.parent.list(followLinks: false)) {
        if (entity is File && entity.uri.pathSegments.last.startsWith(base)) {
          found.add(entity);
        }
      }
      if (found.length <= keep) return;
      found.sort((a, b) => a.path.compareTo(b.path));
      for (final stale in found.take(found.length - keep)) {
        try {
          await stale.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> commit(File file, String text) async {
    if (blocked) throw StateError('Queue needs recovery');
    await file.parent.create(recursive: true);
    if (await file.exists()) {
      final prior = await file.readAsString();
      if (prior.length > 65536) {
        await Isolate.run(() { validate(prior); });
      } else {
        validate(prior);
      }
      await _stage(File('${file.path}.bak'), prior);
    }
    await _stage(file, text);
  }
}
