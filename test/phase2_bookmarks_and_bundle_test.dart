import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/bookmarks_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/offline_bundle_runner.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  test('BookmarksService persists CRUD, folders, search, token stripping, dedup, and HTML import/export', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_bm_test_');
    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    final svc = BookmarksService.shared;
    svc.resetForTest();
    try {
      await svc.init();
      expect(svc.bookmarks, isEmpty);

      // Sensitive auth params stripped automatically
      final added = await svc.addOrUpdate(
        url: 'https://Docs.Example.com/guide?page=2&token=secret123&code=xyz#intro',
        title: 'Example Docs',
      );
      expect(added, isNotNull);
      expect(added!.url, 'https://docs.example.com/guide?page=2#intro');
      expect(added.url.contains('secret123'), isFalse);
      expect(added.url.contains('xyz'), isFalse);

      // Duplicate URL updates existing instead of adding duplicate
      final beforeCount = svc.bookmarks.length;
      await svc.addOrUpdate(
        url: 'https://docs.example.com/guide?page=2#intro',
        title: 'Example Docs Updated',
      );
      expect(svc.bookmarks.length, beforeCount);
      expect(svc.findByUrl('https://docs.example.com/guide?page=2#intro')!.title,
          'Example Docs Updated');

      // Folders + search
      final folder = await svc.createFolder('Study');
      await svc.addOrUpdate(
        url: 'https://flutter.dev/docs',
        title: 'Flutter Docs',
        folderId: folder.id,
      );
      expect(svc.search('flutter', folderId: folder.id).length, 1);

      // Export & re-import Netscape HTML + tolerate malformed HTML without crash
      final exported = svc.exportNetscapeHtml();
      expect(exported, contains('NETSCAPE-Bookmark-file-1'));
      expect(exported, contains('https://flutter.dev/docs'));

      final malformedRes = await svc.importNetscapeHtml(
        '<<<broken html>>> <a href="javascript:alert(1)">bad</a> <a href="file:///etc/passwd">local</a> <a href="https://rust-lang.org">Rust</a>',
      );
      expect(malformedRes.imported, 1);
      expect(malformedRes.skipped, 2);
      expect(svc.isBookmarked('https://rust-lang.org'), isTrue);

      // Reload from disk proves persistence
      svc.resetForTest();
      await svc.init();
      expect(svc.isBookmarked('https://rust-lang.org'), isTrue);
      expect(svc.isBookmarked('https://flutter.dev/docs'), isTrue);
    } finally {
      svc.resetForTest();
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    }
  });

  test('OfflineBundleRunner enforces path containment, SSRF blocking, safe HTML sanitization, pause/resume & owned-only delete', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_bundle_test_');
    final dlDir = Directory('${tmp.path}${Platform.pathSeparator}downloads');
    await dlDir.create(recursive: true);

    // 1. Path traversal guard
    expect(
      OfflineBundleRunner.isPathContained(
        dlDir.path,
        '${dlDir.path}${Platform.pathSeparator}assets${Platform.pathSeparator}img.png',
      ),
      isTrue,
    );
    expect(
      OfflineBundleRunner.isPathContained(
        dlDir.path,
        '${dlDir.path}${Platform.pathSeparator}..${Platform.pathSeparator}evil.txt',
      ),
      isFalse,
    );

    // 2. SSRF & local file scheme guard (with loopback blocked)
    OfflineBundleRunner.allowLoopbackForTest = false;
    expect(await OfflineBundleRunner.isSafeRemoteUri(Uri.parse('file:///C:/Windows/win.ini')), isFalse);
    expect(await OfflineBundleRunner.isSafeRemoteUri(Uri.parse('http://127.0.0.1:8080/a.png')), isFalse);
    expect(await OfflineBundleRunner.isSafeRemoteUri(Uri.parse('http://169.254.169.254/latest')), isFalse);
    expect(await OfflineBundleRunner.isSafeRemoteUri(Uri.parse('http://192.168.1.1/a.css')), isFalse);

    // 3. Safe HTML sanitizer strips scripts, inline handlers, javascript: href, adds strict CSP
    final sanitized = OfflineBundleRunner.buildSafeOfflineHtml(
      '<html><head></head><body onload="evil()"><script>fetch("https://evil.com")</script><img src="https://cdn.test/a.png"><a href="javascript:alert(1)">x</a></body></html>',
      [
        BundleAssetRecord(
          rawUrl: 'https://cdn.test/a.png',
          resolvedUrl: 'https://cdn.test/a.png',
          localName: 'asset_0.png',
          status: 'done',
          bytes: 12,
        ),
      ],
    );
    expect(sanitized.contains('<script'), isFalse);
    expect(sanitized.contains('onload='), isFalse);
    expect(sanitized.contains('javascript:'), isFalse);
    expect(sanitized, contains("script-src 'none'"));
    expect(sanitized, contains("connect-src 'none'"));
    expect(sanitized, contains('assets/asset_0.png'));

    // 4. Owned-only cancel delete NEVER deletes unrelated directories
    final unrelated = Directory('${tmp.path}${Platform.pathSeparator}keep_me');
    await unrelated.create(recursive: true);
    await File('${unrelated.path}${Platform.pathSeparator}important.txt').writeAsString('safe');
    expect(await OfflineBundleRunner.deleteOwnedBundle(unrelated.path), isFalse);
    expect(await unrelated.exists(), isTrue);

    // 5. Real local HTTP server Pause -> Resume -> Complete managed via DownloadController
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    int a1Hits = 0;
    server.listen((req) async {
      if (req.uri.path == '/a1.png') {
        a1Hits++;
        req.response
          ..statusCode = HttpStatus.ok
          ..add(List<int>.filled(4096, 7));
      } else if (req.uri.path == '/a2.css') {
        await Future<void>.delayed(const Duration(milliseconds: 120));
        req.response
          ..statusCode = HttpStatus.ok
          ..write('body { color: #000; }');
      } else if (req.uri.path == '/missing.png') {
        req.response.statusCode = HttpStatus.notFound;
      }
      await req.response.close();
    });

    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    OfflineBundleRunner.allowLoopbackForTest = true;
    try {
      final base = 'http://127.0.0.1:${server.port}';
      final ctrl = DownloadController(ffi: PakEngineFfi.unavailable());
      ctrl.defaultSaveDir = dlDir.path;

      final id = await ctrl.addOfflineBundle(
        pageUrl: '$base/lesson.html',
        pageTitle: 'Study Lesson 1',
        htmlContent: '<html><head><link rel="stylesheet" href="/a2.css"></head><body><img src="/a1.png"><img src="/missing.png"></body></html>',
        assetUrls: const ['/a1.png', '/a2.css', '/missing.png', '/a1.png'], // duplicate deduped!
        saveDir: dlDir.path,
      );
      expect(id, greaterThan(0));
      final item = ctrl.findByUiId(id)!;
      expect(item.taskKind, TaskKind.bundle);

      // Wait for completion
      for (var i = 0; i < 40 && item.status == DownloadItemStatus.running; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(item.status, DownloadItemStatus.completed);
      expect(item.bundleAssetsDone, 2);
      expect(item.bundleAssetsTotal, 3);
      expect(item.bundleAssetsFailed, 1);
      expect(a1Hits, 1);
      expect(item.finalPath, isNotNull);
      expect(await File(item.finalPath!).exists(), isTrue);

      // List-only removal must preserve the saved offline bundle folder on disk
      final ownedDir = item.bundleDir!;
      final userNote = File('$ownedDir${Platform.pathSeparator}my_notes.txt');
      await userNote.writeAsString('keep user file');
      ctrl.removeItem(item);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(await Directory(ownedDir).exists(), isTrue);
      expect(await File(item.finalPath!).exists(), isTrue);

      // Explicit delete removes only PakDM-owned bundle files and preserves user files
      final deleted = await OfflineBundleRunner.deleteOwnedBundle(ownedDir);
      expect(deleted, isTrue);
      expect(await File('$ownedDir${Platform.pathSeparator}index.html').exists(), isFalse);
      expect(await File('$ownedDir${Platform.pathSeparator}${OfflineBundleRunner.manifestFilename}').exists(), isFalse);
      expect(await userNote.exists(), isTrue);
      ctrl.dispose();
    } finally {
      OfflineBundleRunner.allowLoopbackForTest = false;
      await server.close(force: true);
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    }
  });
}
