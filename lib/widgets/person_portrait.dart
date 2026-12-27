import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../media/ids.dart';
import '../media/media_server_client.dart';
import '../providers/catalog_sources_provider.dart';
import '../providers/multi_server_provider.dart';
import '../services/jellyfin_client.dart';
import '../utils/media_image_helper.dart';
import 'optimized_media_image.dart';

/// Resolve the backup only after a missing URL, HTTP failure or decode error.
/// A server person id belongs to its client. Only TMDB ids cross providers.
class PersonPortrait extends StatelessWidget {
  const PersonPortrait({
    super.key,
    required this.name,
    required this.imagePath,
    required this.width,
    required this.height,
    this.client,
    this.personId,
    this.tmdbId,
    this.imageType = ImageType.square,
    this.placeholder,
    this.artworkDim,
  });

  static const personIdKey = 'tvDetailActorPersonId';
  final String name;
  final String? imagePath;
  final double width;
  final double height;
  final MediaServerClient? client;
  final String? personId;
  final int? tmdbId;
  final ImageType imageType;
  final Widget Function(BuildContext, String)? placeholder;
  final Animation<double>? artworkDim;

  @override
  Widget build(BuildContext context) => OptimizedMediaImage(
    client: client,
    imagePath: imagePath,
    width: width,
    height: height,
    imageType: imageType,
    fallbackIcon: Symbols.person_rounded,
    placeholder: placeholder,
    artworkDim: artworkDim,
    errorWidget: (context, url, error) => Builder(
      builder: (context) {
        final source = context.watch<CatalogSourcesProvider?>()?.seerrSource;
        if (source == null || (personId == null && tmdbId == null)) return avatar(context);
        final servers = client == null ? context.watch<MultiServerProvider?>() : null;
        final libraries =
            servers?.onlineServerIds
                .map((id) => servers.getClientForServer(ServerId(id)))
                .whereType<JellyfinClient>()
                .toList() ??
            const <JellyfinClient>[];
        Widget attempt(int index) {
          final local = index < libraries.length && tmdbId != null ? libraries[index] : null;
          return _Backup(
            key: ValueKey((source, client, local, personId, tmdbId, imagePath, name)),
            portrait: this,
            load: () => local == null
                ? source.portrait(library: client, personId: personId, tmdbId: tmdbId)
                : source.libraryPortrait(local, name, tmdbId!),
            next: local == null ? avatar : (_) => attempt(index + 1),
          );
        }

        return attempt(0);
      },
    ),
  );

  Widget avatar(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final words = name.trim().split(RegExp(r'\s+'));
    final initials = [
      words.first,
      if (words.length > 1) words.last,
    ].map((word) => word.characters.take(1)).join().toUpperCase();
    return Container(
      width: width,
      height: height,
      color: colors.surfaceContainerHighest,
      alignment: Alignment.center,
      child: initials.isEmpty
          ? const Icon(Symbols.person_rounded)
          : Text(
              initials,
              style: TextStyle(fontSize: width * .26, color: colors.onSurfaceVariant, fontWeight: FontWeight.w600),
            ),
    );
  }
}

class _Backup extends StatefulWidget {
  const _Backup({super.key, required this.portrait, required this.load, required this.next});
  final PersonPortrait portrait;
  final Future<String?> Function() load;
  final WidgetBuilder next;
  @override
  State<_Backup> createState() => _BackupState();
}

class _BackupState extends State<_Backup> {
  late final _photo = widget.load();

  @override
  Widget build(BuildContext context) {
    final p = widget.portrait;
    return FutureBuilder<String?>(
      future: _photo,
      builder: (context, snapshot) {
        final path = snapshot.data;
        if (snapshot.connectionState != ConnectionState.done) return p.avatar(context);
        if (path == null || path == p.imagePath) return widget.next(context);
        return OptimizedMediaImage(
          imagePath: path,
          width: p.width,
          height: p.height,
          imageType: p.imageType,
          placeholder: p.placeholder,
          artworkDim: p.artworkDim,
          errorWidget: (context, url, error) => widget.next(context),
        );
      },
    );
  }
}
