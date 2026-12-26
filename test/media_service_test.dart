import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/services/browser_sniffer_service.dart';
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

  group('YouTubeUrlClassifier', () {
    test('classifies watch?v=...&list=RD... (Mix) as single video, not openable playlist', () {
      final c = MediaService.classifyYouTubeUrl(
        'https://www.youtube.com/watch?v=fIP9_62vh3Q&list=RDW_LoUQcWlBM&index=3',
      );
      expect(c.kind, YouTubeUrlKind.singleVideoInPlaylist);
      expect(c.videoId, 'fIP9_62vh3Q');
      expect(c.playlistId, 'RDW_LoUQcWlBM');
      expect(c.isAutoMix, isTrue);
      expect(c.shouldExtractPlaylistByDefault, isFalse);
      expect(c.hasOpenablePlaylist, isFalse);
      expect(c.canonicalSingleVideoUrl, 'https://www.youtube.com/watch?v=fIP9_62vh3Q');
    });

    test('classifies watch?v=...&list=PL... as single video with openable playlist option', () {
      final c = MediaService.classifyYouTubeUrl(
        'https://www.youtube.com/watch?list=PLlYsrzDvIU9Rl3KTGvX2tPr6yBwPPjaH0&v=a18py61_F_w&index=2',
      );
      expect(c.kind, YouTubeUrlKind.singleVideoInPlaylist);
      expect(c.videoId, 'a18py61_F_w');
      expect(c.playlistId, 'PLlYsrzDvIU9Rl3KTGvX2tPr6yBwPPjaH0');
      expect(c.isAutoMix, isFalse);
      expect(c.shouldExtractPlaylistByDefault, isFalse);
      expect(c.hasOpenablePlaylist, isTrue);
      expect(
        c.canonicalPlaylistUrl,
        'https://www.youtube.com/playlist?list=PLlYsrzDvIU9Rl3KTGvX2tPr6yBwPPjaH0',
      );
    });

    test('classifies explicit playlist URLs as fullPlaylist', () {
      final c = MediaService.classifyYouTubeUrl(
        'https://youtube.com/playlist?list=PLlYsrzDvIU9Rl3KTGvX2tPr6yBwPPjaH0&si=dsGq-UQG39mTpOHo',
      );
      expect(c.kind, YouTubeUrlKind.fullPlaylist);
      expect(c.videoId, isNull);
      expect(c.playlistId, 'PLlYsrzDvIU9Rl3KTGvX2tPr6yBwPPjaH0');
      expect(c.shouldExtractPlaylistByDefault, isTrue);
    });

    test('classifies youtu.be, shorts, live, embed, music.youtube.com as singleVideo', () {
      final samples = <String, String>{
        'https://youtu.be/fIP9_62vh3Q?si=abc': 'fIP9_62vh3Q',
        'https://www.youtube.com/shorts/fIP9_62vh3Q?feature=share': 'fIP9_62vh3Q',
        'https://m.youtube.com/live/fIP9_62vh3Q?feature=share': 'fIP9_62vh3Q',
        'https://www.youtube-nocookie.com/embed/fIP9_62vh3Q': 'fIP9_62vh3Q',
        'https://music.youtube.com/watch?v=fIP9_62vh3Q': 'fIP9_62vh3Q',
      };
      for (final entry in samples.entries) {
        final c = MediaService.classifyYouTubeUrl(entry.key);
        expect(c.kind, YouTubeUrlKind.singleVideo, reason: entry.key);
        expect(c.videoId, entry.value, reason: entry.key);
        expect(c.shouldExtractPlaylistByDefault, isFalse, reason: entry.key);
      }
    });

    test('handles duplicate query params and rejects non-YouTube URLs', () {
      final dup = MediaService.classifyYouTubeUrl(
        'https://www.youtube.com/watch?v=&v=fIP9_62vh3Q',
      );
      expect(dup.kind, YouTubeUrlKind.singleVideo);
      expect(dup.videoId, 'fIP9_62vh3Q');

      expect(
        MediaService.classifyYouTubeUrl('https://vimeo.com/12345').kind,
        YouTubeUrlKind.notYouTube,
      );
      expect(
        MediaService.classifyYouTubeUrl('not a url').kind,
        YouTubeUrlKind.notYouTube,
      );
    });
  });

  group('MediaService.classifyYtDlpError', () {
    test('classifies bot check, login, geo, missing JS runtime, and rate limits', () {
      expect(
        MediaService.classifyYtDlpError(
          'ERROR: [youtube] 2Y0R7seNpWY: Sign in to confirm you\'re not a bot.',
        ).kind,
        YtDlpErrorKind.botCheck,
      );
      expect(
        MediaService.classifyYtDlpError('Sign in to confirm your age').kind,
        YtDlpErrorKind.ageOrLogin,
      );
      expect(
        MediaService.classifyYtDlpError(
          'The uploader has not made this video available in your country',
        ).kind,
        YtDlpErrorKind.geoBlocked,
      );
      expect(
        MediaService.classifyYtDlpError(
          'WARNING: No supported JavaScript runtime could be found (EJS)',
        ).kind,
        YtDlpErrorKind.missingJsRuntime,
      );
      expect(
        MediaService.classifyYtDlpError('HTTP Error 429: Too Many Requests').kind,
        YtDlpErrorKind.rateLimited,
      );
    });
  });

  group('BrowserSnifferService safety', () {
    test('flags executable downloads while allowing normal media/docs', () {
      expect(BrowserSnifferService.isDangerousExecutable('setup.exe'), isTrue);
      expect(
        BrowserSnifferService.isDangerousExecutable('https://bad.site/app.apk?v=1'),
        isTrue,
      );
      expect(BrowserSnifferService.isDangerousExecutable('installer.msi'), isTrue);
      expect(BrowserSnifferService.isDangerousExecutable('movie.mp4'), isFalse);
      expect(BrowserSnifferService.isDangerousExecutable('archive.zip'), isFalse);
    });
  });
}
