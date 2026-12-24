import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/data/datasources/artwork_client.dart';
import 'package:musify/data/datasources/jiosaavn_client.dart';
import 'package:musify/data/datasources/lyrics_client.dart';
import 'package:musify/data/datasources/playlist_importer.dart';
import 'package:musify/data/models/track.dart';
import 'package:musify/data/repositories/music_repository.dart';
import 'package:musify/services/media_cache.dart';
import 'package:musify/services/network_monitor.dart';
import 'package:musify/services/settings_service.dart';

class _FakeMusicRepository extends MusicRepository {
  _FakeMusicRepository()
      : super(
          saavn: JioSaavnClient(Dio()),
          lyrics: LyricsClient(Dio()),
          artwork: ArtworkClient(Dio()),
          cache: MediaCache(Dio()),
          settings: SettingsService(),
          network: NetworkMonitor(),
        );

  final List<String> fallbackQueries = [];
  int active = 0;
  int maxActive = 0;

  @override
  Future<List<Track>> searchSongsForImport(
    String query, {
    bool youtubeFallback = false,
  }) async {
    if (youtubeFallback) {
      fallbackQueries.add(query);
      if (query.startsWith('Rare Track')) {
        return const [
          Track(
            id: 'yt:rare',
            title: 'Rare Track',
            artist: 'Indie Artist',
            source: TrackSource.youtube,
          ),
        ];
      }
      return const [];
    }

    active++;
    if (active > maxActive) maxActive = active;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (query.startsWith('Rare Track')) return const [];
      final title = query.split(' Artist').first;
      return [
        Track(
          id: 'id:$title',
          title: title,
          artist: 'Artist',
        ),
      ];
    } finally {
      active--;
    }
  }
}

void main() {
  test('matches entries concurrently in original order with YouTube fallback only on misses', () async {
    final music = _FakeMusicRepository();
    final importer = PlaylistImporter(Dio(), music);
    final progressEvents = <ImportProgress>[];

    final entries = const [
      ImportedEntry(title: 'Song One', artist: 'Artist'),
      ImportedEntry(title: 'Rare Track', artist: 'Indie Artist'),
      ImportedEntry(title: 'Song Two', artist: 'Artist'),
      ImportedEntry(title: 'Song Two', artist: 'Artist'),
      ImportedEntry(title: 'Song Three', artist: 'Artist'),
      ImportedEntry(title: 'Song Four', artist: 'Artist'),
    ];

    final tracks = await importer.match(entries, progressEvents.add);

    expect(music.maxActive, greaterThan(1));
    expect(tracks.map((t) => t.id).toList(), [
      'id:Song One',
      'yt:rare',
      'id:Song Two',
      'id:Song Three',
      'id:Song Four',
    ]);
    expect(music.fallbackQueries, ['Rare Track Indie Artist']);
    expect(progressEvents.last.phase, ImportPhase.done);
    expect(progressEvents.last.matched, 5);
  });
}
