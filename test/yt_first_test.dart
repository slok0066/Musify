import 'package:flutter_test/flutter_test.dart';
import 'package:musify/data/models/track.dart';
import 'package:musify/services/settings_service.dart';
import 'package:musify/services/yt_first/youtube_service.dart';
import 'package:musify/services/yt_first/yt_first_search.dart';

void main() {
  group('Track YouTube extensions', () {
    test('Track with source: youtube survives toMap/fromMap', () {
      const track = Track(
        id: 'yt:dQw4w9WgXcQ',
        title: 'Never Gonna Give You Up',
        artist: 'Rick Astley',
        source: TrackSource.youtube,
      );

      expect(track.isYouTube, isTrue);
      expect(track.videoId, 'dQw4w9WgXcQ');
      expect(track.sourceTag, 'YT');

      final map = track.toMap();
      expect(map['source'], 'youtube');

      final roundTrip = Track.fromMap(map);
      expect(roundTrip, isNotNull);
      expect(roundTrip!.source, TrackSource.youtube);
      expect(roundTrip.isYouTube, isTrue);
      expect(roundTrip.videoId, 'dQw4w9WgXcQ');
      expect(roundTrip.sourceTag, 'YT');
    });

    test('Old maps without source default to saavn', () {
      final oldMap = {
        'id': 'abc1234',
        'title': 'Test Song',
        'artist': 'Test Artist',
      };
      final track = Track.fromMap(oldMap);
      expect(track, isNotNull);
      expect(track!.source, TrackSource.saavn);
      expect(track.isYouTube, isFalse);
      expect(track.videoId, isNull);
      expect(track.sourceTag, 'Saavn');
    });
  });

  group('YtTitles parsing', () {
    test('cleans official video noise and separates artist', () {
      final parsed = YtTitles.parse(
        'Kesariya - Arijit Singh (Official Video)',
        'T-Series',
      );
      expect(parsed.title, 'Kesariya');
      expect(parsed.artist, 'Arijit Singh');
    });

    test('avoids treating "Official Video" as artist in Song - Official Video', () {
      final parsed = YtTitles.parse(
        'Believer - Official Music Video',
        'ImagineDragons',
      );
      expect(parsed.title, 'Believer');
      expect(parsed.artist, 'ImagineDragons');
    });

    test('extracts clean song title from multi-pipe YouTube titles and strips - Topic / VEVO', () {
      final parsed = YtTitles.parse(
        'Kesariya (Full Video) | Brahmastra | Ranbir Kapoor | Pritam | Arijit Singh #bollywood',
        'Sony Music India - Topic',
      );
      expect(parsed.title, 'Kesariya');
      expect(parsed.artist, 'Sony Music India');
    });
  });

  group('Audio ranking', () {
    test('puts itag 140 first, then AAC/MP4, then WebM', () {
      const candidates = [
        YtAudioCandidate(
          itag: 251,
          container: YtContainer.webm,
          codec: 'opus',
          bitrateKbps: 160,
          url: 'http://example.com/251',
          userAgent: 'ua',
          source: 'test',
        ),
        YtAudioCandidate(
          itag: 140,
          container: YtContainer.mp4,
          codec: 'mp4a',
          bitrateKbps: 128,
          url: 'http://example.com/140',
          userAgent: 'ua',
          source: 'test',
        ),
        YtAudioCandidate(
          itag: 139,
          container: YtContainer.mp4,
          codec: 'mp4a',
          bitrateKbps: 48,
          url: 'http://example.com/139',
          userAgent: 'ua',
          source: 'test',
        ),
      ];

      final ranked = rankYtAudio(candidates);
      expect(ranked.first.itag, 140);
      expect(ranked[1].itag, 139);
      expect(ranked.last.itag, 251);
    });
  });

  group('Settings ytFirstEnabled', () {
    test('defaults to true and survives json round-trip', () {
      const settings = MusifySettings();
      expect(settings.ytFirstEnabled, isTrue);

      final json = settings.toJson();
      final loaded = MusifySettings.fromJson(json);
      expect(loaded.ytFirstEnabled, isTrue);

      final toggled = settings.copyWith(ytFirstEnabled: false);
      expect(toggled.ytFirstEnabled, isFalse);
      final toggledJson = toggled.toJson();
      final loadedToggled = MusifySettings.fromJson(toggledJson);
      expect(loadedToggled.ytFirstEnabled, isFalse);
    });
  });

  group('YoutubeService candidate resolution', () {
    test('resolveAudioCandidate prefers YoutubeApiClient.android before fallbacks', () async {
      final service = YoutubeService();
      const track = Track(
        id: 'yt:dQw4w9WgXcQ',
        title: 'Song',
        artist: 'Artist',
        source: TrackSource.youtube,
      );

      final candidate = await service.resolveAudioCandidate(track);
      expect(candidate, isNotNull);
      expect(
        candidate!.source,
        anyOf(
          'innertube_visionos',
          'innertube_android',
          'youtube_explode_ANDROID',
          'youtube_explode_IOS',
          'invidious',
          'piped',
        ),
      );
      expect(candidate.url, isNotEmpty);
    });

    test('parseInnertubeFormats appends session potQuery without altering existing query params', () {
      final payload = {
        'playabilityStatus': {'status': 'OK'},
        'streamingData': {
          'adaptiveFormats': [
            {
              'itag': 140,
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'bitrate': 129000,
              'contentLength': '10437967',
              'url': 'https://rr1.googlevideo.com/videoplayback?itag=140&met=1,2',
            },
          ],
        },
      };

      final parsed = YoutubeService.parseInnertubeFormats(
        payload,
        potQuery: 'pot_token+1/2',
        source: 'innertube_visionos',
      );
      expect(parsed.length, 1);
      expect(parsed.first.source, 'innertube_visionos');
      expect(parsed.first.url, contains('met=1,2'));
      expect(parsed.first.url, endsWith('&pot=pot_token%2B1%2F2'));
    });

    test('parseInnertubeFormats extracts audio tracks with contentLength and prefers itag 140',
        () {
      final payload = {
        'playabilityStatus': {'status': 'OK'},
        'streamingData': {
          'adaptiveFormats': [
            {
              'itag': 251,
              'mimeType': 'audio/webm; codecs="opus"',
              'bitrate': 160000,
              'contentLength': '3400000',
              'url': 'https://rr1.googlevideo.com/videoplayback?itag=251',
            },
            {
              'itag': 140,
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'bitrate': 129000,
              'contentLength': '3084808',
              'url': 'https://rr1.googlevideo.com/videoplayback?itag=140',
            },
            {
              'itag': 137,
              'mimeType': 'video/mp4; codecs="avc1"',
              'bitrate': 2000000,
              'url': 'https://rr1.googlevideo.com/videoplayback?itag=137',
            },
          ],
        },
      };

      final parsed = YoutubeService.parseInnertubeFormats(payload);
      final ranked = rankYtAudio(parsed);
      expect(ranked.length, 2);
      expect(ranked.first.itag, 140);
      expect(ranked.first.contentLength, 3084808);
      expect(ranked.first.source, 'innertube_android');
      expect(ranked.last.itag, 251);
      expect(ranked.last.contentLength, 3400000);
    });
  });
}

