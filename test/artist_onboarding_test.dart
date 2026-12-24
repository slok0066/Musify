import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/core/theme/app_theme.dart';
import 'package:musify/core/theme/swiss_tokens.dart';
import 'package:musify/core/theme/tactile_decorations.dart';
import 'package:musify/data/datasources/artwork_client.dart';
import 'package:musify/data/datasources/jiosaavn_client.dart';
import 'package:musify/data/datasources/lyrics_client.dart';
import 'package:musify/data/models/collection.dart';
import 'package:musify/data/repositories/music_repository.dart';
import 'package:musify/presentation/screens/onboarding/artist_onboarding_screen.dart';
import 'package:musify/services/media_cache.dart';
import 'package:musify/services/network_monitor.dart';
import 'package:musify/services/service_locator.dart';
import 'package:musify/services/settings_service.dart';

class _StubArtistRepo extends MusicRepository {
  _StubArtistRepo()
      : super(
          saavn: JioSaavnClient(Dio()),
          lyrics: LyricsClient(Dio()),
          artwork: ArtworkClient(Dio()),
          cache: MediaCache(Dio()),
          settings: SettingsService(),
          network: NetworkMonitor(),
        );

  final List<String> queries = [];

  @override
  Future<List<Collection>> searchArtists(String query, {int limit = 30}) async {
    queries.add(query);
    if (query.toLowerCase() == 'sonu nigam') {
      return const [
        Collection(
          id: 'sonu-1',
          title: 'Sonu Nigam',
          kind: CollectionKind.artist,
        ),
      ];
    }
    return const [
      Collection(
        id: 'kk-1',
        title: 'KK',
        kind: CollectionKind.artist,
      ),
      Collection(
        id: 'va-1',
        title: 'Various Artists',
        kind: CollectionKind.artist,
      ),
    ];
  }
}

void main() {
  setUp(() async {
    Haptics.enabled = false;
    await locator.reset();
  });

  tearDown(() async {
    await locator.reset();
    Haptics.enabled = true;
  });

  testWidgets('loads JioSaavn artists on open and supports live artist search', (tester) async {
    final repo = _StubArtistRepo();
    locator.registerSingleton<MusicRepository>(repo);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildMusifyTheme(SwissTokens.carbon),
        home: ArtistOnboardingScreen(onComplete: (_) {}),
      ),
    );
    await tester.pumpAndSettle();

    expect(repo.queries, isNotEmpty);
    await tester.scrollUntilVisible(
      find.text('KK'),
      400,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('KK'), findsOneWidget);
    expect(find.text('Various Artists'), findsNothing);

    await tester.scrollUntilVisible(
      find.byType(TextField),
      -400,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.enterText(find.byType(TextField), 'Sonu Nigam');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(repo.queries, contains('Sonu Nigam'));
    expect(
      find.descendant(
        of: find.byType(SliverGrid),
        matching: find.text('Sonu Nigam'),
      ),
      findsOneWidget,
    );
  });
}
