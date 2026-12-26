import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/bookmarks_service.dart';
import 'package:pak_download_manager/widgets/bookmarks_manager_dialog.dart';

void main() {
  testWidgets('Edit title, save while focused, reopen and cancel on mobile', (
    t,
  ) async {
    final dir = await t.runAsync(
      () => Directory.systemTemp.createTemp('rename'),
    );
    AppProfile.setOverridesForTest(supportDir: dir!.path, configDir: dir.path);
    addTearDown(() async {
      AppProfile.clearOverridesForTest();
      await dir.delete(recursive: true);
    });
    final service = BookmarksService();
    const url = 'https://bookmark.example/page';
    await t.runAsync(() async {
      await service.init();
      await service.addOrUpdate(url: url, title: 'Old');
    });
    await t.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BookmarksManagerDialog(
            service: service,
            defaultExportDir: dir.path,
            onOpenUrl: (_) {},
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).first, 'bookmark.example');
    await t.pumpAndSettle();
    var saved = false;
    service.addListener(() => saved = true);
    for (final save in [true, false]) {
      await t.tap(find.byTooltip('Edit').first);
      await t.pumpAndSettle();
      await t.enterText(
        find.byType(TextField).last,
        save ? 'New title' : 'Discard',
      );
      await t.tap(find.text(save ? 'Save' : 'Cancel'));
      await t.pumpAndSettle();
      for (var i = 0; i < 50 && !saved; i++) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await t.pump();
      }
      expect(saved, isTrue);
      expect(t.takeException(), isNull);
      expect(service.findByUrl(url)?.title, 'New title');
    }
    await t.runAsync(() async {
      final reloaded = BookmarksService();
      await reloaded.init();
      expect(reloaded.findByUrl(url)?.title, 'New title');
    });
  });
}
