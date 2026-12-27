import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/update_service.dart';

void main() {
  group('P4-D: Android VersionCode Distribution Track Compatibility', () {
    test('detects all 4 v1.6.3 Android distribution tracks accurately', () {
      expect(UpdateService.detectInstalledAndroidTrack(1040), 'armeabi-v7a');
      expect(UpdateService.detectInstalledAndroidTrack(2040), 'arm64-v8a');
      expect(UpdateService.detectInstalledAndroidTrack(4040), 'x86_64');
      expect(UpdateService.detectInstalledAndroidTrack(40), 'universal');
    });

    test('blocks split-ABI to lower universal downgrade fallback (2040 -> 41)', () {
      final res = UpdateService.validateAndroidUpgradeCandidate(
        installedVersionCode: 2040,
        deviceAbi: 'arm64-v8a',
        candidateAssetName: 'pakdm-v1.6.4-universal-release.apk',
        candidateVersionCode: 41,
      );
      expect(res.ok, isFalse);
      expect(res.reason, contains('universal downgrade'));

      // Also blocked when candidateVersionCode is omitted for split->universal
      final resNoCode = UpdateService.validateAndroidUpgradeCandidate(
        installedVersionCode: 2040,
        deviceAbi: 'arm64-v8a',
        candidateAssetName: 'pakdm-v1.6.4-universal.apk',
      );
      expect(resNoCode.ok, isFalse);
    });

    test('blocks cross-ABI mismatch and versionCode replay/downgrade', () {
      final wrongAbi = UpdateService.validateAndroidUpgradeCandidate(
        installedVersionCode: 2040,
        deviceAbi: 'arm64-v8a',
        candidateAssetName: 'pakdm-v1.6.4-armeabi-v7a-release.apk',
        candidateVersionCode: 1041,
      );
      expect(wrongAbi.ok, isFalse);

      final replay = UpdateService.validateAndroidUpgradeCandidate(
        installedVersionCode: 2040,
        deviceAbi: 'arm64-v8a',
        candidateAssetName: 'pakdm-v1.6.4-arm64-v8a-release.apk',
        candidateVersionCode: 2040,
      );
      expect(replay.ok, isFalse);
    });

    test('accepts monotonic same-track upgrades and higher-code universal migration', () {
      final arm64Ok = UpdateService.validateAndroidUpgradeCandidate(
        installedVersionCode: 2040,
        deviceAbi: 'arm64-v8a',
        candidateAssetName: 'pakdm-v1.6.4-arm64-v8a-release.apk',
        candidateVersionCode: 2041,
      );
      expect(arm64Ok.ok, isTrue);

      final universalOk = UpdateService.validateAndroidUpgradeCandidate(
        installedVersionCode: 40,
        deviceAbi: 'arm64-v8a',
        candidateAssetName: 'pakdm-v1.6.4-universal-release.apk',
        candidateVersionCode: 41,
      );
      expect(universalOk.ok, isTrue);

      // Future monotonic universal code strictly > 4040 cleanly upgrades any split track!
      final futureUnifiedOk = UpdateService.validateAndroidUpgradeCandidate(
        installedVersionCode: 2040,
        deviceAbi: 'arm64-v8a',
        candidateAssetName: 'pakdm-v1.7.0-universal-release.apk',
        candidateVersionCode: 5000,
      );
      expect(futureUnifiedOk.ok, isTrue);
    });
  });
}
