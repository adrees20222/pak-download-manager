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

  test('MediaService.buildNetscapeCookieFile formats cookies safely', () {
    final txt = MediaService.buildNetscapeCookieFile(
      'sessionid=abc123; csrftoken=xyz789; bad\nname=val; malformed',
      Uri.parse('https://www.instagram.com/reels/DeRxxUJxSgd/'),
    );
    expect(txt, startsWith('# Netscape HTTP Cookie File\n'));
    expect(txt, contains('.instagram.com\tTRUE\t/\tTRUE\t0\tsessionid\tabc123'));
    expect(txt, contains('.instagram.com\tTRUE\t/\tTRUE\t0\tcsrftoken\txyz789'));
    expect(txt, isNot(contains('malformed')));
    expect(txt, isNot(contains('bad\nname')));
  });

  test('MediaService.sanitizeTitle strips unsafe chars and trailing dots', () {
    expect(MediaService.sanitizeTitle('...   '), 'video');
    expect(MediaService.sanitizeTitle('My:Video*Name?.'), 'My_Video_Name');
  });
}
