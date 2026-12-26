// Local device fixture runner. This entrypoint is never used by normal builds.
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';
import 'package:pak_download_manager/main.dart' as app;
import 'package:pak_download_manager/services/app_profile.dart';

Future<void> main(List<String> args) async {
  if(!kDebugMode) throw StateError('Debug only');
  WidgetsFlutterBinding.ensureInitialized();
  final isolated = Platform.isWindows && args.contains('--fixture-only');
  if (args.contains('--popup') && !isolated) {
    await app.main(args);
    return;
  }
  final root=await Directory.systemTemp.createTemp('pak-live-');
  final report=File('${root.path}/checks.txt');
  void log(String value) {
    report.writeAsStringSync('$value\n',mode:FileMode.append);
    debugPrint('PAK_TEST $value');
  }
  var passed = false;
  log('begin ${AppProfile.buildCommit}');
  const channel=MethodChannel('com.pakdm/share');
  const base='http://127.0.0.1:18923';
  try {
    final ffi=PakEngineFfi();
    if(!ffi.isAvailable) throw StateError('missing debug engine');
    final client=HttpClient()..connectionTimeout=const Duration(seconds:5);
    final response=await (await client.getUrl(Uri.parse('$base/hashes'))).close();
    final hashes=jsonDecode(await response.transform(utf8.decoder).join());
    client.close();
    for(final path in ['range/5mb.bin','unknown/clean.bin','stream/50mb.bin','mismatch']) {
      final bad=path=='mismatch';
      final name='pakdm-test-${DateTime.now().microsecondsSinceEpoch}.bin';
      final scoped=Platform.isAndroid && (bad || path=='range/5mb.bin');
      final fd=scoped ? await channel.invokeMapMethod<String,dynamic>('openTargetFd',{'filename':name}) : null;
      if(scoped && fd==null) throw StateError('No media descriptor');
      final id=ffi.startDownload(url:'$base/${bad?"range/5mb.bin":path}',saveDir:root.path,filename:name,
          outputFd:fd?['fd'],expectedSha256:bad?'0'*64:hashes[path.startsWith('unknown')?'unknown_clean_256k':path.startsWith('stream')?'50mb':'5mb']);
      final sw=Stopwatch()..start();
      try {
        if(id<=0) throw StateError('start');
        var done=false;
        while(!done && sw.elapsed.inSeconds<100){
          await Future<void>.delayed(const Duration(milliseconds:30));
          for(final event in ffi.pollEvents()){
            if(event['id']!=id || event['type']=='progress') continue;
            done=bad ? (event['type']=='failed' && event['reason'] is Map &&
                event['reason']['kind']=='checksum_mismatch') : event['type']=='completed';
            if(!done) throw StateError('unexpected result $path ${event['type']} ${event['reason']}');
          }
        }
        if(!done){ffi.cancelDownload(id);throw StateError('timeout');}
        log('PASS $path scoped=$scoped ${sw.elapsedMilliseconds}ms');
      } finally {
        if(fd!=null && await channel.invokeMethod<bool>('finishTargetFd',{'uri':fd['uri'],'publish':false})!=true) {
          throw StateError('fixture cleanup failed');
        }
      }
    }
    passed = true;
    log('PASS all');
  } catch(e) {log('FAIL $e');}
  for (final entity in root.listSync(followLinks:false)) {
    if(entity is File && entity.uri.pathSegments.last.startsWith('pakdm-test-')) {
      await entity.delete();
    }
  }
  if (isolated) exit(passed ? 0 : 1);
  await app.main(args);
}
