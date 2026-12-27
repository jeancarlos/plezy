/// One entry of a catalog item's cast section: an actor with their character
/// (Trakt) or an anime character with its role (MAL).
class CatalogCastMember {
  final int? tmdbId;
  final String name;

  /// Character name (Trakt) or role such as `Main` / `Supporting` (MAL).
  final String? secondary;

  /// Absolute https headshot/portrait URL.
  final String? imageUrl;

  /// Episodes featuring this person, distinct from the series total.
  final int? appearances;

  const CatalogCastMember({required this.name, this.tmdbId, this.secondary, this.imageUrl, this.appearances});

  Map<String, Object?> toJson() => {
    'name': name,
    if (appearances != null) 'appearances': appearances,
    if (tmdbId != null) 'tmdbId': tmdbId,
    if (secondary != null) 'secondary': secondary,
    if (imageUrl != null) 'imageUrl': imageUrl,
  };

  static CatalogCastMember? fromJson(Map<String, Object?> json) {
    final name = json['name'] as String?;
    if (name == null) return null;
    return CatalogCastMember(
      tmdbId: json['tmdbId'] as int?,
      name: name,
      appearances: json['appearances'] as int?,
      secondary: json['secondary'] as String?,
      imageUrl: json['imageUrl'] as String?,
    );
  }
}
