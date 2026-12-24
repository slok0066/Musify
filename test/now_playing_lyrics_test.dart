import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/core/theme/app_theme.dart';
import 'package:musify/core/theme/swiss_tokens.dart';
import 'package:musify/core/theme/tactile_decorations.dart';
import 'package:musify/data/datasources/artwork_client.dart';
import 'package:musify/data/datasources/jiosaavn_client.dart';
import 'package:musify/data/datasources/lyrics_client.dart';
import 'package:musify/data/models/lyrics.dart';
import 'package:musify/data/models/track.dart';
import 'package:musify/data/repositories/library_repository.dart';
import 'package:musify/data/repositories/music_repository.dart';
import 'package:musify/data/sources/local_store.dart';
import 'package:musify/presentation/cubits/library_cubit.dart';
import 'package:musify/presentation/cubits/player_cubit.dart';
import 'package:musify/presentation/cubits/settings_cubit.dart';
import 'package:musify/presentation/screens/now_playing/full_lyrics_screen.dart';
import 'package:musify/presentation/screens/now_playing/now_playing_screen.dart';
import 'package:musify/services/backup_service.dart';
import 'package:musify/services/media_cache.dart';
import 'package:musify/services/network_monitor.dart';
import 'package:musify/services/player/playback_service.dart';
import 'package:musify/services/ringtone_service.dart';
import 'package:musify/services/service_locator.dart';
import 'package:musify/services/settings_service.dart';

class _StubMusicRepository extends MusicRepository {
  _StubMusicRepository(this._lyrics)
      : super(
          saavn: JioSaavnClient(Dio()),
          lyrics: LyricsClient(Dio()),
          artwork: ArtworkClient(Dio()),
          cache: MediaCache(Dio()),
          settings: SettingsService(),
          network: NetworkMonitor(),
        );

  final Lyrics? _lyrics;

  @override
  Future<Lyrics?> lyricsFor(Track track) async => _lyrics;

  @override
  Future<String?> canvasFor(Track track) async => null;

  @override
  Future<String?> resolveRingtoneAudio(
    Track track, {
    ValueChanged<String>? onPreviewUrlReady,
    ValueChanged<double?>? onProgress,
  }) async =>
      '/tmp/kesariya_160.m4a';
}

class _SpyPlaybackService extends PlaybackService {
  _SpyPlaybackService({
    required super.resolveSource,
    required super.settings,
  });

  final List<Duration> seekTargets = [];

  @override
  Future<void> seek(Duration target) async {
    seekTargets.add(target);
    position.value = target;
  }
}

class _StubRingtoneService extends RingtoneService {
  _StubRingtoneService(super.music, {super.playback});

  @override
  Future<bool> warmPreview(
    Track track, {
    ValueChanged<Duration>? onDurationResolved,
  }) async =>
      true;

  @override
  Future<void> stopPreview({
    bool notifyEnded = false,
    bool disposePlayer = false,
  }) async {}
}

Future<_SpyPlaybackService> _pumpPlayer(
  WidgetTester tester, {
  required Lyrics lyrics,
  Duration initialPosition = const Duration(seconds: 12),
  Size logicalSize = const Size(412, 915),
}) async {
  tester.view.physicalSize = logicalSize * 2;
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  const track = Track(
    id: 'yt:BddP6PYo2gs',
    title: 'Kesariya',
    artist: 'Arijit Singh',
    duration: Duration(minutes: 4, seconds: 28),
    source: TrackSource.youtube,
  );

  final settings = SettingsService();
  final store = LocalStore();
  final library = LibraryRepository(store);
  final stubMusic = _StubMusicRepository(lyrics);
  final network = NetworkMonitor();
  final backup = BackupService(store: store, settings: settings);
  final playback = _SpyPlaybackService(
    resolveSource: stubMusic.resolvePlayable,
    settings: settings,
  );
  playback.currentTrack.value = track;
  playback.duration.value = track.duration;
  playback.position.value = initialPosition;

  locator.registerSingleton<SettingsService>(settings);
  locator.registerSingleton<MusicRepository>(stubMusic);
  locator.registerSingleton<PlaybackService>(playback);
  locator.registerSingleton<RingtoneService>(
    _StubRingtoneService(stubMusic, playback: playback),
  );

  final playerCubit =
      PlayerCubit(player: playback, library: library, store: store);
  final libraryCubit = LibraryCubit(
    library: library,
    music: stubMusic,
    store: store,
    backup: backup,
  );
  final settingsCubit = SettingsCubit(
    settings: settings,
    music: stubMusic,
    library: library,
    backup: backup,
    player: playback,
    network: network,
  );
  addTearDown(() async {
    await playerCubit.close();
    await libraryCubit.close();
    await settingsCubit.close();
  });

  await tester.pumpWidget(
    MultiBlocProvider(
      providers: [
        BlocProvider<PlayerCubit>.value(value: playerCubit),
        BlocProvider<LibraryCubit>.value(value: libraryCubit),
        BlocProvider<SettingsCubit>.value(value: settingsCubit),
      ],
      child: MaterialApp(
        theme: buildMusifyTheme(SwissTokens.carbon),
        home: const NowPlayingScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return playback;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    Haptics.enabled = false;
    await locator.reset();
  });

  tearDown(() async {
    await locator.reset();
    Haptics.enabled = true;
  });

  testWidgets(
      'Bottom 4-pill strip places RINGTONE beside SPATIAL 8D, QUEUE, SLEEP and opens RingtoneSheet',
      (tester) async {
    const lyrics = Lyrics(
      synced: true,
      lines: [
        LyricLine(text: 'Opening verse', time: Duration(seconds: 12)),
      ],
    );
    await _pumpPlayer(
      tester,
      lyrics: lyrics,
      logicalSize: const Size(360, 800),
    );

    expect(find.byIcon(Icons.lyrics_outlined), findsNothing);
    expect(find.text('RINGTONE'), findsOneWidget);
    expect(find.text('SPATIAL 8D'), findsOneWidget);
    expect(find.text('QUEUE'), findsOneWidget);
    expect(find.text('SLEEP'), findsOneWidget);

    expect(
      tester.getTopLeft(find.text('RINGTONE')).dx,
      lessThan(tester.getTopLeft(find.text('SPATIAL 8D')).dx),
    );

    await tester.tap(find.text('RINGTONE'));
    await tester.pumpAndSettle();
    expect(find.text('SET AS RINGTONE'), findsOneWidget);
  });

  testWidgets(
      'Scrolling reveals bounded Spotify-style LYRICS card and opens FullLyricsScreen for tap-to-seek',
      (tester) async {
    final lines = List<LyricLine>.generate(
      60,
      (i) => LyricLine(
        text: 'Lyric line ${i.toString().padLeft(2, '0')}',
        time: Duration(seconds: i * 3),
      ),
    );
    final playback = await _pumpPlayer(
      tester,
      lyrics: Lyrics(synced: true, lines: lines),
      initialPosition: const Duration(seconds: 9),
    );

    final outerScrollFinder = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(
      find.text('LYRICS'),
      300,
      scrollable: outerScrollFinder,
    );
    await tester.pumpAndSettle();

    expect(find.text('LYRICS'), findsOneWidget);
    expect(find.text('SYNCED'), findsOneWidget);
    expect(find.byTooltip('Expand lyrics'), findsOneWidget);
    expect(find.text('SET RINGTONE'), findsNothing);

    // Card stays compact (~312dp) rather than dumping all 60 lines unclipped.
    final expandRect = tester.getRect(find.byTooltip('Expand lyrics'));
    expect(find.text('Lyric line 59'), findsNothing);
    expect(expandRect.height, lessThan(50));

    final cardContainer = find.ancestor(
      of: find.text('LYRICS'),
      matching: find.byWidgetPredicate(
        (w) => w is Container && w.constraints?.maxHeight == 312,
      ),
    );
    expect(cardContainer, findsOneWidget);
    expect(tester.getSize(cardContainer).height, 312);

    // Position updates inside the compact window must not yank the outer page scroll.
    final outerOffsetBefore =
        tester.state<ScrollableState>(outerScrollFinder).position.pixels;
    playback.position.value = const Duration(seconds: 15);
    await tester.pumpAndSettle();
    expect(
      tester.state<ScrollableState>(outerScrollFinder).position.pixels,
      outerOffsetBefore,
    );

    // Tapping the expand icon opens FullLyricsScreen where tapping a line seeks.
    await tester.tap(find.byTooltip('Expand lyrics'));
    await tester.pumpAndSettle();

    expect(find.byType(FullLyricsScreen), findsOneWidget);
    expect(find.byTooltip('Set ringtone'), findsOneWidget);

    await tester.tap(find.text('Lyric line 02'));
    await tester.pumpAndSettle();
    expect(playback.seekTargets.last, const Duration(seconds: 6));

    // Long-pressing a timed line opens the ringtone sheet seeded to that line.
    await tester.longPress(find.text('Lyric line 05'));
    await tester.pumpAndSettle();
    expect(find.text('SET AS RINGTONE'), findsOneWidget);
  });
}
