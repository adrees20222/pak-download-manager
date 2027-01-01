import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/widgets/add_download_dialog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
      'INVARIANT #09: AddDownloadDialog disables autofocus when URL is prefilled and collapses Advanced options',
      (tester) async {
    final controller = DownloadController();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () {
                AddDownloadDialog.show(
                  ctx,
                  controller,
                  initialUrl: 'https://example.org/file.zip',
                  initialFilename: 'file.zip',
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    // URL field must NOT autofocus when prefilled (prevents soft keyboard popup on Android Share)
    final urlField = tester.widget<TextField>(find.byType(TextField).first);
    expect(urlField.autofocus, isFalse);

    // Advanced options (Connections, SHA-256) are tucked inside ExpansionTile
    expect(find.textContaining('Advanced options'), findsOneWidget);
    expect(find.text('Expected SHA-256 (optional)'), findsNothing);

    // Expanding reveals Connections and SHA-256
    await tester.tap(find.textContaining('Advanced options'));
    await tester.pumpAndSettle();
    expect(find.text('Expected SHA-256 (optional)'), findsOneWidget);

    controller.dispose();
  });

  testWidgets(
      'INVARIANT #09: AddDownloadDialog enables autofocus when opened manually with empty URL',
      (tester) async {
    final controller = DownloadController();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () {
                AddDownloadDialog.show(ctx, controller);
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    final urlField = tester.widget<TextField>(find.byType(TextField).first);
    expect(urlField.autofocus, isTrue);

    controller.dispose();
  });
}
