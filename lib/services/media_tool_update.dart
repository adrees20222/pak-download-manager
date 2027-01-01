import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dart_pg/dart_pg.dart';
import 'package:http/http.dart' as http;

import 'yt_dlp_signing_key.dart';

/// Verify the signed release list before trusting even a single digest.
String verifiedToolDigest(Uint8List checksums, Uint8List signature) {
  final key = OpenPGP.readPublicKey(ytDlpSigningKey);
  final sig = OpenPGP.readSignature(
    '-----BEGIN PGP SIGNATURE-----\n\n${base64Encode(signature)}\n-----END PGP SIGNATURE-----',
  );
  final results = OpenPGP.createLiteralMessage(
    checksums,
  ).verifyDetached([key], sig);
  if (!results.any((v) => v.isVerified)) {
    throw const FormatException('Invalid yt-dlp release signature');
  }
  return const LineSplitter()
      .convert(utf8.decode(checksums))
      .map(RegExp(r'^([a-f0-9]{64}) [ *]yt-dlp\.exe$').firstMatch)
      .whereType<RegExpMatch>()
      .single
      .group(1)!;
}

class MediaToolUpdate {
  static Future<String>? _pending;

  static Future<String> install(Directory dir) =>
      _pending ??= _install(dir).whenComplete(() => _pending = null);

  static Future<String> _install(Directory dir) async {
    final client = http.Client();
    final target = File('${dir.path}/yt-dlp.exe');
    final stage = await dir.createTemp('yt-update-');
    final candidate = File('${stage.path}/yt-dlp.exe');
    try {
      // Resolve latest once, then fetch every asset from that same version.
      Future<void> fetch(Uri url, File out, int limit) async {
        final response = await client
            .send(http.Request('GET', url))
            .timeout(const Duration(seconds: 20));
        if (response.statusCode != 200) {
          throw HttpException('Tool update HTTP ${response.statusCode}');
        }
        var count = 0;
        final sink = out.openWrite();
        try {
          await sink.addStream(
            response.stream.timeout(const Duration(seconds: 30)).map((bytes) {
              count += bytes.length;
              if (count > limit)
                throw const FormatException('Oversized tool update');
              return bytes;
            }),
          );
        } finally {
          await sink.close();
        }
      }

      final meta = File('${stage.path}/release.json');
      await fetch(
        Uri.https('api.github.com', '/repos/yt-dlp/yt-dlp/releases/latest'),
        meta,
        2000000,
      );
      final version =
          jsonDecode(await meta.readAsString())['tag_name'] as String;
      if (!RegExp(r'^\d{4}\.\d{2}\.\d{2}(?:\.\d+)?$').hasMatch(version)) {
        throw const FormatException('Unrecognised yt-dlp release');
      }
      Uri asset(String name) => Uri.https(
        'github.com',
        '/yt-dlp/yt-dlp/releases/download/$version/$name',
      );
      final sums = File('${stage.path}/SHA2-256SUMS');
      final sig = File('${sums.path}.sig');
      await fetch(asset('SHA2-256SUMS'), sums, 256 * 1024);
      await fetch(asset('SHA2-256SUMS.sig'), sig, 16384);
      final digest = verifiedToolDigest(
        await sums.readAsBytes(),
        await sig.readAsBytes(),
      );
      await fetch(asset('yt-dlp.exe'), candidate, 128 * 1024 * 1024);
      await activate(candidate, target, digest, (exe) async {
        final proc = await Process.start(exe.path, [
          '--ignore-config',
          '--version',
        ]);
        final stdout = proc.stdout.transform(utf8.decoder).join();
        unawaited(proc.stderr.drain<void>());
        final code = await proc.exitCode.timeout(
          const Duration(seconds: 20),
          onTimeout: () {
            proc.kill();
            return -1;
          },
        );
        return code == 0 && (await stdout).trim() == version;
      });
      return target.path;
    } finally {
      client.close();
      try {
        await stage.delete(recursive: true);
      } on FileSystemException {
        /* Retry on next cleanup. */
      }
    }
  }

  static Future<void> activate(
    File candidate,
    File target,
    String digest,
    Future<bool> Function(File) probe,
  ) async {
    if ((await sha256.bind(candidate.openRead()).first).toString() != digest) {
      throw const FormatException('yt-dlp checksum mismatch');
    }
    if (!await probe(candidate)) throw StateError('yt-dlp launch check failed');
    // Keep the previous executable available until the same-volume swap.
    if (await target.exists()) await target.copy('${target.path}.previous');
    try {
      await candidate.rename(target.path);
    } on FileSystemException {
      final old = File('${target.path}.previous');
      if (!await target.exists() && await old.exists())
        await old.copy(target.path);
      rethrow;
    }
  }
}
