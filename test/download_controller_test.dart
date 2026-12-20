import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/download_controller.dart';

void main() {
  test('DownloadCategory detects common file extensions', () {
    expect(DownloadCategory.fromFilename('movie.mp4'), DownloadCategory.video);
    expect(DownloadCategory.fromFilename('song.mp3'), DownloadCategory.music);
    expect(DownloadCategory.fromFilename('report.pdf'), DownloadCategory.documents);
    expect(DownloadCategory.fromFilename('archive.zip'), DownloadCategory.compressed);
    expect(DownloadCategory.fromFilename('installer.apk'), DownloadCategory.programs);
    expect(DownloadCategory.fromFilename('readme'), DownloadCategory.general);
  });

  test('DownloadItem formats bytes cleanly', () {
    expect(DownloadItem.formatBytes(500), '500 B');
    expect(DownloadItem.formatBytes(2048), '2.0 KB');
    expect(DownloadItem.formatBytes(5 * 1024 * 1024), '5.00 MB');
  });

  test('DownloadController.resolveUniqueFilename avoids disk & active collisions', () async {
    final tmp = await Directory.systemTemp.createTemp('pakdm_uniq_test_');
    try {
      await File('${tmp.path}${Platform.pathSeparator}video.mp4').writeAsString('a');
      await File('${tmp.path}${Platform.pathSeparator}video (1).mp4').writeAsString('b');

      expect(
        DownloadController.resolveUniqueFilename(tmp.path, 'fresh.mp4'),
        'fresh.mp4',
      );
      expect(
        DownloadController.resolveUniqueFilename(tmp.path, 'video.mp4'),
        'video (2).mp4',
      );
      expect(
        DownloadController.resolveUniqueFilename(
          tmp.path,
          'video.mp4',
          reservedNames: {'video (2).mp4'},
        ),
        'video (3).mp4',
      );
      expect(
        DownloadController.resolveUniqueFilename(
          tmp.path,
          'noext',
          reservedNames: {'NOEXT'},
        ),
        'noext (1)',
      );
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('DownloadController.buildPakDmDir appends PakDM subfolder cleanly', () {
    final sep = Platform.pathSeparator;
    expect(
      DownloadController.buildPakDmDir('C:${sep}Users${sep}Test${sep}Downloads'),
      'C:${sep}Users${sep}Test${sep}Downloads${sep}PakDM',
    );
    expect(
      DownloadController.buildPakDmDir('C:${sep}Users${sep}Test${sep}Downloads${sep}PakDM'),
      'C:${sep}Users${sep}Test${sep}Downloads${sep}PakDM',
    );
  });
}
