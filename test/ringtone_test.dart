import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/core/theme/app_theme.dart';
import 'package:musify/core/theme/swiss_tokens.dart';
import 'package:musify/core/theme/tactile_decorations.dart';
import 'package:musify/data/datasources/artwork_client.dart';
import 'package:musify/data/datasources/jiosaavn_client.dart';
import 'package:musify/data/datasources/lyrics_client.dart';
import 'package:musify/data/models/lyrics.dart';
import 'package:musify/data/models/track.dart';
import 'package:musify/data/repositories/music_repository.dart';
import 'package:musify/presentation/widgets/ringtone_sheet.dart';
import 'package:musify/services/media_cache.dart';
import 'package:musify/services/network_monitor.dart';
import 'package:musify/services/player/playback_service.dart';
import 'package:musify/services/ringtone_service.dart';
import 'package:musify/services/service_locator.dart';
import 'package:musify/services/settings_service.dart';

class _StubMusicRepository extends MusicRepository {
  _StubMusicRepository(this._lyrics, this._localPath)
      : super(
          saavn: JioSaavnClient(Dio()),
          lyrics: LyricsClient(Dio()),
          artwork: ArtworkClient(Dio()),
          cache: MediaCache(Dio()),
          settings: SettingsService(),
          network: NetworkMonitor(),
        );

  final Lyrics? _lyrics;
  final String? _localPath;

  @override
  Future<Lyrics?> lyricsFor(Track track) async => _lyrics;

  @override
  Future<String?> resolveRingtoneAudio(
    Track track, {
    ValueChanged<String>? onPreviewUrlReady,
    ValueChanged<double?>? onProgress,
  }) async {
    if (_localPath != null) onPreviewUrlReady?.call(_localPath);
    return _localPath;
  }
}

class _SpyRingtoneService extends RingtoneService {
  _SpyRingtoneService(super.music, {super.playback});

  final List<Duration> previewStarts = [];
  final List<Duration> scrubbedStarts = [];
  int stopCount = 0;

  @override
  Future<bool> warmPreview(
    Track track, {
    ValueChanged<Duration>? onDurationResolved,
  }) async =>
      true;

  @override
  Future<bool> startPreview({
    required Track track,
    required Duration start,
    required Duration clipDuration,
    VoidCallback? onEnded,
    ValueChanged<Duration>? onDurationResolved,
  }) async {
    previewStarts.add(start);
    return true;
  }

  @override
  Future<void> scrubPreview({
    required Track track,
    required Duration start,
    required Duration clipDuration,
    VoidCallback? onEnded,
    ValueChanged<Duration>? onDurationResolved,
  }) async {
    scrubbedStarts.add(start);
  }

  @override
  Future<void> stopPreview({
    bool notifyEnded = false,
    bool disposePlayer = false,
  }) async {
    stopCount++;
  }
}

class _MockLrcAdapter implements HttpClientAdapter {
  _MockLrcAdapter(this.onFetch);
  final String? Function(RequestOptions options) onFetch;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = onFetch(options);
    if (body == null) {
      return ResponseBody.fromString('', 404);
    }
    return ResponseBody.fromString(
      body,
      200,
      headers: {Headers.contentTypeHeader: ['application/json']},
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.slok0066.musify/ringtone');

  setUp(() => Haptics.enabled = false);

  tearDown(() async {
    Haptics.enabled = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await locator.reset();
  });

  group('RingtoneService pure helpers', () {
    test('clampStart respects negative, tail, short track, and zero duration', () {
      expect(
        RingtoneService.clampStart(
          desiredStart: const Duration(seconds: -5),
          trackDuration: const Duration(minutes: 3),
          clipDuration: const Duration(seconds: 20),
        ),
        Duration.zero,
      );

      expect(
        RingtoneService.clampStart(
          desiredStart: const Duration(minutes: 2, seconds: 55),
          trackDuration: const Duration(minutes: 3),
          clipDuration: const Duration(seconds: 20),
        ),
        const Duration(minutes: 2, seconds: 40),
      );

      expect(
        RingtoneService.clampStart(
          desiredStart: const Duration(seconds: 42),
          trackDuration: Duration.zero,
          clipDuration: const Duration(seconds: 20),
        ),
        const Duration(seconds: 42),
      );
    });

    test('isLyricInClip highlights lines inside window with 350ms grace', () {
      const start = Duration(seconds: 40);
      const clip = Duration(seconds: 20);

      expect(
        RingtoneService.isLyricInClip(
          const LyricLine(text: 'Too early', time: Duration(seconds: 35)),
          start: start,
          clipDuration: clip,
        ),
        isFalse,
      );
      expect(
        RingtoneService.isLyricInClip(
          const LyricLine(
            text: 'Right on cue',
            time: Duration(seconds: 39, milliseconds: 800),
          ),
          start: start,
          clipDuration: clip,
        ),
        isTrue,
      );
      expect(
        RingtoneService.isLyricInClip(
          const LyricLine(text: 'Mid chorus', time: Duration(seconds: 52)),
          start: start,
          clipDuration: clip,
        ),
        isTrue,
      );
      expect(
        RingtoneService.isLyricInClip(
          const LyricLine(text: 'Past end', time: Duration(seconds: 61)),
          start: start,
          clipDuration: clip,
        ),
        isFalse,
      );
      expect(
        RingtoneService.isLyricInClip(
          const LyricLine(text: 'Untimed'),
          start: start,
          clipDuration: clip,
        ),
        isFalse,
      );
    });
  });

  group('LyricsClient YouTube fallback', () {
    test('skips YouTube label channels and finds synced lyrics by clean title + duration',
        () async {
      final seenPaths = <String>[];
      final dio = Dio();
      dio.httpClientAdapter = _MockLrcAdapter((opts) {
        seenPaths.add('${opts.path}?${opts.queryParameters}');
        if (opts.path.endsWith('/search') &&
            opts.queryParameters['q'] == 'Kesariya') {
          return jsonEncode([
            {
              'trackName': 'Kesariya Short',
              'artistName': 'Cover Artist',
              'duration': 90,
              'syncedLyrics': '[00:10.00]Wrong cut',
            },
            {
              'trackName': 'Kesariya',
              'artistName': 'Arijit Singh',
              'duration': 268,
              'syncedLyrics': '[00:42.00]Kesariya tera ishq hai piya',
            },
          ]);
        }
        return null;
      });

      final client = LyricsClient(dio);
      const ytTrack = Track(
        id: 'yt:BddP6PYo2gs',
        title: 'Kesariya (Full Video) | Brahmastra | Ranbir Kapoor #bollywood',
        artist: 'Sony Music India',
        duration: Duration(minutes: 4, seconds: 28),
        source: TrackSource.youtube,
      );

      final result = await client.fetch(ytTrack);
      expect(result, isNotNull);
      expect(result!.synced, isTrue);
      expect(result.lines.single.text, 'Kesariya tera ishq hai piya');
      // Never burned a `/get` lookup pretending "Sony Music India" was the singer.
      expect(seenPaths.any((p) => p.contains('/get')), isFalse);
    });
  });

  group('RingtoneService MethodChannel', () {
    test('trimAndSetRingtone handles success and permission gate', () async {
      final music = _StubMusicRepository(null, '/tmp/song.m4a');
      final service = RingtoneService(music);
      final calls = <MethodCall>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'canWriteSettings') return true;
        if (call.method == 'trimAndSetRingtone') {
          return {'ok': true, 'elapsedMs': 42};
        }
        return null;
      });

      const track = Track(id: 's1', title: 'Kesariya', artist: 'Arijit Singh');
      final ok = await service.trimAndSetRingtone(
        inputPath: '/tmp/song.m4a',
        start: const Duration(seconds: 48),
        clipDuration: const Duration(seconds: 20),
        track: track,
      );
      expect(ok.ok, isTrue);
      expect(ok.elapsedMs, 42);
      expect(calls.last.arguments, {
        'inputPath': '/tmp/song.m4a',
        'startMs': 48000,
        'durationMs': 20000,
        'title': 'Kesariya',
        'artist': 'Arijit Singh',
      });

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'trimAndSetRingtone') {
          return {'ok': false, 'needsPermission': true};
        }
        return null;
      });
      final perm = await service.trimAndSetRingtone(
        inputPath: '/tmp/song.m4a',
        start: const Duration(seconds: 48),
        clipDuration: const Duration(seconds: 20),
        track: track,
      );
      expect(perm.ok, isFalse);
      expect(perm.needsPermission, isTrue);
    });
  });

  testWidgets(
      'RingtoneSheet plays on lyric tap, toggle, slide, and applies ringtone',
      (tester) async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'canWriteSettings' => true,
        'trimAndSetRingtone' => {'ok': true, 'elapsedMs': 35},
        _ => null,
      };
    });

    const lyrics = Lyrics(
      synced: true,
      lines: [
        LyricLine(text: 'Opening verse', time: Duration(seconds: 12)),
        LyricLine(text: 'Kesariya tera ishq hai piya', time: Duration(seconds: 42)),
        LyricLine(text: 'Rang jaaun jo main haath lagaaun', time: Duration(seconds: 65)),
      ],
    );
    final stubMusic = _StubMusicRepository(lyrics, '/tmp/kesariya_160.m4a');
    final settings = SettingsService();
    final playback = PlaybackService(
      resolveSource: stubMusic.resolvePlayable,
      resolveFallback: stubMusic.resolveFallback,
      completedPath: stubMusic.completedPathFor,
      settings: settings,
    );
    final spyRingtone = _SpyRingtoneService(stubMusic, playback: playback);
    locator.registerSingleton<SettingsService>(settings);
    locator.registerSingleton<MusicRepository>(stubMusic);
    locator.registerSingleton<PlaybackService>(playback);
    locator.registerSingleton<RingtoneService>(spyRingtone);

    const track = Track(
      id: 'yt:BddP6PYo2gs',
      title: 'Kesariya',
      artist: 'Arijit Singh',
      duration: Duration(minutes: 4, seconds: 28),
      source: TrackSource.youtube,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildMusifyTheme(SwissTokens.carbon),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => showRingtoneSheet(context, track),
                child: const Text('OPEN'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('OPEN'));
    await tester.pumpAndSettle();

    expect(find.text('SET RINGTONE'), findsOneWidget);
    expect(find.text('Kesariya tera ishq hai piya'), findsOneWidget);

    // 1. Tap the 00:42 lyric line -> jumps timing & triggers immediate preview.
    await tester.tap(find.text('Kesariya tera ishq hai piya'));
    await tester.pumpAndSettle();

    expect(find.text('00:42 → 01:02'), findsOneWidget);
    expect(spyRingtone.previewStarts.last, const Duration(seconds: 42));

    // 2. Tap Stop then Play toggle -> stops cleanly and replays from 00:42.
    await tester.tap(find.byIcon(Icons.stop_rounded));
    await tester.pumpAndSettle();
    expect(spyRingtone.stopCount, greaterThanOrEqualTo(1));

    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pumpAndSettle();
    expect(spyRingtone.previewStarts.length, 2);

    // 3. Slide timeline -> scrubs audio live during drag and commits on release.
    await tester.drag(find.byType(Slider), const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(spyRingtone.scrubbedStarts, isNotEmpty);

    // 4. Switch clip length to 30S & apply.
    await tester.tap(find.text('30S'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('SET AS RINGTONE'));
    await tester.pumpAndSettle();

    final applyCall = calls.lastWhere((c) => c.method == 'trimAndSetRingtone');
    expect((applyCall.arguments as Map)['inputPath'], '/tmp/kesariya_160.m4a');
    expect((applyCall.arguments as Map)['durationMs'], 30000);
  });
}
