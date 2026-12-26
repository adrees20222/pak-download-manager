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
        onCapture: (_) {},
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
  });

  test('NativeHostService validates Chromium 32-char a-p Extension IDs strictly', () {
    expect(
      NativeHostService.bundledChromiumExtId,
      'kcjjckkgkokekimlblhlkkenahlifnpk',
    );
    expect(
      NativeHostService.isValidChromiumExtensionId(
        NativeHostService.bundledChromiumExtId,
      ),
      isTrue,
    );
    expect(
      NativeHostService.officialChromiumStoreIds,
      contains(NativeHostService.bundledChromiumExtId),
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
