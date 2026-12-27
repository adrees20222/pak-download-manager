import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pak_download_manager/services/safe_redirect_http.dart';

void main() {
  test('P0-C Dart SafeRedirectHttpClient: same-origin, cross-port strip, A->B->A bounce, loop & downgrade block',
      () async {
    final hitsA = <(String, String?, String?, String?)>[];
    final hitsB = <(String, String?, String?, String?)>[];

    final srvA = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final srvB = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

    srvA.listen((req) async {
      hitsA.add((
        req.uri.path,
        req.headers.value('cookie'),
        req.headers.value('referer'),
        req.headers.value('authorization'),
      ));
      if (req.uri.path == '/start') {
        req.response
          ..statusCode = 302
          ..headers.set('location', '/next');
      } else if (req.uri.path == '/next') {
        req.response
          ..statusCode = 302
          ..headers.set('location', 'http://127.0.0.1:${srvB.port}/data');
      } else if (req.uri.path == '/bounce_a') {
        req.response
          ..statusCode = 302
          ..headers.set('location', 'http://127.0.0.1:${srvB.port}/bounce_b');
      } else if (req.uri.path == '/bounce_final') {
        req.response
          ..statusCode = 200
          ..write('OK_BOUNCE');
      } else if (req.uri.path == '/loop1') {
        req.response
          ..statusCode = 302
          ..headers.set('location', '/loop2');
      } else if (req.uri.path == '/loop2') {
        req.response
          ..statusCode = 302
          ..headers.set('location', '/loop1');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    srvB.listen((req) async {
      hitsB.add((
        req.uri.path,
        req.headers.value('cookie'),
        req.headers.value('referer'),
        req.headers.value('authorization'),
      ));
      if (req.uri.path == '/data') {
        req.response
          ..statusCode = 200
          ..write('OK_CROSS');
      } else if (req.uri.path == '/bounce_b') {
        req.response
          ..statusCode = 302
          ..headers.set('location', 'http://127.0.0.1:${srvA.port}/bounce_final');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final client = http.Client();
    try {
      const secretHeaders = {
        'Cookie': 'session=dummy_cookie',
        'Referer': 'https://source.test/?session=dummy_ref',
        'Authorization': 'Bearer dummy_auth',
      };

      // 1. Same-origin retains, cross-port strips all sensitive headers
      final r1 = await SafeRedirectHttpClient.getBytes(
        client,
        Uri.parse('http://127.0.0.1:${srvA.port}/start'),
        headers: secretHeaders,
      );
      expect(r1.statusCode, 200);
      expect(r1.body, 'OK_CROSS');
      final sameOrigin = hitsA.where((h) => h.$1 == '/start' || h.$1 == '/next').toList();
      expect(sameOrigin.length, 2);
      for (final h in sameOrigin) {
        expect(h.$2, 'session=dummy_cookie');
        expect(h.$3, isNotNull);
        expect(h.$4, 'Bearer dummy_auth');
      }
      final crossHits = hitsB.where((h) => h.$1 == '/data').toList();
      expect(crossHits.length, 1);
      expect(crossHits.first.$2, isNull);
      expect(crossHits.first.$3, isNull);
      expect(crossHits.first.$4, isNull);

      // 2. A -> B -> A bounce never restores dropped credentials
      final r2 = await SafeRedirectHttpClient.getBytes(
        client,
        Uri.parse('http://127.0.0.1:${srvA.port}/bounce_a'),
        headers: secretHeaders,
      );
      expect(r2.body, 'OK_BOUNCE');
      final finalHit = hitsA.firstWhere((h) => h.$1 == '/bounce_final');
      expect(finalHit.$2, isNull);
      expect(finalHit.$3, isNull);
      expect(finalHit.$4, isNull);

      // 3. Redirect loop rejected cleanly
      await expectLater(
        SafeRedirectHttpClient.getBytes(
          client,
          Uri.parse('http://127.0.0.1:${srvA.port}/loop1'),
        ),
        throwsA(isA<HttpException>()),
      );

      // 4. Credentialed/signed HTTPS -> HTTP downgrade rejected BEFORE connecting
      await expectLater(
        SafeRedirectHttpClient.sendGet(
          client,
          Uri.parse('http://127.0.0.1:${srvB.port}/data'),
          sourceOriginUri: Uri.parse('https://127.0.0.1:${srvA.port}/secure?X-Amz-Signature=deadbeef'),
          headers: secretHeaders,
        ),
        throwsA(isA<HttpException>()),
      );

      // 5. Embedded userinfo and unsupported schemes rejected
      expect(
        () => SafeRedirectHttpClient.validateUri(Uri.parse('https://user:pass@example.com/a')),
        throwsArgumentError,
      );
      expect(
        () => SafeRedirectHttpClient.validateUri(Uri.parse('file:///etc/passwd')),
        throwsArgumentError,
      );
    } finally {
      client.close();
      await srvA.close(force: true);
      await srvB.close(force: true);
    }
  });
}
