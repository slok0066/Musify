import 'dart:async';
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

    test('skips probe round-trip when totalBytes is supplied and warms target slice on prefetchAtFraction',
        () async {
      const total = 1100 * 1024;
      final payload = Uint8List.fromList(
        List<int>.generate(total, (i) => (i * 3) & 0xFF),
      );
      final seenRanges = <String>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        seenRanges.add(range);
        final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range);
        if (match == null) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!).clamp(start, total - 1);
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
        req.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
        req.response.add(Uint8List.sublistView(payload, start, end + 1));
        await req.response.close();
      });

      final source = BoundedRangeAudioSource(
        Uri.parse('http://127.0.0.1:${server.port}/audio.m4a'),
        totalBytes: total,
      );
      addTearDown(source.dispose);

      // No probe was triggered on startup when totalBytes is already known.
      expect(seenRanges, isEmpty);

      source.prefetchAtFraction(0.6);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(seenRanges, isNotEmpty);
      final afterPrefetchCount = seenRanges.length;

      // Reading the prefetched chunk serves straight from RAM without a second HTTP request.
      final blockStart = ((total * 0.6).floor() ~/ BoundedRangeAudioSource.chunkSize) *
          BoundedRangeAudioSource.chunkSize;
      final res = await source.request(blockStart, blockStart + 64 * 1024);
      final out = BytesBuilder(copy: false);
      await for (final chunk in res.stream) {
        out.add(chunk);
      }
      expect(
        out.takeBytes(),
        Uint8List.sublistView(payload, blockStart, blockStart + 64 * 1024),
      );
      expect(seenRanges.length, afterPrefetchCount);
    });

    test('streams partial in-flight hint bytes immediately without waiting for chunk EOF',
        () async {
      const total = 600 * 1024;
      final payload = Uint8List.fromList(
        List<int>.generate(total, (i) => (i * 7) & 0xFF),
      );

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final allowTail = Completer<void>();
      addTearDown(() {
        if (!allowTail.isCompleted) allowTail.complete();
      });

      server.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!).clamp(start, total - 1);
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
        req.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
        // Send first 16 KB right away, then hold the rest until allowTail completes.
        final mid = (start + 16 * 1024).clamp(start, end + 1);
        req.response.add(Uint8List.sublistView(payload, start, mid));
        await req.response.flush();
        await allowTail.future;
        req.response.add(Uint8List.sublistView(payload, mid, end + 1));
        await req.response.close();
      });

      final source = BoundedRangeAudioSource(
        Uri.parse('http://127.0.0.1:${server.port}/audio.m4a'),
        totalBytes: total,
      );
      addTearDown(source.dispose);

      source.prefetchAtFraction(0.5);
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final blockStart = ((total * 0.5).floor() ~/ BoundedRangeAudioSource.chunkSize) *
          BoundedRangeAudioSource.chunkSize;
      final res = await source.request(blockStart, blockStart + 32 * 1024);

      final firstChunkCompleter = Completer<List<int>>();
      final collected = BytesBuilder(copy: false);
      final doneCompleter = Completer<void>();
      res.stream.listen(
        (bytes) {
          collected.add(bytes);
          if (!firstChunkCompleter.isCompleted) firstChunkCompleter.complete(bytes);
        },
        onDone: doneCompleter.complete,
      );

      // Must deliver initial 16 KB even while upstream prefetch hasn't finished!
      final firstPacket = await firstChunkCompleter.future.timeout(
        const Duration(milliseconds: 500),
      );
      expect(firstPacket.length, greaterThan(0));
      allowTail.complete();
      await doneCompleter.future.timeout(const Duration(seconds: 2));
      expect(
        collected.takeBytes(),
        Uint8List.sublistView(payload, blockStart, blockStart + 32 * 1024),
      );
    });
  });
}
