import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pak_download_manager/services/app_profile.dart';

class BookmarkFolder {
  final String id;
  String name;
  int sortOrder;

  BookmarkFolder({
    required this.id,
    required this.name,
    required this.sortOrder,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'sort_order': sortOrder,
      };

  factory BookmarkFolder.fromJson(Map<String, dynamic> json) => BookmarkFolder(
        id: (json['id'] ?? 'default').toString(),
        name: (json['name'] ?? 'Bookmarks').toString(),
        sortOrder: (json['sort_order'] as num?)?.toInt() ?? 0,
      );
}

class BrowserBookmark {
  final String id;
  String title;
  String url;
  String folderId;
  String? favicon;
  int sortOrder;
  final DateTime createdAt;
  DateTime updatedAt;

  BrowserBookmark({
    required this.id,
    required this.title,
    required this.url,
    this.folderId = 'default',
    this.favicon,
    required this.sortOrder,
    DateTime? createdAt,
    DateTime? updatedAt,
  })  : createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'url': url,
        'folder_id': folderId,
        'favicon': favicon,
        'sort_order': sortOrder,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
      };

  factory BrowserBookmark.fromJson(Map<String, dynamic> json) =>
      BrowserBookmark(
        id: (json['id'] ?? '').toString(),
        title: (json['title'] ?? 'Untitled').toString(),
        url: (json['url'] ?? '').toString(),
        folderId: (json['folder_id'] ?? 'default').toString(),
        favicon: json['favicon']?.toString(),
        sortOrder: (json['sort_order'] as num?)?.toInt() ?? 0,
        createdAt: DateTime.tryParse(json['created_at']?.toString() ?? '') ??
            DateTime.now(),
        updatedAt: DateTime.tryParse(json['updated_at']?.toString() ?? '') ??
            DateTime.now(),
      );
}

/// Persistent user-managed bookmarks with folders, search, drag/long-press
/// reordering, duplicate URL prevention, sensitive query parameter stripping,
/// and Netscape HTML import/export.
class BookmarksService extends ChangeNotifier {
  static final BookmarksService shared = BookmarksService();

  static const Set<String> _sensitiveQueryKeys = {
    'token',
    'access_token',
    'refresh_token',
    'id_token',
    'auth',
    'authorization',
    'code',
    'session',
    'session_id',
    'sid',
    'key',
    'api_key',
    'apikey',
    'secret',
    'password',
    'passwd',
    'pwd',
    'sig',
    'signature',
    'jwt',
  };

  final List<BookmarkFolder> _folders = <BookmarkFolder>[];
  final List<BrowserBookmark> _bookmarks = <BrowserBookmark>[];
  bool _loaded = false;
  bool showBookmarksBar = true;

  List<BookmarkFolder> get folders => List.unmodifiable(_folders);
  List<BrowserBookmark> get bookmarks => List.unmodifiable(_bookmarks);

  /// Sanitizes a URL before saving: validates http/https, strips userinfo and
  /// sensitive auth/token query parameters, and normalizes scheme/host casing.
  static String? sanitizeBookmarkUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme.toLowerCase() != 'http' &&
            uri.scheme.toLowerCase() != 'https') ||
        uri.host.trim().isEmpty) {
      return null;
    }
    final cleanParams = <String, List<String>>{};
    uri.queryParametersAll.forEach((k, vals) {
      if (!_sensitiveQueryKeys.contains(k.toLowerCase())) {
        cleanParams[k] = vals;
      }
    });
    final cleaned = Uri(
      scheme: uri.scheme.toLowerCase(),
      host: uri.host.toLowerCase(),
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
      queryParameters: cleanParams.isEmpty ? null : cleanParams,
      fragment: uri.fragment.isNotEmpty ? uri.fragment : null,
    );
    return cleaned.toString();
  }

  static String _dedupKey(String sanitizedUrl) {
    return sanitizedUrl.replaceFirst(RegExp(r'/+$'), '').toLowerCase();
  }

  Future<File> _storageFile() async {
    final dir = await AppProfile.supportDirectory();
    return File('${dir.path}${Platform.pathSeparator}browser_bookmarks.json');
  }

  Future<void> init({bool forceReload = false}) async {
    if (_loaded && !forceReload) return;
    _loaded = true;
    final file = await _storageFile();
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, dynamic>) {
          showBookmarksBar = decoded['show_bar'] as bool? ?? true;
          _folders
            ..clear()
            ..addAll((decoded['folders'] as List? ?? const [])
                .whereType<Map>()
                .map((e) =>
                    BookmarkFolder.fromJson(Map<String, dynamic>.from(e))));
          _bookmarks
            ..clear()
            ..addAll((decoded['bookmarks'] as List? ?? const [])
                .whereType<Map>()
                .map((e) =>
                    BrowserBookmark.fromJson(Map<String, dynamic>.from(e))));
          final cleanedSeeds = _removeUntouchedLegacySeeds();
          _ensureDefaultFolder();
          _sortAll();
          if (cleanedSeeds) await _persist();
          notifyListeners();
          return;
        }
      } catch (_) {
        // Corrupt file falls back cleanly to starter bookmarks without crashing.
      }
    }
    _seedEmptyDefaults();
    await _persist();
    notifyListeners();
  }

  bool _removeUntouchedLegacySeeds() {
    const seeds = <String, (String, String, String, int)>{
      'bm_seed_0': ('YouTube', 'https://m.youtube.com', 'media', 0),
      'bm_seed_1': ('Instagram', 'https://www.instagram.com', 'media', 1),
      'bm_seed_2': ('TikTok', 'https://www.tiktok.com', 'media', 2),
      'bm_seed_3': ('Facebook', 'https://m.facebook.com', 'media', 3),
      'bm_seed_4': ('X', 'https://x.com', 'media', 4),
      'bm_seed_5': ('Archive.org', 'https://archive.org', 'tools', 5),
    };
    var changed = false;
    _bookmarks.removeWhere((bookmark) {
      final seed = seeds[bookmark.id];
      final isExactSeed = seed != null &&
          bookmark.title == seed.$1 &&
          bookmark.url == seed.$2 &&
          bookmark.folderId == seed.$3 &&
          bookmark.sortOrder == seed.$4 &&
          bookmark.favicon == null;
      // Seed 6 was migrated in older versions. Remove only its known untouched
      // historical values, preserving renamed, moved, or otherwise edited rows.
      final isKnownGitHubSeed = bookmark.id == 'bm_seed_6' &&
          bookmark.folderId == 'tools' &&
          bookmark.sortOrder == 6 &&
          bookmark.favicon == null &&
          ((bookmark.title == 'GitHub' &&
                  bookmark.url == 'https://github.com') ||
              (bookmark.title == 'PakDM GitHub' &&
                  bookmark.url ==
                      'https://github.com/adrees20222/pak-download-manager'));
      if (isExactSeed || isKnownGitHubSeed) changed = true;
      return isExactSeed || isKnownGitHubSeed;
    });
    return changed;
  }

  void _ensureDefaultFolder() {
    if (!_folders.any((f) => f.id == 'default')) {
      _folders.insert(
        0,
        BookmarkFolder(id: 'default', name: 'Favorites', sortOrder: 0),
      );
    }
  }

  void _seedEmptyDefaults() {
    _folders
      ..clear()
      ..addAll([
        BookmarkFolder(id: 'default', name: 'Favorites', sortOrder: 0),
        BookmarkFolder(id: 'media', name: 'Media', sortOrder: 1),
        BookmarkFolder(id: 'tools', name: 'Research', sortOrder: 2),
      ]);
    _bookmarks.clear();
  }

  void _sortAll() {
    _folders.sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    _bookmarks.sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
  }

  Future<void>? _pendingSave;

  // Serialize rapid edits so two operations never share the staging file.
  Future<void> _persist() => _pendingSave = (_pendingSave ?? Future<void>.value()).then((_) => _writeBookmarks());

  Future<void> _writeBookmarks() async {
    try {
      final file = await _storageFile();
      final tmp = File('${file.path}.tmp');
      final payload = const JsonEncoder.withIndent('  ').convert({
        'version': 1,
        'show_bar': showBookmarksBar,
        'folders': _folders.map((f) => f.toJson()).toList(),
        'bookmarks': _bookmarks.map((b) => b.toJson()).toList(),
      });
      await tmp.writeAsString(payload, flush: true);
      await tmp.rename(file.path);
    } catch (_) {}
  }

  BrowserBookmark? findByUrl(String rawUrl) {
    final clean = sanitizeBookmarkUrl(rawUrl);
    if (clean == null) return null;
    final key = _dedupKey(clean);
    for (final b in _bookmarks) {
      if (_dedupKey(b.url) == key) return b;
    }
    return null;
  }

  bool isBookmarked(String rawUrl) => findByUrl(rawUrl) != null;

  Future<BrowserBookmark?> addOrUpdate({
    required String url,
    required String title,
    String folderId = 'default',
    String? favicon,
  }) async {
    await init();
    final clean = sanitizeBookmarkUrl(url);
    if (clean == null) return null;
    final cleanTitle =
        title.trim().isNotEmpty ? title.trim() : (Uri.tryParse(clean)?.host ?? clean);
    final targetFolder =
        _folders.any((f) => f.id == folderId) ? folderId : 'default';

    final existing = findByUrl(clean);
    if (existing != null) {
      existing.title = cleanTitle;
      existing.folderId = targetFolder;
      if (favicon != null && favicon.isNotEmpty) existing.favicon = favicon;
      existing.updatedAt = DateTime.now();
      await _persist();
      notifyListeners();
      return existing;
    }

    final bm = BrowserBookmark(
      id: 'bm_${DateTime.now().microsecondsSinceEpoch}_${_bookmarks.length}',
      title: cleanTitle,
      url: clean,
      folderId: targetFolder,
      favicon: favicon,
      sortOrder: _bookmarks.length,
    );
    _bookmarks.add(bm);
    await _persist();
    notifyListeners();
    return bm;
  }

  Future<void> remove(String id) async {
    await init();
    _bookmarks.removeWhere((b) => b.id == id);
    for (var i = 0; i < _bookmarks.length; i++) {
      _bookmarks[i].sortOrder = i;
    }
    await _persist();
    notifyListeners();
  }

  Future<void> removeByUrl(String url) async {
    final found = findByUrl(url);
    if (found != null) await remove(found.id);
  }

  Future<BookmarkFolder> createFolder(String name) async {
    await init();
    final clean = name.trim().isEmpty ? 'Folder' : name.trim();
    final folder = BookmarkFolder(
      id: 'fld_${DateTime.now().microsecondsSinceEpoch}',
      name: clean,
      sortOrder: _folders.length,
    );
    _folders.add(folder);
    await _persist();
    notifyListeners();
    return folder;
  }

  Future<void> deleteFolder(String folderId) async {
    if (folderId == 'default') return;
    await init();
    _folders.removeWhere((f) => f.id == folderId);
    for (final b in _bookmarks) {
      if (b.folderId == folderId) b.folderId = 'default';
    }
    await _persist();
    notifyListeners();
  }

  Future<void> reorder(
    int oldIndex,
    int newIndex, {
    String? folderId,
    bool alreadyAdjusted = false,
  }) async {
    await init();
    final list = folderId == null
        ? List<BrowserBookmark>.from(_bookmarks)
        : _bookmarks.where((b) => b.folderId == folderId).toList();
    if (oldIndex < 0 || oldIndex >= list.length) return;
    if (!alreadyAdjusted && newIndex > oldIndex) newIndex -= 1;
    if (newIndex < 0 || newIndex >= list.length) return;
    final moved = list.removeAt(oldIndex);
    list.insert(newIndex, moved);
    if (folderId == null) {
      _bookmarks
        ..clear()
        ..addAll(list);
      for (var i = 0; i < _bookmarks.length; i++) {
        _bookmarks[i].sortOrder = i;
      }
    } else {
      final orderSlots = _bookmarks
          .where((b) => b.folderId == folderId)
          .map((b) => b.sortOrder)
          .toList()
        ..sort();
      for (var i = 0; i < list.length && i < orderSlots.length; i++) {
        list[i].sortOrder = orderSlots[i];
      }
      _sortAll();
    }
    await _persist();
    notifyListeners();
  }

  Future<void> setShowBookmarksBar(bool show) async {
    await init();
    showBookmarksBar = show;
    await _persist();
    notifyListeners();
  }

  List<BrowserBookmark> search(String query, {String? folderId}) {
    final q = query.trim().toLowerCase();
    return _bookmarks.where((b) {
      if (folderId != null && folderId != 'all' && b.folderId != folderId) {
        return false;
      }
      if (q.isEmpty) return true;
      return b.title.toLowerCase().contains(q) ||
          b.url.toLowerCase().contains(q);
    }).toList();
  }

  /// Exports bookmarks in standard Netscape HTML Bookmark format (compatible
  /// with Chrome, Firefox, Edge, and Brave).
  String exportNetscapeHtml() {
    final buf = StringBuffer()
      ..writeln('<!DOCTYPE NETSCAPE-Bookmark-file-1>')
      ..writeln('<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">')
      ..writeln('<TITLE>PakDM Bookmarks</TITLE>')
      ..writeln('<H1>PakDM Bookmarks</H1>')
      ..writeln('<DL><p>');
    for (final folder in _folders) {
      final items = _bookmarks.where((b) => b.folderId == folder.id).toList();
      buf.writeln('  <DT><H3>${_htmlEscape(folder.name)}</H3>');
      buf.writeln('  <DL><p>');
      for (final b in items) {
        final ts = b.createdAt.millisecondsSinceEpoch ~/ 1000;
        buf.writeln(
          '    <DT><A HREF="${_htmlEscape(b.url)}" ADD_DATE="$ts">${_htmlEscape(b.title)}</A>',
        );
      }
      buf.writeln('  </DL><p>');
    }
    buf.writeln('</DL><p>');
    return buf.toString();
  }

  /// Safely imports bookmarks from Netscape HTML; tolerates malformed/invalid
  /// HTML without crashing and skips non-HTTP(S) / duplicate links.
  Future<({int imported, int skipped})> importNetscapeHtml(String html) async {
    await init();
    if (html.trim().isEmpty) return (imported: 0, skipped: 0);
    int imported = 0;
    int skipped = 0;
    final linkRe = RegExp(
      r'''<a\b[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>''',
      caseSensitive: false,
      dotAll: true,
    );
    for (final m in linkRe.allMatches(html)) {
      final rawUrl = _htmlUnescape(m.group(1) ?? '');
      final rawTitle =
          _htmlUnescape((m.group(2) ?? '').replaceAll(RegExp(r'<[^>]+>'), ''))
              .trim();
      final clean = sanitizeBookmarkUrl(rawUrl);
      if (clean == null || isBookmarked(clean)) {
        skipped++;
        continue;
      }
      final bm = await addOrUpdate(
        url: clean,
        title: rawTitle.isNotEmpty ? rawTitle : clean,
      );
      if (bm != null) {
        imported++;
      } else {
        skipped++;
      }
    }
    return (imported: imported, skipped: skipped);
  }

  static String _htmlEscape(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  static String _htmlUnescape(String s) => s
      .replaceAll('&quot;', '"')
      .replaceAll('&gt;', '>')
      .replaceAll('&lt;', '<')
      .replaceAll('&amp;', '&');

  @visibleForTesting
  void resetForTest() {
    _loaded = false;
    _folders.clear();
    _bookmarks.clear();
    showBookmarksBar = true;
  }
}
