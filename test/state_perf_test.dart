import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

void main() {
  for (final size in [10,100,199,200,201,1000,5000,10000]) {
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
        ctrl.setSearchQuery('does-not-match');
        expect(ctrl.items,isEmpty);
        final progress = ctrl.taskProgress(1)!;
        expect(progress['filename'], '0.zip');
        expect(progress.containsKey('url'),isFalse);
        final payload = utf8.encode(jsonEncode(progress));
        expect(payload.length,lessThan(512));
        final lookup=Stopwatch()..start();
        for(var i=0;i<10000;i++){
          ctrl.taskProgress(i%size+1);
        }
        lookup.stop();
        // ignore: avoid_print
        print('rows=$size progress_bytes=${payload.length} lookups_10000_us=${lookup.elapsedMicroseconds}');
        ctrl.setSearchQuery('');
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
