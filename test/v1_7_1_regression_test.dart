import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/filename_resolver.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/widgets/playlist_downloader_page.dart';

void main() {
  test('1. FilenameResolver extracts real .mkv from signed query & Content-Disposition', () async {
    const signedUrl =
        'https://cdn.example.com/68d1b08053892151b34e5428293a0b0f?X-Amz-Algorithm=AWS4-HMAC-SHA256&response-content-disposition=attachment%3B%20filename%3D%22G.O.A.T.2026.480p.mkv%22';
    expect(
      FilenameResolver.isHashLikeWithoutExtension('68d1b08053892151b34e5428293a0b0f'),
      isTrue,
    );
    expect(
      await FilenameResolver.resolveRemoteFilename(signedUrl),
      equals('G.O.A.T.2026.480p.mkv'),
    );
  });

  test('2. FilenameResolver parses RFC 5987 filename*= and prevents path traversal', () {
    expect(
      FilenameResolver.parseContentDisposition(
        "attachment; filename*=UTF-8''..%2F..%2FMovie%20Name.mkv",
      ),
      equals('Movie Name.mkv'),
    );
    expect(
      FilenameResolver.sanitizeFilename('../../Windows/System32/evil.exe'),
      equals('evil.exe'),
    );
    expect(FilenameResolver.sanitizeFilename('CON.mkv'), equals('_CON.mkv'));
    expect(FilenameResolver.sanitizeFilename('CON .mkv'), equals('_CON.mkv'));
    expect(FilenameResolver.sanitizeFilename('COM1.'), equals('_COM1'));
    expect(FilenameResolver.sanitizeFilename(r'\\server\share\movie.mkv'),
        equals('movie.mkv'));
    expect(FilenameResolver.sanitizeFilename('C:test.zip'), equals('test.zip'));
  });

  test('3. FilenameResolver probes Content-Disposition via HTTP client', () async {
    final mockClient = MockClient((req) async {
      return http.Response(
        '',
        200,
        headers: {
          'content-disposition':
              'attachment; filename="Resolved.Movie.2026.mkv"',
        },
      );
    });

    final resolved = await FilenameResolver.resolveRemoteFilename(
      'https://cdn.example.com/68d1b08053892151b34e5428293a0b0f',
      currentName: '68d1b08053892151b34e5428293a0b0f',
      client: mockClient,
    );
    expect(resolved, equals('Resolved.Movie.2026.mkv'));
  });

  test('4. IDM bulk actions: stopAll pauses, stopItem stops, clearCompleted keeps active', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_v171_bulk_');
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

    final id1 = ctrl.addDownload(
      url: 'https://example.com/a.zip',
      filename: 'a.zip',
      startPaused: true,
    );
    final id2 = ctrl.addDownload(
      url: 'https://example.com/b.zip',
      filename: 'b.zip',
      startPaused: true,
    );
    final item1 = ctrl.findByUiId(id1)!..status = DownloadItemStatus.running;
    ctrl.findByUiId(id2)!..status = DownloadItemStatus.completed;

    ctrl.clearCompleted();
    expect(ctrl.findByUiId(id2), isNull);
    expect(ctrl.findByUiId(id1), isNotNull);

    ctrl.stopAll();
    expect(item1.status, equals(DownloadItemStatus.paused));

    item1.status = DownloadItemStatus.running;
    ctrl.stopItem(item1);
    expect(item1.status, equals(DownloadItemStatus.failed));
    expect(item1.interruptionReason, equals('Stopped by user'));

    ctrl.deleteAll();
    expect(ctrl.items, isEmpty);
    ctrl.dispose();
  });

  testWidgets('5. Embedded PlaylistDownloaderPage renders without Scaffold AppBar',
      (tester) async {
    final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlaylistDownloaderPage(
            controller: ctrl,
            embedded: true,
          ),
        ),
      ),
    );
    expect(find.text('Playlist Downloader'), findsOneWidget);
    expect(find.byTooltip('Back'), findsNothing);
    ctrl.dispose();
  });
}
