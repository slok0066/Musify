import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/player/bounded_audio_source.dart';

void main() {
  HttpOverrides.global = null;

  group('BoundedRangeAudioSource', () {
    test('never sends unbounded Range: bytes=0- and chunks large reads at <= 512 KB',
        () async {
      const total = 1200 * 1024; // ~1.2 MB (> 2 chunks)
      final payload = Uint8List.fromList(
        List<int>.generate(total, (i) => i & 0xFF),
      );
      final seenRanges = <String>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        seenRanges.add(range);

        // Simulate Google CDN rejecting unbounded Range: bytes=0- with HTTP 403.
        final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range);
        if (match == null) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }

        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!).clamp(start, total - 1);
        expect(end - start + 1, lessThanOrEqualTo(BoundedRangeAudioSource.chunkSize));

        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
        req.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
        req.response.add(Uint8List.sublistView(payload, start, end + 1));
        await req.response.close();
      });

      final source = BoundedRangeAudioSource(
        Uri.parse('http://127.0.0.1:${server.port}/audio.m4a'),
      );
      addTearDown(source.dispose);

      // Full stream read from 0 -> end: must succeed via bounded 512 KB chunks.
      final res = await source.request();
      expect(res.sourceLength, total);
      expect(res.contentLength, total);
      expect(res.rangeRequestsSupported, isTrue);

      final out = BytesBuilder(copy: false);
      await for (final chunk in res.stream) {
        out.add(chunk);
      }
      expect(out.takeBytes(), payload);
      final requestsBeforeSeek = seenRanges.length;
      expect(requestsBeforeSeek, greaterThanOrEqualTo(3));

      // Seek read [700 KB, 900 KB) must return exact byte slice from cache (0 extra requests).
      final seekRes = await source.request(700 * 1024, 900 * 1024);
      final seekOut = BytesBuilder(copy: false);
      await for (final chunk in seekRes.stream) {
        seekOut.add(chunk);
      }
      expect(
        seekOut.takeBytes(),
        Uint8List.sublistView(payload, 700 * 1024, 900 * 1024),
      );
      expect(seenRanges.length, requestsBeforeSeek);
    });
  });
}
