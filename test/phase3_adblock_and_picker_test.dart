import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/browser_sniffer_service.dart';
import 'package:pak_download_manager/services/element_rules_service.dart';

void main() {
  test('Phase 3: Shield migrates legacy standard -> aggressive, preserves off, persists allowlist & element rules', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_shield_p3_');
    AppProfile.setOverridesForTest(
      isDebug: true,
      supportDir: tmp.path,
      configDir: tmp.path,
    );
    final svc = ElementRulesService.shared;
    svc.resetForTest();
    try {
      // Simulate legacy `standard` preference on disk
      final prefsFile = File('${tmp.path}${Platform.pathSeparator}browser_shield_prefs.json');
      await prefsFile.writeAsString(jsonEncode({
        'mode': 'standard',
        'disabledHosts': ['trusted.example.com'],
      }));

      await svc.init();
      expect(svc.globalMode, BrowserShieldMode.aggressive);
      expect(svc.isHostDisabled('trusted.example.com'), isTrue);
      expect(svc.effectiveModeForUrl('https://trusted.example.com/app'), BrowserShieldMode.off);
      expect(svc.effectiveModeForUrl('https://movies.example/watch'), BrowserShieldMode.aggressive);

      // Verify `off` mode is preserved across restart
      await svc.setGlobalMode(BrowserShieldMode.off);
      svc.resetForTest();
      await svc.init();
      expect(svc.globalMode, BrowserShieldMode.off);
      await svc.setGlobalMode(BrowserShieldMode.aggressive);

      // Permanent vs Temporary Element Picker rules
      final perm = await svc.addElementRule(
        host: 'vegamoviez.im',
        selector: '#custom-promo-box',
        networkSourceUrl: 'https://adcdn.bad/banner.png',
        temporary: false,
      );
      final temp = await svc.addElementRule(
        host: 'vegamoviez.im',
        selector: '.session-banner',
        temporary: true,
      );
      expect(perm, isNotNull);
      expect(perm!.networkRule, '||adcdn.bad/banner.png^');
      expect(temp, isNotNull);

      final cssBefore = svc.customCosmeticCssForUrl('https://vegamoviez.im/page/2/');
      expect(cssBefore, contains('#custom-promo-box'));
      expect(cssBefore, contains('.session-banner'));

      // Reload from disk -> permanent rule survives, temporary rule clears
      svc.resetForTest();
      await svc.init();
      final cssAfter = svc.customCosmeticCssForUrl('https://vegamoviez.im/page/2/');
      expect(cssAfter, contains('#custom-promo-box'));
      expect(cssAfter.contains('.session-banner'), isFalse);

      // Reset site rules removes permanent rules cleanly
      await svc.resetHostRules('vegamoviez.im');
      expect(svc.allRulesForHost('vegamoviez.im'), isEmpty);
    } finally {
      svc.resetForTest();
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    }
  });

  test('Phase 3: Selector sanitizer, fast-path non-HTTP skip, ad vs tracker classification, and Adblock Lab fixture', () {
    expect(ElementRulesService.sanitizeCssSelector('#promo-box > .inner'), '#promo-box > .inner');
    expect(ElementRulesService.sanitizeCssSelector('body { background: red }'), isNull);
    expect(ElementRulesService.sanitizeCssSelector('<script>alert(1)</script>'), isNull);

    // Non-HTTP schemes short-circuit to allow (0) without touching FFI
    expect(BrowserSnifferService.classifyBlockKind('data:image/png;base64,AAA'), 0);
    expect(BrowserSnifferService.classifyBlockKind('blob:https://site.test/123'), 0);
    expect(BrowserSnifferService.classifyBlockKind('file:///C:/index.html'), 0);

    // Fallback ad vs tracker classification
    expect(BrowserSnifferService.classifyBlockKind('https://popads.net/pop.js'), 1);
    expect(BrowserSnifferService.classifyBlockKind('https://www.google-analytics.com/g.js'), 2);
    expect(BrowserSnifferService.classifyBlockKind('https://flutter.dev/main.js'), 0);

    // Controlled local Adblock Lab fixture exists with required test vectors
    final lab = File('test/fixtures/adblock_lab/index.html');
    expect(lab.existsSync(), isTrue);
    final html = lab.readAsStringSync();
    expect(html, contains('id="transparent-trap"'));
    expect(html, contains('id="legit-login-dialog"'));
    expect(html, contains('id="cookie-consent-banner"'));
    expect(html, contains('id="custom-promo-box"'));

    // Phase C: Document-start shield uses incremental WeakSet + rAF-budgeted
    // scanner rather than full-document querySelectorAll('div,a,iframe').
    final js = BrowserSnifferService.buildDocumentStartShieldJs();
    expect(js, contains('new WeakSet()'));
    expect(js, contains('MAX_NODES_PER_FRAME'));
    expect(js, contains('document.hidden'));
    expect(js.contains("document.querySelectorAll('div,a,iframe')"), isFalse);
    expect(AppProfile.debugLabel, contains(AppProfile.buildMilestone));
  });
}
