// just_audio 0.10.x marks StreamAudioSource @experimental, but it is the
// official hook needed to translate unbounded ExoPlayer ranges cleanly.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:just_audio/just_audio.dart';

/// A [StreamAudioSource] that translates ExoPlayer's unbounded range requests
/// (`Range: bytes=0-` or `bytes=N-`) into bounded 512 KB upstream HTTP range
/// chunks (`Range: bytes=start-end`), preventing Google Video CDN HTTP 403s on
/// adaptive YouTube DASH audio streams while keeping instant start & seeking.
class BoundedRangeAudioSource extends StreamAudioSource {
  BoundedRangeAudioSource(
    this.url, {
    this.headers,
    this.contentType = 'audio/mp4',
    int? totalBytes,
    HttpClient? httpClient,
    super.tag,
  })  : _totalBytes = totalBytes,
        _resolvedContentType = contentType,
        _http = httpClient ??
            (HttpClient()
              ..autoUncompress = false
              ..connectionTimeout = const Duration(seconds: 6)
              ..idleTimeout = const Duration(seconds: 15));

  final Uri url;
  final Map<String, String>? headers;
  final String contentType;
  final HttpClient _http;

  static const int chunkSize = 512 * 1024;
  static const int _probeBytes = 64 * 1024;
  static const int _maxCachedChunks = 12; // ~6 MB bounded RAM cache

  int? _totalBytes;
  String _resolvedContentType;
  Future<void>? _probeFuture;
  bool _disposed = false;

  /// Cached byte blocks keyed by their start offset (`start` -> `[start, start + bytes.length)`).
  final LinkedHashMap<int, Uint8List> _chunkCache =
      LinkedHashMap<int, Uint8List>();

  int? get totalBytes => _totalBytes;

  /// Pre-warms TLS + initial 64 KB header/audio block asynchronously so
  /// ExoPlayer's first read hits RAM instead of waiting on a round-trip.
  void warmup() {
    if (_disposed || (_totalBytes != null && _totalBytes! > 0)) return;
    unawaited(_ensureProbed().catchError((Object _) {}));
  }

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    await _ensureProbed();
    final total = _totalBytes;
    if (total == null || total <= 0) {
      throw HttpException('Missing content length for $url', uri: url);
    }

    final reqStart = (start ?? 0).clamp(0, total);
    final reqEnd = (end ?? total).clamp(reqStart, total);

    return StreamAudioResponse(
      sourceLength: total,
      contentLength: reqEnd - reqStart,
      offset: reqStart,
      stream: _streamBoundedChunks(reqStart, reqEnd),
      contentType: _resolvedContentType,
      rangeRequestsSupported: true,
    );
  }

  Future<void> _ensureProbed() {
    if (_totalBytes != null && _totalBytes! > 0) return Future.value();
    return _probeFuture ??= _probe().whenComplete(() => _probeFuture = null);
  }

  Future<void> _probe() async {
    final probeEnd = _probeBytes - 1;
    final req = await _http.getUrl(url).timeout(const Duration(seconds: 6));
    _applyHeaders(req, 0, probeEnd);
    final res = await req.close().timeout(const Duration(seconds: 6));

    if (res.statusCode != HttpStatus.partialContent &&
        res.statusCode != HttpStatus.ok) {
      await res.drain<void>();
      throw HttpException('HTTP ${res.statusCode} probing $url', uri: url);
    }

    final mime = res.headers.contentType?.mimeType;
    if (mime != null &&
        mime.isNotEmpty &&
        !mime.contains('text/html') &&
        mime != 'application/octet-stream') {
      _resolvedContentType = mime;
    }

    final total = _parseTotalLength(res);
    if (total == null || total <= 0) {
      await res.drain<void>();
      throw HttpException('No content length on $url', uri: url);
    }

    // Keep the probed header/initial audio bytes instead of discarding them.
    final builder = BytesBuilder(copy: false);
    final maxKeep = math.min(_probeBytes, total);
    await for (final data in res.timeout(const Duration(seconds: 8))) {
      if (_disposed) break;
      if (data.isEmpty) continue;
      final remaining = maxKeep - builder.length;
      if (remaining <= 0) break;
      builder.add(_sliceHead(data, remaining));
      if (builder.length >= maxKeep) break;
    }

    _totalBytes = total;
    final firstChunk = builder.takeBytes();
    if (firstChunk.isNotEmpty) {
      _putCache(0, firstChunk);
    }
  }

  Stream<List<int>> _streamBoundedChunks(int start, int end) {
    var cancelled = false;
    HttpClientRequest? activeReq;
    StreamSubscription<List<int>>? activeResSub;

    late final StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onListen: () {
        unawaited(() async {
          var cursor = start;
          try {
            while (cursor < end && !cancelled && !_disposed) {
              final cached = _readCachedSlice(cursor, end);
              if (cached != null && cached.isNotEmpty) {
                cursor += cached.length;
                if (!controller.isClosed) controller.add(cached);
                continue;
              }

              final chunkEnd = math.min(cursor + chunkSize - 1, end - 1);
              final req =
                  await _http.getUrl(url).timeout(const Duration(seconds: 8));
              if (cancelled || _disposed) {
                req.abort();
                break;
              }
              activeReq = req;
              _applyHeaders(req, cursor, chunkEnd);
              final res = await req.close().timeout(const Duration(seconds: 8));
              if (cancelled || _disposed) {
                req.abort();
                break;
              }

              if (res.statusCode != HttpStatus.partialContent &&
                  res.statusCode != HttpStatus.ok) {
                await res.drain<void>();
                activeReq = null;
                throw HttpException(
                  'HTTP ${res.statusCode} for range $cursor-$chunkEnd',
                  uri: url,
                );
              }

              final chunkStart = cursor;
              final expected = chunkEnd - chunkStart + 1;
              final chunkBuilder = BytesBuilder(copy: false);
              var receivedInChunk = 0;

              final chunkDone = Completer<void>();
              activeResSub = res.timeout(const Duration(seconds: 10)).listen(
                (data) {
                  if (cancelled || _disposed) return;
                  if (data.isEmpty) return;
                  if (res.statusCode == HttpStatus.ok &&
                      receivedInChunk == 0 &&
                      cursor > 0) {
                    if (!chunkDone.isCompleted) {
                      chunkDone.completeError(
                        HttpException('Upstream ignored range for $url',
                            uri: url),
                      );
                    }
                    return;
                  }
                  final remaining = expected - receivedInChunk;
                  if (remaining <= 0) {
                    if (!chunkDone.isCompleted) chunkDone.complete();
                    return;
                  }
                  final slice = _sliceHead(data, remaining);
                  receivedInChunk += slice.length;
                  chunkBuilder.add(slice);
                  if (!controller.isClosed) controller.add(slice);
                  if (receivedInChunk >= expected && !chunkDone.isCompleted) {
                    chunkDone.complete();
                  }
                },
                onError: (Object e, StackTrace st) {
                  if (!chunkDone.isCompleted) chunkDone.completeError(e, st);
                },
                onDone: () {
                  if (!chunkDone.isCompleted) chunkDone.complete();
                },
                cancelOnError: true,
              );

              await chunkDone.future;
              await activeResSub?.cancel();
              activeResSub = null;
              activeReq = null;

              if (receivedInChunk == 0) break;
              _putCache(chunkStart, chunkBuilder.takeBytes());
              cursor += receivedInChunk;
            }
          } catch (e, st) {
            if (!cancelled && !_disposed && !controller.isClosed) {
              controller.addError(e, st);
            }
          } finally {
            if (!controller.isClosed) await controller.close();
          }
        }());
      },
      onCancel: () async {
        cancelled = true;
        await activeResSub?.cancel();
        activeResSub = null;
        try {
          activeReq?.abort();
        } catch (_) {}
        activeReq = null;
      },
    );

    return controller.stream;
  }

  void _putCache(int start, Uint8List bytes) {
    if (bytes.isEmpty || _disposed) return;
    _chunkCache.remove(start);
    _chunkCache[start] = bytes;
    while (_chunkCache.length > _maxCachedChunks) {
      _chunkCache.remove(_chunkCache.keys.first);
    }
  }

  Uint8List? _readCachedSlice(int cursor, int end) {
    for (final entry in _chunkCache.entries) {
      final blockStart = entry.key;
      final block = entry.value;
      final blockEnd = blockStart + block.length;
      if (cursor >= blockStart && cursor < blockEnd) {
        final localStart = cursor - blockStart;
        final localEnd = math.min(block.length, end - blockStart);
        // Refresh LRU order on hit.
        _chunkCache.remove(blockStart);
        _chunkCache[blockStart] = block;
        return Uint8List.sublistView(block, localStart, localEnd);
      }
    }
    return null;
  }

  static List<int> _sliceHead(List<int> data, int remaining) {
    if (data.length <= remaining) return data;
    if (data is TypedData) {
      return Uint8List.sublistView(data as TypedData, 0, remaining);
    }
    return data.sublist(0, remaining);
  }

  void _applyHeaders(HttpClientRequest req, int start, int end) {
    headers?.forEach((k, v) {
      if (k.toLowerCase() != 'range') req.headers.set(k, v);
    });
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
  }

  static int? _parseTotalLength(HttpClientResponse res) {
    final contentRange = res.headers.value(HttpHeaders.contentRangeHeader);
    if (contentRange != null) {
      final slash = contentRange.lastIndexOf('/');
      if (slash >= 0) {
        final total = int.tryParse(contentRange.substring(slash + 1));
        if (total != null && total > 0) return total;
      }
    }
    if (res.statusCode == HttpStatus.ok && res.contentLength > 0) {
      return res.contentLength;
    }
    return null;
  }

  void dispose() {
    _disposed = true;
    _chunkCache.clear();
    try {
      _http.close(force: true);
    } catch (_) {}
  }
}
