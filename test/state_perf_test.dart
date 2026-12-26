import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  for (final size in [10,199,200,201,1000,10000]) {
    test('queue round trip $size', () async {
      final dir=await Directory.systemTemp.createTemp('pak-state-perf-');
      AppProfile.setOverridesForTest(isDebug:true,supportDir:dir.path,configDir:dir.path);
      final ctrl=DownloadController(ffi:PakEngineFfi.unavailable());
      try {
        final file=File('${dir.path}/downloads_ui.json');
        await file.writeAsString(jsonEncode({'items':List.generate(size,(i)=>{
          'uiId':i+1,'url':'https://example.com/$i.zip','filename':'$i.zip',
          'saveDir':dir.path,'status':'completed','category':'compressed'
        })}));
        await ctrl.loadStateForTest();
        expect(ctrl.items.length,size);
        final sw=Stopwatch()..start();
        expect(await ctrl.flushStateNow(),isTrue);
        final ms=sw.elapsedMilliseconds;
        final items=jsonDecode(await file.readAsString())['items'] as List;
        expect(items.length,size);
        expect(items.last['uiId'],size);
        // ignore: avoid_print
        print('queue rows=$size flush_ms=$ms');
      } finally {
        ctrl.dispose();
        AppProfile.clearOverridesForTest();
        await dir.delete(recursive:true);
      }
    });
  }
}
