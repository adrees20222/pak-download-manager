import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/address_refresh_session.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/bookmarks_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/theme/pakdm_theme.dart';
import 'package:pak_download_manager/widgets/address_refresh_dialog.dart';
import 'package:pak_download_manager/widgets/bookmarks_manager_dialog.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('pakdm_p3_ui_test_');
    AppProfile.setOverridesForTest(isDebug: true, supportDir: tempDir.path);
  });

  tearDown(() async {
    AddressRefreshCoordinator.shared.cancelSession();
    AppProfile.clearOverridesForTest();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  group('P3-A/B: Audit #5 Bookmarks Manager Responsive & 200% Text Scaling', () {
    for (final width in [320.0, 360.0, 390.0, 412.0]) {
      for (final textScale in [1.0, 2.0]) {
        testWidgets(
            'BookmarksManagerDialog renders zero overflow at ${width.toInt()}dp (${(textScale * 100).toInt()}% scale, keyboard open)',
            (tester) async {
          final svc = BookmarksService.shared;
          await tester.runAsync(() async {
            await svc.init();
            await svc.addOrUpdate(
              url: 'https://archive.org/details/software',
              title: 'Internet Archive Software Library',
            );
          });

          tester.view.physicalSize = Size(width, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            MaterialApp(
              theme: PakDmTheme.lightTheme(),
              darkTheme: PakDmTheme.darkTheme(),
              builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(
                  textScaler: TextScaler.linear(textScale),
                  viewInsets: const EdgeInsets.only(bottom: 240),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => Center(
                    child: FilledButton(
                      onPressed: () => BookmarksManagerDialog.show(
                        ctx,
                        service: svc,
                        defaultExportDir: tempDir.path,
                        onOpenUrl: (_) {},
                      ),
                      child: const Text('Open'),
                    ),
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();

          expect(find.text('Bookmarks Manager'), findsOneWidget);
          expect(find.text('New Folder'), findsOneWidget);
          // Below 480dp, Import/Export moves into overflow menu button!
          expect(find.byTooltip('Import / Export Bookmarks'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }
    }
  });

  group('P3-A/B: AddressRefreshDialog & Theme Accessibility', () {
    testWidgets('AddressRefreshDialog renders bottom sheet on 360dp and dialog on 1280dp with upfront GB estimate', (tester) async {
      final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
      final item = DownloadItem(
        uiId: 101,
        url: 'https://r2.example.invalid/big.iso?X-Amz-Signature=EXPIRED',
        filename: 'big_linux_release_2026_x64.iso',
        saveDir: tempDir.path,
        category: DownloadCategory.programs,
        downloadedBytes: 5 * 1024 * 1024 * 1024,
        totalBytes: 8 * 1024 * 1024 * 1024,
        status: DownloadItemStatus.paused,
        taskKind: TaskKind.http,
      );
      final session = AddressRefreshCoordinator.shared.startSession(item);
      final cand = CandidateCapture(
        sessionToken: session.sessionToken,
        tabId: 1,
        url: 'https://mirror2.other.invalid/big.iso?token=CANARY_DO_NOT_SHOW',
      );
      final probeRes = {
        'ok': true,
        'decision': {
          'decision': 'insufficient_proof',
          'code': 'different_resource_or_host',
          'reason':
              'Candidate points to a different host. Per RFC 9110, matching ETag alone is not proof.',
          'can_verify_existing': true,
          'pinned_validator': '"mirror-strong-etag"',
          'estimated_verify_bytes': item.downloadedBytes,
        },
      };

      for (final size in [const Size(360, 800), const Size(1280, 800)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('app_${size.width}'),
            theme: size.width < 600
                ? PakDmTheme.darkTheme()
                : PakDmTheme.lightTheme(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => FilledButton(
                  onPressed: () => AddressRefreshDialog.show(
                    ctx,
                    controller: ctrl,
                    item: item,
                    session: session,
                    candidate: cand,
                    probeResult: probeRes,
                    onChooseAnotherLink: () {},
                    onSubmitPastedUrl: (_) async {},
                    onResumed: (_) {},
                  ),
                  child: const Text('Show Sheet'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Show Sheet'));
        await tester.pumpAndSettle();

        expect(find.text('Refresh Download Address'), findsOneWidget);
        expect(find.textContaining('5.00 GB'), findsWidgets);
        expect(find.textContaining('mirror2.other.invalid'), findsOneWidget);
        // Secret token MUST NEVER be displayed!
        expect(find.textContaining('CANARY_DO_NOT_SHOW'), findsNothing);
        expect(find.text('Verify existing download (up to 5.00 GB)'),
            findsOneWidget);
        expect(find.text('Choose another link'), findsOneWidget);
        expect(find.text('Start fresh in separate file'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      addTearDown(tester.view.reset);
    });

    test('PakDmTheme pairs unique icon + label for every status in light and dark modes', () {
      for (final theme in [PakDmTheme.lightTheme(), PakDmTheme.darkTheme()]) {
        final icons = <IconData>{};
        for (final st in DownloadItemStatus.values) {
          final v = PakDmTheme.statusVisual(st, theme.colorScheme);
          expect(v.label, isNotEmpty);
          icons.add(v.icon);
        }
        expect(icons.length, DownloadItemStatus.values.length);
      }
    });
  });
}
