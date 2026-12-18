import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/media_service.dart';

void main() {
  test('MediaService builds safe yt-dlp arguments with --ignore-config', () {
    final args = MediaService.buildArguments(
      url: 'https://www.tiktok.com/@user/video/123',
      saveDir: 'C:/Downloads',
      quality: MediaQuality.audioMp3,
      allowPlaylist: true,
      embedSubtitles: true,
      skipSponsors: true,
    );

    expect(args, contains('--ignore-config'));
    expect(args, contains('--yes-playlist'));
    expect(args, contains('--audio-format'));
    expect(args, contains('mp3'));
    expect(args, contains('--sponsorblock-remove'));
    expect(args.last, 'https://www.tiktok.com/@user/video/123');
  });
}
