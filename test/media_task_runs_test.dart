import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/download_launch_policy.dart';

void main() {
  test(
    'rapid pause, resume and delete serialize per task and keep partial bytes',
    () async {
      final dir = await Directory.systemTemp.createTemp('pak-stage-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/video.part');
      final runs = MediaTaskRuns();
      final close = Completer<void>();
      final worker = runs.serialize('task', () async {
        await file.writeAsString('A');
        await close.future;
      });
      var running = 0;
      final resumes = List.generate(
        10,
        (i) => runs.serialize('task', () async {
          expect(++running, 1);
          expect(await file.readAsString(), 'A' + 'B' * i);
          await file.writeAsString('B', mode: FileMode.append);
          running--;
        }),
      );
      await runs.serialize('other', () async => expect(running, 0));
      close.complete();
      await Future.wait([worker, ...resumes]);
      expect(await file.readAsString(), 'A' + 'B' * 10);
      await runs.serialize('task', () async {
        await file.delete();
      });
      expect(file.existsSync(), isFalse);
    },
  );
  test('old worker failure cannot block next attempt', () async {
    final runs = MediaTaskRuns();
    final fail = runs.serialize('a', () async => throw StateError('failed'));
    final resume = runs.serialize('a', () async {});
    await expectLater(fail, throwsStateError);
    await resume;
  });
}
