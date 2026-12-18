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

  group('UpdateService.checkForUpdate', () {
    test('parses Cloudflare Worker JSON and returns update when newer', () async {
      final mockClient = MockClient((request) async {
        expect(
          request.url.toString(),
          'https://app-updater.adrees-saleem20222.workers.dev/?app=pakdm',
        );
        return http.Response(
          jsonEncode({
            'tag_name': 'v1.2.0',
            'name': 'Pak DM 1.2.0',
            'body': 'Faster multi-segment engine',
            'asset_size': 12582912,
            'download_url':
                'https://github.com/adrees20222/pak-download-manager-releases/releases/download/v1.2.0/pakdm.apk',
          }),
          200,
        );
      });

      final info = await UpdateService.checkForUpdate(
        client: mockClient,
        currentVersionOverride: '1.0.0',
      );
      expect(info, isNotNull);
      expect(info!.tagName, 'v1.2.0');
      expect(info.assetSize, 12582912);
    });

    test('returns null when already on latest version', () async {
      final mockClient = MockClient((_) async {
        return http.Response(
          jsonEncode({
            'tag_name': 'v1.0.0',
            'name': 'Pak DM 1.0.0',
            'body': 'Initial',
            'asset_size': 1024,
            'download_url': 'https://example.com/pakdm.apk',
          }),
          200,
        );
      });

      final info = await UpdateService.checkForUpdate(
        client: mockClient,
        currentVersionOverride: '1.0.0',
      );
      expect(info, isNull);
    });
  });
}
