import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Progress of an in-flight transfer.
class TransferProgress {
  const TransferProgress({
    required this.received,
    required this.total,
    required this.fraction,
  });

  const TransferProgress.indeterminate()
      : received = 0,
        total = 0,
        fraction = null;

  final int received;
  final int total;

  /// `null` when the server does not send `Content-Length`.
  final double? fraction;
}

/// What a one-byte range probe learned about a media URL.
class _Probe {
  const _Probe({required this.total, required this.dead});

  /// The file's full length, or `null` when the server refused ranges or did
  /// not report one.
  final int? total;

  /// The URL answered with an error page instead of media.
  final bool dead;
}

/// Whether a cached file belongs to the playback cache or permanent downloads.
enum CacheEntryKind { stream, download }

/// The single owner of every audio byte Musify writes to disk.
///
/// Two responsibilities, one implementation:
///
/// * **Rolling stream cache** â€” a bounded (512 MB) LRU of media fetched for
///   offline replay, prefetching, and the Settings cache meter.
/// * **Offline downloads** â€” the same transfer written to a permanent folder,
///   so "download" and "cache" can never disagree about a file.
class MediaCache {
  MediaCache(this._dio);

  final Dio _dio;

  static const int maxCacheBytes = 512 * 1024 * 1024;
  static const Duration _staleAfter = Duration(hours: 12);

  /// Parallel connections used for one stream file when the CDN allows ranges.
  static const int laneCount = 4;

  /// Below this, splitting a transfer costs more than it saves.
  static const int chunkThreshold = 2 * 1024 * 1024;

  Directory? _cacheDir;
  Directory? _downloadsDir;

  final Map<String, String> _urlToPath = {};
  final ValueNotifier<int> cacheBytes = ValueNotifier<int>(0);
  final Map<String, CancelToken> _inFlight = {};

  bool get isReady => _cacheDir != null && _downloadsDir != null;

  /// Points the cache at explicit directories.
  ///
  /// The app never calls this â€” `path_provider` decides where the bytes go â€”
  /// but tests need a cache that is a temporary folder rather than a device.
  @visibleForTesting
  Future<void> useDirectories({
    required Directory cache,
    required Directory downloads,
  }) async {
    _cacheDir = cache;
    _downloadsDir = downloads;
    await _cacheDir!.create(recursive: true);
    await _downloadsDir!.create(recursive: true);
  }

  Future<void> init() async {
    try {
      final root = await getApplicationSupportDirectory();
      _cacheDir = Directory('${root.path}${Platform.pathSeparator}stream_cache');
      _downloadsDir = Directory('${root.path}${Platform.pathSeparator}downloads');
      await _cacheDir!.create(recursive: true);
      await _downloadsDir!.create(recursive: true);
      await _prune();
    } catch (e) {
      debugPrint('MediaCache init failed (playback will use direct URLs): $e');
    }
  }

  /// A stable, filesystem-safe name for a remote URL.
  String _fileNameFor(String url) {
    final uri = Uri.tryParse(url);
    final last = uri?.pathSegments.isNotEmpty == true ? uri!.pathSegments.last : 'audio';
    final safe = last.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return '${url.hashCode.toUnsigned(20).toRadixString(36)}_$safe';
  }

  String? cachedPathFor(String url) {
    final known = _urlToPath[url];
    if (known != null && File(known).existsSync()) return known;

    final dir = _cacheDir;
    if (dir == null) return null;
    final candidate = File('${dir.path}${Platform.pathSeparator}${_fileNameFor(url)}');
    if (candidate.existsSync()) {
      _urlToPath[url] = candidate.path;
      return candidate.path;
    }
    return null;
  }

  /// Path of a completed offline download, or `null`.
  String? downloadedPathFor(String fileName) {
    final dir = _downloadsDir;
    if (dir == null || fileName.isEmpty) return null;
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    return file.existsSync() ? file.path : null;
  }

  /// Path of a completed stream-cache entry by its file name, or `null`.
  ///
  /// The mirror of [downloadedPathFor] for the rolling cache: the progressive
  /// player checks both before it touches the network.
  String? streamPathFor(String fileName) {
    final dir = _cacheDir;
    if (dir == null || fileName.isEmpty) return null;
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    return file.existsSync() ? file.path : null;
  }

  /// Makes sure [url] exists locally, returning its path.
  ///
  /// Returns `null` for [CacheEntryKind.stream] when the transfer fails â€” the
  /// caller can then hand the raw URL to the engine as a last resort.
  ///
  /// The transfer is split over [laneCount] connections whenever the server
  /// supports ranges. A 320 kbps track is ~10 MB and JioSaavn's CDN throttles a
  /// single socket well below a phone's bandwidth, so one connection used to
  /// mean 10â€“15 seconds of `BUFFERING` before the first sample; four of them
  /// land the same file in a fraction of that, and the bytes are still written
  /// through the same `.part` â†’ rename path so a killed transfer can never
  /// masquerade as a playable file.
  Future<String?> ensure({
    required String url,
    required String fileName,
    CacheEntryKind kind = CacheEntryKind.stream,
    ValueChanged<TransferProgress>? onProgress,
    CancelToken? cancelToken,
  }) async {
    if (url.isEmpty) return null;

    final targetDir = kind == CacheEntryKind.download ? _downloadsDir : _cacheDir;
    if (targetDir == null) return null;

    final target = File('${targetDir.path}${Platform.pathSeparator}$fileName');
    if (target.existsSync() && await target.length() > 0) {
      if (kind == CacheEntryKind.stream) {
        _urlToPath[url] = target.path;
        await _touch(target);
      }
      onProgress?.call(
        TransferProgress(
          received: await target.length(),
          total: await target.length(),
          fraction: 1,
        ),
      );
      return target.path;
    }

    onProgress?.call(const TransferProgress.indeterminate());

    final partial = File('${target.path}.part');
    try {
      // 1. One probe request buys the length (so the file can be split) and
      //    catches a delisted rendition before a byte of its error page lands.
      final probe = await _probe(url, cancelToken);
      if (probe == null) return null;
      if (probe.dead) {
        debugPrint('MediaCache: $url answered with an error page, not audio');
        return null;
      }

      // 2. Several connections when the file is big enough to be worth itâ€¦
      final total = probe.total;
      var received = 0;
      if (total != null && total > chunkThreshold) {
        received = await _downloadChunked(
              url: url,
              partial: partial,
              total: total,
              cancelToken: cancelToken,
              onProgress: onProgress,
            ) ??
            0;
      }

      // 3. â€¦one otherwise, or when the CDN refused ranges.
      if (received == 0) {
        received = await _downloadSingle(
              url: url,
              partial: partial,
              cancelToken: cancelToken,
              onProgress: onProgress,
            ) ??
            0;
      }
      if (received == 0) {
        await _safeDelete(partial);
        return null;
      }

      // 4. Whatever the headers claimed, the container's magic bytes have the
      //    final word.
      if (!await _fileLooksLikeAudio(partial)) {
        debugPrint('MediaCache: $url staged a non-audio payload');
        await _safeDelete(partial);
        return null;
      }

      onProgress?.call(
        TransferProgress(received: received, total: received, fraction: 1),
      );

      // Rename only once the whole body landed, so a killed transfer can never
      // masquerade as a playable file.
      final staged = await partial.rename(target.path);
      if (kind == CacheEntryKind.stream) {
        _urlToPath[url] = staged.path;
        await _recount();
        unawaited(_prune());
      }
      return staged.path;
    } on DioException catch (e) {
      await _safeDelete(partial);
      if (e.type == DioExceptionType.cancel) rethrow;
      debugPrint('MediaCache transfer failed for $url: ${e.type} ${e.message}');
      return null;
    } catch (e) {
      await _safeDelete(partial);
      debugPrint('MediaCache transfer failed for $url: $e');
      return null;
    }
  }


  /// A one-byte range request: the cheapest way to learn a file's real length,
  /// whether the server honours `Range`, and whether the URL still resolves to
  /// audio at all.
  Future<_Probe?> _probe(
    String url,
    CancelToken? cancelToken, {
    Map<String, String>? headers,
  }) async {
    ResponseBody? body;
    try {
      final response = await _dio.get<ResponseBody>(
        url,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: true,
          headers: {
            'Accept': '*/*',
            if (headers != null) ...headers,
            'Range': 'bytes=0-0',
          },
        ),
      );
      body = response.data;
      if (isErrorPage(response.headers.value(Headers.contentTypeHeader))) {
        return const _Probe(total: null, dead: true);
      }
      final ranged = response.statusCode == 206;
      final total = ranged
          ? _totalFromContentRange(response.headers.value('content-range'))
          : null;
      return _Probe(total: total, dead: false);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      debugPrint('MediaCache probe failed for $url: ${e.type} ${e.message}');
      return null;
    } catch (e) {
      debugPrint('MediaCache probe failed for $url: $e');
      return null;
    } finally {
      // Drop the probe body: it is either one byte or a whole file we do not
      // want to pay for twice.
      await _abandon(body);
    }
  }

  /// Splits [total] bytes into contiguous `(start, end)` ranges, largest first
  /// so a slow lane cannot become the tail of the transfer.
  @visibleForTesting
  static List<(int, int)> chunkRanges(
    int total, {
    int lanes = laneCount,
    int minLaneBytes = 1 << 18,
  }) {
    if (total <= 0) return const [];
    final count = lanes < 1
        ? 1
        : (total / minLaneBytes).ceil().clamp(1, lanes);
    final per = (total / count).ceil();
    final out = <(int, int)>[];
    for (var i = 0; i < count; i++) {
      final start = i * per;
      if (start >= total) break;
      final end = (start + per - 1).clamp(0, total - 1);
      out.add((start, end));
    }
    return out;
  }

  /// Downloads [total] bytes over one connection per range, each into its own
  /// file, then concatenates them in order.
  ///
  /// Returns the bytes written, or `null` when any lane failed â€” the caller
  /// then re-runs the transfer over a single connection.
  Future<int?> _downloadChunked({
    required String url,
    required File partial,
    required int total,
    CancelToken? cancelToken,
    ValueChanged<TransferProgress>? onProgress,
  }) async {
    final ranges = chunkRanges(total);
    if (ranges.length < 2) return null;

    final lanes = [
      for (var i = 0; i < ranges.length; i++) File('${partial.path}.lane$i'),
    ];
    var received = 0;
    var reported = 0;

    void report() {
      if (received != total && received - reported < (1 << 16)) return;
      reported = received;
      onProgress?.call(
        TransferProgress(
          received: received,
          total: total,
          fraction: (received / total).clamp(0.0, 1.0),
        ),
      );
    }

    try {
      final results = await Future.wait([
        for (var i = 0; i < ranges.length; i++)
          _downloadLane(
            url: url,
            target: lanes[i],
            start: ranges[i].$1,
            end: ranges[i].$2,
            cancelToken: cancelToken,
            onBytes: (int bytes) {
              received += bytes;
              report();
            },
          ),
      ]);
      if (results.contains(false)) return null;
      report();

      // One sequential pass over the slices â€” a few milliseconds for ~10 MB.
      final sink = partial.openWrite();
      try {
        for (final lane in lanes) {
          await sink.addStream(lane.openRead());
        }
      } finally {
        await sink.flush();
        await sink.close();
      }

      var written = 0;
      for (final lane in lanes) {
        written += await lane.length();
      }
      if (written != total) {
        debugPrint('MediaCache chunked transfer short: $written of $total bytes');
        return null;
      }
      return written;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      debugPrint('MediaCache chunked transfer failed for $url: ${e.message}');
      return null;
    } catch (e) {
      debugPrint('MediaCache chunked transfer failed for $url: $e');
      return null;
    } finally {
      for (final lane in lanes) {
        await _safeDelete(lane);
      }
    }
  }

  Future<bool> _downloadLane({
    required String url,
    required File target,
    required int start,
    required int end,
    required void Function(int bytes) onBytes,
    CancelToken? cancelToken,
  }) async {
    try {
      final response = await _dio.get<ResponseBody>(
        url,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: true,
          headers: {'Accept': '*/*', 'Range': 'bytes=$start-$end'},
        ),
      );

      final body = response.data;
      if (body == null) return false;

      final sink = target.openWrite();
      try {
        await for (final chunk in body.stream) {
          sink.add(chunk);
          onBytes(chunk.length);
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
      return await target.length() == end - start + 1;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) rethrow;
      debugPrint('MediaCache lane $start-$end failed: ${e.type} ${e.message}');
      return false;
    } catch (e) {
      debugPrint('MediaCache lane $start-$end failed: $e');
      return false;
    }
  }

  /// The original single-connection transfer â€” the fallback whenever the CDN
  /// does not honour `Range`, on every platform that streams without it, and
  /// the path a failed chunked attempt retries through.
  Future<int?> _downloadSingle({
    required String url,
    required File partial,
    CancelToken? cancelToken,
    ValueChanged<TransferProgress>? onProgress,
  }) async {
    final response = await _dio.get<ResponseBody>(
      url,
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: true,
        headers: const {'Accept': '*/*'},
      ),
    );

    final body = response.data;
    if (body == null) return null;

    if (isErrorPage(response.headers.value(Headers.contentTypeHeader))) {
      debugPrint('MediaCache: $url answered with an error page, not audio');
      return null;
    }

    final total = int.tryParse(
          response.headers.value(Headers.contentLengthHeader) ?? '',
        ) ??
        0;
    var received = 0;

    final sink = partial.openWrite();
    try {
      await for (final chunk in body.stream) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(
          TransferProgress(
            received: received,
            total: total,
            fraction: total > 0 ? (received / total).clamp(0.0, 1.0) : null,
          ),
        );
      }
    } finally {
      await sink.flush();
      await sink.close();
    }
    return received;
  }

  /// True when a `Content-Type` header describes an error page rather than a
  /// media container.
  @visibleForTesting
  static bool isErrorPage(String? contentType) {
    final type = (contentType ?? '').toLowerCase();
    return type.contains('text/html') ||
        type.contains('application/json') ||
        type.contains('xml');
  }

  /// Sniffs a payload's magic bytes. An MP4/M4A (what JioSaavn serves) starts
  /// with a box size followed by `ftyp`; MP3 with `ID3` or a frame sync.
  ///
  /// Public because the progressive player uses it to decide whether a payload
  /// can be fed to the engine raw.
  static bool looksLikeAudio({String? contentType, required List<int> head}) {
    if (head.isEmpty) return false;

    // An error page is never audio, whatever the headers claimed.
    final first = head.first;
    if (first == 0x3C || first == 0x7B || first == 0x5B) return false; // < { [

    final type = (contentType ?? '').toLowerCase();
    if (type.startsWith('audio/') || type.startsWith('video/')) return true;

    bool ascii(String value, [int at = 0]) {
      if (head.length < at + value.length) return false;
      for (var i = 0; i < value.length; i++) {
        if (head[at + i] != value.codeUnitAt(i)) return false;
      }
      return true;
    }

    if (ascii('ftyp', 4)) return true; // MP4 / M4A / AAC-in-MP4
    if (ascii('ID3')) return true; // MP3 with an ID3 tag
    if (ascii('OggS')) return true;
    if (ascii('fLaC')) return true;
    if (ascii('RIFF')) return true;
    if (head.length >= 2 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0) {
      return true; // MPEG frame sync
    }
    return false;
  }

  Future<bool> _fileLooksLikeAudio(File file) async {
    try {
      final handle = await file.open();
      try {
        final head = await handle.read(16);
        return looksLikeAudio(head: head);
      } finally {
        await handle.close();
      }
    } catch (e) {
      // Unreadable for a reason we cannot see here: let the engine judge.
      debugPrint('MediaCache could not verify $file: $e');
      return true;
    }
  }

  static int? _totalFromContentRange(String? contentRange) {
    final header = contentRange;
    if (header == null) return null;
    final slash = header.lastIndexOf('/');
    if (slash < 0) return null;
    final value = header.substring(slash + 1).trim();
    if (value.isEmpty || value == '*') return null;
    return int.tryParse(value);
  }

  /// Closes a response we asked for but do not intend to read.
  Future<void> _abandon(ResponseBody? body) async {
    if (body == null) return;
    try {
      final subscription = body.stream.listen(null);
      await subscription.cancel();
    } catch (_) {
      // Already closed or never opened: nothing to release.
    }
  }

  /// Kicks off a background fetch (used to prefetch the next queue entry).
  /// Returns the staged path once the bytes have landed, or `null`.
  Future<String?> prefetch({
    required String url,
    required String fileName,
    CacheEntryKind kind = CacheEntryKind.stream,
  }) async {
    if (url.isEmpty) return null;
    final known = cachedPathFor(url);
    if (known != null) return known;
    if (_inFlight.containsKey(url)) return null;

    final token = CancelToken();
    _inFlight[url] = token;
    try {
      return await ensure(
        url: url,
        fileName: fileName,
        kind: kind,
        cancelToken: token,
      );
    } finally {
      _inFlight.remove(url);
    }
  }

  /// Size of the rolling stream cache on disk.
  Future<int> measureCache() async {
    final dir = _cacheDir;
    if (dir == null) return 0;
    var total = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          total += await entity.length();
        }
      }
    } catch (e) {
      debugPrint('MediaCache measure failed: $e');
    }
    cacheBytes.value = total;
    return total;
  }

  Future<void> _recount() async {
    cacheBytes.value = await measureCache();
  }

  /// Evicts least-recently-used stream files until the cache is under budget,
  /// and drops anything untouched for three weeks.
  Future<void> _prune() async {
    final dir = _cacheDir;
    if (dir == null) return;
    try {
      final files = <FileSystemEntity>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) files.add(entity);
      }

      final now = DateTime.now();
      final survivors = <({File file, DateTime accessed, int size})>[];

      for (final entity in files) {
        final file = entity as File;
        try {
          final stat = await file.stat();
          if (file.path.endsWith('.part') ||
              now.difference(stat.accessed) > _staleAfter) {
            await _safeDelete(file);
            continue;
          }
          survivors.add((
            file: file,
            accessed: stat.accessed,
            size: stat.size,
          ));
        } catch (_) {
          // A file we cannot stat is not worth keeping.
        }
      }

      var total = survivors.fold<int>(0, (sum, e) => sum + e.size);
      if (total <= maxCacheBytes) {
        cacheBytes.value = total;
        return;
      }

      // Oldest first. Never prune files accessed within the last 30 minutes,
      // as they belong to the current listening session or the active queue!
      survivors.sort((a, b) => a.accessed.compareTo(b.accessed));
      for (final entry in survivors) {
        if (total <= maxCacheBytes) break;
        if (now.difference(entry.accessed) < const Duration(minutes: 30)) {
          continue;
        }
        await _safeDelete(entry.file);
        total -= entry.size;
      }
      cacheBytes.value = total < 0 ? 0 : total;
    } catch (e) {
      debugPrint('MediaCache prune failed: $e');
    }
  }

  /// `CLEAR STREAM CACHE` â€” never touches offline downloads.
  Future<int> clearStreamCache() async {
    for (final token in _inFlight.values) {
      if (!token.isCancelled) token.cancel('cache cleared');
    }
    _inFlight.clear();
    _urlToPath.clear();

    final dir = _cacheDir;
    if (dir == null) return 0;
    var freed = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          freed += await entity.length();
          await _safeDelete(entity);
        }
      }
    } catch (e) {
      debugPrint('MediaCache clear failed: $e');
    }
    cacheBytes.value = 0;
    return freed;
  }

  /// Total size of the offline vault.
  Future<int> measureDownloads() async {
    final dir = _downloadsDir;
    if (dir == null) return 0;
    var total = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) total += await entity.length();
      }
    } catch (e) {
      debugPrint('MediaCache download measure failed: $e');
    }
    return total;
  }

  Future<void> deleteDownload(String fileName) async {
    final path = downloadedPathFor(fileName);
    if (path == null) return;
    await _safeDelete(File(path));
    _urlToPath.removeWhere((_, value) => value == path);
  }

  Future<int> deleteAllDownloads() async {
    final dir = _downloadsDir;
    if (dir == null) return 0;
    var freed = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          freed += await entity.length();
          await _safeDelete(entity);
        }
      }
    } catch (e) {
      debugPrint('MediaCache download purge failed: $e');
    }
    return freed;
  }

  /// Deterministic on-disk name for an offline download.
  static String downloadFileName({required String songId, required int kbps}) {
    final safe = songId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');
    return 'musify_${safe}_$kbps.m4a';
  }

  Future<void> _touch(File file) async {
    try {
      await file.setLastAccessed(DateTime.now());
    } catch (_) {
      // Not supported on every platform/filesystem; harmless.
    }
  }

  Future<void> _safeDelete(FileSystemEntity entity) async {
    try {
      if (entity.existsSync()) await entity.delete();
    } catch (_) {
      // Best effort.
    }
  }
}
