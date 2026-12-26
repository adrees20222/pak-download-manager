import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/offline_bundle_runner.dart';

void main() {
  test('Reject oversized body before full transfer', () async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final dir = await Directory.systemTemp.createTemp('budget_review');
    try {
      s.listen((r) async {
        try {
          r.response.contentLength = 8192;
          r.response.add(List.filled(2048, 65));
          await r.response.flush();
          await Future.delayed(Duration(seconds: 2));
          r.response.add(List.filled(6144, 66));
          await r.response.close();
        } catch (_) {}
      });
      OfflineBundleRunner.allowLoopbackForTest = true;
      final path = await OfflineBundleRunner.prepareBundle(
        pageUrl: 'http://127.0.0.1:${s.port}/',
        pageTitle: 'test',
        htmlContent: '<html></html>',
        assetUrls: ['a.png'],
        saveRootDir: dir.path,
      );
      final sw = Stopwatch()..start();
      final res = await OfflineBundleRunner.runBundle(
        bundleDirPath: path,
        token: BundleCancelToken(),
        maxTotalBytes: 1024,
      );
      expect(res.totalBytes, 0);
      expect(sw.elapsedMilliseconds, lessThan(1500));
    } finally {
      OfflineBundleRunner.allowLoopbackForTest = false;
      await s.close(force: true);
      await dir.delete(recursive: true);
    }
  });
  test(
    'resume from complete staging manifest after interrupted replacement',
    () async {
      final dir = await Directory.systemTemp.createTemp('manifest_review');
      try {
        final path = await OfflineBundleRunner.prepareBundle(
          pageUrl: 'https://example.com/',
          pageTitle: 'test',
          htmlContent: '<html>hello</html>',
          assetUrls: [],
          saveRootDir: dir.path,
        );
        final f = File('$path/${OfflineBundleRunner.manifestFilename}');
        await f.rename('${f.path}.tmp');
        final res = await OfflineBundleRunner.runBundle(
          bundleDirPath: path,
          token: BundleCancelToken(),
        );
        expect(res.completed, true);
        final backup = File('${f.path}.bak');
        expect(await backup.exists(), isTrue);
        await f.writeAsString('{');
        final restored = await OfflineBundleRunner.runBundle(
          bundleDirPath: path,
          token: BundleCancelToken(),
        );
        expect(restored.completed, true);
        await f.writeAsString('{');
        await backup.writeAsString('{');
        final corrupt = await OfflineBundleRunner.runBundle(
          bundleDirPath: path,
          token: BundleCancelToken(),
        );
        expect(corrupt.completed, false);
        expect(await Directory(path).exists(), true);
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
}
