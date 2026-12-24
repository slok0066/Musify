import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../core/utils/formatters.dart';
import '../models/lyrics.dart';
import '../models/track.dart';

/// Time-synced lyrics from LRCLIB — free, no key, no attribution requirement.
///
/// Multiple strategies are tried in order because the catalogue's idea of an
/// artist credit ("Arijit Singh, Pritam") never matches LRCLIB's ("Arijit
/// Singh"), and getting a synced sheet is the difference between a karaoke
/// view and a wall of text.
class LyricsClient {
  LyricsClient(this._dio);

  final Dio _dio;

  static const String _base = 'https://lrclib.net/api';
  static const Map<String, String> _headers = {
    'User-Agent': 'Musify/1.0.0 (open-source music player; contact: musify@example.com)',
    'Accept': 'application/json',
  };

  final Map<String, Lyrics?> _cache = {};

  Future<Lyrics?> fetch(Track track) async {
    final key = track.dedupeKey;
    if (_cache.containsKey(key)) return _cache[key];

    final lyrics = await _fetchUncached(track);
    _cache[key] = lyrics;
    return lyrics;
  }

  Future<Lyrics?> _fetchUncached(Track track) async {
    final title = _clean(track.title);
    final artists = _artistCandidates(track);
    final duration = track.duration.inSeconds;

    // 1. Exact match with real artist candidates (skip noisy YouTube label names).
    for (final artist in artists) {
      if (_looksLikeLabel(artist)) continue;
      final exact = await _get(
        artist: artist,
        title: title,
        duration: duration > 0 ? duration : null,
      );
      if (exact != null && !exact.isEmpty) {
        if (exact.synced) return exact;
        _cache['${track.dedupeKey}:plain'] = exact;
      }
    }

    // 2. Exact match without duration (music videos / remasters differ by seconds).
    for (final artist in artists) {
      if (_looksLikeLabel(artist)) continue;
      final exact = await _get(artist: artist, title: title);
      if (exact != null && exact.synced) return exact;
    }

    // 3. Free search with artist + clean title (skipping generic label channels).
    final nonLabelArtists =
        artists.where((a) => !_looksLikeLabel(a)).toList(growable: false);
    if (nonLabelArtists.isNotEmpty) {
      final searched = await _search(
        '${nonLabelArtists.first} $title',
        expectedDurationSec: duration > 0 ? duration : null,
        artistHints: nonLabelArtists,
      );
      if (searched != null && searched.synced) return searched;
      if (searched != null && !searched.isEmpty) {
        _cache['${track.dedupeKey}:plain'] ??= searched;
      }
    }

    // 4. YouTube & remix fallback: search by clean title alone (critical when
    // YouTube credit was a label like T-Series/Sony or `Artist - Title` flipped)
    // and also try primary title before `-` / `|`.
    final titleQueries = <String>{
      title,
      _primarySegment(title),
    }.where((q) => q.trim().length >= 2);
    for (final q in titleQueries) {
      final byTitle = await _search(
        q,
        expectedDurationSec: duration > 0 ? duration : null,
        artistHints: artists,
      );
      if (byTitle != null && !byTitle.isEmpty) return byTitle;
    }

    return _cache['${track.dedupeKey}:plain'];
  }

  Future<Lyrics?> _get({
    required String artist,
    required String title,
    int? duration,
  }) async {
    try {
      final response = await _dio.get<dynamic>(
        '$_base/get',
        queryParameters: {
          'artist_name': artist,
          'track_name': title,
          if (duration != null) 'duration': '$duration',
        },
        options: Options(
          headers: _headers,
          responseType: ResponseType.plain,
          validateStatus: (code) => code != null && code < 500,
        ),
      );
      if (response.statusCode == 404) return null;
      return _parse(response.data);
    } catch (e) {
      debugPrint('LRCLIB /get failed: $e');
      return null;
    }
  }

  Future<Lyrics?> _search(
    String query, {
    int? expectedDurationSec,
    List<String> artistHints = const [],
  }) async {
    try {
      final response = await _dio.get<dynamic>(
        '$_base/search',
        queryParameters: {'q': query},
        options: Options(
          headers: _headers,
          responseType: ResponseType.plain,
          validateStatus: (code) => code != null && code < 500,
        ),
      );
      final data = response.data;
      if (data is! String || data.isEmpty) return null;
      final decoded = _decode(data);
      if (decoded is! List) return null;

      Lyrics? bestSynced;
      var bestSyncedScore = -1;
      Lyrics? bestPlain;

      for (final entry in decoded.whereType<Map>()) {
        final map = entry.cast<String, dynamic>();
        final candidate = _parseFromMap(map);
        if (candidate == null || candidate.isEmpty) continue;
        if (candidate.synced) {
          var score = 0;
          final candArtist = (map['artistName'] as String? ?? '').toLowerCase();
          for (final hint in artistHints) {
            final cleanHint = hint.toLowerCase().trim();
            if (cleanHint.length >= 2 && candArtist.contains(cleanHint)) {
              score += 50;
              break;
            }
          }
          final candDur = (map['duration'] as num?)?.round();
          if (expectedDurationSec != null &&
              expectedDurationSec > 0 &&
              candDur != null &&
              candDur > 0) {
            final diff = (candDur - expectedDurationSec).abs();
            if (diff <= 6) {
              score += 40;
            } else if (diff <= 25) {
              score += 20;
            }
          }
          if (score > bestSyncedScore) {
            bestSyncedScore = score;
            bestSynced = candidate;
          }
        }
        bestPlain ??= candidate;
      }
      return bestSynced ?? bestPlain;
    } catch (e) {
      debugPrint('LRCLIB /search failed: $e');
      return null;
    }
  }

  Lyrics? _parse(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return null;
    final decoded = _decode(raw);
    if (decoded is! Map) return null;
    return _parseFromMap(decoded.cast<String, dynamic>());
  }

  Lyrics? _parseFromMap(Map<String, dynamic> map) {
    final synced = map['syncedLyrics'];
    final plain = map['plainLyrics'];
    final instrumental = map['instrumental'] == true;

    if (instrumental) {
      return const Lyrics(
        lines: [LyricLine(text: '♪  INSTRUMENTAL')],
        synced: false,
      );
    }

    final lyrics = Lyrics.parse(
      syncedLyrics: synced is String ? synced : null,
      plainLyrics: plain is String ? plain : null,
    );
    return lyrics.isEmpty ? null : lyrics;
  }

  /// Title cleanup: strip YouTube & catalogue suffix noise (`(From "Film")`,
  /// `(Official Video)`, `(Lyrical)`, hashtags, `- Remastered`, `| ...`).
  static String _clean(String raw) {
    var s = Fmt.cleanTitle(raw);
    s = s.replaceAll(RegExp(r'#\S+'), ' ');
    s = s.replaceAll(
      RegExp(
        r'\s*[\(\[](?:[^\)\]]*\b(?:from|feat|ft|with|official|lyrics?|lyrical|audio|video|full\s*(?:song|video)|remaster(?:ed)?|hd|4k|8k|slowed|reverb)\b[^\)\]]*)[\)\]]',
        caseSensitive: false,
      ),
      ' ',
    );
    s = s.replaceAll(
      RegExp(
        r'\s*-\s*(?:remaster(?:ed)?|from|feat\.?|ft\.?|official.*|lyrical.*|full\s*video.*).*$',
        caseSensitive: false,
      ),
      '',
    );
    if (s.contains('|')) {
      s = s.split('|').first;
    }
    return s.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String _primarySegment(String raw) {
    final parts = raw.split(RegExp(r'\s+[-–—|]\s+'));
    return parts.first.trim();
  }

  static bool _looksLikeLabel(String artist) {
    final q = artist.toLowerCase().trim();
    if (q.isEmpty || q == 'unknown') return true;
    return RegExp(
      r'\b(t-series|sony music|zee music|tips official|saregama|yrf|speed records|eros now|universal music|warner music|vevo|topic|records|entertainment|official)\b',
    ).hasMatch(q);
  }

  /// Every plausible artist credit, most specific first.
  static List<String> _artistCandidates(Track track) {
    final raw = track.displayArtist
        .replaceAll(RegExp(r'\s*-\s*Topic$', caseSensitive: false), '')
        .replaceAll(RegExp(r'VEVO$', caseSensitive: false), '')
        .trim();
    final parts = raw
        .split(RegExp(r'[,&|]|\bfeat\.?\b|\bft\.?\b|\bwith\b', caseSensitive: false))
        .map((p) => Fmt.cleanTitle(p))
        .where((p) => p.isNotEmpty && p.toLowerCase() != 'unknown')
        .toList();

    final candidates = <String>{
      if (parts.isNotEmpty) parts.first,
      raw,
      ...parts,
    }.where((c) => c.isNotEmpty).toList();

    return candidates.isEmpty ? const ['Unknown'] : candidates;
  }

  static Object? _decode(String raw) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }
}
