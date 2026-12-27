import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/providers/catalog_sources_provider.dart';
import 'package:plezy/services/catalog/seerr_catalog_source.dart';
import 'package:plezy/widgets/optimized_media_image.dart';
import 'package:plezy/widgets/person_portrait.dart';
import 'package:provider/provider.dart';
import 'package:plezy/providers/multi_server_provider.dart';
import 'package:plezy/services/jellyfin_client.dart';
import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/multi_server_fixtures.dart';

class _Sources extends CatalogSourcesProvider {
  @override
  final _Source seerrSource = _Source();
}

class _Source extends Fake implements SeerrCatalogSource {
  final calls = <int?>[];
  final servers = <String>[];
  @override
  Future<String?> libraryPortrait(JellyfinClient library, String name, int tmdbId) async {
    servers.add(library.serverId);
    return null;
  }

  @override
  Future<String?> portrait({MediaServerClient? library, String? personId, int? tmdbId}) async {
    calls.add(tmdbId);
    return 'https://example.invalid/person/$tmdbId.jpg';
  }
}

void main() {
  testWidgets('tries the active Jellyfin libraries before the Seerr person endpoint', (tester) async {
    final sources = _Sources();
    addTearDown(sources.dispose);
    final multi = testMultiServer(
      clients: [
        for (final id in ['one', 'two']) testJellyfinClient(connection: testJellyfinConnection(machineId: id)),
      ],
    );
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<CatalogSourcesProvider>.value(value: sources),
          ChangeNotifierProvider<MultiServerProvider>.value(value: multi.provider),
        ],
        child: const MaterialApp(
          home: Scaffold(
            body: Center(child: PersonPortrait(name: 'Tom', tmdbId: 31, imagePath: null, width: 96, height: 96)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(sources.seerrSource.servers, ['one', 'two']);
    expect(sources.seerrSource.calls, [31]);
  });

  for (final path in [null, 'https://example.invalid/broken.jpg']) {
    testWidgets('missing or broken image ($path) falls back once and keeps the same dimensions', (tester) async {
      final sources = _Sources();
      addTearDown(sources.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<CatalogSourcesProvider>.value(
          value: sources,
          child: MaterialApp(
            home: Scaffold(
              body: Center(
                child: PersonPortrait(name: 'Chiwa Saito', width: 96, height: 96, imagePath: path, tmdbId: 81245),
              ),
            ),
          ),
        ),
      );
      if (path != null) {
        expect(sources.seerrSource.calls, isEmpty);
        final element = tester.element(find.byType(OptimizedMediaImage));
        final image = element.widget as OptimizedMediaImage;
        final fallback = image.errorWidget!(element, path, Exception('404'));
        await tester.pumpWidget(
          ChangeNotifierProvider<CatalogSourcesProvider>.value(
            value: sources,
            child: MaterialApp(
              home: Scaffold(body: Center(child: fallback)),
            ),
          ),
        );
      }
      await tester.pumpAndSettle();
      expect(sources.seerrSource.calls, [81245]);
      expect(
        tester.widgetList<OptimizedMediaImage>(find.byType(OptimizedMediaImage)).last.imagePath,
        'https://example.invalid/person/81245.jpg',
      );
      final last = find.byType(OptimizedMediaImage).last;
      expect(tester.getSize(last), const Size.square(96));
      final image = tester.widget<OptimizedMediaImage>(last);
      final avatar = image.errorWidget!(tester.element(last), image.imagePath!, Exception('decode failed'));
      await tester.pumpWidget(MaterialApp(home: Center(child: avatar)));
      expect(find.text('CS'), findsOneWidget);
    });
  }
}
