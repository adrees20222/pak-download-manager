import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/address_refresh_session.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/widgets/browser_tab_view.dart';

void main() {
  tearDown(() {
    AddressRefreshCoordinator.shared.cancelSession();
    BrowserTabView.platformSupportedOverrideForTest = null;
  });

  group('P2-A: 2-Slot Recovery Page Tracker', () {
    test('retains generator (slot 1) + earlier landing (slot 2) and never stores signed storage URLs', () {
      final slots = RecoveryPageSlots();
      // Listing -> File landing -> Generator -> Dead signed R2 storage URL
      slots.recordTopLevelNavigation('https://site.example.org/files/page/2');
      slots.recordTopLevelNavigation('https://site.example.org/item/ubuntu-24');
      slots.recordTopLevelNavigation(
        'https://dl.example.org/generate/abc123?token=SECRET_XYZ12345678901234567890',
      );
      // Signed cloud storage URL MUST NOT overwrite either slot!
      slots.recordTopLevelNavigation(
        'https://r2.storage.invalid/bucket/ubuntu.iso?X-Amz-Signature=DEAD999&X-Amz-Expires=21600',
      );

      final snap = slots.captureSynchronously();
      expect(snap.slot1, 'https://dl.example.org/generate/abc123');
      expect(snap.slot2, 'https://site.example.org/item/ubuntu-24');

      // Private mode persists zero recovery pages.
      final privSnap = slots.captureSynchronously(isPrivate: true);
      expect(privSnap.slot1, isNull);
      expect(privSnap.slot2, isNull);
    });
  });

  group('P2-A: AddressRefreshCoordinator Lifecycle & Isolation', () {
    DownloadItem makeHttpTask() => DownloadItem(
          uiId: 7,
          url: 'https://r2.invalid/ubuntu.iso?X-Amz-Signature=OLD',
          filename: 'ubuntu.iso',
          saveDir: 'C:/tmp',
          category: DownloadCategory.programs,
          downloadedBytes: 5 * 1024 * 1024 * 1024,
          totalBytes: 8 * 1024 * 1024 * 1024,
          status: DownloadItemStatus.paused,
          taskKind: TaskKind.http,
          sourcePageUrl: 'https://dl.example.org/generate/123',
          fallbackPageUrl: 'https://site.example.org/item/ubuntu',
          generation: 2,
          checkpointRevision: 14,
        );

    test('enforces eligibility, feature switch, tab scoping, double-click dedupe & invalidation', () {
      final item = makeHttpTask();
      expect(
        AddressRefreshCoordinator.isEligibleForRefresh(item, featureEnabled: true),
        isTrue,
      );
      expect(
        AddressRefreshCoordinator.isEligibleForRefresh(item, featureEnabled: false),
        isFalse,
      );

      final torrent = DownloadItem(
        uiId: 8,
        url: 'magnet:?xt=urn:btih:123',
        filename: 't',
        saveDir: 'C:/tmp',
        category: DownloadCategory.general,
        taskKind: TaskKind.torrent,
      );
      expect(
        AddressRefreshCoordinator.isEligibleForRefresh(torrent, featureEnabled: true),
        isFalse,
      );

      final coord = AddressRefreshCoordinator.shared;
      final session = coord.startSession(item);
      coord.bindRecoveryTab(session.sessionToken, 10);
      expect(session.matchesTab(10), isTrue);
      expect(session.matchesTab(99), isFalse);

      // Child tab opened from recovery tab is allowed; unrelated tabs stay ignored.
      coord.approveChildTab(session.sessionToken, 11);
      expect(session.matchesTab(11), isTrue);
      expect(session.matchesTab(12), isFalse);

      // First click begins verification; duplicate second click while verifying is rejected.
      final cand = CandidateCapture(
        sessionToken: session.sessionToken,
        tabId: 10,
        url: 'https://r2.invalid/ubuntu.iso?X-Amz-Signature=NEW',
      );
      expect(coord.beginVerifyingCandidate(cand), isTrue);
      expect(coord.beginVerifyingCandidate(cand), isFalse);

      // Generation bump invalidates session against current item.
      item.generation += 1;
      expect(coord.isSessionValid(session.sessionToken, currentItem: item), isFalse);
      item.generation -= 1;
      expect(coord.isSessionValid(session.sessionToken, currentItem: item), isTrue);

      // Closing recovery tab cancels session cleanly without mutating saved bytes.
      coord.onTabClosed(10);
      expect(coord.hasActiveSession, isFalse);
      expect(item.downloadedBytes, 5 * 1024 * 1024 * 1024);
    });

    test('scopes Referer safely across origins and blocks HTTPS-to-HTTP leak', () {
      expect(
        AddressRefreshCoordinator.scopeRefererForCandidate(
          'https://dl.example.org/gen/1?token=SECRET12345678901234567890',
          'https://dl.example.org/file/archive.zip',
        ),
        'https://dl.example.org/gen/1',
      );
      expect(
        AddressRefreshCoordinator.scopeRefererForCandidate(
          'https://dl.example.org/private/generator/999',
          'https://storage.othercdn.net/archive.zip',
        ),
        'https://dl.example.org/',
      );
      expect(
        AddressRefreshCoordinator.scopeRefererForCandidate(
          'https://dl.example.org/private/generator',
          'http://insecure.mirror.net/archive.zip',
        ),
        isNull,
      );
    });
  });

  group('P2-A: Browser Recovery Banner UI', () {
    testWidgets('renders compact Recovery Banner with fallback & cancel controls', (tester) async {
      BrowserTabView.platformSupportedOverrideForTest = true;
      final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
      final item = DownloadItem(
        uiId: 21,
        url: 'https://r2.invalid/iso.bin',
        filename: 'fedora.iso',
        saveDir: 'C:/tmp',
        category: DownloadCategory.programs,
        downloadedBytes: 5 * 1024 * 1024 * 1024,
        totalBytes: 8 * 1024 * 1024 * 1024,
        status: DownloadItemStatus.paused,
        taskKind: TaskKind.http,
        sourcePageUrl: 'https://dl.example.org/gen/fedora',
        fallbackPageUrl: 'https://site.example.org/releases/fedora',
      );

      final coord = AddressRefreshCoordinator.shared;
      final session = coord.startSession(item);
      // Pre-bind to tab 1 (Browser Home tab when initialUrl is empty, avoiding WebView creation in widget test!)
      coord.bindRecoveryTab(session.sessionToken, 1);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserTabView(
              controller: ctrl,
              onPasteRecoveryUrl: (_) async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('fedora.iso'), findsOneWidget);
      expect(find.textContaining('5.00 GB saved'), findsOneWidget);
      expect(find.text('Try earlier page'), findsOneWidget);
      expect(find.text('Paste address'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(coord.hasActiveSession, isFalse);
      expect(find.text('Try earlier page'), findsNothing);
    });
  });
}
