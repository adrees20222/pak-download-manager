/// Single source of truth for notification and sound behavior across
/// Windows, Android, and Dart UI layers.
class SoundPolicy {
  final bool showNotifications;
  final bool completionSound;
  final bool errorSound;
  final bool seedingSound;

  const SoundPolicy({
    this.showNotifications = true,
    this.completionSound = false,
    this.errorSound = false,
    this.seedingSound = false,
  });

  bool shouldPlaySound({required bool isError, bool isSeeding = false}) {
    if (!showNotifications) return false;
    if (isError) return errorSound;
    if (isSeeding) return seedingSound;
    return completionSound;
  }

  SoundPolicy copyWith({
    bool? showNotifications,
    bool? completionSound,
    bool? errorSound,
    bool? seedingSound,
  }) {
    return SoundPolicy(
      showNotifications: showNotifications ?? this.showNotifications,
      completionSound: completionSound ?? this.completionSound,
      errorSound: errorSound ?? this.errorSound,
      seedingSound: seedingSound ?? this.seedingSound,
    );
  }

  Map<String, dynamic> toJson() => {
        'showNotifications': showNotifications,
        'completionSound': completionSound,
        'errorSound': errorSound,
        'seedingSound': seedingSound,
      };

  factory SoundPolicy.fromJson(Map<String, dynamic>? json, {bool? legacySound}) {
    if (json == null) {
      // Default completion sound to Off even when migrating legacy boolean,
      // unless explicitly migrated in the future.
      return const SoundPolicy();
    }
    return SoundPolicy(
      showNotifications: json['showNotifications'] as bool? ?? true,
      completionSound: json['completionSound'] as bool? ?? false,
      errorSound: json['errorSound'] as bool? ?? false,
      seedingSound: json['seedingSound'] as bool? ?? false,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SoundPolicy &&
          showNotifications == other.showNotifications &&
          completionSound == other.completionSound &&
          errorSound == other.errorSound &&
          seedingSound == other.seedingSound;

  @override
  int get hashCode =>
      Object.hash(showNotifications, completionSound, errorSound, seedingSound);
}
