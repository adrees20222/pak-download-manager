import 'package:pak_download_manager/services/element_rules_service.dart';
import 'package:pak_download_manager/services/pak_engine_ffi.dart';

class AdblockHostTrace {
  final String hostname;
  final String requestType;
  final String action; // 'blocked' | 'allowed'

  const AdblockHostTrace({
    required this.hostname,
    required this.requestType,
    required this.action,
  });
}

class AdblockCapabilityHealth {
  final String network;
  final String cache;
  final String cosmetic;
  final String scriptlets;
  final String genericCss;
  final String serviceWorkerStatus;

  const AdblockCapabilityHealth({
    required this.network,
    required this.cache,
    required this.cosmetic,
    required this.scriptlets,
    required this.genericCss,
    required this.serviceWorkerStatus,
  });
}

/// Per-tab, privacy-safe adblock diagnostic state.
/// Stores strictly `{hostname, requestType, action}` in memory (max 20 entries) —
/// never full URLs, query strings, paths, headers, cookies, tokens, or payloads.
class AdblockTabDiagnostics {
  static const int maxHostTraces = 20;
  static const int maxCounter = 999999;

  int navGeneration = 0;
  int observed = 0;
  int unknownType = 0;
  int blockedNetwork = 0;
  int allowedMedia = 0;
  int hiddenDom = 0;
  int prevented = 0;
  int genericApplied = 0;
  int probeCount = 0;
  final Map<String,int> _lastSequence = {};
  int _acceptedEvents = 0;

  // The application binds each bridge to its own tab. JS messages are
  // supplementary observations, never evidence of a network block.
  bool acceptEvent(Map event) {
    final frame = event['frame'], seq = event['seq'], delta = event['delta'];
    if (event['generation'] != navGeneration || frame is! String ||
        frame.isEmpty || frame.length > 48 || seq is! int ||
        seq <= (_lastSequence[frame] ?? 0) || delta is! int ||
        delta < 1 || delta > 500 || _acceptedEvents >= 2000 ||
        (!_lastSequence.containsKey(frame) && _lastSequence.length >= 64)) {
      return false;
    }
    switch (event['kind']) {
      case 'dom': recordHiddenDom(delta);
      case 'script_iframe': recordRemovedIframeScript(delta);
      case 'popup': recordPopupRedirectBlocked(delta);
      case 'prevented': prevented = (prevented+delta).clamp(0,maxCounter);
      case 'generic': genericApplied = (genericApplied+delta).clamp(0,maxCounter);
      default: return false;
    }
    _lastSequence[frame] = seq;
    _acceptedEvents++;
    return true;
  }
  int removedIframeScript = 0;
  int popupRedirectBlocked = 0;
  final List<AdblockHostTrace> lastHosts = <AdblockHostTrace>[];

  void resetForNavigation() {
    navGeneration++;
    probeCount = prevented = genericApplied = _acceptedEvents = 0;
    _lastSequence.clear();
    observed = 0;
    unknownType = 0;
    blockedNetwork = 0;
    allowedMedia = 0;
    hiddenDom = 0;
    removedIframeScript = 0;
    popupRedirectBlocked = 0;
    lastHosts.clear();
  }

  void dispose() {
    resetForNavigation();
  }

  static String sanitizeHost(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    final host = (uri?.host ?? '').toLowerCase().trim();
    if (host.isEmpty) return '<unknown>';
    // Avoid exposing raw IPv4/IPv6 or overly long token-like subdomains in summaries
    if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host) || host.contains(':')) {
      return '<ip-host>';
    }
    if (host.length > 64 || host.split('.').any((s) => s.length > 24 ||
        RegExp(r'[a-f0-9]{12}|\d{10}').hasMatch(s))) { return '<long-host>'; }
    return host;
  }

  void recordRequest({
    required String rawUrl,
    required String requestType,
    required bool blocked,
    bool isMediaAllowed = false,
  }) {
    if (observed < maxCounter) observed++;
    if (requestType == 'other' && unknownType < maxCounter) unknownType++;
    if (blocked) {
      if (blockedNetwork < maxCounter) blockedNetwork++;
    } else if (isMediaAllowed) {
      if (allowedMedia < maxCounter) allowedMedia++;
    }
    final trace = AdblockHostTrace(
      hostname: sanitizeHost(rawUrl),
      requestType: requestType,
      action: blocked ? 'blocked' : 'allowed',
    );
    lastHosts.add(trace);
    if (lastHosts.length > maxHostTraces) {
      lastHosts.removeAt(0);
    }
  }

  void recordHiddenDom([int delta = 1]) {
    hiddenDom = (hiddenDom + delta).clamp(0, maxCounter);
  }

  void recordRemovedIframeScript([int delta = 1]) {
    removedIframeScript = (removedIframeScript + delta).clamp(0, maxCounter);
  }

  void recordPopupRedirectBlocked([int delta = 1]) {
    popupRedirectBlocked = (popupRedirectBlocked + delta).clamp(0, maxCounter);
  }

  static AdblockCapabilityHealth currentHealth({
    String serviceWorkerStatus = 'unavailable',
  }) {
    final ffi = PakEngineFfi.shared;
    return AdblockCapabilityHealth(
      network: ffi.isAvailable && ffi.hasNetworkAdblockSupport
          ? 'native active'
          : 'Dart fallback',
      cache: ElementRulesService.shared.lastSyncState,
      cosmetic: ffi.isAvailable && ffi.hasCosmeticSupport
          ? 'native active'
          : 'Dart fallback',
      scriptlets: ffi.isAvailable && ffi.hasScriptletSupport
          ? 'available'
          : 'unavailable',
      genericCss: ffi.isAvailable && ffi.hasHiddenClassIdSupport
          ? 'available'
          : 'unavailable',
      serviceWorkerStatus: serviceWorkerStatus,
    );
  }
}
