import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pak_download_manager/models/download_item.dart';

class DuplicateMatch {
  final DownloadItem existing;
  final String level; // 'url', 'filename_size'
  DuplicateMatch({required this.existing, required this.level});
}

class DefenderScanResult {
  final String state; // 'antivirus_scan_completed', 'threat_detected', 'unavailable'
  final String detail;
  DefenderScanResult({required this.state, required this.detail});
}

/// Phase 4 Tools: Batch Wildcard Grabber (#2), Duplicate Guard, Archive/Mirror Finder, Defender Scan.
class Phase4ToolsService {
  /// Expands bounded wildcard patterns like `https://site.com/img_[001-025].jpg` or `file_[a-f].zip`.
  static List<String> expandWildcardPattern(String pattern, {int maxUrls = 500}) {
    final trimmed = pattern.trim();
    if (trimmed.isEmpty) return const [];

    // Numeric range: [001-100]
    final numMatch = RegExp(r'\[(\d+)-(\d+)\]').firstMatch(trimmed);
    if (numMatch != null) {
      final startStr = numMatch.group(1)!;
      final endStr = numMatch.group(2)!;
      final start = int.tryParse(startStr) ?? 0;
      final end = int.tryParse(endStr) ?? 0;
      if (end < start) return const [];
      final width = startStr.length;
      final count = (end - start + 1).clamp(0, maxUrls);
      return List.generate(count, (i) {
        final val = (start + i).toString().padLeft(width, '0');
        return trimmed.replaceRange(numMatch.start, numMatch.end, val);
      });
    }

    // Alpha range: [a-z] or [A-Z]
    final alphaMatch = RegExp(r'\[([a-zA-Z])-([a-zA-Z])\]').firstMatch(trimmed);
    if (alphaMatch != null) {
      final s = alphaMatch.group(1)!.codeUnitAt(0);
      final e = alphaMatch.group(2)!.codeUnitAt(0);
      if (e < s) return const [];
      final count = (e - s + 1).clamp(0, maxUrls);
      return List.generate(count, (i) {
        final ch = String.fromCharCode(s + i);
        return trimmed.replaceRange(alphaMatch.start, alphaMatch.end, ch);
      });
    }

    return [trimmed];
  }

  /// Layered duplicate check against existing history.
  static DuplicateMatch? checkDuplicate({
    required List<DownloadItem> items,
    required String url,
    String? filename,
    int? totalBytes,
  }) {
    final normUrl = url.trim();
    for (final it in items) {
      if (it.url.trim() == normUrl && it.status == DownloadItemStatus.completed) {
        return DuplicateMatch(existing: it, level: 'Exact source URL');
      }
    }
    if (filename != null && filename.trim().isNotEmpty && totalBytes != null && totalBytes > 0) {
      final normName = filename.trim().toLowerCase();
      for (final it in items) {
        if (it.status == DownloadItemStatus.completed &&
            it.filename.trim().toLowerCase() == normName &&
            it.totalBytes == totalBytes) {
          return DuplicateMatch(existing: it, level: 'Filename + Size');
        }
      }
    }
    return null;
  }

  /// Archive & Mirror Finder: queries Wayback Machine for candidate snapshots of a 404 URL.
  static Future<List<Map<String, String>>> findArchiveSnapshots(String url) async {
    try {
      final api = Uri.parse(
        'https://archive.org/wayback/available?url=${Uri.encodeComponent(url)}',
      );
      final resp = await http.get(api).timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) return const [];
      final decoded = jsonDecode(resp.body);
      final closest = decoded?['archived_snapshots']?['closest'];
      if (closest is Map && closest['available'] == true && closest['url'] is String) {
        return [
          {
            'source': 'Internet Archive (Wayback)',
            'url': closest['url'] as String,
            'timestamp': '${closest['timestamp'] ?? ''}',
          }
        ];
      }
    } catch (_) {}
    return const [];
  }

  /// Runs Windows Defender (`MpCmdRun.exe`) custom file scan if available.
  static Future<DefenderScanResult> scanWithWindowsDefender(String filePath) async {
    if (!Platform.isWindows) {
      return DefenderScanResult(
        state: 'unavailable',
        detail: 'Windows Defender scan is only available on Windows.',
      );
    }
    final exe = File(r'C:\Program Files\Windows Defender\MpCmdRun.exe');
    if (!await exe.exists()) {
      return DefenderScanResult(
        state: 'unavailable',
        detail: 'MpCmdRun.exe not found on this system.',
      );
    }
    try {
      final proc = await Process.run(
        exe.path,
        ['-Scan', '-ScanType', '3', '-File', filePath],
      ).timeout(const Duration(seconds: 45));
      if (proc.exitCode == 0) {
        return DefenderScanResult(
          state: 'antivirus_scan_completed',
          detail: 'Windows Defender scan completed (no threats reported).',
        );
      }
      if (proc.exitCode == 2) {
        return DefenderScanResult(
          state: 'threat_detected',
          detail: 'Windows Defender detected a potential threat!',
        );
      }
      return DefenderScanResult(
        state: 'unavailable',
        detail: 'Defender exited with code ${proc.exitCode}.',
      );
    } catch (e) {
      return DefenderScanResult(
        state: 'unavailable',
        detail: 'Defender scan timed out or failed: $e',
      );
    }
  }
}
