import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/playlist_session.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/popup_window_app.dart';

void main() {
  group('Phase 4 (#03): Playlist availability states', () {
    test('preserves loginRequired, metadataFailed, unknown and confirmed blocked separately', () {
      expect(PlaylistAvailabilityState.available.isBlocked, isFalse);
      expect(PlaylistAvailabilityState.unknown.isBlocked, isFalse);
      expect(PlaylistAvailabilityState.unknown.isConfirmedBlocked, isFalse);

      expect(PlaylistAvailabilityState.privateVideo.isConfirmedBlocked, isTrue);
      expect(PlaylistAvailabilityState.deletedVideo.isConfirmedBlocked, isTrue);
      expect(PlaylistAvailabilityState.blockedOrDrm.isConfirmedBlocked, isTrue);
      expect(PlaylistAvailabilityState.unavailable.isConfirmedBlocked, isTrue);

      expect(PlaylistAvailabilityState.loginRequired.isConfirmedBlocked, isFalse);
      expect(PlaylistAvailabilityState.loginRequired.isBlocked, isTrue);
      expect(PlaylistAvailabilityState.loginRequired.badgeLabel, 'Sign-in Required');

      expect(PlaylistAvailabilityState.metadataFailed.isConfirmedBlocked, isFalse);
      expect(PlaylistAvailabilityState.metadataFailed.isBlocked, isTrue);
      expect(PlaylistAvailabilityState.metadataFailed.badgeLabel, 'Check Failed');

      expect(
        PlaylistAvailabilityExt.fromError('Sign-in required for age-restricted video'),
        PlaylistAvailabilityState.loginRequired,
      );
      expect(
        PlaylistAvailabilityExt.fromError('Unknown'),
        PlaylistAvailabilityState.unknown,
      );
    });
  });

  group('Phase 4 (#11): Bare social homepage/feed guidance', () {
    test('rejects bare social homepages and feed roots', () {
      for (final url in [
        'https://www.facebook.com/',
        'https://m.facebook.com/watch/',
        'https://www.facebook.com/reels',
        'https://www.instagram.com/',
        'https://www.instagram.com/reels/',
        'https://x.com/home',
        'https://twitter.com/',
        'https://www.tiktok.com/foryou',
        'https://www.reddit.com/',
        'https://www.reddit.com/r/flutter',
        'https://www.youtube.com/',
        'https://www.youtube.com/shorts/',
      ]) {
        expect(
          MediaService.bareSocialFeedGuidance(url),
          isNotNull,
          reason: 'Expected bare feed guidance for $url',
        );
      }
    });

    test('allows direct video, Reel, post, playlist and file URLs', () {
      for (final url in [
        'https://www.facebook.com/reel/1234567890',
        'https://www.facebook.com/watch/?v=1234567890',
        'https://www.facebook.com/user/videos/987654321',
        'https://www.instagram.com/reel/Cxyz123/',
        'https://www.instagram.com/p/Cxyz123/',
        'https://x.com/user/status/1234567890123',
        'https://www.tiktok.com/@creator/video/7123456789',
        'https://www.reddit.com/r/flutter/comments/abc123/demo/',
        'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
        'https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL1234567890',
        'https://www.youtube.com/playlist?list=PL1234567890',
        'https://example.com/archive.zip',
      ]) {
        expect(
          MediaService.bareSocialFeedGuidance(url),
          isNull,
          reason: 'Expected $url to be allowed',
        );
      }
    });

    testWidgets('PopupWindowApp shows bare feed guidance instead of login error', (tester) async {
      await tester.pumpWidget(
        PopupWindowApp(
          windowController: null,
          payload: const {
            'kind': 'media',
            'url': 'https://www.facebook.com/',
            'captureId': 'cap-feed-1',
          },
          ipcTransportForTest: (_, _, _) async => (statusCode: 200, body: {'ok': true}),
          onCloseForTest: () {},
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('homepage or feed link'), findsOneWidget);
      expect(find.textContaining('age verification'), findsNothing);
    });
  });

  group('Phase 4 (#04): Standalone popup routes full playlists to Playlist Downloader', () {
    testWidgets('full YouTube playlist shows Open in Playlist Downloader and sends open_playlist', (tester) async {
      final calls = <(String, String, Map<String, dynamic>?)>[];
      var closed = false;

      await tester.pumpWidget(
        PopupWindowApp(
          windowController: null,
          payload: const {
            'kind': 'media',
            'url': 'https://www.youtube.com/playlist?list=PL1234567890ABCDEF',
            'captureId': 'cap-pl-1',
          },
          ipcTransportForTest: (method, path, body) async {
            calls.add((method, path, body));
            return (statusCode: 200, body: {'ok': true});
          },
          onCloseForTest: () => closed = true,
        ),
      );
      await tester.pumpAndSettle();

      final openBtn = find.text('Open in Playlist Downloader');
      expect(openBtn, findsOneWidget);

      await tester.tap(openBtn);
      await tester.pumpAndSettle();

      expect(closed, isTrue);
      expect(calls, hasLength(1));
      expect(calls.first.$2, '/action');
      expect(calls.first.$3?['action'], 'open_playlist');
      expect(calls.first.$3?['captureId'], 'cap-pl-1');
      expect(
        calls.first.$3?['url'].toString(),
        contains('list=PL1234567890ABCDEF'),
      );
    });
  });
}
