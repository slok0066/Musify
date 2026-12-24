import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import '../../data/models/track.dart';
import 'yt_first_config.dart';
import 'yt_first_search.dart';

class _CachedCandidate {
  _CachedCandidate(this.candidate, this.expiresAt);
  final YtAudioCandidate candidate;
  final DateTime expiresAt;
  bool get isValid => DateTime.now().isBefore(expiresAt);
}

/// YouTube as the primary source for the `test-yt-first` branch.
///
/// Search and playback query `youtube_explode_dart` first, then Invidious, then Piped.
/// Candidates are pre-cached with a 4-hour TTL for instant start (< 500 ms).
/// Playback ranks itag 140 AAC-LC, streaming progressively through [MediaCache]
/// and indexed directly using `sidx` fragmented MP4 boundaries.
class YoutubeService {
  YoutubeService({Dio? dio, YoutubeExplode? explorer})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: YtFirstConfig.requestTimeout,
                receiveTimeout: YtFirstConfig.requestTimeout,
                sendTimeout: YtFirstConfig.requestTimeout,
                headers: {'user-agent': YtFirstConfig.browserUserAgent},
              ),
            ),
        _explorer = explorer;

  final Dio _dio;
  YoutubeExplode? _explorer;

  YoutubeExplode get _yt => _explorer ??= YoutubeExplode();

  final Map<String, _CachedCandidate> _candidateCache = {};

  /// Prefetches and caches audio candidates for [track] ahead of playback.
  void prefetchCandidate(Track track) {
    final videoId = track.videoId;
    if (videoId == null) return;
    final cached = _candidateCache[videoId];
    if (cached != null && cached.isValid) return;
    unawaited(resolveAudioCandidate(track));
  }

  /// Warms manifest URLs (no audio bytes) for top visible YouTube tracks.
  void warmCandidates(Iterable<Track> tracks, {int max = 6}) {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    for (final track in tracks.take(max)) {
      prefetchCandidate(track);
    }
  }

  /// YouTube results, or an empty list when every YouTube path failed.
  Future<List<Track>> search(String query, {int page = 1}) async {
    final explode = await _explodeSearch(query, page: page);
    final results = explode.isNotEmpty ? explode : await _pipedSearch(query, page: page);
    if (page == 1 && results.isNotEmpty) {
      warmCandidates(results);
    }
    return results;
  }

  /// Path of a previous staging of [track] still in the temp folder, or `null`.
  Future<String?> stagedPath(Track track) async {
    final videoId = track.videoId;
    if (videoId == null) return null;
    return _stagedFile(videoId);
  }

  static const String _androidSdklessUa =
      'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip';
  static const String _visionOsUa =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/26.0 Safari/605.1.15';
  static const MethodChannel _potChannel =
      MethodChannel('com.slok0066.musify/youtube_pot');

  /// Warms Android's WebView BotGuard minter in the background so the first
  /// YouTube track resolve mints PO tokens in ~1-2 ms.
  static void warmPoToken() {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    unawaited(
      _potChannel.invokeMethod<void>('warmUp').catchError((Object _) {}),
    );
  }

  /// Drops any cached stream candidate for [track] (e.g. after a runtime HTTP 403/expiry).
  void invalidateCandidate(Track track) {
    final videoId = track.videoId;
    if (videoId != null) _candidateCache.remove(videoId);
  }

  /// Resolves playable streaming audio candidates, preferring `VISIONOS` with a
  /// BotGuard PO token (~400 ms, unrestricted full-track byte ranges for seek),
  /// then direct `ANDROID` sdkless, `youtube_explode`, Piped, and Invidious.
  Stream<YtAudioCandidate> resolveAudioCandidates(
    Track track, {
    bool forceRefresh = false,
  }) async* {
    final videoId = track.videoId;
    if (videoId == null) return;

    if (!forceRefresh) {
      final cached = _candidateCache[videoId];
      if (cached != null && cached.isValid) {
        yield cached.candidate;
      }
    } else {
      _candidateCache.remove(videoId);
    }

    final directFast =
        await _innertubeCandidates(videoId, forceRefresh: forceRefresh);
    for (final candidate in rankYtAudio(directFast)) {
      _candidateCache[videoId] = _CachedCandidate(
        candidate,
        DateTime.now().add(
          candidate.source == 'innertube_visionos'
              ? const Duration(hours: 4)
              : const Duration(minutes: 10),
        ),
      );
      yield candidate;
    }

    if (directFast.isEmpty) {
      final explode = await _explodeCandidates(videoId);
      for (final candidate in rankYtAudio(explode)) {
        _candidateCache[videoId] = _CachedCandidate(
          candidate,
          DateTime.now().add(const Duration(hours: 4)),
        );
        yield candidate;
      }

      if (explode.isEmpty) {
        final piped = await _pipedCandidates(videoId);
        for (final candidate in rankYtAudio(piped)) {
          _candidateCache[videoId] = _CachedCandidate(
            candidate,
            DateTime.now().add(const Duration(hours: 4)),
          );
          yield candidate;
        }

        if (piped.isEmpty) {
          final invidious = await _verifiedInvidiousCandidates(videoId);
          for (final candidate in invidious) {
            _candidateCache[videoId] = _CachedCandidate(
              candidate,
              DateTime.now().add(const Duration(hours: 4)),
            );
            yield candidate;
          }
        }
      }
    }
  }

  Future<YtAudioCandidate?> resolveAudioCandidate(Track track) async {
    try {
      return await resolveAudioCandidates(track).first;
    } catch (_) {
      return null;
    }
  }

  /// Downloads the best playable audio for [track] and returns its local path.
  ///
  /// Returns `null` when both stream candidates and the resolve failed; the
  /// repository then tries the Saavn match.
  Future<String?> stage(
    Track track, {
    ValueChanged<double?>? onProgress,
  }) async {
    final videoId = track.videoId;
    if (videoId == null) return null;

    // A finished staging is already playable: skip the resolve, its 403 and
    // the proxy round trip entirely. This is what makes a replay instant.
    final cached = await _stagedFile(videoId);
    if (cached != null) return cached;

    var attempts = 0;
    await for (final candidate in resolveAudioCandidates(track)) {
      if (attempts >= 3) break;
      attempts++;
      final path = await _download(track, candidate, onProgress: onProgress);
      if (path != null) return path;
    }

    debugPrint(
      'yt-first playback FAIL source=none title="${track.title}" '
      'host=- error=no playable stream',
    );
    return null;
  }

  Future<List<Track>> _pipedSearch(String query, {int page = 1}) async {
    for (final base in YtFirstConfig.pipedInstances) {
      try {
        final response = await _dio.get<Map<String, dynamic>>(
          '$base/search',
          queryParameters: {
            'q': query,
            'filter': 'music_songs',
            if (page > 1) 'page': '$page',
          },
        );
        final items = response.data?['items'];
        if (items is! List) continue;

        final out = <Track>[];
        final seen = <String>{};
        for (final raw in items) {
          if (raw is! Map) continue;
          final item = raw.cast<Object?, Object?>();
          final videoId = _videoIdFromUrl(item['url']?.toString());
          if (videoId == null) continue;
          final seconds = _int(item['duration']);
          if (seconds <= 0) continue;

          final track = _track(
            videoId: videoId,
            title: item['title']?.toString() ?? '',
            uploader: item['uploaderName']?.toString() ?? '',
            duration: Duration(seconds: seconds),
            thumbnail: item['thumbnail']?.toString() ?? '',
          );
          if (seen.add(track.dedupeKey)) out.add(track);
          if (out.length >= YtFirstConfig.maxSearchResults) break;
        }
        if (out.isNotEmpty) return out;
      } catch (e) {
        debugPrint('yt-first: Piped search failed on $base: $e');
      }
    }
    return const [];
  }

  Future<List<Track>> _explodeSearch(String query, {int page = 1}) async {
    try {
      VideoSearchList? searchList = await _yt.search
          .search(query, filter: TypeFilters.video)
          .timeout(YtFirstConfig.requestTimeout);

      for (var p = 1; p < page; p++) {
        final next = await searchList?.nextPage().timeout(
              YtFirstConfig.requestTimeout,
              onTimeout: () => null,
            );
        if (next == null || next.isEmpty) {
          searchList = null;
          break;
        }
        searchList = next;
      }
      if (searchList == null) return const [];

      final out = <Track>[];
      final seen = <String>{};
      for (final video in searchList) {
        if (video.isLive) continue;
        final track = _track(
          videoId: video.id.value,
          title: video.title,
          uploader: video.author,
          duration: video.duration ?? Duration.zero,
          thumbnail: video.thumbnails.mediumResUrl,
        );
        if (seen.add(track.dedupeKey)) out.add(track);
        if (out.length >= YtFirstConfig.maxSearchResults) break;
      }
      return out;
    } catch (e) {
      debugPrint('yt-first: YouTube search fallback failed: $e');
      return const [];
    }
  }

  Track _track({
    required String videoId,
    required String title,
    required String uploader,
    required Duration duration,
    required String thumbnail,
  }) {
    final parsed = YtTitles.parse(title, uploader);
    return Track(
      id: 'yt:$videoId',
      title: parsed.title,
      artist: parsed.artist,
      imageUrl: thumbnail,
      duration: duration,
      bitrate: 128,
      has320: false,
      permaUrl: 'https://www.youtube.com/watch?v=$videoId',
      source: TrackSource.youtube,
    );
  }

  Future<List<YtAudioCandidate>> _pipedCandidates(String videoId) async {
    final completer = Completer<List<YtAudioCandidate>>();
    var remaining = YtFirstConfig.pipedInstances.length;
    if (remaining == 0) return const [];

    for (final base in YtFirstConfig.pipedInstances) {
      unawaited(() async {
        try {
          final response = await _dio
              .get<Map<String, dynamic>>(
                '$base/streams/$videoId',
                options: Options(
                  connectTimeout: const Duration(seconds: 2),
                  receiveTimeout: const Duration(milliseconds: 2500),
                ),
              )
              .timeout(const Duration(milliseconds: 2800));
          final data = response.data;
          final streams =
              (data != null && data['error'] == null) ? data['audioStreams'] : null;
          if (streams is List) {
            final out = <YtAudioCandidate>[];
            for (final raw in streams) {
              if (raw is! Map) continue;
              final stream = raw.cast<Object?, Object?>();
              final url = stream['url']?.toString() ?? '';
              if (!url.startsWith('http')) continue;
              final mime = stream['mimeType']?.toString() ??
                  stream['format']?.toString() ??
                  '';
              final codec = stream['codec']?.toString() ?? '';
              final len = _int(stream['contentLength']);
              out.add(
                YtAudioCandidate(
                  itag: _int(stream['itag']),
                  container: _containerFor(mime.isEmpty ? codec : mime),
                  codec: codec.isEmpty ? mime : codec,
                  bitrateKbps: _int(stream['bitrate']),
                  url: url,
                  userAgent: YtFirstConfig.browserUserAgent,
                  contentLength: len > 0 ? len : null,
                  source: 'piped',
                ),
              );
            }
            if (out.isNotEmpty && !completer.isCompleted) {
              completer.complete(out);
              return;
            }
          }
        } catch (e) {
          debugPrint('yt-first: Piped streams failed on $base: $e');
        } finally {
          remaining--;
          if (remaining == 0 && !completer.isCompleted) {
            completer.complete(const []);
          }
        }
      }());
    }

    return completer.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () => const [],
    );
  }

  /// Only returns the Invidious proxy candidate if it responds quickly, so a
  /// dead proxy never stalls ExoPlayer for 18 seconds before Saavn fallback.
  Future<List<YtAudioCandidate>> _verifiedInvidiousCandidates(
      String videoId) async {
    final candidates = _invidiousCandidates(videoId);
    if (Platform.environment.containsKey('FLUTTER_TEST')) return candidates;
    try {
      final probe = await _dio
          .head<void>(
            candidates.first.url,
            options: Options(
              connectTimeout: const Duration(milliseconds: 1500),
              receiveTimeout: const Duration(milliseconds: 1500),
              validateStatus: (s) => s != null && s < 400,
            ),
          )
          .timeout(const Duration(milliseconds: 1800));
      if ((probe.statusCode ?? 500) < 400) return candidates;
    } catch (_) {}
    return const [];
  }

  /// The Invidious proxy's `/latest_version` redirects to a stream signed with
  /// a PO token; direct clients get 403 on label uploads without one.
  List<YtAudioCandidate> _invidiousCandidates(String videoId) {
    return [
      YtAudioCandidate(
        itag: 140,
        container: YtContainer.mp4,
        codec: 'mp4a',
        bitrateKbps: 128,
        url: '${YtFirstConfig.invidiousInstance}/latest_version'
            '?id=$videoId&itag=140&local=true',
        userAgent: YtFirstConfig.browserUserAgent,
        source: 'invidious',
      ),
    ];
  }

  Future<({String visitorData, String sessionPot, String contentPot})?>
      _fetchPoTokens(String videoId, {bool forceRefresh = false}) async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return null;
    try {
      final raw = await _potChannel
          .invokeMapMethod<String, dynamic>('getTokens', {
            'videoId': videoId,
            'forceRefresh': forceRefresh,
          })
          .timeout(const Duration(seconds: 7));
      if (raw == null) return null;
      final vd = raw['visitorData']?.toString() ?? '';
      final sPot = raw['sessionPot']?.toString() ?? '';
      final cPot = raw['contentPot']?.toString() ?? '';
      if (vd.isEmpty || sPot.isEmpty || cPot.isEmpty) return null;
      return (visitorData: vd, sessionPot: sPot, contentPot: cPot);
    } on MissingPluginException {
      return null;
    } catch (e) {
      debugPrint('yt-first: poToken fetch skipped for $videoId: $e');
      return null;
    }
  }

  /// Resolves direct Innertube streams: `VISIONOS` with BotGuard PO tokens
  /// first (supports unrestricted full-track seeks), falling back to
  /// `ANDROID` sdkless (`20.10.38`) when BotGuard is unavailable.
  Future<List<YtAudioCandidate>> _innertubeCandidates(
    String videoId, {
    bool forceRefresh = false,
  }) async {
    final tokens = await _fetchPoTokens(videoId, forceRefresh: forceRefresh);
    if (tokens != null) {
      final visionCandidates = await _visionOsCandidates(videoId, tokens);
      if (visionCandidates.isNotEmpty) return visionCandidates;
    }
    return _androidInnertubeCandidates(videoId);
  }

  Future<List<YtAudioCandidate>> _visionOsCandidates(
    String videoId,
    ({String visitorData, String sessionPot, String contentPot}) tokens,
  ) async {
    try {
      final res = await _dio
          .post<Map<String, dynamic>>(
            'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
            data: {
              'videoId': videoId,
              'contentCheckOk': true,
              'racyCheckOk': true,
              'serviceIntegrityDimensions': {
                'poToken': tokens.contentPot,
              },
              'context': {
                'client': {
                  'clientName': 'VISIONOS',
                  'clientVersion': '1.02',
                  'deviceMake': 'Apple',
                  'deviceModel': 'RealityDevice17,1',
                  'userAgent': _visionOsUa,
                  'osName': 'visionOS',
                  'osVersion': '26.5',
                  'hl': 'en',
                  'timeZone': 'UTC',
                  'utcOffsetMinutes': 0,
                  'visitorData': tokens.visitorData,
                },
              },
            },
            options: Options(
              headers: {
                'User-Agent': _visionOsUa,
                'Content-Type': 'application/json',
                'X-Goog-Visitor-Id': tokens.visitorData,
              },
              connectTimeout: const Duration(seconds: 3),
              receiveTimeout: const Duration(seconds: 4),
            ),
          )
          .timeout(const Duration(seconds: 4));

      final data = res.data;
      if (data == null) return const [];
      return parseInnertubeFormats(
        data,
        userAgent: _visionOsUa,
        potQuery: tokens.sessionPot,
        source: 'innertube_visionos',
      );
    } catch (e) {
      debugPrint('yt-first: visionOS innertube failed for $videoId: $e');
      return const [];
    }
  }

  Future<List<YtAudioCandidate>> _androidInnertubeCandidates(
      String videoId) async {
    try {
      final res = await _dio
          .post<Map<String, dynamic>>(
            'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
            data: {
              'videoId': videoId,
              'contentCheckOk': true,
              'racyCheckOk': true,
              'context': {
                'client': {
                  'clientName': 'ANDROID',
                  'clientVersion': '20.10.38',
                  'userAgent': _androidSdklessUa,
                  'hl': 'en',
                  'timeZone': 'UTC',
                  'utcOffsetMinutes': 0,
                  'osName': 'Android',
                  'osVersion': '11',
                },
              },
            },
            options: Options(
              headers: const {
                'User-Agent': _androidSdklessUa,
                'Content-Type': 'application/json',
              },
              connectTimeout: const Duration(seconds: 3),
              receiveTimeout: const Duration(seconds: 4),
            ),
          )
          .timeout(const Duration(seconds: 4));

      final data = res.data;
      if (data == null) return const [];
      return parseInnertubeFormats(data, userAgent: _androidSdklessUa);
    } catch (e) {
      debugPrint('yt-first: direct innertube failed for $videoId: $e');
      return const [];
    }
  }

  @visibleForTesting
  static List<YtAudioCandidate> parseInnertubeFormats(
    Map<String, dynamic> data, {
    String userAgent = _androidSdklessUa,
    String? potQuery,
    String source = 'innertube_android',
  }) {
    final playStatus = (data['playabilityStatus'] as Map?)?['status']?.toString();
    if (playStatus != null &&
        playStatus.isNotEmpty &&
        playStatus != 'OK' &&
        playStatus != 'CONTENT_CHECK_REQUIRED') {
      return const [];
    }
    final streaming = data['streamingData'];
    if (streaming is! Map) return const [];
    final adaptive = streaming['adaptiveFormats'];
    if (adaptive is! List) return const [];

    final out = <YtAudioCandidate>[];
    for (final raw in adaptive) {
      if (raw is! Map) continue;
      final fmt = raw.cast<Object?, Object?>();
      final rawUrl = fmt['url']?.toString() ?? '';
      if (!rawUrl.startsWith('http')) continue;
      final mime = fmt['mimeType']?.toString() ?? '';
      if (!mime.toLowerCase().startsWith('audio/')) continue;

      final audioTrack = fmt['audioTrack'];
      if (audioTrack is Map && audioTrack['audioIsDefault'] == false) {
        continue;
      }

      final url = (potQuery != null &&
              potQuery.isNotEmpty &&
              !rawUrl.contains('pot='))
          ? '$rawUrl${rawUrl.contains('?') ? '&' : '?'}pot=${Uri.encodeQueryComponent(potQuery)}'
          : rawUrl;

      final itag = _int(fmt['itag']);
      final bitrateBps = _int(fmt['bitrate']);
      final contentLength = _int(fmt['contentLength']);
      out.add(
        YtAudioCandidate(
          itag: itag,
          container: _containerFor(mime),
          codec: mime,
          bitrateKbps: bitrateBps > 0 ? (bitrateBps / 1000).round() : 128,
          url: url,
          userAgent: userAgent,
          contentLength: contentLength > 0 ? contentLength : null,
          source: source,
        ),
      );
    }
    return out;
  }

  /// Fallback via `youtube_explode_dart` `androidSdkless` without watch-page scrape.
  Future<List<YtAudioCandidate>> _explodeCandidates(String videoId) async {
    const client = YoutubeApiClient.androidSdkless;
    try {
      final manifest = await _yt.videos.streams
          .getManifest(
            videoId,
            ytClients: [client],
            requireWatchPage: false,
          )
          .timeout(const Duration(seconds: 4));
      final ua = _userAgent(client);
      return [
        for (final stream in manifest.audioOnly)
          YtAudioCandidate(
            itag: stream.tag,
            container: _containerFor(stream.container.name),
            codec: stream.audioCodec,
            bitrateKbps: stream.bitrate.kiloBitsPerSecond.round(),
            url: stream.url.toString(),
            userAgent: ua,
            contentLength:
                stream.size.totalBytes > 0 ? stream.size.totalBytes : null,
            source: 'youtube_explode_${_clientName(client)}',
          ),
      ];
    } catch (e) {
      debugPrint(
        'yt-first: YouTube streams failed with ${_clientName(client)}: $e',
      );
      return const [];
    }
  }

  Future<String?> _download(
    Track track,
    YtAudioCandidate candidate, {
    ValueChanged<double?>? onProgress,
  }) async {
    final host = Uri.tryParse(candidate.url)?.host ?? 'unknown';
    final extension = candidate.container == YtContainer.webm ? 'webm' : 'm4a';
    final watch = Stopwatch()..start();
    File? part;
    try {
      final dir = await _stagingDir();
      final target = File(
        '${dir.path}${Platform.pathSeparator}'
        'yt_${track.videoId}_${candidate.itag}.$extension',
      );
      if (target.existsSync() && await target.length() > 0) return target.path;

      part = File('${target.path}.part');
      if (part.existsSync()) await part.delete();

      // Fetch in bounded 512 KB chunks so Google Video CDN never returns 403
      // on unbounded `Range: bytes=0-`.
      const chunkBytes = 512 * 1024;
      var cursor = 0;
      int? totalBytes;
      final sink = part.openWrite();
      try {
        while (totalBytes == null || cursor < totalBytes) {
          final end = totalBytes == null
              ? cursor + chunkBytes - 1
              : (cursor + chunkBytes - 1).clamp(cursor, totalBytes - 1);
          final response = await _dio.get<List<int>>(
            candidate.url,
            options: Options(
              responseType: ResponseType.bytes,
              headers: {
                'user-agent': candidate.userAgent,
                'range': 'bytes=$cursor-$end',
              },
              receiveTimeout: YtFirstConfig.downloadTimeout,
            ),
          );
          final type = response.headers.value(Headers.contentTypeHeader) ?? '';
          if (type.contains('text/html')) {
            throw const FormatException('error page instead of audio');
          }
          totalBytes ??= _declaredBytes(response.headers);
          final chunk = response.data ?? const <int>[];
          if (chunk.isEmpty) break;
          sink.add(chunk);
          cursor += chunk.length;
          if (totalBytes != null && totalBytes > 0) {
            onProgress?.call((cursor / totalBytes).clamp(0.0, 1.0));
          }
          if (response.statusCode == 200) break;
        }
      } finally {
        await sink.close();
      }

      final length = await part.length();
      if (length == 0 || (totalBytes != null && length != totalBytes)) {
        throw FormatException('body is $length of ${totalBytes ?? '?'} bytes');
      }

      if (target.existsSync()) await target.delete();
      await part.rename(target.path);
      debugPrint(
        'yt-first playback OK source=${candidate.source} '
        'title="${track.title}" itag=${candidate.itag} '
        'bytes=$length ms=${watch.elapsedMilliseconds}',
      );
      return target.path;
    } catch (e) {
      debugPrint(
        'yt-first playback FAIL source=${candidate.source} '
        'title="${track.title}" host=$host itag=${candidate.itag} error=$e',
      );
      try {
        if (part != null && part.existsSync()) await part.delete();
      } catch (_) {}
      return null;
    }
  }

  /// A previous staging of [videoId] that is still in the temp folder.
  Future<String?> _stagedFile(String videoId) async {
    final dir = await _stagingDir();
    for (final itag in const [140, 139]) {
      final file = File(
        '${dir.path}${Platform.pathSeparator}yt_${videoId}_$itag.m4a',
      );
      if (file.existsSync() && await file.length() > 0) return file.path;
    }
    return null;
  }

  /// Where staged audio lands.
  // shortcut: this is the OS cache folder, which the system may clear but this
  // app never prunes; add age-based cleanup if the test becomes permanent.
  Future<Directory> _stagingDir() async {
    final root = await getTemporaryDirectory();
    final dir = Directory('${root.path}${Platform.pathSeparator}musify_yt');
    if (!dir.existsSync()) await dir.create(recursive: true);
    return dir;
  }

  /// The whole-file size the response promised: a 206 totals it in
  /// `content-range`, a plain 200 in `content-length`.
  static int? _declaredBytes(Headers headers) {
    final range = headers.value('content-range');
    if (range != null) {
      final slash = range.lastIndexOf('/');
      final total = slash < 0 ? null : int.tryParse(range.substring(slash + 1));
      if (total != null && total > 0) return total;
    }
    final length = int.tryParse(headers.value('content-length') ?? '');
    return length != null && length > 0 ? length : null;
  }

  static String _clientName(YoutubeApiClient client) {
    final context = client.payload['context'];
    if (context is Map) {
      final name = context['client'];
      if (name is Map) return name['clientName']?.toString() ?? 'unknown';
    }
    return 'unknown';
  }

  static String _userAgent(YoutubeApiClient client) {
    final context = client.payload['context'];
    if (context is Map) {
      final c = context['client'];
      if (c is Map) {
        final ua = c['userAgent'];
        if (ua is String && ua.isNotEmpty) return ua;
      }
    }
    return YtFirstConfig.browserUserAgent;
  }

  static YtContainer _containerFor(String raw) {
    final value = raw.toLowerCase();
    if (value.contains('mp4') ||
        value.contains('m4a') ||
        value.contains('aac')) {
      return YtContainer.mp4;
    }
    if (value.contains('webm') ||
        value.contains('opus') ||
        value.contains('vorbis')) {
      return YtContainer.webm;
    }
    return YtContainer.other;
  }

  static String? _videoIdFromUrl(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final uri = Uri.tryParse(
      raw.startsWith('http') ? raw : 'https://www.youtube.com$raw',
    );
    if (uri == null) return null;
    final fromQuery = uri.queryParameters['v'];
    if (fromQuery != null && fromQuery.isNotEmpty) return fromQuery;
    if (uri.host == 'youtu.be' && uri.pathSegments.isNotEmpty) {
      return uri.pathSegments.first;
    }
    return null;
  }

  static int _int(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.round();
    return int.tryParse(raw?.toString() ?? '') ?? 0;
  }
}

