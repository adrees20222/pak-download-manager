import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/ipc_server.dart';
import 'package:pak_download_manager/services/native_host_service.dart';

void main() {
  group('LocalIpcServer Protocol v3 & Security', () {
    late LocalIpcServer server;
    var enqueueCalls = 0;

    setUp(() async {
      enqueueCalls = 0;
      server = LocalIpcServer(
        onCapture: (_) => null,
        getProgress: (id) => id == 42 ? {'uiId': id, 'status':'running'} : null,
        onRpc: (rpc) async {
          final action = rpc['action']?.toString() ?? '';
          final payload = rpc['payload'] is Map
              ? Map<String, dynamic>.from(rpc['payload'] as Map)
              : <String, dynamic>{};
          if (action == 'status') {
            return {
              'ok': true,
              'protocolVersion': 3,
              'appVersion': '1.6.0',
              'status': 'APP_RUNNING',
            };
          }
          if (action == 'enqueueDownload') {
            final url = (payload['url'] ?? '').toString();
            if (!url.startsWith('http://') &&
                !url.startsWith('https://') &&
                !url.startsWith('magnet:')) {
              return {
                'ok': false,
                'protocolVersion': 3,
                'status': 'ERROR',
                'errorCode': 'UNSUPPORTED_URL',
              };
            }
            enqueueCalls++;
            return {
              'ok': true,
              'protocolVersion': 3,
              'appVersion': '1.6.0',
              'status': 'TASK_ACCEPTED',
              'taskId': 'task-$enqueueCalls',
            };
          }
          return {
            'ok': false,
            'protocolVersion': 3,
            'status': 'ERROR',
            'errorCode': 'INVALID_REQUEST',
          };
        },
      );
      await server.start(listenPort: 0, overrideToken: 'a' * 64);
    });

    tearDown(() async {
      await server.stop();
    });

    Future<({int status, String body})> postRpc(
      Object body, {
      String? token,
      String? origin,
    }) async {
      final client = HttpClient();
      try {
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/v3/rpc'),
        );
        req.headers.contentType = ContentType.json;
        if (token != null) req.headers.set('x-pak-token', token);
        if (origin != null) req.headers.set('origin', origin);
        req.write(body is String ? body : jsonEncode(body));
        final resp = await req.close();
        final text = await utf8.decoder.bind(resp).join();
        return (status: resp.statusCode, body: text);
      } finally {
        client.close(force: true);
      }
    }

    test('task progress requires authentication and reports removal', () async {
      final client = HttpClient();
      try {
        for (final entry in [(42,false,401),(42,true,200),(99,true,404)]) {
          final req = await client.getUrl(Uri.parse(
              'http://127.0.0.1:${server.boundPort}/tasks/${entry.$1}/progress'));
          if (entry.$2) req.headers.set('x-pak-token', server.token);
          final response = await req.close();
          final body = await utf8.decoder.bind(response).join();
          expect(response.statusCode, entry.$3);
          if (entry.$3 == 200) {
            expect(jsonDecode(body)['task'], {'uiId':42,'status':'running'});
          }
        }
      } finally {
        client.close(force:true);
      }
    });

    test('rejects unauthenticated requests and third-party browser extension origins', () async {
      final noToken = await postRpc({
        'protocolVersion': 3,
        'requestId': 'r1',
        'action': 'status',
      });
      expect(noToken.status, HttpStatus.unauthorized);

      // Even a chrome-extension:// origin MUST be blocked (no token bypass!)
      final extOrigin = await postRpc(
        {'protocolVersion': 3, 'requestId': 'r2', 'action': 'status'},
        token: server.token,
        origin: 'chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      );
      expect(extOrigin.status, HttpStatus.forbidden);
    });

    test('accepts valid Protocol v3 RPC and deduplicates duplicate requestId', () async {
      final r1 = await postRpc(
        {
          'protocolVersion': 3,
          'requestId': 'dedup-1',
          'action': 'enqueueDownload',
          'payload': {'url': 'https://example.com/file.zip', 'source': 'auto_capture'},
        },
        token: server.token,
      );
      expect(r1.status, HttpStatus.ok);
      final j1 = jsonDecode(r1.body) as Map<String, dynamic>;
      expect(j1['ok'], isTrue);
      expect(j1['status'], 'TASK_ACCEPTED');
      expect(j1['taskId'], 'task-1');
      expect(enqueueCalls, 1);

      // Replay identical requestId -> DUPLICATE_REQUEST, no second enqueue
      final r2 = await postRpc(
        {
          'protocolVersion': 3,
          'requestId': 'dedup-1',
          'action': 'enqueueDownload',
          'payload': {'url': 'https://example.com/file.zip', 'source': 'auto_capture'},
        },
        token: server.token,
      );
      final j2 = jsonDecode(r2.body) as Map<String, dynamic>;
      expect(j2['status'], 'DUPLICATE_REQUEST');
      expect(j2['taskId'], 'task-1');
      expect(enqueueCalls, 1);
    });

    test('rejects wrong protocolVersion and oversized payloads', () async {
      final wrongVer = await postRpc(
        {'protocolVersion': 99, 'requestId': 'r3', 'action': 'status'},
        token: server.token,
      );
      expect(wrongVer.status, HttpStatus.badRequest);
      final j = jsonDecode(wrongVer.body) as Map<String, dynamic>;
      expect(j['errorCode'], 'PROTOCOL_MISMATCH');

      final huge = await postRpc(
        '{"protocolVersion":3,"pad":"${'x' * (LocalIpcServer.maxBodyBytes + 100)}"}',
        token: server.token,
      );
      expect(huge.status, HttpStatus.requestEntityTooLarge);
    });

    test('responds with explicit Content-Length (never chunked) for native host compatibility', () async {
      final client = HttpClient();
      try {
        final req = await client.postUrl(
          Uri.parse('http://127.0.0.1:${server.boundPort}/v3/rpc'),
        );
        req.headers.contentType = ContentType.json;
        req.headers.set('x-pak-token', server.token);
        req.write(jsonEncode({
          'protocolVersion': 3,
          'requestId': 'cl-check',
          'action': 'status',
        }));
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.ok);
        expect(resp.contentLength, greaterThan(0));
        expect(resp.headers.value(HttpHeaders.transferEncodingHeader), isNull);
      } finally {
        client.close(force: true);
      }
    });

    test('deduplicates PENDING_CAPTURE requestId without creating duplicate popup', () async {
      final capServer = LocalIpcServer(
        onCapture: (p) async => p['fail'] == true
            ? {'ok': false, 'error': 'disk full'}
            : {'ok': true, 'taskId': '99'},
        onRpc: (rpc) async {
          if (rpc['action'] == 'enqueueDownload') {
            return {
              'ok': true,
              'protocolVersion': 3,
              'status': 'PENDING_CAPTURE',
              'captureId': 'cap_test_1',
            };
          }
          return {'ok': false, 'protocolVersion': 3, 'status': 'ERROR'};
        },
      );
      await capServer.start(listenPort: 0, overrideToken: 'b' * 64);
      try {
        Future<({int status, String body})> postPath(String path, Object body) async {
          final c = HttpClient();
          try {
            final req = await c.postUrl(
              Uri.parse('http://127.0.0.1:${capServer.boundPort}$path'),
            );
            req.headers.contentType = ContentType.json;
            req.headers.set('x-pak-token', capServer.token);
            req.write(jsonEncode(body));
            final r = await req.close();
            final t = await utf8.decoder.bind(r).join();
            return (status: r.statusCode, body: t);
          } finally {
            c.close(force: true);
          }
        }

        final first = await postPath('/v3/rpc', {
          'protocolVersion': 3,
          'requestId': 'pending-1',
          'action': 'enqueueDownload',
          'payload': {'url': 'https://example.com/big.zip', 'source': 'auto_capture'},
        });
        final j1 = jsonDecode(first.body) as Map<String, dynamic>;
        expect(j1['status'], 'PENDING_CAPTURE');
        expect(j1['captureId'], 'cap_test_1');

        final replay = await postPath('/v3/rpc', {
          'protocolVersion': 3,
          'requestId': 'pending-1',
          'action': 'enqueueDownload',
          'payload': {'url': 'https://example.com/big.zip', 'source': 'auto_capture'},
        });
        final j2 = jsonDecode(replay.body) as Map<String, dynamic>;
        expect(j2['status'], 'PENDING_CAPTURE');
        expect(j2['captureId'], 'cap_test_1');

        // /capture failure maps cleanly to HTTP 500
        final failCap = await postPath('/capture', {'confirmed': true, 'fail': true});
        expect(failCap.status, HttpStatus.internalServerError);
      } finally {
        await capServer.stop();
      }
    });

    test('maps CAPTURE_EXPIRED to HTTP 409, routes cancelCapture, and coalesces concurrent in-flight enqueueDownload', () async {
      var slowRpcCalls = 0;
      final srv = LocalIpcServer(
        onCapture: (payload) async {
          if (payload['expired'] == true) {
            return {'ok': false, 'error': 'CAPTURE_EXPIRED'};
          }
          return {'ok': true, 'taskId': '99'};
        },
        onRpc: (rpc) async {
          final action = rpc['action']?.toString() ?? '';
          if (action == 'cancelCapture') {
            return {'ok': true, 'protocolVersion': 3, 'status': 'EXPIRED'};
          }
          if (action == 'enqueueDownload') {
            slowRpcCalls++;
            await Future<void>.delayed(const Duration(milliseconds: 60));
            return {
              'ok': true,
              'protocolVersion': 3,
              'status': 'TASK_ACCEPTED',
              'taskId': '501',
            };
          }
          return {'ok': false, 'protocolVersion': 3, 'status': 'ERROR'};
        },
      );
      await srv.start(listenPort: 0, overrideToken: 'c' * 64);
      try {
        Future<({int status, String body})> postPath(String path, Object body) async {
          final c = HttpClient();
          try {
            final req = await c.postUrl(
              Uri.parse('http://127.0.0.1:${srv.boundPort}$path'),
            );
            req.headers.contentType = ContentType.json;
            req.headers.set('x-pak-token', srv.token);
            req.write(jsonEncode(body));
            final r = await req.close();
            final t = await utf8.decoder.bind(r).join();
            return (status: r.statusCode, body: t);
          } finally {
            c.close(force: true);
          }
        }

        // 1. Expired capture confirmation returns 409 Conflict
        final expResp = await postPath('/capture', {'confirmed': true, 'expired': true});
        expect(expResp.status, HttpStatus.conflict);
        expect((jsonDecode(expResp.body) as Map)['error'], 'CAPTURE_EXPIRED');

        // 2. cancelCapture RPC routes cleanly
        final cancelResp = await postPath('/v3/rpc', {
          'protocolVersion': 3,
          'requestId': 'cc-1',
          'action': 'cancelCapture',
          'payload': {'captureId': 'cap_exp', 'reason': 'EXTENSION_TIMEOUT'},
        });
        expect(cancelResp.status, HttpStatus.ok);
        expect((jsonDecode(cancelResp.body) as Map)['status'], 'EXPIRED');

        // 3. Two simultaneous identical enqueueDownload RPCs coalesce into 1 onRpc call
        final reqBody = {
          'protocolVersion': 3,
          'requestId': 'coalesce-1',
          'action': 'enqueueDownload',
          'payload': {'url': 'https://example.com/race.zip', 'source': 'auto_capture'},
        };
        final results = await Future.wait([
          postPath('/v3/rpc', reqBody),
          postPath('/v3/rpc', reqBody),
        ]);
        expect(slowRpcCalls, 1);
        expect((jsonDecode(results[0].body) as Map)['taskId'], '501');
        expect((jsonDecode(results[1].body) as Map)['taskId'], '501');
      } finally {
        await srv.stop();
      }
    });
  });

  test('NativeHostService validates Chromium 32-char a-p Extension IDs strictly', () {
    expect(
      NativeHostService.bundledChromiumExtId,
      'kcjjckkgkokekimlblhlkkenahlifnpk',
    );
    expect(
      NativeHostService.chromeStoreExtId,
      'bcpicljackaecniooofmfemkpndmodkb',
    );
    expect(
      NativeHostService.isValidChromiumExtensionId(
        NativeHostService.bundledChromiumExtId,
      ),
      isTrue,
    );
    expect(
      NativeHostService.isValidChromiumExtensionId(
        NativeHostService.chromeStoreExtId,
      ),
      isTrue,
    );
    expect(
      NativeHostService.officialChromiumStoreIds,
      containsAll(<String>[
        NativeHostService.bundledChromiumExtId,
        NativeHostService.chromeStoreExtId,
      ]),
    );
    expect(
      NativeHostService.isValidChromiumExtensionId('abcdefghijklmnopabcdefghijklmnop'),
      isTrue,
    );
    expect(NativeHostService.isValidChromiumExtensionId('short'), isFalse);
    expect(
      NativeHostService.isValidChromiumExtensionId('zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz'),
      isFalse,
    );
    expect(
      NativeHostService.isValidChromiumExtensionId('../malicious'),
      isFalse,
    );
  });
}
