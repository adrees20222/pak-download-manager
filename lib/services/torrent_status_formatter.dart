/// Formats honest, telemetry-backed BitTorrent statuses instead of HTTP
/// link-expiry messages.
class TorrentStatusFormatter {
  static String formatStatus({
    required int peers,
    int? seeds,
    bool isPrivate = false,
    bool metadataPending = false,
    bool isSeeding = false,
    bool trackerError = false,
    bool networkError = false,
    int speedBps = 0,
  }) {
    if (networkError) {
      return 'Network error while contacting torrent swarm';
    }
    if (trackerError && peers == 0) {
      return isPrivate
          ? 'Tracker unavailable (private torrent — DHT/PEX disabled)'
          : 'Tracker unavailable — retrying swarm discovery';
    }
    if (metadataPending) {
      return peers > 0
          ? 'Fetching metadata ($peers peers)...'
          : 'Metadata pending (waiting for peers)...';
    }
    if (isSeeding) {
      return peers > 0 ? 'Seeding to $peers peers' : 'Seeding (0 peers)';
    }
    if (peers <= 0 && (seeds == null || seeds <= 0)) {
      return isPrivate
          ? 'Waiting for active seeds (0 peers · private torrent)'
          : 'Waiting for active seeds (0 peers)';
    }
    if (speedBps > 0) {
      final seedPart = seeds != null ? ' · $seeds seeds' : '';
      return 'Connected to $peers peers$seedPart';
    }
    return peers > 0
        ? 'Connected to $peers peers (stalled)'
        : 'No peers available';
  }

  static String formatError({
    required String rawError,
    required int peers,
    int? seeds,
    bool isPrivate = false,
  }) {
    final lower = rawError.toLowerCase();
    if (lower.contains('tracker')) {
      return formatStatus(
        peers: peers,
        seeds: seeds,
        isPrivate: isPrivate,
        trackerError: true,
      );
    }
    if (lower.contains('metadata')) {
      return formatStatus(
        peers: peers,
        seeds: seeds,
        isPrivate: isPrivate,
        metadataPending: true,
      );
    }
    if (lower.contains('seed') || lower.contains('peer') || peers == 0) {
      return formatStatus(
        peers: peers,
        seeds: seeds,
        isPrivate: isPrivate,
      );
    }
    return rawError;
  }
}
