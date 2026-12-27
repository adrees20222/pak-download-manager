import 'package:flutter/foundation.dart';
import 'package:pak_download_manager/models/download_item.dart';
import 'package:pak_download_manager/services/url_sanitizer.dart';

/// Tracks up to 2 sanitized top-level recovery page URLs for a browser tab:
/// - Slot 1 (`lastUsefulGeneratorPage`): the working page immediately before a
///   download click.
/// - Slot 2 (`earlierStableLandingPage`): one earlier distinct stable page
///   (e.g. listing or file landing page before a short-lived generator redirect).
///
/// Never stores dead signed storage/CDN URLs or embedded credentials.
class RecoveryPageSlots {
  String? _slot1;
  String? _slot2;

  String? get lastUsefulGeneratorPage => _slot1;
  String? get earlierStableLandingPage => _slot2;

  void recordTopLevelNavigation(String rawUrl) {
    final clean = UrlSanitizer.sanitizeRecoveryPageUrl(rawUrl);
    if (clean == null || clean.isEmpty) return;
    if (_slot1 == clean) return;
    if (_slot1 != null && _isDistinctPage(_slot1!, clean)) {
      _slot2 = _slot1;
    }
    _slot1 = clean;
  }

  /// Synchronously snapshots both slots at click time (before any `await` or
  /// post-click redirect can mutate tab state).
  ({String? slot1, String? slot2}) captureSynchronously({
    bool isPrivate = false,
  }) {
    if (isPrivate) return (slot1: null, slot2: null);
    return (slot1: _slot1, slot2: _slot2);
  }

  void clear() {
    _slot1 = null;
    _slot2 = null;
  }

  static bool _isDistinctPage(String a, String b) {
    final ua = Uri.tryParse(a);
    final ub = Uri.tryParse(b);
    if (ua == null || ub == null) return a != b;
    return ua.host.toLowerCase() != ub.host.toLowerCase() || ua.path != ub.path;
  }
}

/// Captures a single candidate download click inside a dedicated Recovery Tab.
/// Keeps exact raw URL bytes in memory only — never written raw to logs/JSON.
class CandidateCapture {
  final String sessionToken;
  final int tabId;
  final String url;
  final String? suggestedFilename;
  final String? cookies;
  final String? userAgent;
  final String? scopedReferer;
  final DateTime capturedAt;

  CandidateCapture({
    required this.sessionToken,
    required this.tabId,
    required this.url,
    this.suggestedFilename,
    this.cookies,
    this.userAgent,
    this.scopedReferer,
    DateTime? capturedAt,
  }) : capturedAt = capturedAt ?? DateTime.now();
}

enum AddressRefreshPhase {
  browsing,
  verifying,
  needsUserDecision,
  resumed,
  cancelled,
}

/// Active recovery session bound strictly to one task's immutable identity
/// `(taskUuid, generation, checkpointRevision)` and one dedicated recovery tab.
class AddressRefreshSession {
  final String sessionToken;
  final String taskUuid;
  final int uiId;
  final String filename;
  final int savedBytes;
  final int? totalBytes;
  final int generation;
  final int checkpointRevision;
  final String? primaryRecoveryPage;
  final String? fallbackRecoveryPage;
  final DateTime createdAt;
  final DateTime expiresAt;

  int? recoveryTabId;
  final Set<int> approvedChildTabIds = <int>{};
  bool usingFallbackPage = false;
  AddressRefreshPhase phase = AddressRefreshPhase.browsing;
  CandidateCapture? activeCandidate;
  String? statusMessage;

  AddressRefreshSession({
    required this.sessionToken,
    required this.taskUuid,
    required this.uiId,
    required this.filename,
    required this.savedBytes,
    this.totalBytes,
    required this.generation,
    required this.checkpointRevision,
    this.primaryRecoveryPage,
    this.fallbackRecoveryPage,
    DateTime? createdAt,
    Duration timeout = const Duration(minutes: 15),
  })  : createdAt = createdAt ?? DateTime.now(),
        expiresAt = (createdAt ?? DateTime.now()).add(timeout);

  bool get isExpired => DateTime.now().isAfter(expiresAt);
  bool get isActive =>
      phase != AddressRefreshPhase.cancelled &&
      phase != AddressRefreshPhase.resumed &&
      !isExpired;

  String? get currentTargetPage => usingFallbackPage
      ? fallbackRecoveryPage
      : (primaryRecoveryPage ?? fallbackRecoveryPage);

  bool get hasUnusedFallback =>
      !usingFallbackPage &&
      primaryRecoveryPage != null &&
      fallbackRecoveryPage != null &&
      fallbackRecoveryPage != primaryRecoveryPage;

  bool matchesTab(int tabId) =>
      tabId == recoveryTabId || approvedChildTabIds.contains(tabId);
}

/// Singleton coordinator managing at most ONE active Refresh Download Address
/// session at a time (P2-A). Never persists active browser tab handles across
/// restarts so crashes always restore tasks paused cleanly.
class AddressRefreshCoordinator extends ChangeNotifier {
  static final AddressRefreshCoordinator shared = AddressRefreshCoordinator();

  AddressRefreshSession? _active;

  AddressRefreshSession? get activeSession {
    final s = _active;
    if (s == null) return null;
    if (s.isExpired && s.phase != AddressRefreshPhase.cancelled) {
      s.phase = AddressRefreshPhase.cancelled;
      s.statusMessage = 'Recovery session timed out.';
      _active = null;
      return null;
    }
    return s;
  }

  bool get hasActiveSession => activeSession != null;

  /// Only direct HTTP(S) / Android SAF file downloads are eligible for
  /// Refresh Download Address (never completed items, torrents, bundles, or
  /// remuxed media streams).
  static bool isEligibleForRefresh(
    DownloadItem item, {
    required bool featureEnabled,
  }) {
    if (!featureEnabled) return false;
    if (item.status == DownloadItemStatus.completed) return false;
    return item.taskKind == TaskKind.http || item.taskKind == TaskKind.saf;
  }

  /// Scopes `Referer` strictly to prevent leaking temporary generator URLs
  /// across origins when sending a candidate request.
  static String? scopeRefererForCandidate(String? pageUrl, String candidateUrl) {
    if (pageUrl == null || pageUrl.trim().isEmpty) return null;
    final pageUri = Uri.tryParse(pageUrl.trim());
    final candUri = Uri.tryParse(candidateUrl.trim());
    if (pageUri == null || candUri == null || pageUri.host.isEmpty) {
      return null;
    }
    final sameScheme = pageUri.scheme.toLowerCase() == candUri.scheme.toLowerCase();
    final sameHost = pageUri.host.toLowerCase() == candUri.host.toLowerCase();
    final pPort = pageUri.hasPort
        ? pageUri.port
        : (pageUri.scheme == 'https' ? 443 : 80);
    final cPort = candUri.hasPort
        ? candUri.port
        : (candUri.scheme == 'https' ? 443 : 80);
    if (sameScheme && sameHost && pPort == cPort) {
      return UrlSanitizer.sanitizeRecoveryPageUrl(pageUrl) ??
          '${pageUri.scheme}://${pageUri.host}${pageUri.hasPort ? ':${pageUri.port}' : ''}/';
    }
    // Cross-origin: send origin-only (never leak temporary generator path/query!)
    if (pageUri.scheme == 'https' && candUri.scheme == 'http') {
      return null;
    }
    return '${pageUri.scheme}://${pageUri.host}${pageUri.hasPort ? ':${pageUri.port}' : ''}/';
  }

  /// Starts a fresh recovery session bound to [item]. Replaces any prior
  /// session cleanly (caller should confirm with user if [hasActiveSession]).
  AddressRefreshSession startSession(
    DownloadItem item, {
    Duration timeout = const Duration(minutes: 15),
  }) {
    if (_active != null) {
      _active!.phase = AddressRefreshPhase.cancelled;
    }
    final slot1 = UrlSanitizer.sanitizeRecoveryPageUrl(item.sourcePageUrl) ??
        UrlSanitizer.sanitizeRecoveryPageUrl(item.referer);
    final slot2 = UrlSanitizer.sanitizeRecoveryPageUrl(item.fallbackPageUrl);
    final session = AddressRefreshSession(
      sessionToken: generateTaskUuid(),
      taskUuid: item.taskUuid,
      uiId: item.uiId,
      filename: item.lockedFilename ?? item.filename,
      savedBytes: item.downloadedBytes,
      totalBytes: item.totalBytes,
      generation: item.generation,
      checkpointRevision: item.checkpointRevision,
      primaryRecoveryPage: slot1,
      fallbackRecoveryPage: (slot2 != null && slot2 != slot1) ? slot2 : null,
      timeout: timeout,
    );
    _active = session;
    notifyListeners();
    return session;
  }

  void bindRecoveryTab(String sessionToken, int tabId) {
    final s = activeSession;
    if (s == null || s.sessionToken != sessionToken) return;
    s.recoveryTabId = tabId;
    notifyListeners();
  }

  void approveChildTab(String sessionToken, int childTabId) {
    final s = activeSession;
    if (s == null || s.sessionToken != sessionToken) return;
    s.approvedChildTabIds.add(childTabId);
    notifyListeners();
  }

  bool isSessionValid(String sessionToken, {DownloadItem? currentItem}) {
    final s = activeSession;
    if (s == null || s.sessionToken != sessionToken || !s.isActive) {
      return false;
    }
    if (currentItem != null) {
      if (currentItem.taskUuid != s.taskUuid ||
          currentItem.generation != s.generation ||
          currentItem.checkpointRevision != s.checkpointRevision ||
          currentItem.status == DownloadItemStatus.completed) {
        return false;
      }
    }
    return true;
  }

  bool beginVerifyingCandidate(CandidateCapture candidate) {
    final s = activeSession;
    if (s == null || s.sessionToken != candidate.sessionToken || !s.isActive) {
      return false;
    }
    if (s.phase == AddressRefreshPhase.verifying) {
      // Deduplicate rapid double-clicks while a candidate is already verifying.
      return false;
    }
    s.activeCandidate = candidate;
    s.phase = AddressRefreshPhase.verifying;
    s.statusMessage = 'Verifying candidate address...';
    notifyListeners();
    return true;
  }

  void returnToBrowsing(String sessionToken, {String? message}) {
    final s = activeSession;
    if (s == null || s.sessionToken != sessionToken) return;
    s.activeCandidate = null;
    s.phase = AddressRefreshPhase.browsing;
    s.statusMessage = message;
    notifyListeners();
  }

  void markNeedsDecision(String sessionToken, String message) {
    final s = activeSession;
    if (s == null || s.sessionToken != sessionToken) return;
    s.phase = AddressRefreshPhase.needsUserDecision;
    s.statusMessage = message;
    notifyListeners();
  }

  String? switchToFallbackPage(String sessionToken) {
    final s = activeSession;
    if (s == null || s.sessionToken != sessionToken || !s.hasUnusedFallback) {
      return null;
    }
    s.usingFallbackPage = true;
    s.phase = AddressRefreshPhase.browsing;
    s.activeCandidate = null;
    notifyListeners();
    return s.fallbackRecoveryPage;
  }

  void markResumed(String sessionToken) {
    final s = _active;
    if (s == null || s.sessionToken != sessionToken) return;
    s.phase = AddressRefreshPhase.resumed;
    _active = null;
    notifyListeners();
  }

  void cancelSession([String? reason]) {
    final s = _active;
    if (s == null) return;
    s.phase = AddressRefreshPhase.cancelled;
    s.statusMessage = reason;
    _active = null;
    notifyListeners();
  }

  void onTabClosed(int tabId) {
    final s = _active;
    if (s == null) return;
    if (s.recoveryTabId == tabId) {
      cancelSession('Recovery tab closed.');
    } else {
      s.approvedChildTabIds.remove(tabId);
    }
  }

  void onTaskDeletedOrCompleted(String taskUuid) {
    final s = _active;
    if (s != null && s.taskUuid == taskUuid) {
      cancelSession('Target task no longer needs address refresh.');
    }
  }

  void onFeatureSwitchDisabled() {
    cancelSession('Refresh Download Address disabled.');
  }
}
