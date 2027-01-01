/// A successful commit outlives its popup. A failed one can only be
/// retried during the original browser lease, never after dismissal.
class CaptureLease {
  static bool begin(Map<String, dynamic> entry, int now) {
    if (entry['status'] != 'PENDING_CAPTURE') return false;
    if (now >= (entry['expiresAt'] as int)) {
      entry['status'] = 'EXPIRED';
      return false;
    }
    entry.remove('errorCode');
    entry['status'] = 'COMMITTING';
    return true;
  }

  static void saveFailed(Map<String, dynamic> entry, int now) {
    if (entry['status'] != 'COMMITTING') return;
    entry['status'] = now < (entry['expiresAt'] as int)
        ? 'PENDING_CAPTURE'
        : 'EXPIRED';
    entry['errorCode'] = 'STORAGE_ERROR';
  }
}