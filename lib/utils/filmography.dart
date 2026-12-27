import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../media/media_hub.dart';
import '../providers/catalog_sources_provider.dart';
import '../screens/hub_detail_screen.dart';

String filmographyLabel(BuildContext context) =>
    Localizations.localeOf(context).languageCode == 'pt' ? 'Filmografia no Seerr' : 'Seerr filmography';

Future<void> openFilmography(BuildContext context, int id, String name) async {
  final source = context.read<CatalogSourcesProvider>().seerrSource;
  if (source == null || id <= 0) return;
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (routeContext) {
        final current = routeContext.select<CatalogSourcesProvider, bool>((p) => identical(p.seerrSource, source));
        if (!current) return Scaffold(appBar: AppBar(title: const Text('Seerr')));
        return HubDetailScreen(
          hub: MediaHub(
            id: 'explore:seerr:person:$id',
            title: '$name · ${filmographyLabel(routeContext)}',
            type: 'mixed',
            items: const [],
            more: true,
          ),
          loadItems: () async {
            if (!routeContext.mounted || routeContext.read<CatalogSourcesProvider>().seerrSource != source) return [];
            final items = await source.filmography(id);
            if (!routeContext.mounted || routeContext.read<CatalogSourcesProvider>().seerrSource != source) return [];
            return [for (final item in items) item.toMediaItem()];
          },
        );
      },
    ),
  );
}
