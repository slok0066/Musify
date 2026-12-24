import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../services/media_cache.dart';
import '../../services/network_monitor.dart';
import '../../services/player/playback_service.dart';
import '../../services/settings_service.dart';
import '../../services/yt_first/yt_first_config.dart';
import '../../services/yt_first/yt_first_search.dart';
import '../../services/yt_first/youtube_service.dart';
import '../datasources/artwork_client.dart';
import '../datasources/canvas_client.dart';
import '../datasources/jiosaavn_client.dart';
import '../datasources/lyrics_client.dart';
import '../models/collection.dart';
import '../models/lyrics.dart';
import '../models/track.dart';
import '../sources/local_store.dart';

/// Everything the Home screen renders, fetched in one orchestrated pass.
class HomeFeed {
  const HomeFeed({
    this.trending = const [],
    this.charts = const [],
    this.playlists = const [],
    this.albums = const [],
    this.genres = const [],
    this.topSearches = const [],
    this.featuredHits = const [],
    this.isOffline = false,
    this.hasData = false,
  });

  final List<RailItem> trending;
  final List<RailItem> charts;
  final List<RailItem> playlists;
  final List<RailItem> albums;
  final List<Collection> genres;
  final List<Track> topSearches;
  final List<Track> featuredHits;

  /// True when the device has no transport — Home swaps its rails for the
  /// local vault instead of showing an error.
  final bool isOffline;

  /// False when every remote rail came back empty.
  final bool hasData;

  Map<String, dynamic> toMap() => {
    'trending': RailItem.listTo(trending),
    'charts': RailItem.listTo(charts),
    'playlists': RailItem.listTo(playlists),
    'albums': RailItem.listTo(albums),
    'genres': Collection.listTo(genres),
    'topSearches': Track.listTo(topSearches),
    'featuredHits': Track.listTo(featuredHits),
  };

  static HomeFeed? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<Object?, Object?>();
    final trending = RailItem.listFrom(map['trending']);
    final charts = RailItem.listFrom(map['charts']);
    final playlists = RailItem.listFrom(map['playlists']);
    final albums = RailItem.listFrom(map['albums']);
    final genres = Collection.listFrom(map['genres']);
    final topSearches = Track.listFrom(map['topSearches']);
    final featuredHits = Track.listFrom(map['featuredHits']);

    final hasData = trending.isNotEmpty ||
        charts.isNotEmpty ||
        playlists.isNotEmpty ||
        albums.isNotEmpty ||
        genres.isNotEmpty ||
        topSearches.isNotEmpty ||
        featuredHits.isNotEmpty;

    return HomeFeed(
      trending: trending,
      charts: charts,
      playlists: playlists,
      albums: albums,
      genres: genres,
      topSearches: topSearches,
      featuredHits: featuredHits,
      isOffline: false,
      hasData: hasData,
    );
  }
}

/// The four search facets the Search screen filters between.
class SearchResults {
  const SearchResults({
    this.songs = const [],
    this.albums = const [],
    this.artists = const [],
    this.playlists = const [],
    this.query = '',
  });

  final List<Track> songs;
  final List<Collection> albums;
  final List<Collection> artists;
  final List<Collection> playlists;
  final String query;

  bool get isEmpty =>
      songs.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty;

  int get total => songs.length + albums.length + artists.length + playlists.length;
}

/// Orchestrates every remote catalogue and local byte in Musify.
///
/// · **Playback resolution waterfall** — offline file → stream cache →
///   JioSaavn 320 → 160 → 96 → direct URL. The player never has to know where
///   a track came from, and a dead rendition degrades instead of failing.
/// · **Home** — one `webapi.getLaunchData` call drives every rail.
/// · **Artwork** — JioSaavn thumbnails are silently upgraded to 1000 px when
///   Deezer or iTunes has a better cover.
class MusicRepository {
  MusicRepository({
    required JioSaavnClient saavn,
    required LyricsClient lyrics,
    required ArtworkClient artwork,
    required MediaCache cache,
    required SettingsService settings,
    required NetworkMonitor network,
    CanvasClient? canvas,
    LocalStore? store,
  })  : _saavn = saavn,
        _lyrics = lyrics,
        _artwork = artwork,
        _canvas = canvas,
        _cache = cache,
        _settings = settings,
        _network = network,
        _store = store {
    _hydrateCache();
  }

  final JioSaavnClient _saavn;
  final LyricsClient _lyrics;
  final ArtworkClient _artwork;
  final CanvasClient? _canvas;
  final MediaCache _cache;
  final SettingsService _settings;
  final NetworkMonitor _network;
  final LocalStore? _store;

  HomeFeed? _cachedFeed;
  List<Collection>? _cachedMixes;
  List<Track>? _cachedSuggestions;
  DateTime? _feedFetchedAt;

  HomeFeed? get cachedHome => _cachedFeed;
  List<Collection>? get cachedMixes => _cachedMixes;
  List<Track>? get cachedSuggestions => _cachedSuggestions;

  void _hydrateCache() {
    final s = _store;
    if (s == null) return;
    try {
      final raw = s.readHomeFeedMap();
      if (raw != null) {
        final feed = HomeFeed.fromMap(raw);
        if (feed != null && feed.hasData) {
          _cachedFeed = feed;
        }
      }
      final mixes = s.readCachedMixes();
      if (mixes.isNotEmpty) {
        _cachedMixes = mixes;
      }
      final suggestions = s.readCachedSuggestions();
      if (suggestions.isNotEmpty) {
        _cachedSuggestions = suggestions;
      }
    } catch (e) {
      debugPrint('MusicRepository._hydrateCache failed: $e');
    }
  }

  Future<void> _persistHome(HomeFeed feed) async {
    final s = _store;
    if (s == null || !feed.hasData) return;
    try {
      await s.writeHomeFeedMap(feed.toMap());
    } catch (_) {}
  }

  Future<void> persistMixes(List<Collection> mixes) async {
    _cachedMixes = mixes;
    final s = _store;
    if (s == null || mixes.isEmpty) return;
    try {
      await s.writeCachedMixes(mixes);
    } catch (_) {}
  }

  Future<void> persistSuggestions(List<Track> suggestions) async {
    _cachedSuggestions = suggestions;
    final s = _store;
    if (s == null || suggestions.isEmpty) return;
    try {
      await s.writeCachedSuggestions(suggestions);
    } catch (_) {}
  }

  /// Constructed on first use: with YouTube-first off there is no client,
  /// no socket and no YouTube call.
  late final YoutubeService _youtube = YoutubeService();

  /// Effective switch: the const master switch and the persisted setting.
  bool get _ytFirst =>
      YtFirstConfig.enabled && _settings.value.ytFirstEnabled;

  /// The quality tier to request right now: the Wi-Fi tier on an unmetered
  /// transport, the mobile tier otherwise.
  int get targetBitrate {
    final s = _settings.value;
    return _network.isUnmetered.value ? s.wifiQuality.kbps : s.mobileQuality.kbps;
  }

  /// Resolves a [Track] into something the engine can load.
  ///
  /// [prefetch] is used for the *next* queue entry: it stages the bytes without
  /// blocking playback, which is what makes transitions and crossfades
  /// instant. It never reports progress because nothing is waiting on it.
  Future<PlayableSource?> resolvePlayable(
    Track track, {
    ValueChanged<double?>? onProgress,
    bool prefetch = false,
  }) async {
    // 1. A real offline download or complete stream-cache file always wins.
    final downloaded = _existingPath(track.localPath) ?? completedPathFor(track);
    if (downloaded != null) {
      return PlayableSource(path: downloaded, isLocalFile: true, bitrate: 320);
    }

    if (!_network.isOnline.value && !prefetch) {
      return await _cachedOnlySource(track);
    }

    // YouTube: check staged file, else stream via bounded 512 KB range source
    // (trying YoutubeApiClient.android first), with Saavn match as fallback.
    if (track.isYouTube) {
      if (prefetch) {
        if (_ytFirst) _youtube.prefetchCandidate(track);
        return null;
      }
      if (_ytFirst) {
        final staged = await _youtube.stagedPath(track);
        if (staged != null) {
          return PlayableSource(
            path: staged,
            isLocalFile: true,
            bitrate: track.bitrate,
          );
        }
        await for (final candidate in _youtube.resolveAudioCandidates(track)) {
          return PlayableSource(
            path: candidate.url,
            isLocalFile: false,
            bitrate: candidate.bitrateKbps,
            headers: {'user-agent': candidate.userAgent},
            useBoundedRange: true,
            contentType: candidate.container == YtContainer.webm
                ? 'audio/webm'
                : 'audio/mp4',
            totalBytes: candidate.contentLength,
          );
        }
      }
      return resolveFallback(track, onProgress: onProgress);
    }

    // 2. Walk JioSaavn renditions from best to worst.
    final ladder = renditionLadder(target: targetBitrate, has320: track.has320);
    String? lastResortUrl;

    for (final kbps in ladder) {
      final url = await _saavn.resolveStreamUrl(track.id, preferredKbps: kbps);
      if (url == null || url.isEmpty) continue;

      final fileName = MediaCache.downloadFileName(songId: track.id, kbps: kbps);

      if (prefetch) {
        final staged = await _cache.prefetch(url: url, fileName: fileName);
        return PlayableSource(
          path: staged ?? url,
          isLocalFile: staged != null,
          bitrate: kbps,
        );
      }

      if (_settings.value.instantStart) {
        // Let ExoPlayer finish its initial buffer before prefetching the whole file.
        unawaited(
          Future<void>.delayed(const Duration(seconds: 2), () {
            if (_network.isOnline.value) {
              unawaited(_cache.prefetch(url: url, fileName: fileName));
            }
          }),
        );
        return PlayableSource(
          path: url,
          isLocalFile: false,
          bitrate: kbps,
        );
      }

      final staged = await _cache.ensure(
        url: url,
        fileName: fileName,
        onProgress: (progress) => onProgress?.call(progress.fraction),
      );

      if (staged != null) {
        return PlayableSource(path: staged, isLocalFile: true, bitrate: kbps);
      }
      lastResortUrl ??= url;
    }

    if (lastResortUrl != null) {
      return PlayableSource(path: lastResortUrl, isLocalFile: false, bitrate: 160);
    }
    return null;
  }

  /// Resolves a Saavn fallback source if a YouTube stream fails during ExoPlayer load.
  Future<PlayableSource?> resolveFallback(
    Track track, {
    ValueChanged<double?>? onProgress,
  }) async {
    if (!track.isYouTube) return null;
    final fallback = await _saavnMatchFor(track);
    if (fallback == null) return null;
    return resolvePlayable(fallback, onProgress: onProgress);
  }

  /// Drops any cached stream candidate so the next resolution fetches fresh URLs.
  void invalidateTrack(Track track) => _youtube.invalidateCandidate(track);

  /// The renditions worth trying, best first.
  ///
  /// A track the catalogue already flagged as `has320: false` skips the 320
  /// rung: on a slow connection that wasted round trip was a second of the
  /// user's life for a file that was never there.
  @visibleForTesting
  static List<int> renditionLadder({required int target, required bool has320}) {
    final wanted = <int>{target, 320, 160, 96};
    final out = wanted.where((kbps) => has320 || kbps < 320).toList()
      ..sort((a, b) => b.compareTo(a));
    return out.isEmpty ? const [96] : out;
  }

  /// Resolves a fast local `.m4a` file path suitable for native ringtone trimming.
  ///
  /// Checks already-downloaded/cached files first (`0 ms`), invokes
  /// [onPreviewUrlReady] as soon as a streamable URL is known (so audio preview
  /// starts before the background transfer finishes), and ensures the file over
  /// 4-lane parallel HTTP ranges when not yet cached.
  Future<String?> resolveRingtoneAudio(
    Track track, {
    ValueChanged<String>? onPreviewUrlReady,
    ValueChanged<double?>? onProgress,
  }) async {
    final downloaded = _existingPath(track.localPath) ?? completedPathFor(track);
    if (downloaded != null) {
      onPreviewUrlReady?.call(downloaded);
      return downloaded;
    }

    if (track.isYouTube) {
      final staged = await _youtube.stagedPath(track);
      if (staged != null && !staged.toLowerCase().endsWith('.webm')) {
        onPreviewUrlReady?.call(staged);
        return staged;
      }
      if (!_network.isOnline.value) return null;

      final ytPath = await _youtube.stage(track, onProgress: onProgress);
      if (ytPath != null && !ytPath.toLowerCase().endsWith('.webm')) {
        onPreviewUrlReady?.call(ytPath);
        return ytPath;
      }

      // Fall back to a studio-mastered Saavn match when YouTube only provides WebM/Opus.
      final saavnMatch = await _saavnMatchFor(track);
      if (saavnMatch != null) {
        final matchPath = await _resolveSaavnRingtone(
          saavnMatch,
          onPreviewUrlReady: onPreviewUrlReady,
          onProgress: onProgress,
        );
        if (matchPath != null) return matchPath;
      }
      return null;
    }

    if (!_network.isOnline.value) return null;
    return _resolveSaavnRingtone(
      track,
      onPreviewUrlReady: onPreviewUrlReady,
      onProgress: onProgress,
    );
  }

  Future<String?> _resolveSaavnRingtone(
    Track track, {
    ValueChanged<String>? onPreviewUrlReady,
    ValueChanged<double?>? onProgress,
  }) async {
    // Prefer 160 kbps -> 96 -> 320 so uncached ringtone prep transfers roughly
    // half the bytes of 320 kbps while staying crisp on phone speakers.
    for (final kbps in const [160, 96, 320]) {
      if (kbps == 320 && !track.has320) continue;
      final existing = completedPathFor(track, kbps: kbps);
      if (existing != null) {
        onPreviewUrlReady?.call(existing);
        return existing;
      }
      final url = await _saavn.resolveStreamUrl(track.id, preferredKbps: kbps);
      if (url == null || url.isEmpty) continue;
      onPreviewUrlReady?.call(url);

      final fileName = MediaCache.downloadFileName(songId: track.id, kbps: kbps);
      final staged = await _cache.ensure(
        url: url,
        fileName: fileName,
        onProgress: (p) => onProgress?.call(p.fraction),
      );
      if (staged != null) return staged;
    }
    return null;
  }

  /// Path of a complete local copy of [track] — a download or a cache entry —
  /// or `null` when the file is not whole on disk.
  String? completedPathFor(Track track, {int? kbps}) {
    final rates = kbps != null ? [kbps] : const [320, 160, 96];
    for (final rate in rates) {
      final fileName = MediaCache.downloadFileName(songId: track.id, kbps: rate);
      final path = _cache.downloadedPathFor(fileName) ??
          _cache.streamPathFor(fileName);
      if (path != null) return path;
    }
    return null;
  }

  /// Warms the cache for the head of a list the user is looking at, so the tap
  /// that follows starts in milliseconds instead of a full download.
  ///
  /// Fire-and-forget by design: it never blocks a screen, never throws, and
  /// `MediaCache` de-duplicates anything already in flight or on disk.
  void prefetchTracks(List<Track> tracks, {int count = 3}) {
    if (tracks.isEmpty || !_network.isOnline.value) return;
    for (final track in tracks.take(count)) {
      if (track.isYouTube) continue;
      if (_existingPath(track.localPath) != null) continue;
      unawaited(
        () async {
          try {
            await resolvePlayable(track, prefetch: true);
          } catch (e) {
            debugPrint('Prefetch skipped for ${track.id}: $e');
          }
        }(),
      );
    }
  }

  Future<PlayableSource?> _cachedOnlySource(Track track) async {
    for (final kbps in const [320, 160, 96]) {
      final fileName = MediaCache.downloadFileName(songId: track.id, kbps: kbps);
      final local = _cache.downloadedPathFor(fileName);
      if (local != null) {
        return PlayableSource(path: local, isLocalFile: true, bitrate: kbps);
      }
    }
    return null;
  }

  String? _existingPath(String? path) {
    if (path == null || path.isEmpty) return null;
    return File(path).existsSync() ? path : null;
  }


  Future<HomeFeed> loadHome({bool refresh = false}) async {
    if (!_network.isOnline.value) {
      if (_cachedFeed != null && _cachedFeed!.hasData) return _cachedFeed!;
      return HomeFeed(isOffline: true, hasData: false, genres: await genresOnly());
    }

    // Fast-path: serve in-memory snapshot if fresh and not explicitly pulled
    if (!refresh && _cachedFeed != null && _cachedFeed!.hasData && _feedFetchedAt != null) {
      if (DateTime.now().difference(_feedFetchedAt!) < const Duration(minutes: 5)) {
        return _cachedFeed!;
      }
    }

    final results = await Future.wait([
      _saavn.fetchLaunch(refresh: refresh),
      _saavn.fetchTopSearches(),
    ]);
    final payload = results[0] as LaunchPayload;
    final topSearches = results[1] as List<Track>;

    final featuredHits = await _fetchFeaturedHits(payload);

    final feed = HomeFeed(
      trending: payload.trending,
      charts: payload.charts,
      playlists: payload.playlists,
      albums: payload.albums,
      genres: payload.genres,
      topSearches: topSearches,
      featuredHits: featuredHits,
      isOffline: false,
      hasData: !payload.isEmpty || topSearches.isNotEmpty || featuredHits.isNotEmpty,
    );

    _cachedFeed = feed;
    _feedFetchedAt = DateTime.now();
    unawaited(_persistHome(feed));

    return feed;
  }

  Future<List<Track>> _fetchFeaturedHits(LaunchPayload payload) async {
    final hindiHits = <Track>[];
    final englishHits = <Track>[];
    final seen = <String>{};

    void addTrack(Track? t, {required bool isEnglish}) {
      if (t == null || t.id.isEmpty) return;
      if (t.isYouTube ||
          t.source != TrackSource.saavn ||
          t.id.startsWith('yt:') ||
          t.imageUrl.contains('ytimg')) {
        return;
      }
      if (seen.add(t.dedupeKey)) {
        if (isEnglish) {
          englishHits.add(t);
        } else {
          hindiHits.add(t);
        }
      }
    }

    // 0. Instant harvest from trending & top searches already decoded
    for (final item in payload.trending) {
      if (item.isTrack && item.track != null) {
        final isEng = item.track!.language?.toLowerCase() == 'english';
        addTrack(item.track!, isEnglish: isEng);
      }
    }
    for (final track in payload.topSearches) {
      final isEng = track.language?.toLowerCase() == 'english';
      addTrack(track, isEnglish: isEng);
    }

    try {
      // 1. Kick off top English hits concurrently
      final englishFuture = _saavn.searchSongs('english pop hits', limit: 15);

      // 2. Fetch tracks from the top trending playlists/charts concurrently
      final collectionsToExamine = <Collection>[];
      for (final item in payload.trending) {
        if (item.isCollection && item.collection != null && collectionsToExamine.length < 2) {
          collectionsToExamine.add(item.collection!);
        }
      }
      for (final item in payload.charts) {
        if (item.isCollection && item.collection != null && collectionsToExamine.length < 4) {
          collectionsToExamine.add(item.collection!);
        }
      }

      if (collectionsToExamine.isNotEmpty) {
        final details = await Future.wait(
          collectionsToExamine.map(
            (col) => _saavn.playlistDetail(col, maxTracks: 15).catchError((_) => null),
          ),
        );
        for (final detail in details) {
          if (detail != null && detail.tracks.isNotEmpty) {
            for (final track in detail.tracks) {
              final isEng = track.language?.toLowerCase() == 'english';
              addTrack(track, isEnglish: isEng);
            }
          }
        }
      }

      // Query latest trending songs directly if still needed
      if (hindiHits.length < 10) {
        try {
          final queryResults = await _saavn.searchSongs('trending hits', limit: 20);
          for (final track in queryResults) {
            final isEng = track.language?.toLowerCase() == 'english';
            addTrack(track, isEnglish: isEng);
          }
        } catch (_) {}
      }

      // 3. Await English hits
      try {
        final engResults = await englishFuture;
        for (final track in engResults) {
          addTrack(track, isEnglish: true);
        }
        if (englishHits.length < 5) {
          final moreEng = await _saavn.searchSongs('top english hits', limit: 10);
          for (final track in moreEng) {
            addTrack(track, isEnglish: true);
          }
        }
      } catch (_) {}

      // 4. Fallback: Include topSearches
      if (hindiHits.isEmpty && englishHits.isEmpty) {
        final top = await _saavn.fetchTopSearches();
        for (final track in top) {
          final isEng = track.language?.toLowerCase() == 'english';
          addTrack(track, isEnglish: isEng);
        }
      }
    } catch (e) {
      debugPrint('Failed to fetch featured hits: $e');
    }

    // Interleave Hindi/Indian hits with English hits (approx 2:1 ratio for a balanced blend)
    final combined = <Track>[];
    int hIndex = 0;
    int eIndex = 0;

    while (hIndex < hindiHits.length || eIndex < englishHits.length) {
      for (int i = 0; i < 2 && hIndex < hindiHits.length; i++) {
        combined.add(hindiHits[hIndex++]);
      }
      if (eIndex < englishHits.length) {
        combined.add(englishHits[eIndex++]);
      }
    }

    return combined.take(20).toList();
  }

  /// The eight curated genre tiles, with a hard-coded fallback so Search is
  /// never an empty grid on first launch with no network.
  Future<List<Collection>> genresOnly() async {
    final payload = await _saavn.fetchLaunch();
    if (payload.genres.isNotEmpty) {
      return _orderGenres(payload.genres);
    }
    return defaultGenres;
  }

  /// The PRD's eight tiles, in order, matched against whatever the catalogue
  /// actually returned.
  static const List<Collection> defaultGenres = [
    Collection(
      id: 'g-phonk',
      title: 'DRIFT PHONK & BASS',
      kind: CollectionKind.genre,
      subtitle: 'PHONK',
      imageUrl: 'https://images.unsplash.com/photo-1511671782779-c97d3d27a1d4?w=600&auto=format&fit=crop&q=80',
    ),
    Collection(
      id: 'g-bollywood',
      title: 'BOLLYWOOD & INDI-POP',
      kind: CollectionKind.genre,
      subtitle: 'BOLLYWOOD',
      imageUrl: 'https://images.unsplash.com/photo-1514525253161-7a46d19cd819?w=600&auto=format&fit=crop&q=80',
    ),
    Collection(
      id: 'g-global',
      title: 'GLOBAL TOP 50',
      kind: CollectionKind.genre,
      subtitle: 'POP',
      imageUrl: 'https://images.unsplash.com/photo-1470225620780-dba8ba36b745?w=600&auto=format&fit=crop&q=80',
    ),
    Collection(
      id: 'g-lofi',
      title: 'LO-FI & STUDY BEATS',
      kind: CollectionKind.genre,
      subtitle: 'LO-FI',
      imageUrl: 'https://images.unsplash.com/photo-1518709268805-4e9042af9f23?w=600&auto=format&fit=crop&q=80',
    ),
    Collection(
      id: 'g-hiphop',
      title: 'HIP-HOP & RAP',
      kind: CollectionKind.genre,
      subtitle: 'HIP HOP',
      imageUrl: 'https://images.unsplash.com/photo-1508700115892-45ecd05ae2ad?w=600&auto=format&fit=crop&q=80',
    ),
    Collection(
      id: 'g-electronic',
      title: 'ELECTRONIC & SYNTH',
      kind: CollectionKind.genre,
      subtitle: 'EDM',
      imageUrl: 'https://images.unsplash.com/photo-1516450360452-9312f5e86fc7?w=600&auto=format&fit=crop&q=80',
    ),
    Collection(
      id: 'g-8d',
      title: '8D SPATIAL SHOWCASE',
      kind: CollectionKind.genre,
      subtitle: 'SPATIAL AUDIO',
      imageUrl: 'https://images.unsplash.com/photo-1505740420928-5e560c06d30e?w=600&auto=format&fit=crop&q=80',
    ),
    Collection(
      id: 'g-workout',
      title: 'WORKOUT & HIGH BPM',
      kind: CollectionKind.genre,
      subtitle: 'WORKOUT',
      imageUrl: 'https://images.unsplash.com/photo-1534438327276-14e5300c3a48?w=600&auto=format&fit=crop&q=80',
    ),
  ];

  /// Curated search phrases, index-aligned with [defaultGenres].
  static const List<String> _genreQueries = [
    'phonk drift',
    'bollywood hits',
    'top 50 global',
    'lofi study beats',
    'hip hop rap hits',
    'electronic synth',
    '8d audio',
    'workout music',
  ];

  /// Reorders the catalogue's `browse_discover` channels onto the PRD tiles,
  /// falling back to the curated list when a channel is missing.
  List<Collection> _orderGenres(List<Collection> available) {
    final byTitle = {
      for (final c in available) c.title.toLowerCase().trim(): c,
    };

    return List<Collection>.generate(defaultGenres.length, (i) {
      final curated = defaultGenres[i];
      final query = _genreQueries[i].toLowerCase();

      final match = byTitle[query] ??
          available.firstWhere(
            (c) => c.title.toLowerCase().contains(query.split(' ').first),
            orElse: () => curated,
          );

      final resolvedImage = match.imageUrl.isNotEmpty
          ? match.imageUrl
          : curated.imageUrl;

      return match.copyWith(
        // Keep the PRD's display title; the catalogue entry only supplies the
        // query phrase and artwork.
        title: curated.title,
        subtitle: curated.subtitle,
        kind: CollectionKind.genre,
        id: match.id,
        permaToken: match.permaToken,
        permaUrl: match.permaUrl,
        imageUrl: resolvedImage,
      );
    });
  }

  /// "Made For You" mixes derived from what this listener plays and searches.
  Future<List<Collection>> dailyMixes(
    List<Track> history, {
    List<String> recentSearches = const [],
  }) async {
    final counts = <String, int>{};
    for (final track in history) {
      final artist = track.artist.trim();
      if (artist.isEmpty || artist.toLowerCase() == 'unknown') continue;
      counts[artist] = (counts[artist] ?? 0) + 1;
    }

    final seeds = <String>[];
    if (counts.isNotEmpty) {
      final topArtists = counts.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      seeds.addAll(topArtists.take(4).map((e) => e.key));
    } else {
      for (final s in recentSearches) {
        final clean = s.trim();
        if (clean.isNotEmpty && !seeds.contains(clean)) seeds.add(clean);
        if (seeds.length >= 4) break;
      }
      if (seeds.isEmpty) {
        final chosen = _settings.value.selectedArtists
            .where((a) => a.trim().isNotEmpty && a != 'skipped');
        seeds.addAll(chosen.take(4));
      }
    }

    if (seeds.isEmpty) {
      final payload = await _saavn.fetchLaunch();
      return payload.playlists
          .where((r) => r.isCollection)
          .map((r) => r.collection!)
          .take(4)
          .toList();
    }

    final playlistResults = await Future.wait(
      seeds.map((s) => _saavn.searchPlaylists(s, limit: 4).catchError((_) => <Collection>[])),
    );

    final mixes = <Collection>[];
    for (var i = 0; i < seeds.length; i++) {
      final playlists = playlistResults[i];
      if (playlists.isEmpty) continue;
      mixes.add(
        playlists.first.copyWith(
          kind: CollectionKind.mix,
          subtitle: 'MADE FOR YOU · ${seeds[i].toUpperCase()}',
        ),
      );
    }

    if (mixes.isEmpty) {
      final payload = await _saavn.fetchLaunch();
      return payload.playlists
          .where((r) => r.isCollection)
          .map((r) => r.collection!)
          .take(4)
          .toList();
    }
    return mixes;
  }

  /// Personalized suggestions for Home, combining YouTube and Saavn tracks
  /// based on user's recent search queries (falling back to listening history).
  Future<List<Track>> searchSuggestions(
    List<String> recentSearches, {
    List<Track> history = const [],
  }) async {
    final seeds = <String>[];
    for (final s in recentSearches) {
      final clean = s.trim();
      if (clean.length >= 2 && !seeds.contains(clean)) seeds.add(clean);
      if (seeds.length >= 3) break;
    }

    if (seeds.isEmpty) {
      for (final t in history) {
        final artist = t.artist.split(',').first.trim();
        if (artist.isNotEmpty &&
            artist.toLowerCase() != 'unknown' &&
            !seeds.contains(artist)) {
          seeds.add(artist);
        }
        if (seeds.length >= 3) break;
      }
    }

    if (seeds.isEmpty) {
      final chosen = _settings.value.selectedArtists
          .where((a) => a.trim().isNotEmpty && a != 'skipped');
      seeds.addAll(chosen.take(3));
    }

    if (seeds.isEmpty) {
      seeds.addAll(['Trending Songs', 'Top Hits']);
    }

    final allSaavn = <Track>[];
    final allYt = <Track>[];
    final queryFutures = <Future<void>>[];

    for (final seed in seeds) {
      queryFutures.add(() async {
        try {
          final res = await _saavn.searchSongs(seed, limit: 12);
          allSaavn.addAll(res);
        } catch (_) {}
      }());

      if (_ytFirst) {
        queryFutures.add(() async {
          try {
            final res = await _youtube.search(seed).timeout(
                  const Duration(seconds: 4),
                  onTimeout: () => const <Track>[],
                );
            allYt.addAll(res);
          } catch (_) {}
        }());
      }
    }

    await Future.wait(queryFutures);

    final mixed = Track.mixAndDedupe(allSaavn, allYt, limit: 25);
    final deduped = Track.dedupe(mixed);
    for (final track in deduped.take(2)) {
      if (track.isYouTube) {
        _youtube.prefetchCandidate(track);
        break;
      }
    }
    return deduped;
  }

  Future<SearchResults> search(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const SearchResults();

    if (!_network.isOnline.value) {
      // Offline search still works, just only over what is on the device.
      return SearchResults(query: trimmed);
    }

    final ytFuture = _ytFirst
        ? _youtube.search(trimmed).timeout(
              const Duration(seconds: 4),
              onTimeout: () => const <Track>[],
            )
        : Future.value(const <Track>[]);

    final saavnFuture = _saavn.searchSongs(trimmed, limit: 30);
    final albumsFuture = _saavn.searchAlbums(trimmed, limit: 12);
    final artistsFuture = _saavn.searchArtists(trimmed, limit: 12);
    final playlistsFuture = _saavn.searchPlaylists(trimmed, limit: 12);

    final results = await Future.wait([
      ytFuture,
      saavnFuture,
      albumsFuture,
      artistsFuture,
      playlistsFuture,
    ]);

    final ytSongs = results[0] as List<Track>;
    final saavnSongs = results[1] as List<Track>;
    final albums = results[2] as List<Collection>;
    final artists = results[3] as List<Collection>;
    final playlists = results[4] as List<Collection>;

    final mixedSongs = Track.mixAndDedupe(
      saavnSongs,
      ytSongs,
      limit: 40,
    );

    // Warm up the top YouTube track in the background for instant playback
    for (final track in mixedSongs.take(2)) {
      if (track.isYouTube) {
        _youtube.prefetchCandidate(track);
        break;
      }
    }

    return SearchResults(
      query: trimmed,
      songs: mixedSongs,
      albums: albums,
      artists: artists,
      playlists: playlists,
    );
  }

  Future<List<String>> suggest(String query) => _saavn.suggest(query);

  Future<List<Track>> searchSongs(String query, {int page = 1}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];

    final ytFuture = _ytFirst
        ? _youtube.search(trimmed, page: page).timeout(
              const Duration(seconds: 4),
              onTimeout: () => const <Track>[],
            )
        : Future.value(const <Track>[]);

    final saavnFuture = _saavn.searchSongs(trimmed, page: page, limit: 30);

    final results = await Future.wait([ytFuture, saavnFuture]);
    final ytSongs = results[0];
    final saavnSongs = results[1];

    if (ytSongs.isEmpty) return saavnSongs;
    if (saavnSongs.isEmpty) return ytSongs;

    return Track.mixAndDedupe(saavnSongs, ytSongs, limit: 40);
  }

  /// Searches JioSaavn artists directly (used by onboarding picker & discovery).
  Future<List<Collection>> searchArtists(String query, {int limit = 30}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    return _saavn.searchArtists(trimmed, limit: limit);
  }

  /// Fast lookup for playlist imports: hits JioSaavn (`limit: 8`) without
  /// waiting on YouTube. Pass [youtubeFallback] to check YouTube only when
  /// JioSaavn did not yield an acceptable match.
  Future<List<Track>> searchSongsForImport(
    String query, {
    bool youtubeFallback = false,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    if (youtubeFallback) {
      if (!_ytFirst) return const [];
      return _youtube.search(trimmed, page: 1).timeout(
            const Duration(seconds: 3),
            onTimeout: () => const <Track>[],
          );
    }
    return _saavn.searchSongs(trimmed, page: 1, limit: 8);
  }

  /// Voice-free convenience: songs matching a mood keyword for Home's quick
  /// filters.
  Future<List<Track>> moodTracks(String keyword) async {
    final songs = await _saavn.searchSongs(keyword, limit: 30);
    return Track.dedupe(songs);
  }


  Future<CollectionDetail?> loadCollection(Collection collection) async {
    if (collection.id == '__weekly_mix__') {
      return _loadWeeklyMix(collection);
    }
    switch (collection.kind) {
      case CollectionKind.album:
        final album = await _saavn.albumDetail(collection);
        if (album != null && album.tracks.isNotEmpty) return album;
        return _saavn.playlistDetail(collection);
      case CollectionKind.artist:
        return _saavn.artistDetail(collection);
      case CollectionKind.genre:
        return _saavn.genreDetail(collection);
      case CollectionKind.playlist:
      case CollectionKind.chart:
      case CollectionKind.mix:
      case CollectionKind.system:
        final playlist = await _saavn.playlistDetail(collection);
        if (playlist != null && playlist.tracks.isNotEmpty) return playlist;
        final album = await _saavn.albumDetail(collection);
        if (album != null && album.tracks.isNotEmpty) return album;
        return _saavn.genreDetail(collection);
    }
  }

  /// Curates an authentic "Weekly Mix" combining English international chartbusters
  /// and trending all-music hits in a randomized, diverse pool.
  Future<CollectionDetail?> _loadWeeklyMix(Collection collection) async {
    try {
      final results = await Future.wait([
        _saavn.playlistDetail(
          const Collection(
            id: '1134595537',
            kind: CollectionKind.playlist,
            title: 'International Hits',
          ),
          maxTracks: 50,
        ),
        _saavn.playlistDetail(
          const Collection(
            id: '1134548194',
            kind: CollectionKind.playlist,
            title: 'Top Hits',
          ),
          maxTracks: 50,
        ),
      ]);

      final englishTracks = results[0]?.tracks ?? const <Track>[];
      final allTracks = results[1]?.tracks ?? const <Track>[];

      final mixed = <Track>[];
      final maxLen = englishTracks.length > allTracks.length
          ? englishTracks.length
          : allTracks.length;
      for (var i = 0; i < maxLen; i++) {
        if (i < englishTracks.length) mixed.add(englishTracks[i]);
        if (i < allTracks.length) mixed.add(allTracks[i]);
      }

      final deduped = Track.dedupe(mixed);
      if (deduped.isNotEmpty) {
        deduped.shuffle(Random());
        return CollectionDetail(
          collection: collection.copyWith(
            title: 'Weekly Mix',
            subtitle: 'ENGLISH & ALL MUSIC // RANDOM MIX',
            songCount: deduped.length,
          ),
          tracks: deduped,
          description:
              'A diverse weekly mix blending English international chartbusters with trending all-music hits.',
        );
      }
    } catch (e) {
      debugPrint('Weekly mix load error: $e');
    }
    return _saavn.genreDetail(collection);
  }

  /// Loads a chart/playlist that is useful for the genre detail screen even
  /// when the tile is one of the curated fallbacks.
  Future<CollectionDetail?> loadGenreByQuery(String query) async {
    return _saavn.searchPlaylists(query, limit: 6).then((playlists) {
      if (playlists.isEmpty) return null;
      return _saavn.playlistDetail(playlists.first, maxTracks: 60);
    });
  }


  /// A 1000 px cover for a single track, used on the Now Playing screen where
  /// the extra resolution is actually visible.
  Future<String?> enhancedArtwork(Track track) async {
    if (track.album.isEmpty && track.artist.isEmpty) return null;
    final art = await _artwork.albumArt(
      album: track.album,
      artist: track.artist,
      title: track.title,
    );
    return art?.url;
  }

  Future<String?> enhancedArtistImage(String artist) async {
    final art = await _artwork.artistPortrait(artist);
    return art?.url;
  }


  Future<Lyrics?> lyricsFor(Track track) => _lyrics.fetch(track);

  Future<String?> canvasFor(Track track) =>
      _canvas?.fetch(track) ?? Future.value(null);


  /// Writes a permanent offline copy and returns the updated track.
  Future<Track?> downloadTrack(
    Track track, {
    ValueChanged<double?>? onProgress,
  }) async {
    final kbps = _settings.value.downloadQuality.kbps;
    final url = await _saavn.resolveStreamUrl(track.id, preferredKbps: kbps);
    if (url == null) return null;

    final fileName = MediaCache.downloadFileName(songId: track.id, kbps: kbps);
    final path = await _cache.ensure(
      url: url,
      fileName: fileName,
      kind: CacheEntryKind.download,
      onProgress: (progress) => onProgress?.call(progress.fraction),
    );
    if (path == null) return null;

    var size = 0;
    try {
      size = await File(path).length();
    } catch (_) {}

    return track.copyWith(localPath: path, bitrate: kbps, sizeBytes: size);
  }

  Future<void> deleteDownload(Track track) async {
    final path = track.localPath;
    if (path != null && path.isNotEmpty) {
      try {
        final file = File(path);
        if (file.existsSync()) await file.delete();
      } catch (e) {
        debugPrint('delete download failed: $e');
      }
    }
    // Also clean any stray rendition names for this song.
    for (final kbps in const [320, 160, 96]) {
      await _cache.deleteDownload(
        MediaCache.downloadFileName(songId: track.id, kbps: kbps),
      );
    }
  }

  Future<int> downloadsSizeBytes() => _cache.measureDownloads();

  Future<int> streamCacheSizeBytes() => _cache.measureCache();

  Future<int> clearStreamCache() => _cache.clearStreamCache();

  Future<int> deleteAllDownloads() => _cache.deleteAllDownloads();

  /// Finds the same recording on Saavn after a YouTube playback failure.
  Future<Track?> _saavnMatchFor(Track track) async {
    try {
      final matches = await _saavn.searchSongs(
        '${track.title} ${track.artist}'.trim(),
        limit: 8,
      );
      if (matches.isEmpty) return null;
      for (final candidate in matches) {
        if (candidate.dedupeKey == track.dedupeKey) return candidate;
      }
      return matches.first;
    } catch (e) {
      debugPrint('yt-first: Saavn fallback failed for "${track.title}": $e');
      return null;
    }
  }
}
