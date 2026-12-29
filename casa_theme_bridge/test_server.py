import json
import sqlite3
import sys
import tempfile
import threading
import types
import unittest
import urllib.error
import urllib.request
from concurrent.futures import Future
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

import server

ITEM = '0123456789abcdef0123456789abcdef'
USER = 'abcdef0123456789abcdef0123456789'


class AuthHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if 'Token="good"' not in self.headers.get('Authorization', ''):
            self.send_error(401)
            return
        if self.path == '/Users/Me':
            result = {'Id': USER}
        elif self.path == f'/Users/{USER}/Items/{ITEM}':
            result = {'Id': ITEM}
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps(result).encode())


class BridgeTests(unittest.TestCase):
    def test_auth_and_stream(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'theme'
            path.write_bytes(b'synthetic-audio')
            auth = ThreadingHTTPServer(('127.0.0.1', 0), AuthHandler)
            bridge = ThreadingHTTPServer(('127.0.0.1', 0), server.ThemeHandler)
            server.ThemeHandler.index = {ITEM: path}
            threads = [threading.Thread(target=s.serve_forever, daemon=True) for s in (auth, bridge)]
            for thread in threads:
                thread.start()
            try:
                with patch.object(server, 'JELLY_URL', f'http://127.0.0.1:{auth.server_port}'):
                    base = f'http://127.0.0.1:{bridge.server_port}/CasaThemes/{ITEM}'
                    def get(url, token=None):
                        headers = {'X-Emby-Token': token} if token else {}
                        return urllib.request.urlopen(urllib.request.Request(url, headers=headers))
                    with self.assertRaises(urllib.error.HTTPError) as denied:
                        get(base)
                    self.assertEqual(denied.exception.code, 403)
                    with get(base + '/available', 'good') as response:
                        self.assertEqual(response.status, 204)
                    with get(base, 'good') as response:
                        self.assertEqual(response.read(), b'synthetic-audio')
                    with self.assertRaises(urllib.error.HTTPError) as denied:
                        get(base.replace(ITEM, 'f' * 32), 'good')
                    self.assertEqual(denied.exception.code, 403)
            finally:
                for s in (auth, bridge):
                    s.shutdown()
                    s.server_close()
                for thread in threads:
                    thread.join()

    def test_index_requires_unique_matching_ids(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            db = root / 'Plug-in Support/Databases/com.plexapp.plugins.library.db'
            db.parent.mkdir(parents=True)
            plex = sqlite3.connect(db)
            plex.executescript('''create table metadata_items(id, metadata_type, hash, user_music_url, deleted_at);
                create table tags(id, tag, tag_type); create table taggings(metadata_item_id, tag_id);''')
            h = 'a' * 40
            plex.execute('insert into metadata_items values(1,2,?,?,null)', (h, 'metadata://themes/theme.mp3'))
            plex.execute("insert into tags values(1,'imdb://tt1',314)")
            plex.execute('insert into taggings values(1,1)')
            plex.commit()
            plex.close()
            theme = root / 'Metadata/TV Shows/a' / (h[1:] + '.bundle') / 'Contents/_combined/themes/theme.mp3'
            theme.parent.mkdir(parents=True)
            theme.write_bytes(b'synthetic')
            jelly_path = root / 'jelly.db'
            jelly = sqlite3.connect(jelly_path)
            jelly.executescript('create table BaseItems(Id,Type); create table BaseItemProviders(ItemId,ProviderId,ProviderValue);')
            item_type = 'MediaBrowser.Controller.Entities.TV.Series'
            jelly.execute('insert into BaseItems values(?,?)', (ITEM, item_type))
            jelly.execute("insert into BaseItemProviders values(?,'Imdb','tt1')", (ITEM,))
            jelly.commit()
            self.assertEqual(server.build_index(root, jelly_path), {ITEM: theme})
            other = 'f' * 32
            jelly.execute('insert into BaseItems values(?,?)', (other, item_type))
            jelly.execute("insert into BaseItemProviders values(?,'Imdb','tt1')", (other,))
            jelly.commit()
            self.assertEqual(server.build_index(root, jelly_path), {})
            jelly.close()


class FakeResponse:
    def __init__(self, payload):
        self.payload = payload.encode()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False

    def read(self):
        return self.payload


class StubCache:
    def __init__(self, file=None, absent=False):
        self.file_path = file
        self.absent = absent
        self.submitted = []
        self.marked = []

    def file(self, item):
        return self.file_path

    def known_absent(self, item):
        return self.absent

    def mark_absent(self, item):
        self.marked.append(item)

    def submit(self, item, url):
        self.submitted.append((item, url))
        future = Future()
        future.set_result(self.file_path)
        return future


class ThemerrTests(unittest.TestCase):
    def test_unavailable_video_is_temporarily_skipped(self):
        class DownloadError(Exception):
            pass

        class FakeYoutubeDL:
            error = 'ERROR: [youtube] id: Video unavailable. This video is not available'

            def __init__(self, options):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def download(self, urls):
                raise DownloadError(self.error)

        modules = {'yt_dlp': types.ModuleType('yt_dlp'), 'yt_dlp.utils': types.ModuleType('yt_dlp.utils')}
        modules['yt_dlp'].YoutubeDL = FakeYoutubeDL
        modules['yt_dlp.utils'].DownloadError = DownloadError
        with tempfile.TemporaryDirectory() as tmp, patch.dict(sys.modules, modules):
            cache = server.ThemeCache(tmp)
            try:
                self.assertIsNone(cache.submit(ITEM, 'https://youtu.be/example').result(timeout=2))
                self.assertTrue(cache.known_absent(ITEM))
                with patch.object(server, 'themerr_theme') as lookup:
                    self.assertEqual(server.warm_cache(cache, [(ITEM, {'Type': 'Series'})]), 0)
                    lookup.assert_not_called()
                FakeYoutubeDL.error = 'temporary network error'
                other = 'f' * 32
                with self.assertRaises(DownloadError):
                    cache.submit(other, 'https://youtu.be/example').result(timeout=2)
                self.assertFalse(cache.known_absent(other))
            finally:
                cache.executor.shutdown(wait=True)

    def test_main_serves_without_waiting_for_warm_cache(self):
        started = threading.Event()
        release = threading.Event()
        finished = threading.Event()

        def slow_series():
            started.set()
            release.wait(2)
            finished.set()
            return []

        class FakeServer:
            def __init__(self, *args):
                pass

            def serve_forever(self):
                self.assert_started = started.wait(1)
                if not self.assert_started or finished.is_set():
                    raise AssertionError('warm cache did not run in background')

        try:
            with patch.dict(server.os.environ, {'WARM_CACHE': '1'}), \
                 patch.object(server, 'build_index', return_value={}), \
                 patch.object(server, 'series_items', side_effect=slow_series), \
                 patch.object(server.ThemeHandler, 'ensure_cache', return_value=StubCache()), \
                 patch.object(server, 'ThreadingHTTPServer', FakeServer):
                server.main()
        finally:
            release.set()

    def test_youtube_url_validation(self):
        valid = ['https://www.youtube.com/watch?v=abc123', 'https://youtu.be/abc123', 'https://m.youtube.com/watch?v=abc123']
        invalid = ['http://www.youtube.com/watch?v=abc123', 'https://youtube.com', 'https://evil.example/watch?v=abc123',
                   'https://youtube.com.evil.example/watch', None, 42]
        for url in valid:
            self.assertTrue(server._valid_youtube_url(url), url)
        for url in invalid:
            self.assertFalse(server._valid_youtube_url(url), url)

    def test_themerr_lookup_series_with_tmdb(self):
        entry = {'youtube_theme_url': 'https://www.youtube.com/watch?v=abc123'}
        with patch.object(server.urllib.request, 'urlopen', return_value=FakeResponse(json.dumps(entry))) as fetch:
            item = {'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}
            self.assertEqual(server.themerr_theme(item), ('https://www.youtube.com/watch?v=abc123', True))
            self.assertEqual(fetch.call_args[0][0].full_url, f'{server.THEMERRDB_BASE}/tv_shows/themoviedb/1399.json')
        for item in ({'Type': 'Movie', 'ProviderIds': {'Tmdb': '1399'}},
                     {'Type': 'Series', 'ProviderIds': {'Imdb': 'tt1'}},
                     {'Type': 'Series', 'ProviderIds': {'Tmdb': 'abc'}},
                     {'Type': 'Series'}):
            self.assertEqual(server.themerr_theme(item), (None, True))

    def test_themerr_lookup_rejects_bad_youtube_url(self):
        entry = {'youtube_theme_url': 'https://evil.example/watch'}
        with patch.object(server.urllib.request, 'urlopen', return_value=FakeResponse(json.dumps(entry))):
            self.assertEqual(server.themerr_theme({'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}), (None, True))

    def test_themerr_lookup_error_is_transient(self):
        with patch.object(server.urllib.request, 'urlopen', side_effect=urllib.error.URLError('down')):
            self.assertEqual(server.themerr_theme({'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}), (None, False))

    def test_cache_ignores_partial_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = server.ThemeCache(directory=tmp)
            part = Path(tmp) / f'{ITEM}.m4a.part'
            part.write_bytes(b'partial')
            self.assertIsNone(cache.file(ITEM))
            done = Path(tmp) / f'{ITEM}.m4a'
            done.write_bytes(b'full')
            self.assertEqual(cache.file(ITEM), done)

    def test_plex_index_with_missing_file_falls_back_to_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            cached = Path(tmp) / f'{ITEM}.m4a'
            cached.write_bytes(b'themerr-audio')
            server.ThemeHandler.index = {ITEM: Path(tmp) / 'gone.mp3'}
            server.ThemeHandler.cache = StubCache(file=cached)
            bridge = ThreadingHTTPServer(('127.0.0.1', 0), server.ThemeHandler)
            thread = threading.Thread(target=bridge.serve_forever, daemon=True)
            thread.start()
            try:
                item = {'Id': ITEM, 'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}
                with patch.object(server, 'fetch_item', return_value=item):
                    url = f'http://127.0.0.1:{bridge.server_port}/CasaThemes/{ITEM}'
                    with urllib.request.urlopen(urllib.request.Request(url, headers={'X-Emby-Token': 'good'})) as response:
                        self.assertEqual(response.read(), b'themerr-audio')
            finally:
                bridge.shutdown()
                bridge.server_close()
                thread.join()

    def test_warm_queues_only_uncached_series(self):
        existing = {ITEM: Path('/cache/existing.m4a')}
        cache = StubCache()
        cache.file_path = None

        class WarmCache(StubCache):
            def file(self, item):
                return existing.get(item)

        cache = WarmCache()
        series = [
            (ITEM, {'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}),
            ('f' * 32, {'Type': 'Series', 'ProviderIds': {'Tmdb': '1429'}}),
        ]
        with patch.object(server, 'themerr_theme', return_value=('https://www.youtube.com/watch?v=abc123', True)):
            self.assertEqual(server.warm_cache(cache, series), 1)
            self.assertEqual(cache.submitted, [('f' * 32, 'https://www.youtube.com/watch?v=abc123')])

    def test_index_without_plex_db_is_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            jelly_path = root / 'jelly.db'
            jelly = sqlite3.connect(jelly_path)
            jelly.executescript('create table BaseItems(Id,Type); create table BaseItemProviders(ItemId,ProviderId,ProviderValue);')
            jelly.commit()
            jelly.close()
            self.assertEqual(server.build_index(root, jelly_path), {})

    def test_fallback_streams_cached_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            cached = Path(tmp) / f'{ITEM}.m4a'
            cached.write_bytes(b'themerr-audio')
            server.ThemeHandler.index = {}
            server.ThemeHandler.cache = StubCache(file=cached)
            bridge = ThreadingHTTPServer(('127.0.0.1', 0), server.ThemeHandler)
            thread = threading.Thread(target=bridge.serve_forever, daemon=True)
            thread.start()
            try:
                item = {'Id': ITEM, 'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}
                with patch.object(server, 'fetch_item', return_value=item):
                    base = f'http://127.0.0.1:{bridge.server_port}/CasaThemes/{ITEM}'
                    headers = {'X-Emby-Token': 'good'}
                    with urllib.request.urlopen(urllib.request.Request(base + '/available', headers=headers)) as response:
                        self.assertEqual(response.status, 204)
                    with urllib.request.urlopen(urllib.request.Request(base, headers=headers)) as response:
                        self.assertEqual(response.headers['Content-Type'], 'audio/mp4')
                        self.assertEqual(response.read(), b'themerr-audio')
            finally:
                bridge.shutdown()
                bridge.server_close()
                thread.join()

    def test_available_triggers_themerr_download(self):
        server.ThemeHandler.index = {}
        stub = StubCache()
        server.ThemeHandler.cache = stub
        bridge = ThreadingHTTPServer(('127.0.0.1', 0), server.ThemeHandler)
        thread = threading.Thread(target=bridge.serve_forever, daemon=True)
        thread.start()
        try:
            item = {'Id': ITEM, 'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}
            with patch.object(server, 'fetch_item', return_value=item), \
                 patch.object(server, 'themerr_theme', return_value=('https://www.youtube.com/watch?v=abc123', True)):
                url = f'http://127.0.0.1:{bridge.server_port}/CasaThemes/{ITEM}/available'
                with urllib.request.urlopen(urllib.request.Request(url, headers={'X-Emby-Token': 'good'})) as response:
                    self.assertEqual(response.status, 204)
                self.assertEqual(len(stub.submitted), 1)
                self.assertEqual(stub.marked, [])
        finally:
            bridge.shutdown()
            bridge.server_close()
            thread.join()

    def test_available_404_when_no_theme(self):
        server.ThemeHandler.index = {}
        server.ThemeHandler.cache = StubCache(absent=True)
        bridge = ThreadingHTTPServer(('127.0.0.1', 0), server.ThemeHandler)
        thread = threading.Thread(target=bridge.serve_forever, daemon=True)
        thread.start()
        try:
            item = {'Id': ITEM, 'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}
            with patch.object(server, 'fetch_item', return_value=item):
                url = f'http://127.0.0.1:{bridge.server_port}/CasaThemes/{ITEM}/available'
                with self.assertRaises(urllib.error.HTTPError) as denied:
                    urllib.request.urlopen(urllib.request.Request(url, headers={'X-Emby-Token': 'good'}))
                self.assertEqual(denied.exception.code, 404)
        finally:
            bridge.shutdown()
            bridge.server_close()
            thread.join()

    def test_transient_lookup_failure_is_not_marked_absent(self):
        server.ThemeHandler.index = {}
        stub = StubCache()
        server.ThemeHandler.cache = stub
        bridge = ThreadingHTTPServer(('127.0.0.1', 0), server.ThemeHandler)
        thread = threading.Thread(target=bridge.serve_forever, daemon=True)
        thread.start()
        try:
            item = {'Id': ITEM, 'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}
            with patch.object(server, 'fetch_item', return_value=item), \
                 patch.object(server, 'themerr_theme', return_value=(None, False)):
                url = f'http://127.0.0.1:{bridge.server_port}/CasaThemes/{ITEM}/available'
                with self.assertRaises(urllib.error.HTTPError) as denied:
                    urllib.request.urlopen(urllib.request.Request(url, headers={'X-Emby-Token': 'good'}))
                self.assertEqual(denied.exception.code, 404)
                self.assertEqual(stub.marked, [])
        finally:
            bridge.shutdown()
            bridge.server_close()
            thread.join()

    def test_known_absent_is_not_renewed(self):
        server.ThemeHandler.index = {}
        stub = StubCache(absent=True)
        server.ThemeHandler.cache = stub
        bridge = ThreadingHTTPServer(('127.0.0.1', 0), server.ThemeHandler)
        thread = threading.Thread(target=bridge.serve_forever, daemon=True)
        thread.start()
        try:
            item = {'Id': ITEM, 'Type': 'Series', 'ProviderIds': {'Tmdb': '1399'}}
            with patch.object(server, 'fetch_item', return_value=item), \
                 patch.object(server, 'themerr_theme', return_value=('https://www.youtube.com/watch?v=abc123', True)):
                url = f'http://127.0.0.1:{bridge.server_port}/CasaThemes/{ITEM}/available'
                with self.assertRaises(urllib.error.HTTPError) as denied:
                    urllib.request.urlopen(urllib.request.Request(url, headers={'X-Emby-Token': 'good'}))
                self.assertEqual(denied.exception.code, 404)
                self.assertEqual(stub.marked, [])
                self.assertEqual(stub.submitted, [])
        finally:
            bridge.shutdown()
            bridge.server_close()
            thread.join()


if __name__ == '__main__':
    unittest.main()
