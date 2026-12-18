import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/models/download_item.dart';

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
}
