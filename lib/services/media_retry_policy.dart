import 'dart:io';

/// User-visible diagnostics are categories only. Never surface signed URLs or
/// session paths from process stderr in the queue.
enum MediaFailure {
  session('Cannot read the selected session. Check your browser profile.'),
  unavailable('This video is unavailable. Check the source before retrying.'),
  signIn('Sign in on the site and confirm access before retrying.'),
  verification('Verification required. Open the video and verify access.'),
  storage('Storage full. Free space before resuming.'),
  limit('Too many requests. This host is temporarily paused.'),
  expired('The media link expired. Refresh the source link.'),
  forbidden('Access denied (403). Check access to this video.'),
  network('Temporary network error. Check your connection.'),
  quality('Selected quality unavailable. Choose a different quality.'),
  other('Media download failed. Check the source or update the media tool.');

  const MediaFailure(this.label);
  final String label;
  static MediaFailure parse(String error) {
    final text = error.toLowerCase();
    if (text.contains('cookie') &&
        (text.contains('database') || text.contains('decrypt')))
      return session;
    if (text.contains('private video') ||
        text.contains('video unavailable') ||
        text.contains('video has been removed') ||
        text.contains('deleted video'))
      return unavailable;
    if (text.contains('no space left') || text.contains('disk full') ||
        text.contains('errno 28') || text.contains('winerror 112')) return storage;
    if (text.contains('429') || text.contains('too many requests')) return limit;
    if (text.contains('not a bot') || text.contains('captcha') ||
        text.contains('verification required') || text.contains('verify your')) {
      return verification;
    }
    if (text.contains('sign in') || text.contains('login required') ||
        text.contains('log in') || text.contains('sign-in required')) return signIn;
    if (text.contains('requested format is not available')) return quality;
    if (text.contains('expired') || text.contains('url has expired'))
      return expired;
    if (text.contains('403') || text.contains('forbidden')) return forbidden;
    if (RegExp(
      r'timed? out|connection (?:reset|refused|aborted)|temporar(?:y|ily)|network is unreachable|http error 50[0234]',
    ).hasMatch(text))
      return network;
    return other;
  }

  bool get needsUser => this == session || this == signIn || this == verification;
  bool retry(int attempt) =>
      (this == network && attempt < 2) || (this == expired && attempt == 0);
  String describe(MediaFailure? first) => first == null || first == this
      ? label
      : 'First attempt: ${first.label} Last attempt: $label';
}

class MediaBackoff {
  final _until = <String, DateTime>{};
  final _failures = <String, int>{};
  String _host(String url) {
    final h = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    return h == 'youtu.be' || h.endsWith('.youtube.com') ? 'youtube.com' : h;
  }

  bool waiting(String url, DateTime now) {
    final host = _host(url);
    final end = _until[host];
    if (end == null) return false;
    if (now.isBefore(end)) return true;
    _until.remove(host);
    return false;
  }

  void success(String url) => _failures.remove(_host(url));
  void failed(String url, MediaFailure failure, String error, DateTime now) {
    final host = _host(url);
    if (host.isEmpty) return;
    if (![
      MediaFailure.network,
      MediaFailure.limit,
      MediaFailure.forbidden,
    ].contains(failure))
      return;
    final count = (_failures[host] ?? 0) + 1;
    _failures[host] = count;
    if (failure != MediaFailure.limit && count < 3) return;
    _failures.remove(host);
    final value =
        RegExp(
          r'retry-after:\s*([^\r\n]+)',
          caseSensitive: false,
        ).firstMatch(error)?.group(1)?.trim() ??
        '';
    var end = now.add(
      Duration(seconds: failure == MediaFailure.limit ? 60 : 15),
    );
    final seconds = int.tryParse(value);
    if (seconds != null && seconds >= 0) {
      end = now.add(Duration(seconds: seconds.clamp(1, 86400)));
    } else {
      try {
        final date = HttpDate.parse(value);
        if (date.isAfter(now)) end = date;
      } on FormatException {
        /* keep bounded default */
      } on HttpException {
        /* invalid Retry-After */
      }
    }
    if (_until[host]?.isAfter(end) != true) _until[host] = end;
  }
}
