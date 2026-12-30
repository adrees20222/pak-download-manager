import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pak_download_manager/services/app_profile.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/adblock_diagnostics.dart';
import 'package:pak_download_manager/services/adblock_filter_updater.dart';
import 'package:pak_download_manager/services/browser_sniffer_service.dart';
import 'package:pak_download_manager/services/element_rules_service.dart';
import 'package:pak_download_manager/services/hls_remux_service.dart';

void main() {
  test('M03 preserve TS fallback and never mislabel fragmented MP4', () async {
    final dir = await Directory.systemTemp.createTemp('shield_ts_');
    addTearDown(() => dir.delete(recursive: true));
    final source = File('${dir.path}/stream');
    final bytes = List.filled(564, 0);
    for (final i in [0, 188, 376]) {
      bytes[i] = 0x47;
    }
    await source.writeAsBytes(bytes);
    expect(await HlsRemuxService.fallbackName(source, 'Lesson.MP4'), 'Lesson.ts');
    expect(await source.readAsBytes(), bytes);
    await source.writeAsBytes([0, 0, 0, 32, ...ascii.encode('ftypisom')]);
    expect(await HlsRemuxService.fallbackName(source, 'Lesson.mp4'), 'Lesson.mp4');
  });
  final base = List.generate(100, (i) => '||base$i.example^').join('\n');
  Future<Directory> isolateProfile() async {
    final dir = await Directory.systemTemp.createTemp('shield_recheck_');
    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: dir.path,
      configDir: dir.path,
    );
    addTearDown(() async {
      AppProfile.clearOverridesForTest();
      await dir.delete(recursive: true);
    });
    return dir;
  }

  test(
    'C06 restore metadata plus text and compiled bytes, even after partial writes',
    () async {
      final dir = await isolateProfile();
      final files = [
        'remote.txt',
        'adblock_rules.dat',
        'adblock_meta.json',
      ].map((n) => File('${dir.path}/$n')).toList();
      for (final f in files) {
        await f.writeAsString('A');
      }
      expect(
        await AdblockFilterUpdater.commitRulesAtomically(
          target: files[0],
          datFile: files[1],
          newRulesText: 'B',
          onCompile: () async {
            await files[1].writeAsString('B');
            await files[2].writeAsString('B');
            return false;
          },
        ),
        isFalse,
      );
      for (final f in files) {
        expect(await f.readAsString(), 'A');
      }
    },
  );
  test(
    'C07 overlapping initialization and picker edits survive restart',
    () async {
      await isolateProfile();
      final engine = ElementRulesService();
      await Future.wait([engine.init(), engine.init()]);
      final items = await Future.wait(
        List.generate(
          8,
          (i) =>
              engine.addElementRule(host: 'fixture.test', selector: '.promo$i'),
        ),
      );
      await Future.wait([
        engine.removeRule(items.first!.id),
        engine.syncEngineCache(),
        engine.addElementRule(host: 'fixture.test', selector: '.another'),
      ]);
      final loaded = ElementRulesService();
      await loaded.init();
      expect(loaded.permanentRules.length, 8);
      expect(
        loaded.permanentRules.map((r) => r.selector),
        isNot(contains('.promo0')),
      );
    },
  );
  test('F04 isolate does not capture listeners or open requests', () async {
    await isolateProfile();
    final updater = AdblockFilterUpdater();
    final future = Completer<void>();
    updater.addListener(() {
      if (!future.isCompleted) future.complete();
    });
    final urls = <String>[];
    final result = await http.runWithClient(
      updater.updateFilters,
      () => MockClient((req) async {
        urls.add(req.url.path);
        return http.Response(
          req.url.path.endsWith('/filters.txt')
              ? '!#include filters-general.txt'
              : base,
          200,
        );
      }),
    );
    expect(urls.length, 3);
    expect(future.isCompleted, isTrue);
    expect(
      result.error,
      anyOf(isNull, contains('Native filter engine unavailable')),
    );
  });
  test(
    'F02 F03 unexpected redirect and malformed UTF8 fail before activation',
    () async {
      await isolateProfile();
      for (final response in [
        http.Response.bytes([255], 200),
        http.Response('', 302, headers: {'location': 'https://fake.test/host'}),
      ]) {
        final up = AdblockFilterUpdater();
        var calls = 0;
        final result = await http.runWithClient(
          up.updateFilters,
          () => MockClient((r) async {
            calls++;
            return response;
          }),
        );
        expect(result.error, isNotNull);
        expect(result.nativeActive, isFalse);
        expect(calls, 1);
      }
    },
  );
  test('F08 changed remote source invalidates old applied metadata', () async {
    await isolateProfile();
    final f = await AdblockFilterUpdater.remoteRulesFile();
    await f.writeAsString('modified');
    await File('${f.parent.path}/adblock_rules.dat').writeAsString('compiled');
    await File('${f.parent.path}/adblock_remote_meta.json').writeAsString(
      jsonEncode({
        'lastUpdated': DateTime.now().toIso8601String(),
        'sourceSha256': 'old',
        'abpindoEnabled': true,
        'abpindoApplied': true,
        'ruleCount': 500,
      }),
    );
    final updater = AdblockFilterUpdater();
    await updater.loadSavedStatus();
    expect(updater.status.abpindoEnabled, isTrue);
    expect(updater.status.abpindoApplied, isFalse);
    expect(updater.status.error, isNotNull);
  });
  test('F01 correct branch, nested inactive parent and negated conditions', () {
    final result = AdblockFilterUpdater.validateAndDeduplicateLists([
      '''$base
!#if env_chromium
||chromium.example^
!#else
!#if !env_safari
||excluded.example^
!#else
||nested.example^
!#endif
!#endif
!#if !env_chromium
||excluded2.example^
!#else
||allowed.example^
!#endif''',
    ]);
    expect(result.ok, isTrue);
    expect(result.accepted, 102);
    expect(result.text, contains('chromium.example'));
    expect(result.text, contains('allowed.example'));
    expect(result.text, isNot(contains('excluded')));
  });
  test('F01/F02 unsupported or broken lists cannot replace working lists', () {
    for (final directive in [
      '!#if env_unknown',
      '!#endif',
      '!#else',
      '!#if true\n!#else\n!#else\n!#endif',
      '!#if env_chromium',
      '!#include https://external.example/rules',
    ]) {
      expect(
        AdblockFilterUpdater.validateAndDeduplicateLists([
          '$base\n$directive',
        ]).ok,
        isFalse,
        reason: directive,
      );
    }
    expect(
      AdblockFilterUpdater.validateAndDeduplicateLists([
        List.filled(100, '||repeat.example^').join('\n'),
      ]).ok,
      isFalse,
    );
  });
  test('F03 HTTPS redirect stays on the approved endpoint', () {
    final src = Uri.parse('https://filters.example/list.txt');
    expect(AdblockFilterUpdater.acceptsDestination(src, src), isTrue);
    for (final other in [
      'http://filters.example/list.txt',
      'https://filters.example.other/list.txt',
      'https://other.example/list.txt',
      'https://filters.example:444/list.txt',
      'https://filters.example/other',
      'https://other@filters.example/list.txt',
    ]) {
      expect(
        AdblockFilterUpdater.acceptsDestination(src, Uri.parse(other)),
        isFalse,
      );
    }
  });
  test(
    'D01 D03 D05 typed events, stale navigation, duplicates and malformed data',
    () {
      final d = AdblockTabDiagnostics()..resetForNavigation();
      Map<String, dynamic> event(int n, String kind) => {
        'generation': 1,
        'seq': n,
        'kind': kind,
        'frame': 'frame-1',
        'delta': 1,
      };
      expect(d.acceptEvent(event(1, 'prevented')), isTrue);
      expect(d.acceptEvent(event(2, 'script_iframe')), isTrue);
      expect(d.acceptEvent(event(3, 'dom')), isTrue);
      expect(d.prevented, 1);
      expect(d.hiddenDom, 1);
      expect(d.removedIframeScript, 1);
      expect(d.popupRedirectBlocked, 0);
      expect(d.acceptEvent(event(3, 'popup')), isFalse);
      expect(d.acceptEvent(event(4, 'popup')..['delta'] = 999999), isFalse);
      expect(d.acceptEvent(event(4, 'popup')), isTrue);
      d.resetForNavigation();
      expect(d.acceptEvent(event(5, 'popup')), isFalse);
      expect(d.popupRedirectBlocked, 0);
      expect(d.acceptEvent({}), isFalse);
    },
  );
  test('D04 recent hosts do not record IPs or token-like labels', () {
    for (final url in [
      'https://abcdefabcdefffffff.example/',
      'https://[::1]/',
      'https://192.168.0.2/a?pass=yes',
    ]) {
      expect(AdblockTabDiagnostics.sanitizeHost(url), startsWith('<'));
    }
  });
  test('N05 auth exemption requires real HTTPS origin', () {
    for (final url in [
      'https://unknown.example/oauth',
      'https://accounts.google.com:8443/oauth',
      'https://accounts.google.com.evil.example/dialog/oauth',
      'https://a@accounts.google.com/oauth',
      'https://github.com/login-offer',
    ]) {
      expect(BrowserSnifferService.isApprovedOAuthOrAuthUrl(url), isFalse);
    }
    expect(
      BrowserSnifferService.isApprovedOAuthOrAuthUrl(
        'https://github.com/login/oauth/authorize',
      ),
      isTrue,
    );
  });
  test(
    'C07 serialize startup and edit even if first operation fails',
    () async {
      final owner = ElementRulesService.shared;
      final log = <int>[];
      final first = owner.withCacheWriter(() async {
        log.add(1);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        log.add(2);
        throw const FileSystemException('fixture');
      });
      final second = owner.withCacheWriter(() async {
        log.add(3);
      });
      await expectLater(first, throwsA(isA<FileSystemException>()));
      await second;
      expect(log, [1, 2, 3]);
    },
  );
}
