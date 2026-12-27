import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/url_router.dart';
import 'package:pak_download_manager/services/url_sanitizer.dart';

void main() {
  test('P1-A UrlRouter.classifyLocal classifies magnets, files, social, streams, lookalikes & invalid inputs deterministically',
      () {
    // 1. Magnet & torrent first
    expect(
      UrlRouter.classifyLocal('magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567').kind,
      UrlRouteKind.magnetOrTorrent,
    );
    expect(
      UrlRouter.classifyLocal('https://mirror.example/ubuntu.torrent').kind,
      UrlRouteKind.magnetOrTorrent,
    );

    // 2. Direct files including /range/5mb.bin (Audit #3 regression!) & query filenames
    final binRes = UrlRouter.classifyLocal('http://127.0.0.1:8080/range/5mb.bin');
    expect(binRes.kind, UrlRouteKind.directFile);
    expect(binRes.suggestedFilename, '5mb.bin');

    final queryFile = UrlRouter.classifyLocal(
      'https://cdn.example/dl?filename=archive%202026.zip&X-Amz-Signature=abcdef1234567890abcdef1234567890',
    );
    expect(queryFile.kind, UrlRouteKind.directFile);

    final rcdFile = UrlRouter.classifyLocal(
      'https://r2.example/obj/991?response-content-disposition=attachment%3B%20filename%3D%22movie.mkv%22&X-Amz-Signature=1234567890abcdef1234567890abcdef',
    );
    expect(rcdFile.kind, UrlRouteKind.directFile);
    expect(rcdFile.suggestedFilename, 'movie.mkv');

    // 3. Signed HLS / DASH must route to adaptiveStream, never directFile
    expect(
      UrlRouter.classifyLocal('https://cdn.example/live/master.m3u8?token=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa').kind,
      UrlRouteKind.adaptiveStream,
    );
    expect(
      UrlRouter.classifyLocal('https://cdn.example/stream.mpd?sig=12345').kind,
      UrlRouteKind.adaptiveStream,
    );

    // 4. Pixeldrain
    expect(
      UrlRouter.classifyLocal('https://pixeldrain.com/u/AbCdEf12').kind,
      UrlRouteKind.pixeldrain,
    );

    // 5. Verified social media + single watch-with-list vs explicit playlist
    final ytSingle = UrlRouter.classifyLocal(
      'https://www.youtube.com/watch?v=fIP9_62vh3Q&list=RDW_LoUQcWlBM&index=3',
    );
    expect(ytSingle.kind, UrlRouteKind.socialMedia);
    expect(ytSingle.isPlaylist, isFalse);

    final ytPl = UrlRouter.classifyLocal(
      'https://www.youtube.com/playlist?list=PLlYsrzDvIU9Rl3KTGvX2tPr6yBwPPjaH0',
    );
    expect(ytPl.kind, UrlRouteKind.socialMedia);
    expect(ytPl.isPlaylist, isTrue);

    // 6. Lookalike domains must NOT route to socialMedia!
    expect(
      UrlRouter.classifyLocal('https://notyoutube.com/watch?v=12345').kind,
      UrlRouteKind.ambiguousUrl,
    );
    expect(
      UrlRouter.classifyLocal('https://faketiktok.example/@u/video/12345').kind,
      UrlRouteKind.ambiguousUrl,
    );

    // 7. Malformed sensitive URLs & unsafe schemes kept OUT of web search
    expect(
      UrlRouter.classifyLocal('javascript:alert(1)').kind,
      UrlRouteKind.invalidInput,
    );
    expect(
      UrlRouter.classifyLocal('https://user:pass@example.com/file.zip').kind,
      UrlRouteKind.invalidInput,
    );
    expect(
      UrlRouter.classifyLocal('example.com/dl?X-Amz-Signature=deadbeefdeadbeefdeadbeefdeadbeef').kind,
      UrlRouteKind.invalidInput,
    );

    // 8. Normal search text
    expect(
      UrlRouter.classifyLocal('ubuntu 24.04 iso download').kind,
      UrlRouteKind.webSearch,
    );
  });

  test('P1-A UrlRouter.resolveOnSubmit probes ambiguous URLs safely, skips single-use, and handles 403/405/attachment',
      () async {
    var singleUseHits = 0;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    srv.listen((req) async {
      if (req.uri.path == '/extensionless-binary') {
        req.response
          ..statusCode = 206
          ..headers.set('content-type', 'application/octet-stream')
          ..headers.set('content-disposition', 'attachment; filename="bundle%20v2.iso"')
          ..headers.set('content-range', 'bytes 0-0/1048576')
          ..add([0x41]);
      } else if (req.uri.path == '/html-page') {
        req.response
          ..statusCode = 200
          ..headers.set('content-type', 'text/html; charset=utf-8')
          ..write('<html><body>Hello</body></html>');
      } else if (req.uri.path == '/forbidden') {
        req.response.statusCode = 403;
      } else if (req.uri.path == '/post-only') {
        req.response.statusCode = 405;
      } else if (req.uri.path == '/single-use') {
        singleUseHits++;
        req.response.statusCode = 200;
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    try {
      final base = 'http://127.0.0.1:${srv.port}';

      final fileDec = await UrlRouter.resolveOnSubmit('$base/extensionless-binary');
      expect(fileDec.kind, UrlRouteKind.directFile);
      expect(fileDec.suggestedFilename, 'bundle v2.iso');
      expect(fileDec.contentLength, 1048576);

      final htmlDec = await UrlRouter.resolveOnSubmit('$base/html-page');
      expect(htmlDec.kind, UrlRouteKind.webPage);

      // Arbitrary 403 must NEVER claim age verification!
      final f403 = await UrlRouter.resolveOnSubmit('$base/forbidden');
      expect(f403.httpStatus, 403);
      expect(f403.errorMessage?.toLowerCase().contains('age'), isFalse);

      // POST-only 405 guides user to Browser
      final f405 = await UrlRouter.resolveOnSubmit('$base/post-only');
      expect(f405.httpStatus, 405);

      // Suspected single-use link must NOT be spent by classification probe!
      final su = await UrlRouter.resolveOnSubmit('$base/single-use?one_time=1');
      expect(su.kind, UrlRouteKind.directFile);
      expect(su.isSuspectedSingleUse, isTrue);
      expect(singleUseHits, 0);
    } finally {
      await srv.close(force: true);
    }
  });

  test('P1-A UrlSanitizer redacts arbitrary secret tokens, preserves safe params, extracts expiry hints & filters recovery URLs',
      () {
    final signed =
        'https://storage.r2.example/bucket/file.mkv?X-Amz-Date=20261227T000000Z&X-Amz-Expires=21600&X-Amz-Signature=deadbeefcafebabe0123456789abcdef&custom_opaque=Zz9kLmN8pQrStUvWxYz0123456789';
    final redacted = UrlSanitizer.redactForDisplay(signed);
    expect(redacted.contains('deadbeef'), isFalse);
    expect(redacted.contains('Zz9kLmN8'), isFalse);
    expect(redacted, contains('storage.r2.example/bucket/file.mkv'));
    // Idempotency: re-redacting a previously redacted display URL must not percent-encode the suffix
    expect(UrlSanitizer.redactForDisplay(redacted), redacted);
    expect(UrlSanitizer.redactForDisplay(redacted), isNot(contains('%20%5B')));

    final exp = UrlSanitizer.extractExpiryHint(signed);
    expect(exp, DateTime.utc(2026, 12, 27, 6, 0, 0));

    // Dead signed storage URL must NOT be saved as recovery page
    expect(UrlSanitizer.sanitizeRecoveryPageUrl(signed), isNull);

    // Stable landing page keeps non-secret params, strips secret tokens
    final landing = UrlSanitizer.sanitizeRecoveryPageUrl(
      'https://files.example/file?id=42&page=1&session=supersecret1234567890abcdef',
    );
    expect(landing, 'https://files.example/file?id=42&page=1');
  });
}
