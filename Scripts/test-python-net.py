#!/usr/bin/env python3
"""`self.net`, `self.local` and `proxy` of FongMi's newer Python spiders (Runtime/PythonHost/base/spider.py), against a local server.

Runs with build/PythonHost's interpreter (Scripts/build-python-host.sh), whose site-packages has requests.
"""
import gzip
import http.client
import importlib.util
import json
import os
import re
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
PYTHON = ROOT / 'build/PythonHost/python/bin/python3'
if PYTHON.exists() and Path(sys.executable).resolve() != PYTHON.resolve() and not os.environ.get('NET_TEST_ANY_PYTHON'):
    os.execv(str(PYTHON), [str(PYTHON), '-I', __file__, *sys.argv[1:]])
sys.path[:0] = [str(ROOT / 'Runtime/PythonHost'), str(ROOT / 'build/PythonHost/site-packages')]
spec = importlib.util.spec_from_file_location('net_host', ROOT / 'Runtime/PythonHost/host.py')
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)
base = host.base
requests = host.requests

# The shape of 茶杯狐.py (FongMi v1.1.2): no fetch, only self.net.req with its own gzip handling, errors swallowed.
SOURCE = '''import gzip, json, re
from base.spider import Spider as BaseSpider
class Spider(BaseSpider):
    def init(self, extend=''): self.origin = json.loads(extend)['origin']
    def _fetch(self, url):
        try:
            resp = self.net.req(url, {"headers": {"Accept-Encoding": "gzip, deflate"}, "timeout": 8000, "buffer": 3})
        except Exception:
            return ""
        if resp.get("error") or not 200 <= resp.get("code", 0) < 300:
            return ""
        raw = resp.get("content") or b""
        if raw.startswith(b"\\x1f\\x8b") or (resp.get("headers") or {}).get("content-encoding") == "gzip":
            try:
                raw = gzip.decompress(raw)
            except Exception:
                return ""
        return raw.decode("utf-8")
    def categoryContent(self, tid, pg, filter, extend):
        html = self._fetch(self.origin + "/list")
        return {"list": [{"vod_id": i, "vod_name": n} for i, n in re.findall(r'<a href="/v/(\\d+)">([^<]+)</a>', html)]}
    def searchContent(self, key, quick, pg="1"):
        if key == "batch-hold":
            self.net.batch([{"url": self.origin + "/hold"}, {"url": self.origin + "/hold"}])
        return {"list": [{"vod_id": key}]}
'''

# FongMi's newer proxy: `proxyUrl(params)` for the player, answered by `proxy(params)` with net.stream bodies.
PROXY_SOURCE = '''import json, threading
from base.spider import Spider as BaseSpider
class Spider(BaseSpider):
    def init(self, extend=''):
        self.origin = json.loads(extend)['origin']
        self.release = threading.Event()
    def playerContent(self, flag, id, vipFlags):
        if id == "placeholder":
            return {"parse": 0, "url": "http://127.0.0.1:-1/proxy?do=py&u=list",
                    "nested": [["http://127.0.0.1:-1/proxy?u=echo&do=py"],
                               {"deep": "see http://127.0.0.1:-1/proxy?do=py&u=gen end"}],
                    "encoded": "http%3A%2F%2F127.0.0.1%3A-1%2Fproxy%3Fdo%3Dpy%26u%3Dlist",
                    "other": "http://127.0.0.1:-1/proxy?do=bili&aid=1"}
        return {"parse": 0, "url": self.proxyUrl({"u": id})}
    def proxy(self, params):
        kind = params["u"]
        if kind == "gen":
            def chunks():
                with self.net.openStream(self.origin + "/list") as upstream:
                    while (chunk := upstream.read(7)) is not None:
                        yield chunk.upper()
            return [200, "text/plain", self.net.stream(chunks())["stream"]]
        if kind == "manifest":
            return [200, "application/vnd.apple.mpegurl",
                    '#EXTM3U\\n#EXT-X-KEY:METHOD=AES-128,URI="http://127.0.0.1:-1/proxy?do=py&u=key"\\n'
                    'http://127.0.0.1:-1/proxy?u=seg&do=py\\n']
        if kind == "manifest-stream":
            def pieces():
                yield '#EXTM3U\\nhttp://127.0.0.1:-1/pro'
                yield 'xy?do=py&u=seg\\n'
            return [200, "application/vnd.apple.mpegurl", pieces()]
        if kind == "forbidden-hardcoded":
            response = self.net.stream(self.origin + "/forbidden")
            return [200, "video/mp4", response["stream"], response["headers"]]
        if kind == "missing-dict":
            return self.net.stream(self.origin + "/missing")
        if kind == "empty":
            return []
        if kind == "media-forward":
            headers = {"Range": params["range"]} if params.get("range") else {}
            response = self.net.stream(self.origin + "/media", {"headers": headers})
            return [response["code"], response["contentType"], response["stream"], response["headers"]]
        if kind == "media-noext":
            response = self.net.stream(self.origin + "/media-noext")
            return [200, "application/octet-stream", response["stream"], response["headers"]]
        if kind == "hinted":
            return [200, "application/octet-stream", b"playlist-ish"]
        if kind == "slow":
            def slow():
                yield b"first-"
                self.release.wait(30)
                yield b"second"
            return [200, "application/octet-stream", slow()]
        if kind == "release":
            self.release.set()
            return [200, "text/plain", "released"]
        response = self.net.stream(self.origin + "/" + kind, {"timeout": 5000})
        return [response["code"], response["contentType"], response["stream"], response["headers"]]
'''


class NetTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.path = Path(self.folder.name)
        self.release = threading.Event()
        test = self

        class Origin(BaseHTTPRequestHandler):
            def log_message(self, *_): pass

            def answer(self, status, body, headers=()):
                self.send_response(status)
                for key, value in headers:
                    self.send_header(key, value)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                path = urlsplit(self.path).path
                if path == '/list':
                    page = '<a href="/v/1">一</a><a href="/v/2">二</a>'.encode()
                    self.answer(200, gzip.compress(page), [('Content-Type', 'text/html; charset=utf-8'), ('Content-Encoding', 'gzip')])
                elif path == '/hold':
                    test.release.wait(30)
                    self.answer(200, b'ok')
                elif path == '/set':
                    self.answer(200, b'set', [('Set-Cookie', 'sid=abc; Path=/')])
                elif path == '/missing':
                    self.answer(404, b'gone')
                elif path == '/forbidden':
                    self.answer(403, b'nope', [('Content-Type', 'text/html'), ('X-Upstream', 'yes')])
                elif path == '/media':
                    body = b'0123456789' * 10
                    ranged = re.match(r'bytes=(\d+)-(\d*)', self.headers.get('Range', ''))
                    if ranged:
                        first = int(ranged.group(1))
                        last = int(ranged.group(2)) if ranged.group(2) else len(body) - 1
                        self.answer(206, body[first:last + 1],
                                    [('Content-Type', 'video/mp4'), ('Accept-Ranges', 'bytes'),
                                     ('Content-Range', 'bytes %d-%d/%d' % (first, last, len(body)))])
                    else:
                        self.answer(200, body, [('Content-Type', 'video/mp4'), ('Accept-Ranges', 'bytes')])
                elif path in ('/media-noext', '/clip.mp4'):
                    body = b'\x00\x00\x00\x18ftypisom\x00\x00\x00\x00isomiso2' + b'x' * 64
                    self.answer(200, body, [('Content-Type', 'application/octet-stream'), ('X-Media', 'noext')])
                elif path == '/gbk':
                    self.answer(200, '中文'.encode('gbk'), [('Content-Type', 'text/plain; charset=gbk')])
                else:
                    self.echo()

            def do_POST(self):
                self.echo()

            def echo(self):
                length = int(self.headers.get('Content-Length') or 0)
                body = self.rfile.read(length).decode() if length else ''
                value = {'method': self.command, 'path': self.path, 'type': self.headers.get('Content-Type'),
                         'cookie': self.headers.get('Cookie'), 'body': body}
                self.answer(200, json.dumps(value).encode(), [('Content-Type', 'application/json'), ('X-Many', 'a'), ('X-Many', 'b')])

        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Origin)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.origin = 'http://127.0.0.1:%d' % self.server.server_address[1]
        self.spider = base.Spider()

    def tearDown(self):
        self.release.set()
        for slot in tuple(host._slots.values()):
            if slot.session:
                slot.session.close()
        host._slots.clear()
        self.spider.net.close()
        self.server.shutdown(); self.server.server_close()
        self.folder.cleanup()

    def request(self, ident, params, timeout=60, source=SOURCE):
        entry = self.path / ('entry.py' if source is SOURCE else 'proxy_entry.py')
        entry.write_text(source)
        return {'request': ident, 'session': str(entry), 'script': str(entry), 'sourceDirectory': str(self.path),
                'cache': str(self.path / 'cache'), 'profile': str(self.path / 'profile'), 'api': entry.as_uri(),
                'ext': json.dumps({'origin': self.origin}), 'timeoutSeconds': timeout, 'params': params}

    def call(self, ident, params, source=SOURCE):
        answer = json.loads(host.handle(json.dumps(self.request(ident, params, source=source))))
        return json.loads(answer['result']) if 'result' in answer else answer

    def test_a_fongmi_spider_lists_a_gzipped_page(self):
        result = self.call('r1', {'t': '1', 'pg': '1'})
        self.assertEqual(result['list'], [{'vod_id': '1', 'vod_name': '一'}, {'vod_id': '2', 'vod_name': '二'}])

    def test_req_answers_with_code_headers_and_content(self):
        response = self.spider.net.req(self.origin + '/list', {'buffer': 3})
        self.assertEqual(response['code'], 200)
        self.assertEqual(response['content'].decode(), '<a href="/v/1">一</a><a href="/v/2">二</a>')
        self.assertNotIn('content-encoding', response['headers'])  # already undone
        echo = self.spider.net.req(self.origin + '/echo')
        self.assertEqual(echo['headers']['x-many'], ['a', 'b'])
        self.assertEqual(json.loads(echo['content'])['method'], 'GET')
        self.assertEqual(self.spider.net.req(self.origin + '/gbk')['content'], '中文')
        self.assertEqual(self.spider.net.req(self.origin + '/missing')['code'], 404)
        self.assertEqual(self.spider.net.req(self.origin + '/echo', {'buffer': 2})['content'][:4], 'eyJt')
        self.assertIsInstance(self.spider.net.req(self.origin + '/echo', {'buffer': 1})['content'], list)

    def test_req_reports_failures_instead_of_raising(self):
        self.server.shutdown(); self.server.server_close()
        response = self.spider.net.req(self.origin + '/echo', {'timeout': 2000})
        self.assertEqual((response['code'], response['content']), ('', ''))
        self.assertIn('Network request failed', response['error'])
        self.assertIn('Invalid request options', self.spider.net.req(self.origin, {'buffer': 7})['error'])
        self.assertIn('Invalid request options', self.spider.net.req(self.origin, {'method': 'GET', 'data': {'a': 1}})['error'])

    def test_bodies_and_params(self):
        net = self.spider.net
        sent = json.loads(net.req(self.origin + '/echo', {'method': 'post', 'data': {'a': 1}})['content'])
        self.assertEqual((sent['method'], sent['type'], sent['body']), ('POST', 'application/json; charset=utf-8', '{"a":1}'))
        sent = json.loads(net.req(self.origin + '/echo', {'method': 'post', 'postType': 'form', 'data': {'a': 'x y'}})['content'])
        self.assertEqual((sent['type'], sent['body']), ('application/x-www-form-urlencoded', 'a=x+y'))
        sent = json.loads(net.req(self.origin + '/echo', {'method': 'post', 'body': 'raw', 'headers': {'Content-Type': 'text/plain'}})['content'])
        self.assertEqual((sent['type'], sent['body']), ('text/plain', 'raw'))
        sent = net.json(self.origin + '/echo', {'params': {'q': '庆', 'n': [1, 2]}})
        self.assertEqual(sent['path'], '/echo?q=%E5%BA%86&n=1&n=2')
        with self.assertRaises(RuntimeError):
            net.json(self.origin + '/missing')

    def test_batch_and_map_keep_order(self):
        answers = self.spider.net.batch([{'url': self.origin + '/echo?n=%d' % n} for n in range(6)], 3)
        self.assertEqual([json.loads(a['content'])['path'] for a in answers], ['/echo?n=%d' % n for n in range(6)])
        self.assertEqual(self.spider.net.map([3, 1, 2], lambda item, index: item * 10 + index), [30, 11, 22])

    def test_cookies_stay_only_in_sessions(self):
        net = self.spider.net
        net.req(self.origin + '/set')
        self.assertIsNone(json.loads(net.req(self.origin + '/echo')['content'])['cookie'])
        with net.session() as session:
            session.req(self.origin + '/set')
            self.assertEqual(json.loads(session.req(self.origin + '/echo')['content'])['cookie'], 'sid=abc')
        net.setCookie(self.origin, 'token=1')
        self.assertEqual(net.getCookie(self.origin + '/'), 'token=1')
        self.assertEqual(json.loads(net.req(self.origin + '/echo', {'cookie': True})['content'])['cookie'], 'token=1')

    def test_local_link_and_page(self):
        runtime = base._Runtime()
        runtime.cache_file = str(self.path / 'cache.json')
        self.spider._tvbox_runtime = runtime
        self.spider.local.set('k', {'a': [1]})
        again = base.Spider()
        again._tvbox_runtime = runtime
        self.assertEqual(again.local.get('k'), {'a': [1]})
        again.local.delete('k')
        self.assertEqual(self.spider.local.get('k', 'none'), 'none')
        self.assertEqual(base.Spider.link('张三', {'id': '张三'}), '[a=cr:{"id":"张三"}/]张三[/a]')
        self.assertEqual(base.Spider.page(list(range(10)), 3, 4), {'list': [8, 9], 'page': 3, 'pagecount': 3, 'limit': 4, 'total': 10})

    def test_cancel_ends_a_batch_wait(self):
        result, done = {}, threading.Event()
        def run():
            result.update(json.loads(host.handle(json.dumps(self.request('r1', {'wd': 'batch-hold'})))))
            done.set()
        threading.Thread(target=run, daemon=True).start()
        time.sleep(.3)
        host.handle(json.dumps({'command': 'cancel', 'request': 'r1'}))
        self.assertTrue(done.wait(2), 'the batch kept its source busy')
        self.assertEqual(result.get('errorCode'), 'request_cancelled', result)


    def test_new_style_proxy_passes_streams_on(self):
        page = '<a href="/v/1">一</a><a href="/v/2">二</a>'.encode()
        url = self.call('p1', {'play': 'list'}, PROXY_SOURCE)['url']
        self.assertIn('/py-proxy?do=py&u=list', url)
        answer = requests.get(url, timeout=10)
        self.assertEqual((answer.status_code, answer.content), (200, page))  # gzip undone once, not passed on as gzip
        self.assertEqual(answer.headers['Content-Type'], 'text/html; charset=utf-8')
        self.assertEqual(requests.get(self.call('p2', {'play': 'missing'}, PROXY_SOURCE)['url'], timeout=10).status_code, 404)
        echo = requests.get(self.call('p3', {'play': 'echo'}, PROXY_SOURCE)['url'], timeout=10)
        self.assertEqual(echo.raw.headers.getlist('X-Many'), ['a', 'b'])
        self.assertEqual(requests.get(self.call('p4', {'play': 'gen'}, PROXY_SOURCE)['url'], timeout=10).content, page.upper())
        with self.assertRaises(ValueError):
            self.spider.proxyUrl({'do': 'x'})
        self.assertEqual(self.spider.localProxy({}), [404, 'text/plain', ''])

    def proxy_url(self, kind):
        return self.call('px-' + kind, {'play': kind}, PROXY_SOURCE)['url']

    def test_placeholder_proxy_addresses_are_rebound(self):
        result = self.call('ph', {'play': 'placeholder'}, PROXY_SOURCE)
        self.assertRegex(result['url'], r'^http://127\.0\.0\.1:\d+/py-proxy\?do=py&u=list$')
        self.assertRegex(result['nested'][0][0], r'^http://127\.0\.0\.1:\d+/py-proxy\?do=py&u=echo$')
        self.assertIn('/py-proxy?do=py&u=gen end', result['nested'][1]['deep'])
        self.assertIn('%2Fpy-proxy%3Fdo%3Dpy', result['encoded'])
        self.assertNotIn('-1', result['encoded'])
        # Another plugin's placeholder is not this host's to rebind.
        self.assertEqual(result['other'], 'http://127.0.0.1:-1/proxy?do=bili&aid=1')
        self.assertEqual(host.bind_values({'a': ('http://127.0.0.1:-1/proxy?do=py&x=1',)}, 'http://h/py-proxy?do=py'),
                         {'a': ['http://h/py-proxy?do=py&x=1']})

    def test_proxy_manifest_addresses_are_rebound(self):
        for kind in ('manifest', 'manifest-stream'):
            answer = requests.get(self.proxy_url(kind), timeout=10)
            self.assertEqual(answer.status_code, 200, kind)
            self.assertEqual(answer.headers['Content-Type'], 'application/vnd.apple.mpegurl', kind)
            self.assertNotIn('127.0.0.1:-1', answer.text, kind)
            self.assertIn('/py-proxy?do=py&u=seg', answer.text, kind)
            self.assertEqual(int(answer.headers['Content-Length']), len(answer.content), kind)
        self.assertIn('/py-proxy?do=py&u=key', requests.get(self.proxy_url('manifest'), timeout=10).text)

    def test_proxy_keeps_upstream_error_status_and_headers(self):
        # The spider labelled its answer 200 video/mp4; upstream said 403, and 403 is what is served.
        answer = requests.get(self.proxy_url('forbidden-hardcoded'), timeout=10)
        self.assertEqual((answer.status_code, answer.content), (403, b'nope'))
        self.assertEqual(answer.headers['X-Upstream'], 'yes')
        self.assertTrue(answer.headers['Content-Type'].startswith('text/html'), answer.headers)
        answer = requests.get(self.proxy_url('missing-dict'), timeout=10)  # a net.stream dict as the answer
        self.assertEqual((answer.status_code, answer.content), (404, b'gone'))
        self.assertEqual(requests.get(self.proxy_url('empty'), timeout=10).status_code, 404)

    def test_proxy_streams_without_serializing_other_requests(self):
        url = urlsplit(self.proxy_url('slow'))
        connection = http.client.HTTPConnection(url.hostname, url.port, timeout=10)
        connection.request('GET', url.path + '?' + url.query)
        answer = connection.getresponse()
        self.assertEqual(answer.status, 200)
        # The first chunk arrives while the generator is still blocked: nothing is buffered whole,
        # and no lock is held over the stream, so another proxy request answers meanwhile.
        self.assertEqual(answer.read(6), b'first-')
        self.assertEqual(requests.get(self.proxy_url('list'), timeout=10).status_code, 200)
        self.assertEqual(requests.get(self.proxy_url('release'), timeout=10).text, 'released')
        self.assertEqual(answer.read(), b'second')
        connection.close()

    def test_proxy_ranges_slice_streams_and_forward_to_the_spider(self):
        media = self.proxy_url('media')
        answer = requests.get(media, headers={'Range': 'bytes=10-19'}, timeout=10)
        self.assertEqual((answer.status_code, answer.content), (206, b'0123456789'))
        self.assertEqual(answer.headers['Content-Range'], 'bytes 10-19/100')
        self.assertEqual(answer.headers['Accept-Ranges'], 'bytes')
        answer = requests.get(media, headers={'Range': 'bytes=-5'}, timeout=10)
        self.assertEqual((answer.status_code, answer.content), (206, b'56789'))
        self.assertEqual(answer.headers['Content-Range'], 'bytes 95-99/100')
        answer = requests.get(media, headers={'Range': 'bytes=200-'}, timeout=10)
        self.assertEqual(answer.status_code, 416)
        self.assertEqual(answer.headers['Content-Range'], 'bytes */100')
        # A spider that forwards params['range'] upstream gets its 206 passed through, not re-sliced.
        answer = requests.get(self.proxy_url('media-forward'), headers={'Range': 'bytes=10-19'}, timeout=10)
        self.assertEqual((answer.status_code, answer.content), (206, b'0123456789'))
        self.assertEqual(answer.headers['Content-Range'], 'bytes 10-19/100')
        answer = requests.head(media, timeout=10)
        self.assertEqual((answer.status_code, answer.headers['Content-Length'], answer.content), (200, '100', b''))
        self.assertEqual(answer.headers['Content-Type'], 'video/mp4')

    def test_proxy_mime_hint_and_sniffing(self):
        # Extensionless media labelled octet-stream: the ftyp box says what it is.
        answer = requests.get(self.proxy_url('media-noext'), timeout=10)
        self.assertEqual(answer.headers['Content-Type'], 'video/mp4')
        self.assertEqual(answer.headers['X-Media'], 'noext')
        self.assertIn(b'ftypisom', answer.content)
        # An explicit type hint in the proxy parameters wins over a generic label.
        answer = requests.get(self.proxy_url('hinted') + '&type=m3u8', timeout=10)
        self.assertEqual(answer.headers['Content-Type'], 'application/vnd.apple.mpegurl')
        # net.stream/openStream hint from the address when upstream labels generically.
        streamed = self.spider.net.stream(self.origin + '/clip.mp4')
        self.assertEqual(streamed['contentType'], 'video/mp4')
        streamed['stream'].close()
        with self.spider.net.openStream(self.origin + '/clip.mp4') as stream:
            self.assertEqual(stream.contentType, 'video/mp4')
        self.assertEqual(host._sniff_mime(b'\x1a\x45\xdf\xa3' + b'x' * 32), 'video/x-matroska')
        self.assertEqual(host._sniff_mime(b'#EXTM3U\n'), 'application/vnd.apple.mpegurl')
        self.assertEqual(host._param_mime_hint({'format': 'mkv'}), 'video/x-matroska')

    def test_open_stream_reads_chunks(self):
        with self.spider.net.openStream(self.origin + '/list', {'headers': {'Accept-Encoding': 'gzip'}}) as stream:
            self.assertEqual((stream.code, stream.contentType), (200, 'text/html; charset=utf-8'))
            self.assertNotIn('content-encoding', stream.headers)
            self.assertEqual(b''.join(iter(lambda: stream.read(5), None)).decode(), '<a href="/v/1">一</a><a href="/v/2">二</a>')
        with self.assertRaises(TypeError):
            self.spider.net.stream([b'a'], {'timeout': 1})

    def test_cached_loads_once_per_ttl(self):
        net, loads = base.Net(folder=str(self.path)), []
        def loader():
            loads.append(1)
            return {'n': len(loads)}
        self.assertEqual(net.cached('k', {'ttl': 60000}, loader), {'n': 1})
        self.assertEqual(net.cached('k', {'ttl': 60000}, loader), {'n': 1})
        self.assertEqual(net.cachedText('k', {'ttl': 60000}, loader), '{"n":1}')
        self.assertEqual(net.cached('k', {'ttl': 0}, loader), {'n': 2})  # ttl 0 always loads
        time.sleep(.06)
        self.assertEqual(net.cached('k', {'ttl': 50}, loader), {'n': 1})  # stale: the old value now, a new one loads
        for _ in range(50):
            if net.peek('k') == {'n': 3}:
                break
            time.sleep(.02)
        self.assertEqual(net.peek('k'), {'n': 3})
        time.sleep(.06)
        self.assertEqual(net.cached('k', {'ttl': 50, 'stale': False}, loader), {'n': 4})
        with self.assertRaises(ZeroDivisionError):
            net.cached('bad', {'ttl': 1000}, lambda: 1 / 0)
        self.assertIsNone(net.peek('bad'))
        with self.assertRaises(ValueError):
            net.cached('k', {'ttl': 1, 'other': 1}, loader)
        net.clearCache('k')
        self.assertIsNone(net.peek('k'))

    def test_cached_merges_loads_persists_and_refreshes(self):
        net, started, release = base.Net(folder=str(self.path)), threading.Event(), threading.Event()
        calls = []
        def slow():
            calls.append(1)
            started.set()
            release.wait(5)
            return 'v'
        results = []
        threads = [threading.Thread(target=lambda: results.append(net.cached('s', {'ttl': 60000}, slow))) for _ in range(3)]
        for thread in threads:
            thread.start()
        started.wait(5)
        release.set()
        for thread in threads:
            thread.join(5)
        self.assertEqual((results, len(calls)), (['v'] * 3, 1))
        net.cached('p', {'ttl': 60000, 'persist': True}, lambda: [1, '二'])
        self.assertEqual(base.Net(folder=str(self.path)).peek('p'), [1, '二'])  # the next launch
        self.assertEqual(base.Net(folder=str(self.path)).cached('p', {'ttl': 60000, 'persist': True}, lambda: 'new'), [1, '二'])
        with self.assertRaises(ValueError):
            net.session().cached('p', {'ttl': 1, 'persist': True}, lambda: 1)
        net.refresh('r', {'ttl': 60000}, lambda: 'later')
        for _ in range(50):
            if net.peek('r'):
                break
            time.sleep(.02)
        self.assertEqual(net.peek('r'), 'later')
        net.clearCache()
        self.assertIsNone(base.Net(folder=str(self.path)).peek('p'))

    def test_download_saves_whole_files_only(self):
        net = base.Net(folder=str(self.path))
        net.download(self.origin + '/list', 'files/a.html')
        self.assertEqual((self.path / 'files/a.html').read_text(), '<a href="/v/1">一</a><a href="/v/2">二</a>')
        with self.assertRaises(ValueError):
            net.download(self.origin + '/list', 'files/b.html', {'maxBytes': 4})
        with self.assertRaises(RuntimeError):
            net.download(self.origin + '/missing', str(self.path / 'files/c.html'))
        self.assertEqual(sorted(p.name for p in (self.path / 'files').iterdir()), ['a.html'])

    def test_js_and_dialog_say_they_are_unsupported(self):
        with self.assertRaisesRegex(RuntimeError, 'JavaScript'):
            self.spider.js.eval('1 + 1')
        with self.assertRaisesRegex(RuntimeError, 'Dialog'):
            self.spider.dialog({'title': 'x'})


if __name__ == '__main__':
    unittest.main(verbosity=2)
