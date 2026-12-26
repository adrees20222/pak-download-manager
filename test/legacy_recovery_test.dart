import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/app_profile.dart';
import 'package:pak_download_manager/services/legacy_recovery.dart';

void main(){
  test('authenticated debug recovery maps metadata names, writes receipt, and never changes sources',() async {
    final tmp=await Directory.systemTemp.createTemp('pak-recovery-');
    AppProfile.setOverridesForTest(isDebug:true,supportDir:tmp.path,configDir:tmp.path);
    addTearDown(()async{AppProfile.clearOverridesForTest();await tmp.delete(recursive:true);});
    final lock=File('${tmp.path}/vault_lock.json');
    final salt=List<int>.filled(16,1);
    final hex='01'*16;
    String hash(String text)=>sha256.convert(utf8.encode(text)).toString();
    var digest=hash('$hex:1234');
    for(var i=0;i<2000;i++){digest=hash('$digest:$hex:$i');}
    final config=jsonEncode({'algo':'sha256_iter_v2','salt':base64Encode(salt),'hash':digest});
    await lock.writeAsString(config);
    final src=await Directory('${tmp.path}/.vault').create();
    final original=File('${src.path}/fixture.pakv');
    final data=List<int>.generate(8192,(i)=>i%251);
    await original.writeAsBytes(data);
    final dest=Directory('${tmp.path}/copies');
    await expectLater(LegacyRecovery.export('invalid',dest),throwsFormatException);
    expect(await dest.exists(),isFalse);

    final legacyMeta = [
      {'finalPath': original.path, 'filename': 'secret_report.pdf', 'isVaulted': true},
    ];
    for(var i=0;i<2;i++){
      expect(await LegacyRecovery.export('1234',dest,legacyItems:legacyMeta),1);
    }
    final exportedFiles=await dest
        .list(recursive:true)
        .where((f)=>f is File && !f.path.endsWith('recovery_receipt.json'))
        .cast<File>()
        .toList();
    expect(exportedFiles.length,2);
    expect(exportedFiles.every((f) => f.path.endsWith('secret_report.pdf')), isTrue);
    expect(await exportedFiles.first.readAsBytes(),await exportedFiles.last.readAsBytes());

    final receipts = await dest
        .list(recursive: true)
        .where((f) => f is File && f.path.endsWith('recovery_receipt.json'))
        .cast<File>()
        .toList();
    expect(receipts.length, 2);
    final receiptText = await receipts.first.readAsString();
    expect(receiptText.contains('1234'), isFalse);
    final receiptJson = jsonDecode(receiptText) as Map<String, dynamic>;
    expect(receiptJson['exportedCount'], 1);
    expect(receiptJson['originalsUntouched'], isTrue);

    expect(await original.readAsBytes(),data);
    expect(await lock.readAsString(),config);
  });

  test('read-only legacy pre-v1.6.2 PIN hash format verifies and exports orphan .pakv safely', () async {
    final tmp = await Directory.systemTemp.createTemp('pak-recovery-v1-');
    AppProfile.setOverridesForTest(isDebug: true, supportDir: tmp.path, configDir: tmp.path);
    addTearDown(() async {
      AppProfile.clearOverridesForTest();
      await tmp.delete(recursive: true);
    });

    // Synthesize exact legacy pre-v1.6.2 lock format (no 'algo' field).
    final salt = List<int>.generate(16, (i) => i + 3);
    final input = utf8.encode('4321');
    final state = Uint8List.fromList([...salt, ...input]);
    for (var round = 0; round < 10000; round++) {
      var acc = 0x9E3779B9 ^ round;
      for (var i = 0; i < state.length; i++) {
        acc = ((acc << 5) - acc + state[i]) & 0xFFFFFFFF;
        state[i] = (state[i] ^ (acc & 0xFF) ^ ((acc >> 8) & 0xFF)) & 0xFF;
      }
    }
    final legacyHash = List<int>.filled(32, 0);
    for (var i = 0; i < state.length; i++) {
      legacyHash[i % 32] = (legacyHash[i % 32] ^ state[i]) & 0xFF;
    }

    final lock = File('${tmp.path}/vault_lock.json');
    final config = jsonEncode({
      'salt': base64Encode(salt),
      'hash': base64Encode(legacyHash),
    });
    await lock.writeAsString(config);

    final src = await Directory('${tmp.path}/.vault').create();
    final orphan = File('${src.path}/orphan_1.pakv');
    await orphan.writeAsBytes(List<int>.filled(512, 0x42));

    final dest = Directory('${tmp.path}/v1_out');
    expect(await LegacyRecovery.export('4321', dest), 1);
    final exported = await dest
        .list(recursive: true)
        .where((f) => f is File && f.path.endsWith('file-1.bin'))
        .toList();
    expect(exported.length, 1);
    // Lock config and original .pakv remain completely untouched
    expect(await lock.readAsString(), config);
    expect((await orphan.readAsBytes()).length, 512);
  });
}
