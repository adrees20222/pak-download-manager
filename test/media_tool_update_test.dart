import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:pak_download_manager/services/media_tool_update.dart';

void main() {
  test('upstream signed binary checksum and altered manifest', () {
    final sums = base64Decode(
      File(
        'test/fixtures/yt-dlp-2026.12.12-SHA2-256SUMS.b64',
      ).readAsStringSync().trim(),
    );
    final sig = base64Decode(
      File(
        'test/fixtures/yt-dlp-2026.12.12-SHA2-256SUMS.sig.b64',
      ).readAsStringSync().trim(),
    );
    expect(
      verifiedToolDigest(sums, sig),
      '4ecf269cf8d492df9a1e5c8b52658a2b531bb18cb7739045229707fa3d8c76b6',
    );
    sums[0] ^= 1;
    expect(() => verifiedToolDigest(sums, sig), throwsA(anything));
  });
  test(
    'invalid download and failed launch retain the working executable',
    () async {
      final dir = await Directory.systemTemp.createTemp('pak-update-');
      addTearDown(() => dir.delete(recursive: true));
      final old = await File('${dir.path}/current').writeAsString('old');
      final next = await File('${dir.path}/new').writeAsString('new');
      final hash = sha256.convert(utf8.encode('new')).toString();
      await expectLater(
        MediaToolUpdate.activate(next, old, 'bad', (_) async => true),
        throwsFormatException,
      );
      await expectLater(
        MediaToolUpdate.activate(next, old, hash, (_) async => false),
        throwsStateError,
      );
      expect(await old.readAsString(), 'old');
      await MediaToolUpdate.activate(next, old, hash, (_) async => true);
      expect(await old.readAsString(), 'new');
      expect(await File('${old.path}.previous').readAsString(), 'old');
    },
  );
}
