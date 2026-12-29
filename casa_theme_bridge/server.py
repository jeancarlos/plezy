"""Read-only Plex theme bridge for the local Jellyfin server, with ThemerrDB fallback."""
import json
import os
import re
import sqlite3
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from uuid import UUID

PLEX = Path(os.environ.get('PLEX_ROOT', '/plex'))
JELLY_DB = Path(os.environ.get('JELLYFIN_DB', '/jellyfin/data/jellyfin.db'))
JELLY_URL = os.environ.get('JELLYFIN_URL', 'http://jellyfin:8096').rstrip('/')
CACHE_DIR = Path(os.environ.get('CACHE_DIR', '/cache'))
THEMERRDB_BASE = os.environ.get('THEMERRDB_BASE', 'https://themerr.lizardbyte.dev/ThemerrDB').rstrip('/')
TOKEN_LIMIT = 512
NEGATIVE_TTL = int(os.environ.get('NEGATIVE_TTL', '86400'))
MAX_THEME_BYTES = int(os.environ.get('MAX_THEME_BYTES', '31457280'))
YOUTUBE_HOSTS = frozenset({'youtube.com', 'www.youtube.com', 'm.youtube.com', 'youtu.be'})
_CONTENT_TYPES = {
    '.mp3': 'audio/mpeg',
    '.m4a': 'audio/mp4',
    '.mp4': 'audio/mp4',
    '.webm': 'audio/webm',
    '.opus': 'audio/ogg',
    '.ogg': 'audio/ogg',
}


def open_db(path):
    return sqlite3.connect(f'file:{path}?mode=ro', uri=True)


def build_index(plex_root=PLEX, jelly_db=JELLY_DB):
    plex_db = plex_root / 'Plug-in Support/Databases/com.plexapp.plugins.library.db'
    if not plex_db.is_file():
        return {}
    with open_db(plex_db) as plex, open_db(jelly_db) as jelly:
        rows = plex.execute("""select id, metadata_type, hash, user_music_url from metadata_items
            where metadata_type in (1,2) and deleted_at is null and user_music_url like 'metadata://themes/%'""").fetchall()
        mapping = {}
        conflicts = set()
        for item_id, kind, item_hash, music in rows:
            filename = music.removeprefix('metadata://themes/')
            if not re.fullmatch(r'[a-fA-F0-9]{40}', item_hash or '') or filename in ('.', '..') or not re.fullmatch(r'[\w.\-]+', filename):
                continue
            base = plex_root / 'Metadata' / ('Movies' if kind == 1 else 'TV Shows') / item_hash[0] / (item_hash[1:] + '.bundle') / 'Contents/_combined/themes'
            file = base / filename
            if file.is_symlink() or not file.is_file() or not file.resolve().is_relative_to(plex_root.resolve()):
                continue
            hits = set()
            tags = plex.execute('select t.tag from taggings g join tags t on t.id=g.tag_id where g.metadata_item_id=? and t.tag_type=314', (item_id,))
            for (tag,) in tags:
                if not isinstance(tag, str) or '://' not in tag:
                    continue
                provider, value = tag.split('://', 1)
                if provider.lower() not in ('imdb', 'tmdb', 'tvdb'):
                    continue
                item_type = 'MediaBrowser.Controller.Entities.Movies.Movie' if kind == 1 else 'MediaBrowser.Controller.Entities.TV.Series'
                results = jelly.execute('''select p.ItemId from BaseItemProviders p join BaseItems i on i.Id=p.ItemId
                    where lower(p.ProviderId)=? and p.ProviderValue=? and i.Type=?''', (provider.lower(), value, item_type))
                for (jf_id,) in results:
                    try:
                        hits.add(UUID(str(jf_id)).hex)
                    except ValueError:
                        pass
            if len(hits) != 1:
                continue
            key = hits.pop()
            if key in mapping and mapping[key] != file:
                conflicts.add(key)
            else:
                mapping[key] = file
        for key in conflicts:
            mapping.pop(key, None)
        return mapping


def fetch_item(item_id, token):
    """Return the Jellyfin item the token can access, or None."""
    if not token or len(token) > TOKEN_LIMIT or not re.fullmatch(r'[A-Za-z0-9_-]+', token):
        return None
    # Jellyfin 12 expects the MediaBrowser authorization scheme by default.
    headers = {'Authorization': f'MediaBrowser Client="Plezy Casa", Device="Tema", DeviceId="plezy-casa-temas", Version="1", Token="{token}"', 'Accept': 'application/json'}
    try:
        def get(path):
            request = urllib.request.Request(JELLY_URL + path, headers=headers)
            with urllib.request.urlopen(request, timeout=4) as response:
                return json.load(response)
        user = get('/Users/Me')
        user_id = UUID(user['Id']).hex
        item = get(f'/Users/{user_id}/Items/{item_id}')
        return item if UUID(item['Id']).hex == item_id else None
    except (OSError, ValueError, KeyError, TypeError, urllib.error.HTTPError):
        return None


def _valid_youtube_url(url):
    if not isinstance(url, str):
        return False
    parts = urllib.parse.urlsplit(url)
    return parts.scheme == 'https' and parts.hostname in YOUTUBE_HOSTS and parts.path != ''


def themerr_theme(item):
    """(youtube_url, definite) for the item's TV theme in ThemerrDB.

    definite is False when the lookup failed transiently and must be retried.
    """
    if not isinstance(item, dict) or item.get('Type') != 'Series':
        return None, True
    tmdb = (item.get('ProviderIds') or {}).get('Tmdb')
    if not isinstance(tmdb, str) or not re.fullmatch(r'\d{1,10}', tmdb):
        return None, True
    try:
        request = urllib.request.Request(f'{THEMERRDB_BASE}/tv_shows/themoviedb/{tmdb}.json', headers={'Accept': 'application/json'})
        with urllib.request.urlopen(request, timeout=4) as response:
            entry = json.load(response)
    except (OSError, ValueError, urllib.error.HTTPError):
        return None, False
    url = entry.get('youtube_theme_url') if isinstance(entry, dict) else None
    if url is None or not _valid_youtube_url(url):
        return None, True
    return url, True


class ThemeCache:
    def __init__(self, directory=CACHE_DIR):
        self.dir = Path(directory)
        self.dir.mkdir(parents=True, exist_ok=True)
        (self.dir / 'tmp').mkdir(exist_ok=True)
        self.lock = threading.Lock()
        self.pending = {}
        self.negative = {}
        self.executor = ThreadPoolExecutor(max_workers=2, thread_name_prefix='themerr')

    def file(self, item):
        for entry in self.dir.glob(f'{item}.*'):
            if entry.is_file() and not entry.is_symlink() and entry.suffix.lower() in _CONTENT_TYPES:
                return entry
        return None

    def known_absent(self, item):
        with self.lock:
            return time.time() - self.negative.get(item, 0) < NEGATIVE_TTL

    def mark_absent(self, item):
        with self.lock:
            self.negative[item] = time.time()

    def submit(self, item, url):
        with self.lock:
            future = self.pending.get(item)
            if future is None:
                future = self.executor.submit(self._download, item, url)
                self.pending[item] = future
            return future

    def _download(self, item, url):
        try:
            from yt_dlp import YoutubeDL
            from yt_dlp.utils import DownloadError
            options = {
                'format': 'bestaudio[ext=m4a]/bestaudio/best',
                'outtmpl': str(self.dir / f'{item}.%(ext)s'),
                'quiet': True,
                'noprogress': True,
                'noplaylist': True,
                'max_filesize': MAX_THEME_BYTES,
                'socket_timeout': 10,
                'retries': 2,
                'cachedir': str(self.dir / 'tmp'),
                'js_runtimes': {'deno': {}},
                'remote_components': ['ejs:github'],
                'postprocessors': [{'key': 'FFmpegExtractAudio', 'preferredcodec': 'm4a'}],
            }
            try:
                with YoutubeDL(options) as ydl:
                    ydl.download([url])
            except DownloadError as error:
                if 'Video unavailable' not in str(error):
                    raise
                self.mark_absent(item)
                return None
            return self.file(item)
        finally:
            with self.lock:
                self.pending.pop(item, None)


def content_type_for(path):
    return _CONTENT_TYPES.get(path.suffix.lower(), 'application/octet-stream')


class ThemeHandler(BaseHTTPRequestHandler):
    index = {}
    cache = None

    def log_message(self, *_):
        pass

    @classmethod
    def ensure_cache(cls):
        if cls.cache is None:
            cls.cache = ThemeCache()
        return cls.cache

    def _no_content(self):
        self.send_response(204)
        self.send_header('Cache-Control', 'private, no-store')
        self.end_headers()

    def _stream(self, path, content_type):
        try:
            with path.open('rb') as source:
                length = os.fstat(source.fileno()).st_size
                self.send_response(200)
                self.send_header('Content-Type', content_type)
                self.send_header('Content-Length', str(length))
                self.send_header('Cache-Control', 'private, no-store')
                self.end_headers()
                while chunk := source.read(65536):
                    self.wfile.write(chunk)
        except (OSError, BrokenPipeError):
            return

    def do_GET(self):
        match = re.fullmatch(r'/CasaThemes/([0-9a-fA-F]{32})(/available)?', self.path)
        if match is None:
            self.send_error(404)
            return
        item_id = match.group(1).lower()
        item = fetch_item(item_id, self.headers.get('X-Emby-Token', ''))
        if item is None:
            self.send_error(403)
            return
        plex = self.index.get(item_id)
        if plex is not None and not plex.is_symlink() and plex.is_file():
            if match.group(2):
                self._no_content()
            else:
                self._stream(plex, 'audio/mpeg')
            return
        cache = self.ensure_cache()
        cached = cache.file(item_id)
        if cached is not None:
            if match.group(2):
                self._no_content()
            else:
                self._stream(cached, content_type_for(cached))
            return
        url = None
        if not cache.known_absent(item_id):
            url, definite = themerr_theme(item)
            if url is None and definite:
                cache.mark_absent(item_id)
        if url is None:
            self.send_error(404)
            return
        if match.group(2):
            cache.submit(item_id, url)
            self._no_content()
            return
        try:
            path = cache.submit(item_id, url).result()
        except Exception:
            self.send_error(502)
            return
        if path is None:
            self.send_error(502)
            return
        self._stream(path, content_type_for(path))


def series_items(jelly_db=JELLY_DB):
    """(item_id, item dict with ProviderIds) for every series in Jellyfin."""
    items = []
    with open_db(jelly_db) as jelly:
        rows = jelly.execute("select Id from BaseItems where Type=?", ('MediaBrowser.Controller.Entities.TV.Series',)).fetchall()
        for (raw_id,) in rows:
            try:
                item_id = UUID(str(raw_id)).hex
            except ValueError:
                continue
            providers = {p: v for (p, v) in jelly.execute('select ProviderId, ProviderValue from BaseItemProviders where ItemId=?', (raw_id,))}
            items.append((item_id, {'Type': 'Series', 'ProviderIds': providers}))
    return items


def warm_cache(cache, series):
    """Queue downloads for every series without a cached theme yet."""
    queued = 0
    for item_id, item in series:
        if cache.file(item_id) is not None or cache.known_absent(item_id):
            continue
        url, _ = themerr_theme(item)
        if url is None:
            continue
        cache.submit(item_id, url)
        queued += 1
    return queued


def main():
    ThemeHandler.index = build_index()
    ThemeHandler.ensure_cache()
    print(f'Loaded {len(ThemeHandler.index)} unique local themes', flush=True)
    if os.environ.get('WARM_CACHE') == '1':
        def warm():
            series = series_items()
            queued = warm_cache(ThemeHandler.cache, series)
            print(f'Warm cache: {queued} downloads queued for {len(series)} series', flush=True)
        threading.Thread(target=warm, name='warm-cache', daemon=True).start()
    server = ThreadingHTTPServer((os.environ.get('LISTEN_HOST', '127.0.0.1'), 8080), ThemeHandler)
    server.serve_forever()


if __name__ == '__main__':
    main()
