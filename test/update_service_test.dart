import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pak_download_manager/services/update_service.dart';

void main() {
  group('UpdateService.isNewerVersion', () {
    test('detects newer major, minor, and patch versions', () {
      expect(UpdateService.isNewerVersion('v1.0.1', '1.0.0'), isTrue);
      expect(UpdateService.isNewerVersion('1.1.0', '1.0.9'), isTrue);
      expect(UpdateService.isNewerVersion('2.0.0', '1.9.9'), isTrue);
    });

    test('returns false for same or older versions', () {
      expect(UpdateService.isNewerVersion('v1.0.0', '1.0.0'), isFalse);
      expect(UpdateService.isNewerVersion('1.0.0', '1.0.1'), isFalse);
      expect(UpdateService.isNewerVersion('0.9.9', '1.0.0+5'), isFalse);
    });
  });

  group('UpdateService platform & ABI matching', () {
    final sampleAssets = [
      {
        'browser_download_url':
            'https://github.com/adrees20222/pak-download-manager/releases/download/v1.0.2/PakDownloadManager-Setup-v1.0.2.exe',
        'size': 20000000,
      },
      {
        'browser_download_url':
            'https://github.com/adrees20222/pak-download-manager/releases/download/v1.0.2/pakdm-android-arm64-v8a-v1.0.2.apk',
        'size': 17600000,
      },
      {
        'browser_download_url':
            'https://github.com/adrees20222/pak-download-manager/releases/download/v1.0.2/pakdm-android-armeabi-v7a-v1.0.2.apk',
        'size': 15200000,
      },
      {
        'browser_download_url':
            'https://github.com/adrees20222/pak-download-manager/releases/download/v1.0.2/pakdm-android-x86_64-v1.0.2.apk',
        'size': 19000000,
      },
    ];

    const baseInfo = AppUpdateInfo(
      tagName: 'v1.0.2',
      name: 'Pak DM 1.0.2',
      body: 'Update',
      assetSize: 1,
      downloadUrl: '',
    );

    test('Windows selects .exe installer', () {
      final picked = UpdateService.pickMatchingAsset(
        baseInfo: baseInfo,
        assets: sampleAssets,
        platform: 'windows',
        arch: 'x64',
      );
      expect(picked?.downloadUrl.endsWith('.exe'), isTrue);
    });

    test('Android selects matching ABI apk (x86_64, armeabi-v7a, arm64-v8a)', () {
      final x64 = UpdateService.pickMatchingAsset(
        baseInfo: baseInfo,
        assets: sampleAssets,
        platform: 'android',
        arch: 'x86_64',
      );
      expect(x64?.downloadUrl, contains('x86_64'));

      final v7 = UpdateService.pickMatchingAsset(
        baseInfo: baseInfo,
        assets: sampleAssets,
        platform: 'android',
        arch: 'armeabi-v7a',
      );
      expect(v7?.downloadUrl, contains('armeabi-v7a'));

      final v8 = UpdateService.pickMatchingAsset(
        baseInfo: baseInfo,
        assets: sampleAssets,
        platform: 'android',
        arch: 'arm64-v8a',
      );
      expect(v8?.downloadUrl, contains('arm64-v8a'));
    });

    test('checkForUpdate falls back to public release assets when Worker returns wrong OS asset', () async {
      final mockClient = MockClient((request) async {
        if (request.url.host == 'app-updater.adrees-saleem20222.workers.dev') {
          return http.Response(
            jsonEncode({
              'tag_name': 'v1.0.2',
              'name': 'Pak DM 1.0.2',
              'body': 'Update',
              'asset_size': 17600000,
              'download_url':
                  'https://github.com/adrees20222/pak-download-manager/releases/download/v1.0.2/pakdm-android-arm64-v8a-v1.0.2.apk',
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'assets': sampleAssets}), 200);
      });

      final info = await UpdateService.checkForUpdate(
        client: mockClient,
        currentVersionOverride: '1.0.1',
        platformOverride: 'windows',
        archOverride: 'x64',
      );
      expect(info, isNotNull);
      expect(info!.downloadUrl, endsWith('PakDownloadManager-Setup-v1.0.2.exe'));
      expect(info.assetSize, 20000000);
    });
  });

  group('UpdateService safe cryptographic OTA verification', () {
    test('sha256Hex matches standard NIST vector', () {
      expect(
        UpdateService.sha256Hex(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });

    test('accepts valid Ed25519 signature + exact size + matching SHA-256', () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_ota_ok_');
      try {
        final payload = utf8.encode('PAKDM_INSTALLER_PAYLOAD_BYTES');
        final sha = UpdateService.sha256Hex(payload);
        final manifestJson = jsonEncode({
          'version': 'v1.6.0',
          'assets': {
            'PakDownloadManager-Setup-v1.6.0.exe': {
              'size': payload.length,
              'sha256': sha,
              'url': 'https://example.com/PakDownloadManager-Setup-v1.6.0.exe',
            },
          },
        });
        String? launchedPath;
        final mock = MockClient((req) async {
          if (req.url.path.endsWith('update-manifest.json')) {
            return http.Response(manifestJson, 200);
          }
          if (req.url.path.endsWith('update-manifest.json.sig')) {
            return http.Response('valid_sig_hex', 200);
          }
          return http.Response.bytes(payload, 200);
        });

        final outPath = await UpdateService.downloadAndInstall(
          AppUpdateInfo(
            tagName: 'v1.6.0',
            name: 'PakDM 1.6.0',
            body: 'Hardening',
            assetName: 'PakDownloadManager-Setup-v1.6.0.exe',
            assetSize: payload.length,
            downloadUrl: 'https://example.com/PakDownloadManager-Setup-v1.6.0.exe',
          ),
          onProgress: (_, _) {},
          client: mock,
          currentVersionOverride: '1.5.1',
          tempDirOverride: tmp,
          verifyEd25519Override: (_, msg, sig) =>
              msg == manifestJson && sig == 'valid_sig_hex',
          launchInstallerOverride: (p) async => launchedPath = p,
        );

        expect(launchedPath, outPath);
        expect(File(outPath).existsSync(), isTrue);
        expect(File('$outPath.part').existsSync(), isFalse);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('rejects invalid Ed25519 signature and does not save file', () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_ota_sig_');
      try {
        final mock = MockClient((req) async {
          if (req.url.path.endsWith('update-manifest.json')) {
            return http.Response('{"version":"v1.6.0","assets":{}}', 200);
          }
          return http.Response('bad_sig', 200);
        });
        await expectLater(
          UpdateService.downloadAndInstall(
            const AppUpdateInfo(
              tagName: 'v1.6.0',
              name: 'PakDM',
              body: '',
              assetName: 'PakDownloadManager-Setup-v1.6.0.exe',
              assetSize: 10,
              downloadUrl: 'https://example.com/PakDownloadManager-Setup-v1.6.0.exe',
            ),
            onProgress: (_, _) {},
            client: mock,
            currentVersionOverride: '1.5.1',
            tempDirOverride: tmp,
            verifyEd25519Override: (_, _, _) => false,
            launchInstallerOverride: (_) async {},
          ),
          throwsA(isA<FormatException>()),
        );
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('rejects truncated download and deletes .part file', () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_ota_trunc_');
      try {
        final full = utf8.encode('FULL_INSTALLER_DATA_1234567890');
        final partial = full.sublist(0, 10);
        final manifestJson = jsonEncode({
          'version': 'v1.6.0',
          'assets': {
            'PakDownloadManager-Setup-v1.6.0.exe': {
              'size': full.length,
              'sha256': UpdateService.sha256Hex(full),
              'url': 'https://example.com/PakDownloadManager-Setup-v1.6.0.exe',
            },
          },
        });
        final mock = MockClient((req) async {
          if (req.url.path.endsWith('update-manifest.json')) {
            return http.Response(manifestJson, 200);
          }
          if (req.url.path.endsWith('update-manifest.json.sig')) {
            return http.Response('ok', 200);
          }
          return http.Response.bytes(partial, 200);
        });

        await expectLater(
          UpdateService.downloadAndInstall(
            AppUpdateInfo(
              tagName: 'v1.6.0',
              name: 'PakDM',
              body: '',
              assetName: 'PakDownloadManager-Setup-v1.6.0.exe',
              assetSize: full.length,
              downloadUrl: 'https://example.com/PakDownloadManager-Setup-v1.6.0.exe',
            ),
            onProgress: (_, _) {},
            client: mock,
            currentVersionOverride: '1.5.1',
            tempDirOverride: tmp,
            verifyEd25519Override: (_, _, _) => true,
            launchInstallerOverride: (_) async {},
          ),
          throwsA(isA<HttpException>()),
        );
        expect(tmp.listSync(), isEmpty);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('rejects wrong SHA-256 and deletes .part file', () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_ota_sha_');
      try {
        final payload = utf8.encode('CORRUPTED_BYTES');
        final manifestJson = jsonEncode({
          'version': 'v1.6.0',
          'assets': {
            'PakDownloadManager-Setup-v1.6.0.exe': {
              'size': payload.length,
              'sha256': '0' * 64,
              'url': 'https://example.com/PakDownloadManager-Setup-v1.6.0.exe',
            },
          },
        });
        final mock = MockClient((req) async {
          if (req.url.path.endsWith('update-manifest.json')) {
            return http.Response(manifestJson, 200);
          }
          if (req.url.path.endsWith('update-manifest.json.sig')) {
            return http.Response('ok', 200);
          }
          return http.Response.bytes(payload, 200);
        });

        await expectLater(
          UpdateService.downloadAndInstall(
            AppUpdateInfo(
              tagName: 'v1.6.0',
              name: 'PakDM',
              body: '',
              assetName: 'PakDownloadManager-Setup-v1.6.0.exe',
              assetSize: payload.length,
              downloadUrl: 'https://example.com/PakDownloadManager-Setup-v1.6.0.exe',
            ),
            onProgress: (_, _) {},
            client: mock,
            currentVersionOverride: '1.5.1',
            tempDirOverride: tmp,
            verifyEd25519Override: (_, _, _) => true,
            launchInstallerOverride: (_) async {},
          ),
          throwsA(isA<FormatException>()),
        );
        expect(tmp.listSync(), isEmpty);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('rejects insecure HTTP URL and downgrade versions', () async {
      await expectLater(
        UpdateService.downloadAndInstall(
          const AppUpdateInfo(
            tagName: 'v1.6.0',
            name: 'PakDM',
            body: '',
            assetSize: 10,
            downloadUrl: 'http://evil.example.com/setup.exe',
          ),
          onProgress: (_, _) {},
          currentVersionOverride: '1.5.1',
        ),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        UpdateService.downloadAndInstall(
          const AppUpdateInfo(
            tagName: 'v1.5.0',
            name: 'PakDM',
            body: '',
            assetSize: 10,
            downloadUrl: 'https://example.com/setup.exe',
          ),
          onProgress: (_, _) {},
          currentVersionOverride: '1.5.1',
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('rejects missing manifest (HTTP 404) cleanly', () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_ota_404_');
      try {
        final mock = MockClient((_) async => http.Response('Not found', 404));
        await expectLater(
          UpdateService.downloadAndInstall(
            const AppUpdateInfo(
              tagName: 'v1.6.2',
              name: 'PakDM',
              body: '',
              assetName: 'PakDownloadManager-Setup-v1.6.2.exe',
              assetSize: 100,
              downloadUrl: 'https://example.com/PakDownloadManager-Setup-v1.6.2.exe',
            ),
            onProgress: (_, _) {},
            client: mock,
            currentVersionOverride: '1.6.1',
            tempDirOverride: tmp,
          ),
          throwsA(isA<HttpException>()),
        );
        expect(tmp.listSync(), isEmpty);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('rejects oversized manifest and oversized installer stream early', () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_ota_oversize_');
      try {
        // 1. Oversized manifest (> 512 KiB)
        final hugeManifest = 'x' * (600 * 1024);
        final mockHugeMan = MockClient((req) async {
          if (req.url.path.endsWith('.sig')) return http.Response('sig', 200);
          return http.Response(hugeManifest, 200);
        });
        await expectLater(
          UpdateService.downloadAndInstall(
            const AppUpdateInfo(
              tagName: 'v1.6.2',
              name: 'PakDM',
              body: '',
              assetName: 'PakDownloadManager-Setup-v1.6.2.exe',
              assetSize: 16,
              downloadUrl: 'https://example.com/PakDownloadManager-Setup-v1.6.2.exe',
            ),
            onProgress: (_, _) {},
            client: mockHugeMan,
            currentVersionOverride: '1.6.1',
            tempDirOverride: tmp,
            verifyEd25519Override: (_, _, _) => true,
          ),
          throwsA(isA<HttpException>()),
        );

        // 2. Oversized installer body exceeding signed manifest size
        final expectedPayload = utf8.encode('SMALL_16_BYTES!!');
        final oversizedBody = List<int>.filled(4096, 65);
        final manifestJson = jsonEncode({
          'version': 'v1.6.2',
          'assets': {
            'PakDownloadManager-Setup-v1.6.2.exe': {
              'size': expectedPayload.length,
              'sha256': UpdateService.sha256Hex(expectedPayload),
              'url': 'https://example.com/PakDownloadManager-Setup-v1.6.2.exe',
            },
          },
        });
        final mockOver = MockClient((req) async {
          if (req.url.path.endsWith('update-manifest.json')) {
            return http.Response(manifestJson, 200);
          }
          if (req.url.path.endsWith('.sig')) return http.Response('ok', 200);
          return http.Response.bytes(oversizedBody, 200);
        });
        await expectLater(
          UpdateService.downloadAndInstall(
            AppUpdateInfo(
              tagName: 'v1.6.2',
              name: 'PakDM',
              body: '',
              assetName: 'PakDownloadManager-Setup-v1.6.2.exe',
              assetSize: expectedPayload.length,
              downloadUrl: 'https://example.com/PakDownloadManager-Setup-v1.6.2.exe',
            ),
            onProgress: (_, _) {},
            client: mockOver,
            currentVersionOverride: '1.6.1',
            tempDirOverride: tmp,
            verifyEd25519Override: (_, _, _) => true,
          ),
          throwsA(isA<HttpException>()),
        );
        expect(tmp.listSync(), isEmpty);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('preserves previous installer intact when interrupted or failing', () async {
      final tmp = await Directory.systemTemp.createTemp('pakdm_ota_keep_prev_');
      try {
        final prevInstaller =
            File('${tmp.path}${Platform.pathSeparator}PakDownloadManager-Setup-v1.6.2.exe');
        await prevInstaller.writeAsString('PREVIOUS_GOOD_INSTALLER');

        final payload = utf8.encode('NEW_INSTALLER_DATA_123456');
        final manifestJson = jsonEncode({
          'version': 'v1.6.2',
          'assets': {
            'PakDownloadManager-Setup-v1.6.2.exe': {
              'size': payload.length,
              'sha256': UpdateService.sha256Hex(payload),
              'url': 'https://example.com/PakDownloadManager-Setup-v1.6.2.exe',
            },
          },
        });

        final mockInterrupted = MockClient.streaming((req, _) async {
          if (req.url.path.endsWith('update-manifest.json')) {
            return http.StreamedResponse(
              Stream.value(utf8.encode(manifestJson)),
              200,
            );
          }
          if (req.url.path.endsWith('.sig')) {
            return http.StreamedResponse(Stream.value(utf8.encode('ok')), 200);
          }
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable([payload.sublist(0, 5)]).asyncExpand(
              (chunk) async* {
                yield chunk;
                throw const SocketException('Connection reset mid-update');
              },
            ),
            200,
          );
        });

        await expectLater(
          UpdateService.downloadAndInstall(
            AppUpdateInfo(
              tagName: 'v1.6.2',
              name: 'PakDM',
              body: '',
              assetName: 'PakDownloadManager-Setup-v1.6.2.exe',
              assetSize: payload.length,
              downloadUrl: 'https://example.com/PakDownloadManager-Setup-v1.6.2.exe',
            ),
            onProgress: (_, _) {},
            client: mockInterrupted,
            currentVersionOverride: '1.6.1',
            tempDirOverride: tmp,
            verifyEd25519Override: (_, _, _) => true,
          ),
          throwsA(isA<SocketException>()),
        );

        // Previous installer MUST remain completely intact and .part deleted!
        expect(await prevInstaller.readAsString(), 'PREVIOUS_GOOD_INSTALLER');
        expect(
          File('${prevInstaller.path}.part').existsSync(),
          isFalse,
        );
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });
}
