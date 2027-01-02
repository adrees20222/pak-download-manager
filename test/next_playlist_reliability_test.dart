import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/models/playlist_session.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_retry_policy.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('KI-01 classification keeps storage, access and network distinct', () {
    expect(MediaFailure.parse('sign in to confirm you are not a bot'), MediaFailure.verification);
    expect(MediaFailure.parse('login required'), MediaFailure.signIn);
    expect(MediaFailure.parse('No space left on device'), MediaFailure.storage);
    expect(MediaFailure.parse('403 Forbidden').needsUser, isFalse);
    expect(MediaFailure.parse('cookie database locked').needsUser, isTrue);
  });

  test('retry budget and explicit access failures', () {
    expect(
      MediaFailure.parse('ERROR: Could not copy Chrome cookie database'),
      MediaFailure.session,
    );
    expect(MediaFailure.parse('HTTP Error 403: Forbidden').retry(0), false);
    expect(
      MediaFailure.parse("Sign in to confirm you're not a bot").retry(0),
      false,
    );
    expect(MediaFailure.parse('video unavailable').retry(0), false);
    expect(MediaFailure.expired.retry(1), false);
    expect(MediaFailure.network.retry(1), true);
    expect(MediaFailure.network.retry(2), false);
    expect(
      MediaFailure.session.describe(MediaFailure.forbidden),
      contains('403'),
    );
  });
  test('429 cooldown and repeated errors respect host boundaries', () {
    final state = MediaBackoff();
    final start = DateTime.utc(2026);
    const a = 'https://example.org/a';
    state.failed(a, MediaFailure.limit, 'Retry-After: 80', start);
    expect(state.waiting(a, start.add(const Duration(seconds: 79))), true);
    expect(state.waiting('https://other.org', start), false);
    expect(state.waiting(a, start.add(const Duration(seconds: 80))), false);
    for (var i = 0; i < 3; i++) {
      state.failed(a, MediaFailure.forbidden, '', start);
    }
    expect(state.waiting(a, start), true);
  });
  test('720p cannot silently turn into 1080p on resume', () {
    final item = DownloadItem(
      uiId: 1,
      url: 'https://example.org',
      filename: 'a.mp4',
      saveDir: '.',
      category: DownloadCategory.video,
      ytDlpFormat: 'bestvideo[height<=720]+bestaudio/best[height<=720]',
    );
    MediaFormatOption option(int h) => MediaFormatOption(
      label: '${h}p',
      extension: 'mp4',
      directUrl: 'https://example.org/$h.mp4',
    );
    final formats = [option(1080), option(360), option(480)];
    expect(
      DownloadController.selectMatchingMediaFormat(item, formats)?.label,
      '480p',
    );
    expect(
      DownloadController.selectMatchingMediaFormat(item, [formats.first]),
      isNull,
    );
    expect(MediaService.atOrBelowHeight(formats, 720)?.label, '480p');
    expect(MediaService.atOrBelowHeight([formats.first], 720), isNull);
  });
  test(
    '55 entries, 50 saved, 5 rejected, restart with repeated URLs, retry once',
    () async {
      final tmp = await Directory.systemTemp.createTemp('pak-queue-');
      AppProfile.setOverridesForTest(
        profile: AppRunProfile.debug,
        supportDir: tmp.path,
        configDir: tmp.path,
      );
      final entries = List.generate(
        55,
        (i) => PlaylistSessionItem(
          index: i + 1,
          title: 'Clip',
          url: 'https://example.org/same',
          identity: PlaylistItemIdentity(
            sourcePlatform: 'test',
            playlistId: 'p',
            sourceVideoId: 'v',
            playlistItemId: '$i',
            formatProfile: '720',
          ),
        ),
      );
      final session = PlaylistSession(
        sessionId: generateTaskUuid(),
        playlistId: 'p',
        playlistUrl: 'https://example.org/list',
        title: 'Test',
        items: entries,
      );
      final restored = PlaylistSession.fromJsonSafe(session.toJson())!;
      final keys = restored.items.map(restored.queueKey).toSet();
      expect(keys.length, 55);
      expect(keys.contains(session.queueKey(entries.first)), true);
      expect(
        keys.contains(
          session.copyWith(videoQuality: '480').queueKey(entries.first),
        ),
        false,
      );
      DownloadController controller() =>
          DownloadController(ffi: PakEngineFfi.unavailable())
            ..defaultSaveDir = tmp.path;
      var ctrl = controller();
      addTearDown(() async {
        ctrl.dispose();
        AppProfile.clearOverridesForTest();
        await tmp.delete(recursive: true);
      });
      await ctrl.init();
      final batch = entries
          .map(
            (e) => <String, dynamic>{
              'filename': '${e.index}.mp4',
              'url': e.url,
              'playlistEntryKey': session.queueKey(e),
            },
          )
          .toList();
      final failed = batch.map((e) => Map<String, dynamic>.from(e)).toList();
      for (final row in failed.skip(50)) {
        row['url'] = '';
      }
      final first = await ctrl.addDownloadsBatchDurable(
        entries: failed,
        saveDir: tmp.path,
        startPaused: true,
      );
      expect(first.acceptedIds.length, 50);
      expect(first.failedIndices, [50, 51, 52, 53, 54]);
      await ctrl.flushStateNow();
      ctrl.dispose();
      ctrl = controller();
      await ctrl.init();
      expect(ctrl.items.length, 50);
      final result = await ctrl.addDownloadsBatchDurable(
        entries: batch,
        saveDir: tmp.path,
        startPaused: true,
      );
      expect(result.acceptedIds.toSet().length, 55);
      expect(ctrl.items.length, 55);
      await ctrl.addDownloadsBatchDurable(
        entries: batch,
        saveDir: tmp.path,
        startPaused: true,
      );
      expect(ctrl.items.length, 55);
    },
  );
}
