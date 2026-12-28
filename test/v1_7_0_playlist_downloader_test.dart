import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/playlist_session.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/widgets/playlist_downloader_page.dart';

void main() {
  test('1 & 2. 50+ item playlist chunks cleanly and persists durably in batch', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_pl_50_');
    addTearDown(() async {
      AppProfile.clearOverridesForTest();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.defaultSaveDir = tmp.path;

    final entries = List.generate(
      60,
      (i) => {
        'url': 'https://www.youtube.com/watch?v=vid_${i.toString().padLeft(3, '0')}',
        'filename': '${(i + 1).toString().padLeft(2, '0')} - Track $i.m4a',
        'videoId': 'vid_${i.toString().padLeft(3, '0')}',
        'audioOnly': true,
      },
    );
    final chunks = PlaylistSession.chunkItems(entries, chunkSize: 25);
    expect(chunks.length, equals(3));

    var accepted = 0;
    for (var c = 0; c < chunks.length; c++) {
      final res = await ctrl.addDownloadsBatchDurable(
        batchKey: 'pl_batch_$c',
        entries: chunks[c],
        startPaused: true,
      );
      accepted += res.acceptedIds.length;
    }
    expect(accepted, equals(60));
    expect(ctrl.items.length, equals(60));
    ctrl.dispose();
  });

  test('9. Playlist Pro flags (subtitles, audio tags, MP3, parallel) persist onto DownloadItem', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_pl_flags_');
    addTearDown(() async {
      AppProfile.clearOverridesForTest();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    AppProfile.setOverridesForTest(
      profile: AppRunProfile.debug,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    ctrl.defaultSaveDir = tmp.path;

    final res = await ctrl.addDownloadsBatchDurable(
      batchKey: 'pl_flags_1',
      maxParallelOverride: 2,
      startPaused: true,
      entries: [
        {
          'url': 'https://www.youtube.com/watch?v=flag1',
          'filename': '01 - Test.mp3',
          'videoId': 'flag1',
          'playlistId': 'PLFLAGS',
          'playlistTitle': 'Flags Playlist',
          'embedSubtitles': true,
          'embedAudioTags': true,
          'convertToMp3': true,
        },
      ],
    );
    expect(res.ok, isTrue);
    expect(ctrl.maxParallelDownloads, equals(2));
    final item = ctrl.findByUiId(res.acceptedIds.first)!;
    expect(item.embedSubtitles, isTrue);
    expect(item.embedAudioTags, isTrue);
    expect(item.convertToMp3, isTrue);
    expect(item.playlistId, equals('PLFLAGS'));
    ctrl.dispose();
  });

  test('3. Availability maps private, deleted, blocked/DRM, and metadata failures', () {
    expect(
      PlaylistAvailabilityExt.fromError('Private video'),
      PlaylistAvailabilityState.privateVideo,
    );
    expect(
      PlaylistAvailabilityExt.fromError('Video removed by uploader'),
      PlaylistAvailabilityState.deletedVideo,
    );
    expect(
      PlaylistAvailabilityExt.fromError('DRM protected stream'),
      PlaylistAvailabilityState.blockedOrDrm,
    );
    expect(
      PlaylistAvailabilityExt.fromError('Network timeout fetching metadata'),
      PlaylistAvailabilityState.metadataFailed,
    );
  });

  test('4. 5-part PlaylistItemIdentity distinguishes format profiles', () {
    const a = PlaylistItemIdentity(
      sourcePlatform: 'youtube',
      playlistId: 'PL123',
      sourceVideoId: 'abc',
      playlistItemId: '1',
      formatProfile: 'mp4_1080',
    );
    const b = PlaylistItemIdentity(
      sourcePlatform: 'youtube',
      playlistId: 'PL123',
      sourceVideoId: 'abc',
      playlistItemId: '1',
      formatProfile: 'm4a',
    );
    expect(a.key, isNot(equals(b.key)));
  });

  test('5 & 6. PlaylistSession persists and restores across app restart', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_pl_sess_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final file = File('${tmp.path}${Platform.pathSeparator}playlist_session.json');
    const session = PlaylistSession(
      playlistUrl: 'https://www.youtube.com/playlist?list=PLXYZ',
      playlistId: 'PLXYZ',
      title: 'My Study Playlist',
      isAudioMode: true,
      audioFormat: 'm4a',
      items: [
        PlaylistSessionItem(
          index: 1,
          title: 'Lecture 1',
          url: 'https://www.youtube.com/watch?v=lec1',
          durationSeconds: 325,
          identity: PlaylistItemIdentity(
            sourcePlatform: 'youtube',
            playlistId: 'PLXYZ',
            sourceVideoId: 'lec1',
            playlistItemId: '1',
            formatProfile: 'm4a',
          ),
        ),
      ],
    );

    await session.saveToFile(file);
    final restored = await PlaylistSession.loadFromFile(file);
    expect(restored, isNotNull);
    expect(restored!.title, equals('My Study Playlist'));
    expect(restored.isAudioMode, isTrue);
    expect(restored.audioFormat, equals('m4a'));
    expect(restored.items.length, equals(1));
    expect(restored.items.first.durationSeconds, equals(325));
  });

  test('7. Output validation checks MP4/M4A ftyp and MP3 headers', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_pl_val_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    final validMp4 = File('${tmp.path}${Platform.pathSeparator}ok.mp4');
    await validMp4.writeAsBytes([
      0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, // ftyp
      ...List.filled(40, 1),
    ]);
    expect(await PlaylistSession.validateOutputMediaFile(validMp4.path), isTrue);

    final validMp3 = File('${tmp.path}${Platform.pathSeparator}ok.mp3');
    await validMp3.writeAsBytes([
      0x49, 0x44, 0x33, 3, 0, // ID3
      ...List.filled(40, 2),
    ]);
    expect(await PlaylistSession.validateOutputMediaFile(validMp3.path), isTrue);

    final badFile = File('${tmp.path}${Platform.pathSeparator}bad.mp4');
    await badFile.writeAsBytes(List.filled(64, 0x47)); // raw TS bytes
    expect(await PlaylistSession.validateOutputMediaFile(badFile.path), isFalse);
  });

  testWidgets('8. PlaylistDownloaderPage renders cleanly without Standard/Pro toggle',
      (tester) async {
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    await tester.pumpWidget(
      MaterialApp(
        home: PlaylistDownloaderPage(controller: ctrl),
      ),
    );
    expect(find.text('Playlist Downloader'), findsOneWidget);
    expect(find.text('Fetch Playlist'), findsOneWidget);
    expect(find.textContaining('Download only content you own'), findsOneWidget);
    ctrl.dispose();
  });
}
