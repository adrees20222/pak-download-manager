import 'package:flutter/material.dart';
import 'package:pak_download_manager/models/download_item.dart';

/// Unified PakDM Design System (P3-A):
/// Preserves PakDM's emerald identity (`#0E7C5B`) with consistent spacing,
/// radii, typography hierarchy, >=48dp touch targets, polished dark contrast,
/// and accessible status roles (always pairing icon + label + color).
class PakDmTheme {
  PakDmTheme._();

  static const Color brandEmerald = Color(0xFF0E7C5B);

  // Spacing scale
  static const double spaceXs = 4;
  static const double spaceSm = 8;
  static const double spaceMd = 12;
  static const double spaceLg = 16;
  static const double spaceXl = 24;

  // Border radii
  static const double radiusSm = 8;
  static const double radiusMd = 12;
  static const double radiusLg = 16;
  static const double radiusPill = 28;

  // Minimum accessible touch target
  static const double minTouchTarget = 48;

  static ThemeData lightTheme() => _build(Brightness.light);
  static ThemeData darkTheme() => _build(Brightness.dark);

  static ThemeData _build(Brightness brightness) {
    final scheme = ColorScheme.fromSeed(
      seedColor: brandEmerald,
      brightness: brightness,
    );
    final isDark = brightness == Brightness.dark;
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      brightness: brightness,
      cardTheme: CardThemeData(
        elevation: isDark ? 0 : 0.5,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusMd),
          side: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: isDark ? 0.45 : 0.6),
          ),
        ),
      ),
      dialogTheme: DialogThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusLg),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        showDragHandle: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        backgroundColor: scheme.surface,
      ),
      inputDecorationTheme: InputDecorationTheme(
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusMd),
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 40),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radiusMd),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 40),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radiusMd),
          ),
        ),
      ),
      chipTheme: ChipThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusSm),
        ),
      ),
    );
  }

  /// Accessible status presentation pairing label, icon, and contrast-safe color
  /// so color is never the sole indicator of download state.
  static ({String label, IconData icon, Color color}) statusVisual(
    DownloadItemStatus status,
    ColorScheme scheme,
  ) {
    final isDark = scheme.brightness == Brightness.dark;
    return switch (status) {
      DownloadItemStatus.running => (
          label: 'Running',
          icon: Icons.downloading_rounded,
          color: isDark ? const Color(0xFF4ADE80) : const Color(0xFF15803D),
        ),
      DownloadItemStatus.paused => (
          label: 'Paused',
          icon: Icons.pause_circle_outline_rounded,
          color: isDark ? const Color(0xFFFBBF24) : const Color(0xFFB45309),
        ),
      DownloadItemStatus.completed => (
          label: 'Done',
          icon: Icons.check_circle_outline_rounded,
          color: isDark ? const Color(0xFF2DD4BF) : brandEmerald,
        ),
      DownloadItemStatus.failed => (
          label: 'Failed',
          icon: Icons.error_outline_rounded,
          color: scheme.error,
        ),
      DownloadItemStatus.queued => (
          label: 'Queued',
          icon: Icons.schedule_rounded,
          color: scheme.onSurfaceVariant,
        ),
    };
  }
}
