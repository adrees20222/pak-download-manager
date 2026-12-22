import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:pak_download_manager/services/browser_sniffer_service.dart';
import 'package:pak_download_manager/services/download_controller.dart';
import 'package:pak_download_manager/services/media_service.dart';
import 'package:pak_download_manager/widgets/media_download_dialog.dart';
import 'package:pak_download_manager/widgets/torrent_picker_dialog.dart';

class _BrowserTabState {
  final int id;
  String url; // empty = Browser Home / Speed-Dial Page
  String title;
  InAppWebViewController? webCtrl;
  final List<SniffedMedia> detected = [];
  bool loading = false;
  double progress = 0;

  _BrowserTabState({
    required this.id,
    this.url = '',
    this.title = 'Home',
  });
}

/// Real Multi-Tab Built-In Chromium Browser with a clean Browser Home / Speed-Dial Page.
class BrowserTabView extends StatefulWidget {
  const BrowserTabView({
    super.key,
    required this.controller,
    this.initialUrl,
  });

  final DownloadController controller;
  final String? initialUrl;

  @override
  State<BrowserTabView> createState() => _BrowserTabViewState();
}

class _BrowserTabViewState extends State<BrowserTabView> {
  final List<_BrowserTabState> _tabs = [];
  int _activeIndex = 0;
  int _nextTabId = 1;
  final TextEditingController _urlCtrl = TextEditingController();
  bool _adBlockEnabled = true;
  int _blockedAdsCount = 0;
  final List<(String, String)> _bookmarks = [
    ('YouTube', 'https://m.youtube.com'),
    ('Instagram', 'https://www.instagram.com'),
    ('TikTok', 'https://www.tiktok.com'),
    ('Facebook', 'https://m.facebook.com'),
    ('X', 'https://x.com'),
    ('Archive.org', 'https://archive.org'),
  ];

  @override
  void initState() {
    super.initState();
    final startUrl = (widget.initialUrl ?? '').trim();
    _tabs.add(_BrowserTabState(
      id: _nextTabId++,
      url: startUrl,
      title: startUrl.isEmpty ? 'Browser Home' : 'Loading...',
    ));
    _urlCtrl.text = startUrl;
  }

  @override
  void didUpdateWidget(covariant BrowserTabView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final incoming = (widget.initialUrl ?? '').trim();
    if (incoming.isNotEmpty && incoming != (oldWidget.initialUrl ?? '').trim()) {
      _openInNewTab(incoming);
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  _BrowserTabState get _activeTab => _tabs[_activeIndex];

  void _openInNewTab([String url = '']) {
    setState(() {
      _tabs.add(_BrowserTabState(
        id: _nextTabId++,
        url: url,
        title: url.isEmpty ? 'Browser Home' : 'Loading...',
      ));
      _activeIndex = _tabs.length - 1;
      _urlCtrl.text = url;
    });
  }

  void _closeTab(int index) {
    if (_tabs.length <= 1) {
      setState(() {
        _tabs[0].url = '';
        _tabs[0].title = 'Browser Home';
        _tabs[0].detected.clear();
        _urlCtrl.text = '';
      });
      return;
    }
    setState(() {
      _tabs.removeAt(index);
      if (_activeIndex >= _tabs.length) {
        _activeIndex = _tabs.length - 1;
      }
      _urlCtrl.text = _activeTab.url;
    });
  }

  String? _lastHandledTorrent;
  DateTime? _lastHandledTorrentAt;

  void _handleTorrentOrMagnet(String url) {
    final clean = url.trim();
    if (clean.isEmpty) return;
    final now = DateTime.now();
    if (_lastHandledTorrent == clean &&
        _lastHandledTorrentAt != null &&
        now.difference(_lastHandledTorrentAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastHandledTorrent = clean;
    _lastHandledTorrentAt = now;
    TorrentPickerDialog.show(
      context,
      controller: widget.controller,
      source: clean,
    );
  }

  String _guessRequestType(String url) {
    final lower = url.toLowerCase();
    if (lower.endsWith('.js') || lower.contains('.js?')) return 'script';
    if (lower.endsWith('.css') || lower.contains('.css?')) return 'stylesheet';
    if (lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.gif')) {
      return 'image';
    }
    return 'other';
  }

  void _navigateActive(String raw) {
    var target = raw.trim();
    if (target.isEmpty) return;
    if (BrowserSnifferService.isTorrentOrMagnet(target)) {
      _handleTorrentOrMagnet(target);
      return;
    }
    if (!target.startsWith('http://') && !target.startsWith('https://')) {
      final looksLikeHost = !target.contains(' ') &&
          (RegExp(r'^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}(/.*)?$').hasMatch(target) ||
              target.startsWith('localhost') ||
              RegExp(r'^\d{1,3}(\.\d{1,3}){3}(:\d+)?(/.*)?$').hasMatch(target));
      target = looksLikeHost
          ? 'https://$target'
          : 'https://www.google.com/search?q=${Uri.encodeComponent(target)}';
    }
    final tab = _activeTab;
    final wasHome = tab.url.isEmpty;
    setState(() {
      tab.url = target;
      tab.title = target;
      tab.detected.clear();
      _urlCtrl.text = target;
    });
    if (!wasHome) {
      tab.webCtrl?.loadUrl(urlRequest: URLRequest(url: WebUri(target)));
    }
  }

  void _goHome() {
    setState(() {
      _activeTab.url = '';
      _activeTab.title = 'Browser Home';
      _activeTab.detected.clear();
      _urlCtrl.text = '';
    });
  }

  void _addDetected(_BrowserTabState tab, SniffedMedia media) {
    if (tab.detected.any((m) => m.url == media.url)) return;
    if (!mounted) return;
    setState(() {
      tab.detected.insert(0, media);
      if (tab.detected.length > 30) tab.detected.removeLast();
    });
  }

  Future<String?> _readCookiesForUrl(String url) async {
    try {
      final cm = CookieManager.instance();
      final list = await cm.getCookies(url: WebUri(url));
      if (list.isEmpty) return null;
      return list.map((c) => '${c.name}=${c.value}').join('; ');
    } catch (_) {
      return null;
    }
  }

  Future<void> _downloadMedia(SniffedMedia media) async {
    final pageUrl = _activeTab.url;
    final cookies = await _readCookiesForUrl(media.url) ??
        (pageUrl.isNotEmpty ? await _readCookiesForUrl(pageUrl) : null);
    final ext = media.kind == 'audio'
        ? 'm4a'
        : (media.kind == 'hls' || media.kind == 'dash' || media.kind == 'mp4')
            ? 'mp4'
            : null;
    final safeName = media.title
        .replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_')
        .trim();
    final filename = (ext != null && !safeName.toLowerCase().endsWith('.$ext'))
        ? '$safeName.$ext'
        : (safeName.isNotEmpty ? safeName : null);

    widget.controller.addDownload(
      url: media.url,
      filename: filename,
      sourcePageUrl: pageUrl.isNotEmpty ? pageUrl : null,
      referer: media.referer ?? (pageUrl.isNotEmpty ? pageUrl : null),
      cookies: cookies,
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Queued: ${filename ?? media.url}')),
      );
    }
  }

  Future<void> _saveOfflineBundle() async {
    final tab = _activeTab;
    final ctrl = tab.webCtrl;
    if (ctrl == null || tab.url.isEmpty) return;
    final html = (await ctrl.getHtml()) ?? '';
    final imgs = await ctrl.evaluateJavascript(
      source:
          "Array.from(document.querySelectorAll('img[src],video[src],source[src]')).map(e => e.getAttribute('src')).filter(Boolean);",
    );
    final assetUrls =
        (imgs is List) ? imgs.whereType<String>().toList() : <String>[];
    final cookies = await _readCookiesForUrl(tab.url);
    final res = await BrowserSnifferService.saveOfflineStudyBundle(
      pageUrl: tab.url,
      pageTitle: tab.title,
      htmlContent: html,
      assetUrls: assetUrls,
      saveRootDir: widget.controller.defaultSaveDir,
      cookies: cookies,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Saved Offline Bundle (${res['assetsSaved']} assets) to ${res['dir']}',
        ),
      ),
    );
  }

  void _showDetectedSheet() {
    final items = _activeTab.detected;
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: items.length,
        itemBuilder: (ctx, i) {
          final m = items[i];
          return ListTile(
            leading: Icon(
              m.kind == 'audio'
                  ? Icons.audiotrack
                  : m.kind == 'file'
                      ? Icons.insert_drive_file
                      : Icons.video_file,
            ),
            title: Text(m.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              '${m.kind.toUpperCase()} • ${m.url}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                _downloadMedia(m);
              },
              child: const Text('Download'),
            ),
          );
        },
      ),
    );
  }

  Widget _buildBrowserHome() {
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        const SizedBox(height: 12),
        const Icon(Icons.public_rounded, size: 52, color: Color(0xFF0E7C5B)),
        const SizedBox(height: 10),
        const Text(
          'PakDM Browser',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 4),
        Text(
          'Browse safely with ad-blocking, multi-tabs & automatic video detection.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 18),
        TextField(
          textInputAction: TextInputAction.search,
          onSubmitted: _navigateActive,
          decoration: InputDecoration(
            hintText: 'Search Google or enter website URL...',
            prefixIcon: const Icon(Icons.search),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(28),
            ),
          ),
        ),
        const SizedBox(height: 22),
        const Text(
          'Quick Sites & Bookmarks',
          textAlign: TextAlign.center,
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
        ),
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.center,
          runAlignment: WrapAlignment.center,
          spacing: 10,
          runSpacing: 10,
          children: _bookmarks.map((b) {
            return ActionChip(
              avatar: const Icon(Icons.language, size: 16),
              label: Text(b.$1),
              onPressed: () => _navigateActive(b.$2),
            );
          }).toList(),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final supported =
        !kIsWeb && (Platform.isAndroid || Platform.isWindows || Platform.isMacOS);
    if (!supported) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Built-in Chromium Browser is supported on Windows, Android, and macOS. On Linux, use the Chrome/Firefox extension.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    final tab = _activeTab;
    return Column(
      children: [
        // Multi-Tab Strip
        SizedBox(
          height: 38,
          child: Row(
            children: [
              Expanded(
                child: ListView.builder(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  itemCount: _tabs.length,
                  itemBuilder: (_, i) {
                    final t = _tabs[i];
                    final selected = i == _activeIndex;
                    return Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: InputChip(
                        selected: selected,
                        label: SizedBox(
                          width: 96,
                          child: Text(
                            t.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        onPressed: () => setState(() {
                          _activeIndex = i;
                          _urlCtrl.text = t.url;
                        }),
                        onDeleted: () => _closeTab(i),
                      ),
                    );
                  },
                ),
              ),
              IconButton(
                tooltip: 'New Tab',
                icon: const Icon(Icons.add_box_outlined, size: 20),
                onPressed: () => _openInNewTab(),
              ),
            ],
          ),
        ),
        // Navigation Bar
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 2, 6, 4),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Browser Home',
                icon: const Icon(Icons.home_outlined, size: 20),
                onPressed: _goHome,
              ),
              IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back, size: 20),
                onPressed: () => tab.webCtrl?.goBack(),
              ),
              IconButton(
                tooltip: 'Reload',
                icon: const Icon(Icons.refresh, size: 20),
                onPressed: () => tab.webCtrl?.reload(),
              ),
              Expanded(
                child: TextField(
                  controller: _urlCtrl,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: 'Search or enter URL...',
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24),
                    ),
                  ),
                  onSubmitted: _navigateActive,
                ),
              ),
              PopupMenuButton<String>(
                tooltip: _adBlockEnabled
                    ? 'Ad-Blocker ON ($_blockedAdsCount blocked)'
                    : 'Ad-Blocker OFF',
                icon: Icon(
                  _adBlockEnabled ? Icons.shield : Icons.shield_outlined,
                  size: 20,
                  color: _adBlockEnabled ? const Color(0xFF0E7C5B) : null,
                ),
                onSelected: (choice) {
                  final host = Uri.tryParse(tab.url)?.host.toLowerCase() ?? '';
                  setState(() {
                    if (choice == 'toggle_global') {
                      _adBlockEnabled = !_adBlockEnabled;
                    } else if (choice == 'toggle_site' && host.isNotEmpty) {
                      if (BrowserSnifferService.allowedExceptions.contains(host)) {
                        BrowserSnifferService.allowedExceptions.remove(host);
                      } else {
                        BrowserSnifferService.allowedExceptions.add(host);
                      }
                    }
                  });
                  tab.webCtrl?.reload();
                },
                itemBuilder: (_) {
                  final host = Uri.tryParse(tab.url)?.host.toLowerCase() ?? '';
                  final siteWhitelisted = host.isNotEmpty &&
                      BrowserSnifferService.allowedExceptions.contains(host);
                  return [
                    PopupMenuItem(
                      value: 'toggle_global',
                      child: Text(
                        _adBlockEnabled
                            ? 'Disable Ad-Blocker ($_blockedAdsCount blocked)'
                            : 'Enable Ad-Blocker',
                      ),
                    ),
                    if (host.isNotEmpty)
                      PopupMenuItem(
                        value: 'toggle_site',
                        child: Text(
                          siteWhitelisted
                              ? 'Enable Ad-Block on $host'
                              : 'Allow Ads on $host',
                        ),
                      ),
                  ];
                },
              ),
              if (tab.url.isNotEmpty)
                IconButton(
                  tooltip: 'Save Offline Study Bundle',
                  icon: const Icon(Icons.save_alt_rounded, size: 20),
                  onPressed: _saveOfflineBundle,
                ),
            ],
          ),
        ),
        if (tab.loading)
          LinearProgressIndicator(value: tab.progress > 0 ? tab.progress : null),
        Expanded(
          child: IndexedStack(
            index: _activeIndex,
            children: _tabs.map((t) {
              if (t.url.isEmpty) {
                return _buildBrowserHome();
              }
              return Stack(
                key: ValueKey('tab_${t.id}'),
                children: [
                  InAppWebView(
                    initialUrlRequest: URLRequest(url: WebUri(t.url)),
                    initialSettings: InAppWebViewSettings(
                      javaScriptEnabled: true,
                      mediaPlaybackRequiresUserGesture: false,
                      useOnDownloadStart: true,
                      useShouldInterceptRequest: true,
                      useShouldOverrideUrlLoading: true,
                      supportMultipleWindows: true,
                      javaScriptCanOpenWindowsAutomatically: false,
                    ),
                    onWebViewCreated: (ctrl) {
                      t.webCtrl = ctrl;
                      ctrl.addJavaScriptHandler(
                        handlerName: 'pakdmMagnet',
                        callback: (args) {
                          if (args.isNotEmpty) {
                            final u = args.first?.toString() ?? '';
                            if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                              _handleTorrentOrMagnet(u);
                            }
                          }
                        },
                      );
                      ctrl.addJavaScriptHandler(
                        handlerName: 'pakdmMedia',
                        callback: (args) {
                          if (args.isNotEmpty && args.first is Map) {
                            final m = args.first as Map;
                            final u = m['url']?.toString() ?? '';
                            final classified = BrowserSnifferService.classifyUrl(
                              u,
                              pageTitle: m['title']?.toString() ?? t.title,
                              referer: m['referer']?.toString() ?? t.url,
                            );
                            if (classified != null) _addDetected(t, classified);
                          }
                        },
                      );
                    },
                    onLoadStart: (ctrl, url) async {
                      setState(() {
                        t.loading = true;
                        t.detected.clear();
                        if (url != null) {
                          t.url = url.toString();
                          if (t == _activeTab) _urlCtrl.text = t.url;
                        }
                      });
                      if (_adBlockEnabled && url != null) {
                        final pageUrl = url.toString();
                        final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
                        if (host.isEmpty ||
                            !BrowserSnifferService.allowedExceptions.contains(host)) {
                          await ctrl.evaluateJavascript(
                            source: BrowserSnifferService.antiPopunderJs,
                          ).catchError((_) => null);
                        }
                      }
                    },
                    onLaunchingExternalUriScheme: (_, request) async {
                      final u = request.uri.toString();
                      if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                        _handleTorrentOrMagnet(u);
                        return LaunchingExternalUriSchemeResponse(
                          cancel: true,
                        );
                      }
                      return null;
                    },
                    onUpdateVisitedHistory: (ctrl, url, androidIsReload) async {
                      final next = url?.toString() ?? '';
                      if (next.isNotEmpty && next != t.url) {
                        setState(() {
                          t.url = next;
                          t.detected.clear();
                          if (t == _activeTab) _urlCtrl.text = next;
                        });
                        await ctrl.evaluateJavascript(
                          source: BrowserSnifferService.snifferJs,
                        );
                      }
                    },
                    onProgressChanged: (_, p) =>
                        setState(() => t.progress = p / 100.0),
                    onTitleChanged: (_, title) {
                      if (title != null && title.isNotEmpty) {
                        setState(() => t.title = title);
                      }
                    },
                    onLoadStop: (ctrl, url) async {
                      setState(() => t.loading = false);
                      if (_adBlockEnabled && url != null) {
                        final pageUrl = url.toString();
                        final css = BrowserSnifferService.cosmeticCss(pageUrl);
                        if (css.isNotEmpty) {
                          await ctrl.injectCSSCode(source: css);
                        }
                        final host = Uri.tryParse(pageUrl)?.host.toLowerCase() ?? '';
                        if (host.isEmpty ||
                            !BrowserSnifferService.allowedExceptions.contains(host)) {
                          await ctrl.evaluateJavascript(
                            source: BrowserSnifferService.antiPopunderJs,
                          );
                        }
                      }
                      await ctrl.evaluateJavascript(
                        source: BrowserSnifferService.snifferJs,
                      );
                    },
                    onCreateWindow: (_, createWindowAction) async {
                      final u = createWindowAction.request.url?.toString() ?? '';
                      if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                        _handleTorrentOrMagnet(u);
                        return false;
                      }
                      final pageHost = Uri.tryParse(t.url)?.host.toLowerCase() ?? '';
                      final targetHost = Uri.tryParse(u)?.host.toLowerCase() ?? '';
                      final siteWhitelisted = pageHost.isNotEmpty &&
                          BrowserSnifferService.allowedExceptions.contains(pageHost);
                      final isOAuthPopup = targetHost.contains('accounts.google.') ||
                          targetHost.contains('login.microsoftonline.') ||
                          targetHost.contains('appleid.apple.') ||
                          u.contains('/oauth') ||
                          u.contains('dialog/oauth') ||
                          targetHost == 'github.com' && u.contains('/login');
                      if (_adBlockEnabled && !siteWhitelisted && !isOAuthPopup) {
                        final isThirdParty = targetHost.isNotEmpty &&
                            pageHost.isNotEmpty &&
                            targetHost != pageHost &&
                            !targetHost.endsWith('.$pageHost');
                        if (u.isEmpty ||
                            isThirdParty ||
                            BrowserSnifferService.shouldBlockUrl(
                              u,
                              sourceUrl: t.url,
                              requestType: 'popup',
                            )) {
                          if (mounted) setState(() => _blockedAdsCount++);
                          return false;
                        }
                      }
                      if (u.isNotEmpty) {
                        _navigateActive(u);
                      }
                      return false;
                    },
                    shouldOverrideUrlLoading: (_, navAction) async {
                      final u = navAction.request.url?.toString() ?? '';
                      if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                        _handleTorrentOrMagnet(u);
                        return NavigationActionPolicy.CANCEL;
                      }
                      if (_adBlockEnabled &&
                          BrowserSnifferService.shouldBlockUrl(
                            u,
                            sourceUrl: t.url,
                            requestType: 'document',
                          )) {
                        setState(() => _blockedAdsCount++);
                        return NavigationActionPolicy.CANCEL;
                      }
                      return NavigationActionPolicy.ALLOW;
                    },
                    shouldInterceptRequest: (_, req) async {
                      final u = req.url.toString();
                      if (_adBlockEnabled &&
                          BrowserSnifferService.shouldBlockUrl(
                            u,
                            sourceUrl: t.url,
                            requestType: _guessRequestType(u),
                          )) {
                        if (mounted) setState(() => _blockedAdsCount++);
                        return WebResourceResponse(
                          contentType: 'text/plain',
                          statusCode: 204,
                          reasonPhrase: 'Blocked',
                          data: Uint8List(0),
                        );
                      }
                      final classified = BrowserSnifferService.classifyUrl(
                        u,
                        pageTitle: t.title,
                        referer: t.url,
                      );
                      if (classified != null) _addDetected(t, classified);
                      return null;
                    },
                    onDownloadStarting: (_, req) async {
                      final u = req.url.toString();
                      if (BrowserSnifferService.isTorrentOrMagnet(u)) {
                        _handleTorrentOrMagnet(u);
                        return DownloadStartResponse(
                          handled: true,
                          action: DownloadStartResponseAction.CANCEL,
                        );
                      }
                      String? fname = req.suggestedFilename;
                      if (fname != null &&
                          fname.toLowerCase().contains('filename=')) {
                        final m = RegExp(
                          r'''filename\*?=(?:UTF-8'')?["']?([^"';]+)["']?''',
                          caseSensitive: false,
                        ).firstMatch(fname);
                        if (m != null) {
                          fname = Uri.decodeComponent(m.group(1)!.trim());
                        }
                      }
                      final cookies = await _readCookiesForUrl(u);
                      widget.controller.addDownload(
                        url: u,
                        filename: fname,
                        referer: t.url,
                        cookies: cookies,
                        userAgent: req.userAgent,
                      );
                      if (mounted) {
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          SnackBar(
                            content: Text(
                              'Captured download: ${fname ?? u}',
                            ),
                          ),
                        );
                      }
                      return DownloadStartResponse(
                        handled: true,
                        action: DownloadStartResponseAction.CANCEL,
                      );
                    },
                  ),
                  if (t.detected.isNotEmpty ||
                      MediaService.isMediaSiteUrl(t.url))
                    Positioned(
                      right: 16,
                      bottom: 16,
                      child: FloatingActionButton(
                        heroTag: 'pakdm_dl_fab_${t.id}',
                        tooltip: t.detected.isNotEmpty
                            ? '${t.detected.length} Media Detected'
                            : 'Download Media',
                        onPressed: () {
                          if (t.detected.isNotEmpty &&
                              !MediaService.isMediaSiteUrl(t.url)) {
                            _showDetectedSheet();
                          } else {
                            MediaDownloadDialog.show(
                              context,
                              controller: widget.controller,
                              initialUrl: t.url,
                            );
                          }
                        },
                        child: Badge(
                          isLabelVisible: t.detected.isNotEmpty,
                          label: Text('${t.detected.length}'),
                          child: const Icon(Icons.download_rounded),
                        ),
                      ),
                    ),
                ],
              );
            }).toList(),
          ),
        ),
      ],
    );
  }
}
