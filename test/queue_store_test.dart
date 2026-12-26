import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/queue_store.dart';

void main() {
  test('recover a validated backup and block writes on double corruption', () async {
    final dir = await Directory.systemTemp.createTemp('queue_store');
    addTearDown(() => dir.delete(recursive:true));
    final file = File('${dir.path}/queue');
    final store = QueueStore();
    await store.commit(file,'{"items":[{"uiId":1}]}');
    await store.commit(file,'{"items":[]}');
    await file.writeAsString('{');
    expect((await store.load(file))!['items'],hasLength(1));
    expect(store.notice,isNotNull);
    await file.writeAsString('{');
    await File('${file.path}.bak').writeAsString('[]');
    await expectLater(store.load(file),throwsFormatException);
    await expectLater(store.commit(file,'{"items":[]}'),throwsStateError);
    expect(await file.readAsString(),'{');
  });

  test('bounds retained .corrupt diagnostic snapshots to at most 5 files', () async {
    final dir = await Directory.systemTemp.createTemp('queue_store_cap');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/queue');
    final store = QueueStore();
    await store.commit(file, '{"items":[{"uiId":1}]}');
    await store.commit(file, '{"items":[{"uiId":2}]}');

    for (var i = 0; i < 8; i++) {
      await file.writeAsString('{broken-$i');
      await Future<void>.delayed(const Duration(milliseconds: 2));
      final loaded = await store.load(file);
      expect(loaded!['items'], hasLength(1));
    }
    final corruptFiles = await dir
        .list()
        .where((e) => e.path.contains('.corrupt.'))
        .toList();
    expect(corruptFiles.length, lessThanOrEqualTo(5));
  });
}
