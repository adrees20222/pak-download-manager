import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/win_lifecycle_tracer.dart';

void main() {
  test('WinLifecycleTracer maintains bounded 200-entry ring buffer', () {
    for (var i = 0; i < 250; i++) {
      WinLifecycleTracer.shared.record('stress', 'step-$i');
    }
    final snap = WinLifecycleTracer.shared.snapshot();
    expect(snap.length, 200);
    expect(snap.first, contains('step-50'));
    expect(snap.last, contains('step-249'));
  });

  testWidgets('W1/W2 regression: rapid expand/reparent/semantics updates (35 reps)', (tester) async {
    final handle = tester.ensureSemantics();
    try {

    var expandedIdx = -1;
    var tick = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: Column(
              children: [
                TextButton(
                  onPressed: () => setState(() {
                    tick++;
                    expandedIdx = (expandedIdx + 1) % 3;
                  }),
                  child: const Text('Cycle'),
                ),
                Expanded(
                  child: ListView.builder(
                    itemCount: 3,
                    itemBuilder: (_, idx) => Semantics(
                      container: true,
                      label: 'Download item $idx tick $tick',
                      child: Card(
                        child: Column(
                          children: [
                            ListTile(
                              title: Text('file_$idx.bin'),
                              subtitle: LinearProgressIndicator(
                                value: ((tick % 10) + 1) / 10.0,
                              ),
                            ),
                            if (expandedIdx == idx)
                              Row(
                                children: [
                                  TextButton(
                                    onPressed: () {},
                                    child: const Text('Remove from list'),
                                  ),
                                  TextButton(
                                    onPressed: () {},
                                    child: const Text('Delete file'),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

      for (var rep = 0; rep < 35; rep++) {
        await tester.tap(find.text('Cycle'));
        await tester.pump();
      }
      expect(tester.takeException(), isNull);
    } finally {
      handle.dispose();
    }
  });
}
