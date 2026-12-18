import 'dart:convert';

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
            'https://github.com/adrees20222/pak-download-manager-releases/releases/download/v1.0.2/PakDownloadManager-Setup-v1.0.2.exe',
        'size': 20000000,
      },
      {
        'browser_download_url':
            'https://github.com/adrees20222/pak-download-manager-releases/releases/download/v1.0.2/pakdm-android-arm64-v8a-v1.0.2.apk',
        'size': 17600000,
      },
      {
        'browser_download_url':
            'https://github.com/adrees20222/pak-download-manager-releases/releases/download/v1.0.2/pakdm-android-armeabi-v7a-v1.0.2.apk',
        'size': 15200000,
      },
      {
        'browser_download_url':
            'https://github.com/adrees20222/pak-download-manager-releases/releases/download/v1.0.2/pakdm-android-x86_64-v1.0.2.apk',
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
                  'https://github.com/adrees20222/pak-download-manager-releases/releases/download/v1.0.2/pakdm-android-arm64-v8a-v1.0.2.apk',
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
}
