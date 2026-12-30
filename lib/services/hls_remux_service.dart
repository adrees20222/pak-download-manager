import 'dart:io';

enum HlsContainerKind {
  mpegTs,
  fmp4,
}

class HlsRemuxResult {
  final String outputPath;
  final bool isMp4;
  final bool usedFallback;
  final String reason;

  const HlsRemuxResult({
    required this.outputPath,
    required this.isMp4,
    required this.usedFallback,
    required this.reason,
  });
}

/// Safe HLS stream-copy remuxing with separate MPEG-TS vs fMP4 (EXT-X-MAP)
/// strategies, output validation, and `.ts` fallback (never renames raw TS to MP4).
class HlsRemuxService {
  /// Name only a confirmed transport stream as .ts. Fragmented MP4 and
  /// audio-only streams may arrive through the same playlist route.
  static Future<String> fallbackName(File source, String requested) async {
    if (requested.toLowerCase().endsWith('.ts')) return requested;
    final file = await source.open();
    try {
      final bytes = await file.read(3 * 188);
      if (bytes.length < 3 * 188 ||
          bytes[0] != 0x47 ||
          bytes[188] != 0x47 ||
          bytes[376] != 0x47) {
        return requested;
      }
      final stem = requested.replaceFirst(
        RegExp(r'\.(?:mp4|m3u8|m4v|mpd)$', caseSensitive: false),
        '',
      );
      return '${stem.isEmpty ? "video" : stem}.ts';
    } finally {
      await file.close();
    }
  }

  static List<String> buildMpegTsArgs({
    required String concatListPath,
    required String outputMp4Path,
    String? separateAudioPath,
  }) {
    final args = <String>[
      '-y',
      '-f',
      'concat',
      '-safe',
      '0',
      '-fflags',
      '+genpts',
      '-i',
      concatListPath,
    ];
    if (separateAudioPath != null && separateAudioPath.isNotEmpty) {
      args.addAll(['-i', separateAudioPath, '-map', '0:v:0', '-map', '1:a:0']);
    }
    args.addAll([
      '-c',
      'copy',
      '-bsf:a',
      'aac_adtstoasc',
      '-movflags',
      '+faststart',
      outputMp4Path,
    ]);
    return args;
  }

  static List<String> buildFmp4Args({
    required String combinedFmp4Path,
    required String outputMp4Path,
    String? separateAudioPath,
  }) {
    final args = <String>['-y', '-i', combinedFmp4Path];
    if (separateAudioPath != null && separateAudioPath.isNotEmpty) {
      args.addAll(['-i', separateAudioPath, '-map', '0:v:0', '-map', '1:a:0']);
    }
    args.addAll([
      '-c',
      'copy',
      '-movflags',
      '+faststart',
      outputMp4Path,
    ]);
    return args;
  }

  /// Validates that [mp4Path] is a non-empty MP4/ISO-BMFF container (ftyp box)
  /// and passes `ffprobe` if available.
  static Future<bool> validateMp4Output(
    String mp4Path, {
    String? ffprobePath,
  }) async {
    final file = File(mp4Path);
    if (!await file.exists()) return false;
    final len = await file.length();
    if (len < 64) return false;

    try {
      final raf = await file.open();
      final header = await raf.read(12);
      await raf.close();
      if (header.length < 8) return false;
      final box = String.fromCharCodes(header.sublist(4, 8));
      if (box != 'ftyp') return false;
    } catch (_) {
      return false;
    }

    if (ffprobePath != null && ffprobePath.isNotEmpty) {
      try {
        final res = await Process.run(ffprobePath, [
          '-v',
          'error',
          '-show_entries',
          'format=duration',
          '-of',
          'default=noprint_wrappers=1:nokey=1',
          mp4Path,
        ]);
        if (res.exitCode != 0) return false;
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  /// Attempts fast `-c copy` remux to [targetMp4Path]. If FFmpeg is unavailable
  /// or container validation fails, preserves [fallbackTsPath] and never
  /// renames raw TS bytes to `.mp4`.
  static Future<HlsRemuxResult> remuxToMp4OrFallback({
    required HlsContainerKind kind,
    required List<String> segmentPaths,
    required String targetMp4Path,
    required String fallbackTsPath,
    String? ffmpegPath,
    String? ffprobePath,
    String? initMapPath,
    String? separateAudioPath,
  }) async {
    if (segmentPaths.isEmpty) {
      return HlsRemuxResult(
        outputPath: fallbackTsPath,
        isMp4: false,
        usedFallback: true,
        reason: 'No segments to remux',
      );
    }

    final hasFfmpeg = ffmpegPath != null &&
        ffmpegPath.isNotEmpty &&
        await File(ffmpegPath).exists();

    if (!hasFfmpeg) {
      if (kind == HlsContainerKind.mpegTs) {
        await _writeFallbackTs(segmentPaths, fallbackTsPath);
        return HlsRemuxResult(
          outputPath: fallbackTsPath,
          isMp4: false,
          usedFallback: true,
          reason: 'FFmpeg unavailable — saved playable .ts',
        );
      }
      return HlsRemuxResult(
        outputPath: fallbackTsPath,
        isMp4: false,
        usedFallback: true,
        reason: 'FFmpeg unavailable for fMP4 muxing',
      );
    }

    final tempDir = await Directory.systemTemp.createTemp('pakdm_hls_remux_');
    try {
      late final List<String> args;
      if (kind == HlsContainerKind.mpegTs) {
        final listFile = File('${tempDir.path}${Platform.pathSeparator}list.txt');
        final buf = StringBuffer();
        for (final p in segmentPaths) {
          final escaped = p.replaceAll("'", "'\\''");
          buf.writeln("file '$escaped'");
        }
        await listFile.writeAsString(buf.toString());
        args = buildMpegTsArgs(
          concatListPath: listFile.path,
          outputMp4Path: targetMp4Path,
          separateAudioPath: separateAudioPath,
        );
      } else {
        final combined =
            File('${tempDir.path}${Platform.pathSeparator}combined.mp4');
        final sink = combined.openWrite();
        if (initMapPath != null && await File(initMapPath).exists()) {
          await sink.addStream(File(initMapPath).openRead());
        }
        for (final p in segmentPaths) {
          final f = File(p);
          if (await f.exists()) {
            await sink.addStream(f.openRead());
          }
        }
        await sink.close();
        args = buildFmp4Args(
          combinedFmp4Path: combined.path,
          outputMp4Path: targetMp4Path,
          separateAudioPath: separateAudioPath,
        );
      }

      final proc = await Process.run(ffmpegPath, args);
      if (proc.exitCode == 0 &&
          await validateMp4Output(targetMp4Path, ffprobePath: ffprobePath)) {
        return HlsRemuxResult(
          outputPath: targetMp4Path,
          isMp4: true,
          usedFallback: false,
          reason: 'Fast stream-copy remux succeeded',
        );
      }

      // Clean up invalid MP4 if FFmpeg wrote a partial file.
      final badMp4 = File(targetMp4Path);
      if (await badMp4.exists()) {
        await badMp4.delete();
      }
      if (kind == HlsContainerKind.mpegTs) {
        await _writeFallbackTs(segmentPaths, fallbackTsPath);
      }
      return HlsRemuxResult(
        outputPath: fallbackTsPath,
        isMp4: false,
        usedFallback: true,
        reason: 'Remux failed — fell back safely without renaming raw bytes',
      );
    } finally {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  static Future<void> _writeFallbackTs(
    List<String> segmentPaths,
    String fallbackTsPath,
  ) async {
    if (segmentPaths.length == 1 && segmentPaths.first == fallbackTsPath) {
      return;
    }
    final out = File(fallbackTsPath);
    final sink = out.openWrite();
    for (final p in segmentPaths) {
      final f = File(p);
      if (await f.exists()) {
        await sink.addStream(f.openRead());
      }
    }
    await sink.close();
  }
}
