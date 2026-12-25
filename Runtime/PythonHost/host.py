"""Run TVBox Python spiders with the same file protocol as ScriptHost/host.mjs.

macOS runs one sandboxed process per source: `host.py --serve request.json` loads the spider, writes
`ready.json`, then reads one JSON command per stdin line and writes `responses/<id>.json`. Without
`--serve` it answers `params` once on stdout. iOS and tvOS embed the interpreter and import this module
instead: `handle(json)` answers one request for any of the app's Python sources (ApplePython.c).
Spider `localProxy` responses are served from a loopback HTTP server for playback, streamed as they
arrive with their status and headers kept; placeholder proxy addresses in results and playlists are
rebound to that server's real address.
"""
import inspect
import json
import os
import re
import sys
import threading
import traceback
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from urllib.parse import parse_qsl, quote, urljoin, urlsplit

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.join(HERE, 'site-packages')]
try:
    import certifi
    os.environ.setdefault('SSL_CERT_FILE', certifi.where())
except ImportError:
    pass

import requests
import urllib3
from base import spider as base

urllib3.disable_warnings()


def log(*values):
    print(*values, file=sys.stderr, flush=True)


def write_json(path, value):
    with open(path + '.tmp', 'w', encoding='utf-8') as stream:
        json.dump(value, stream, ensure_ascii=False)
    os.replace(path + '.tmp', path)


class RemoteFailure(Exception):
    def __init__(self, host, status, message):
        super().__init__(message)
        self.host, self.status = host, status


# The last upstream failure, so an empty spider result can explain itself. A process that serves one
# source keeps it process-wide (spiders fetch on their own threads too); an embedded interpreter
# serves many sources at once, so there each request thread keeps its own.
last_failure = None
_thread = threading.local()
_shared = True
_send = requests.Session.send


def record_failure(failure):
    global last_failure
    if _shared:
        last_failure = failure
    else:
        _thread.failure = failure


def recorded_failure():
    return last_failure if _shared else getattr(_thread, 'failure', None)


def send(session, prepared, **options):
    """Record the last upstream failure, and bound waits."""
    host = urlsplit(prepared.url).netloc
    if options.get('timeout') is None:
        options['timeout'] = 20
    try:
        response = _send(session, prepared, **options)
    except requests.RequestException as error:
        record_failure(RemoteFailure(host, 0, f'Network request failed: {error}'))
        log('PY_HTTP_FAILED', host, error)
        raise
    log('PY_HTTP', host + urlsplit(prepared.url).path, response.status_code)
    if response.status_code >= 400:
        record_failure(RemoteFailure(host, response.status_code, f'The source {host} returned HTTP {response.status_code}'))
    elif (failure := recorded_failure()) and failure.host == host:
        record_failure(None)
    return response


requests.Session.send = send


def envelope(error):
    log(''.join(traceback.format_exception(error)))
    if isinstance(error, requests.RequestException) and recorded_failure():
        error = recorded_failure()
    if isinstance(error, RemoteFailure):
        return {'error': str(error), 'errorCode': 'source_http' if error.status else 'source_network', 'host': error.host, 'status': error.status}
    return {'error': f'{type(error).__name__}: {error}', 'errorCode': 'script_error'}


def load_source(name, path):
    loader = SourceFileLoader(name, path)
    module = module_from_spec(spec_from_loader(name, loader))
    sys.modules[name] = module
    loader.exec_module(module)
    return module


_RANGE = re.compile(r'bytes=(\d*)-(\d*)$')
_CHUNK = 64 * 1024
_MANIFEST_CAP = 16 * 1024 * 1024  # a playlist is buffered whole so its proxy addresses can be rebound
_CACHE_CAP = 512 * 1024 * 1024

# TVBox spiders hardcode the placeholder proxy address `http://127.0.0.1:-1/proxy?do=py&…` (the host is
# meant to substitute its real port) instead of calling getProxyUrl(). Rebind it to this session's actual
# proxy address wherever it appears: play/detail results, nested values, and playlist text. Other `do=`
# values (bili, m3u8, …) belong to other plugins and are left alone.
_PLACEHOLDER = re.compile(r'(?:https?:)?//127\.0\.0\.1:-1/proxy\?do=py(?=$|[^A-Za-z0-9_-])', re.I)
_PLACEHOLDER_LATE = re.compile(r'(?:https?:)?//127\.0\.0\.1:-1/proxy\?(?P<params>[^\s"\'<>$#]*?)&do=py(?=$|[^A-Za-z0-9_-])', re.I)
_PLACEHOLDER_ENCODED = re.compile(r'https?%3A%2F%2F127\.0\.0\.1%3A-1%2Fproxy%3Fdo%3Dpy(?=$|[^A-Za-z0-9_-])', re.I)


def bind_text(text, proxy_url):
    """Rebind placeholder proxy addresses in `text` to the session's real proxy address."""
    if '127.0.0.1' not in text:
        return text
    text = _PLACEHOLDER.sub(proxy_url, text)
    text = _PLACEHOLDER_LATE.sub(lambda match: proxy_url + '&' + match.group('params'), text)
    return _PLACEHOLDER_ENCODED.sub(quote(proxy_url, safe=''), text)


def bind_values(value, proxy_url):
    """`bind_text` over a spider result: nested dicts (keys too), lists, tuples, sets and strings."""
    if isinstance(value, str):
        return bind_text(value, proxy_url)
    if isinstance(value, dict):
        return {bind_text(key, proxy_url) if isinstance(key, str) else key: bind_values(item, proxy_url)
                for key, item in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [bind_values(item, proxy_url) for item in value]
    return value


_MIME_BY_EXT = {
    'mp4': 'video/mp4', 'm4v': 'video/mp4', 'mov': 'video/quicktime', 'mkv': 'video/x-matroska',
    'webm': 'video/webm', 'ts': 'video/mp2t', 'm2ts': 'video/mp2t', 'mts': 'video/mp2t',
    'm3u8': 'application/vnd.apple.mpegurl', 'mpd': 'application/dash+xml',
    'mp3': 'audio/mpeg', 'm4a': 'audio/mp4', 'aac': 'audio/aac', 'flac': 'audio/flac',
    'wav': 'audio/wav', 'ogg': 'audio/ogg', 'ogv': 'video/ogg', 'avi': 'video/x-msvideo',
    'flv': 'video/x-flv', 'wmv': 'video/x-ms-wmv', 'rmvb': 'application/vnd.rn-realmedia-vbr',
    'vtt': 'text/vtt', 'srt': 'text/plain', 'ass': 'text/plain', 'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg', 'png': 'image/png', 'gif': 'image/gif', 'webp': 'image/webp',
    'pdf': 'application/pdf', 'json': 'application/json',
}
_GENERIC_MIME = {'', 'application/octet-stream', 'binary/octet-stream', 'application/x-download',
                 'application/unknown', '*/*'}
_MANIFEST_MIME = {'application/vnd.apple.mpegurl', 'application/x-mpegurl', 'audio/mpegurl',
                  'application/dash+xml'}


def _mime_base(mime):
    return str(mime or '').split(';', 1)[0].strip().lower()


def _meaningful_mime(mime):
    base = _mime_base(mime)
    return base not in _GENERIC_MIME and '/' in base


def _weak_mime(mime):
    # A generic or text/plain label on media is a guess by whoever sent it; a hint or the bytes win.
    return not _meaningful_mime(mime) or _mime_base(mime) == 'text/plain'


def _mime_of_name(name):
    """The MIME type a file name or URL's extension implies, or None. Extensionless proxy addresses
    (a spider's own `http://127.0.0.1:<port>/s/<id>`) get nothing here; sniffing covers those."""
    path = urlsplit(str(name)).path if '://' in str(name) else str(name).split('?', 1)[0].split('#', 1)[0]
    extension = path.rsplit('.', 1)[-1].lower() if '.' in path.rsplit('/', 1)[-1] else ''
    return _MIME_BY_EXT.get(extension)


def _param_mime_hint(params):
    """An explicit type hint in the proxy parameters (`type=mp4`, `format=video/mp4`, `url=….m3u8`)."""
    for key in ('mime', 'contentType', 'content_type', 'format'):
        value = str(params.get(key) or '').strip()
        if '/' in value and _meaningful_mime(value):
            return value
        if value.lower() in _MIME_BY_EXT:
            return _MIME_BY_EXT[value.lower()]
    for key in ('type', 'ext', 'extension'):
        value = str(params.get(key) or '').strip().lstrip('.').lower()
        if value in _MIME_BY_EXT:
            return _MIME_BY_EXT[value]
    for key in ('url', 'src', 'file', 'name', 'path'):
        mime = _mime_of_name(params.get(key) or '')
        if mime:
            return mime
    return None


def _sniff_mime(head):
    """The container the first bytes announce, for extensionless media a spider labelled generically."""
    if head.lstrip(b'\xef\xbb\xbf \t\r\n').startswith(b'#EXTM3U'):
        return 'application/vnd.apple.mpegurl'
    if len(head) >= 12 and head[4:8] == b'ftyp':
        brand = head[8:12]
        if brand[:2] == b'qt':
            return 'video/quicktime'
        return 'audio/mp4' if brand[:3] in (b'M4A', b'M4B') else 'video/mp4'
    if head.startswith(b'\x1a\x45\xdf\xa3'):
        return 'video/x-matroska'
    if head.startswith(b'FLV'):
        return 'video/x-flv'
    if len(head) >= 377 and head[0] == 0x47 and head[188] == 0x47 and head[376] == 0x47:
        return 'video/mp2t'
    if head.startswith(b'ID3') or head[:2] in (b'\xff\xfb', b'\xff\xf3', b'\xff\xf2'):
        return 'audio/mpeg'
    if head.startswith(b'OggS'):
        return 'audio/ogg'
    if head.startswith(b'fLaC'):
        return 'audio/flac'
    if len(head) >= 12 and head[:4] == b'RIFF':
        return {'WEBP': 'image/webp', 'WAVE': 'audio/wav', 'AVI ': 'video/x-msvideo'}.get(head[8:12].decode('latin1'))
    if head.startswith(b'\x89PNG'):
        return 'image/png'
    if head.startswith(b'\xff\xd8\xff'):
        return 'image/jpeg'
    if head.startswith((b'GIF87a', b'GIF89a')):
        return 'image/gif'
    if head.startswith(b'%PDF'):
        return 'application/pdf'
    return None


def _chunk_bytes(chunk):
    if isinstance(chunk, str):
        return chunk.encode('utf-8')
    if isinstance(chunk, (bytearray, memoryview)):
        return bytes(chunk)
    if isinstance(chunk, (list, tuple)):  # a byte list, as net.req buffer:1 answers
        return bytes(chunk)
    return chunk if isinstance(chunk, bytes) else str(chunk).encode('utf-8')


def _body_iterator(body):
    """A byte iterator over a streaming body (an upstream response, a stream, a generator, a file),
    plus its close. The body is read as the player reads, never buffered whole."""
    close = getattr(body, 'close', None)
    if isinstance(body, requests.Response):
        iterator = (_chunk_bytes(chunk) for chunk in body.iter_content(_CHUNK) if chunk)
    elif hasattr(body, 'read'):
        def read_chunks():
            while True:
                chunk = body.read(_CHUNK)
                if not chunk:
                    return
                yield _chunk_bytes(chunk)
        iterator = read_chunks()
    else:
        iterator = (_chunk_bytes(chunk) for chunk in body if chunk not in (None, b'', ''))
    return iterator, close if callable(close) else getattr(iterator, 'close', None)


def _could_sniff(head):
    """Whether more first bytes could still change `_sniff_mime`'s answer. A stream whose first
    chunk already settles it (or never will) is not held back gathering bytes to sniff."""
    if len(head) >= 384:
        return False
    if head and head[0] == 0x47:
        return len(head) < 377  # a transport stream is confirmed at bytes 188 and 376
    stripped = head.lstrip(b'\xef\xbb\xbf \t\r\n')
    if stripped.startswith(b'#') or b'#EXTM3U'.startswith(stripped):
        return len(head) < 16
    if len(head) >= 12:
        return False
    signatures = (b'\x1a\x45\xdf\xa3', b'FLV', b'ID3', b'OggS', b'fLaC', b'\x89PNG',
                  b'\xff\xd8\xff', b'GIF87a', b'GIF89a', b'%PDF', b'RIFF')
    return (any(signature.startswith(head) for signature in signatures)
            or len(head) <= 4 or b'ftyp'.startswith(head[4:]))


def _peek(iterator):
    """The first bytes of a stream (for sniffing), with an iterator that replays them."""
    head, chunks = b'', []
    for chunk in iterator:
        chunks.append(chunk)
        head += chunk
        if not _could_sniff(head):
            break
    def replay():
        yield from chunks
        yield from iterator
    return head, replay()


def _buffer_upto(iterator, cap):
    """(bytes, rest): the whole body if it fits in `cap`, else the first `cap` bytes and the rest."""
    data = b''
    for chunk in iterator:
        data += chunk
        if len(data) > cap:
            def rest(first=data):
                yield first
                yield from iterator
            return None, rest()
    return data, None


def _slice_chunks(iterator, first, length):
    """`length` bytes of a stream starting at `first`, discarding what precedes them."""
    skip, left = first, length
    try:
        for chunk in iterator:
            if skip:
                if len(chunk) <= skip:
                    skip -= len(chunk)
                    continue
                chunk, skip = chunk[skip:], 0
            if len(chunk) > left:
                chunk = chunk[:left]
            if chunk:
                yield chunk
            left -= len(chunk)
            if left <= 0:
                return
    finally:
        close = getattr(iterator, 'close', None)
        if callable(close):
            close()


class _ProxyResponse:
    """One localProxy answer ready to serve: a status, MIME type and headers, and either buffered
    bytes (small or already in memory; range requests slice them) or a byte iterator streamed as
    it arrives. `length` is the body's byte count when known."""

    __slots__ = ('status', 'mime', 'headers', 'buffered', 'iterator', 'length', '_close')

    def __init__(self, status, mime, headers, buffered=None, iterator=None, length=None, close=None):
        self.status, self.mime, self.headers = status, mime, headers
        self.buffered, self.iterator, self._close = buffered, iterator, close
        self.length = len(buffered) if buffered is not None else length

    def chunks(self):
        if self.buffered is not None:
            if self.buffered:
                yield self.buffered
        elif self.iterator is not None:
            yield from self.iterator

    def close(self):
        close, self._close = self._close, None
        if close:
            try:
                close()
            except Exception:
                pass


_HOP_HEADERS = {'connection', 'keep-alive', 'proxy-connection', 'te', 'trailer', 'transfer-encoding',
                'upgrade', 'content-length', 'content-type', 'accept-ranges'}
_HEADER_NAME = re.compile(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$")


def _clean_headers(headers, proxy_url):
    """Headers safe to pass on: no hop-by-hop or framing ones (the handler frames the body itself),
    no line breaks, placeholder proxy addresses rebound (a redirect's Location). Repeated headers
    keep their list, as net.stream answers them."""
    cleaned = {}
    items = headers.items() if isinstance(headers, dict) else headers if isinstance(headers, (list, tuple)) else []
    for key, value in items:
        name = str(key).strip()
        if not _HEADER_NAME.match(name) or name.lower() in _HOP_HEADERS:
            continue
        values = [bind_text(str(item), proxy_url).replace('\r', ' ').replace('\n', ' ')
                  for item in (value if isinstance(value, (list, tuple)) else [value])]
        cleaned[name] = values if isinstance(value, (list, tuple)) else values[0]
    return cleaned


def _header_value(headers, name):
    for key, value in headers.items():
        if key.lower() == name:
            return value[0] if isinstance(value, list) and value else value
    return None


class ProxyHandler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    session = None  # set on each source's subclass

    def do_GET(self):
        self.answer(True)

    def do_HEAD(self):
        self.answer(False)

    def answer(self, include_body):
        session = self.session
        try:
            with open(os.path.join(session.cache, 'proxy-active'), 'w'):
                pass
            # No lock is held while the spider answers or the body streams: one slow or large media
            # response must not serialize every other proxy request behind it. Only the one-entry
            # buffered cache below is locked, and only to read or store it.
            response = session.cached(self.path)
            if response is None:
                response = session.proxy_response(self.path, self.headers.get('Range', '').strip())
                if response.status == 200 and response.buffered is not None and len(response.buffered) <= _CACHE_CAP:
                    # AVPlayer reads progressive media in byte ranges, starting with `bytes=0-1`.
                    # Keep the last complete buffered response so each range does not make the
                    # spider fetch the file again. Streamed bodies are not kept: ranges re-ask.
                    session.store_cache(self.path, response)
        except Exception as error:
            log('PY_PROXY_FAILED', ''.join(traceback.format_exception(error)))
            response = _ProxyResponse(502, 'text/plain', {}, buffered=str(error).encode())
        status, headers, length, iterator = response.status, dict(response.headers), response.length, None
        extra = {}
        # A range slices a complete (200) body. A 206 the spider or upstream already sliced, and an
        # error status, pass through as they are.
        match = _RANGE.match(self.headers.get('Range', '').strip()) if status == 200 else None
        if match and (match.group(1) or match.group(2)):
            total = length
            if match.group(1):
                first = int(match.group(1))
                last = int(match.group(2)) if match.group(2) else (total - 1 if total is not None else None)
            elif total is not None:
                first, last = max(0, total - int(match.group(2))), total - 1
            else:
                first = last = None  # a suffix range needs the total; answer the whole body instead
            if first is not None and total is not None and (first >= total or (last is not None and first > last)):
                status, length, extra = 416, 0, {'Content-Range': f'bytes */{total}'}
                response.close()
                iterator = iter(())
            elif first is not None:
                if total is not None:
                    last = min(last, total - 1)
                status = 206
                extra['Content-Range'] = f'bytes {first}-{last if last is not None else ""}/{total if total is not None else "*"}'
                length = last - first + 1 if last is not None else None
                if response.buffered is not None:
                    data = response.buffered[first:last + 1 if last is not None else None]
                    length, iterator = len(data), iter((data,) if data else ())
                else:
                    iterator = _slice_chunks(response.chunks(), first, length if length is not None else 1 << 62)
        if status in (200, 206):
            extra['Accept-Ranges'] = 'bytes'
        if status != 206:
            headers = {key: value for key, value in headers.items() if key.lower() != 'content-range'}
        if status in (204, 304):
            length = 0
        chunked = length is None and status not in (204, 304)
        try:
            self.send_response(status)
            for key, value in headers.items():
                for item in value if isinstance(value, list) else [value]:
                    self.send_header(key, str(item))
            for key, value in extra.items():
                self.send_header(key, value)
            self.send_header('Content-Type', response.mime)
            if chunked:
                self.send_header('Transfer-Encoding', 'chunked')
            else:
                self.send_header('Content-Length', str(length or 0))
            self.end_headers()
            if include_body and status not in (204, 304):
                sent = 0
                for chunk in iterator if iterator is not None else response.chunks():
                    if not chunk:
                        continue
                    sent += len(chunk)
                    if chunked:
                        self.wfile.write(b'%x\r\n' % len(chunk) + chunk + b'\r\n')
                    else:
                        self.wfile.write(chunk)
                    self.wfile.flush()
                if chunked:
                    self.wfile.write(b'0\r\n\r\n')
                    self.wfile.flush()
                elif length is not None and sent != length:
                    self.close_connection = True
        except (BrokenPipeError, ConnectionResetError):
            pass  # Players routinely drop a range once they have the bytes they need.
        except Exception as error:
            # The status is already sent; dropping the connection is how the player learns the
            # body is incomplete (a chunked body is left unterminated on purpose).
            log('PY_PROXY_STREAM_FAILED', ''.join(traceback.format_exception(error)))
            self.close_connection = True
        finally:
            response.close()

    def log_message(self, format, *args):
        pass


def accepts(method, count):
    try:
        parameters = inspect.signature(method).parameters.values()
    except (TypeError, ValueError):
        return True
    if any(item.kind == item.VAR_POSITIONAL for item in parameters):
        return True
    return len([item for item in parameters if item.kind in (item.POSITIONAL_ONLY, item.POSITIONAL_OR_KEYWORD)]) >= count


def parsed(value):
    if isinstance(value, (bytes, bytearray)):
        value = value.decode('utf-8')
    if isinstance(value, str):
        return json.loads(value) if value.strip() else {}
    return value or {}


class Session:
    """One source's spider, its profile and its loopback media proxy."""

    def __init__(self, request, process_wide=False):
        self.request = request
        self.cache = request['cache']
        self.profile = request.get('profile') or os.path.join(self.cache, 'profile')
        os.makedirs(self.profile, exist_ok=True)
        os.makedirs(os.path.join(self.cache, 'responses'), exist_ok=True)
        self.cached_response = (None, None)  # (path, response): players read one proxied file in many ranges
        self.cache_lock = threading.Lock()  # only guards cached_response, never held while serving
        # Held only while localProxy itself runs (a spider's state is not thread-safe), never while
        # its body streams, so parallel media requests still download side by side.
        self._proxy_call_lock = threading.Lock()
        self.runtime = base._Runtime()
        self.runtime.cache_file = os.path.join(self.profile, 'cache.json')
        self.runtime.load_module = self.load_dependency
        if process_wide:
            base._runtime = self.runtime  # also for spiders the host never sees created
        self.server = None
        self.proxy_url = self.runtime.proxy_url = self.start_proxy()
        self.spider = self.initialize()

    def load_dependency(self, name):
        """`Spider.loadModule(name)`: a sibling `<name>.py` of the spider, cached in the profile."""
        if name in sys.modules:
            return sys.modules[name]
        if not re.fullmatch(r'[\w.-]{1,80}', name):
            raise ValueError('Invalid module name: ' + name)
        folder = os.path.join(self.profile, 'modules')
        os.makedirs(folder, exist_ok=True)
        address = urljoin(self.request['api'], name + '.py')
        path = os.path.join(folder, sha256(address.encode()).hexdigest() + '.py')
        if not os.path.exists(path):
            response = requests.get(address, headers={'User-Agent': 'Mozilla/5.0'}, timeout=20)
            response.raise_for_status()
            with open(path, 'wb') as stream:
                stream.write(response.content)
        return load_source(name, path)

    def start_proxy(self):
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), type('SourceProxyHandler', (ProxyHandler,), {'session': self}))
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        # Not `/proxy?`: the app treats that path as an unsupported plugin proxy and never loads it.
        return f'http://127.0.0.1:{self.server.server_address[1]}/py-proxy?do=py'

    def initialize(self):
        request = self.request
        module = load_source('tvbox_spider_' + sha256(request['api'].encode()).hexdigest()[:16], request['script'])
        if not hasattr(module, 'Spider'):
            raise RuntimeError('The script defines no Spider class')
        spider_class = module.Spider
        # Some scripts declare a bare `class Spider:` instead of extending base.spider's. Put the base class
        # behind theirs, so the calls a script leaves out (getDependence, homeVideoContent…) get its defaults.
        if isinstance(spider_class, type) and not issubclass(spider_class, base.Spider):
            spider_class = type(spider_class.__name__, (spider_class, base.Spider), {'__module__': spider_class.__module__})
        instance = spider_class()
        instance._tvbox_runtime = self.runtime
        extension = request.get('ext') or ''
        if not extension:
            extension = dict(parse_qsl(urlsplit(request['api']).query)).get('extend', '')
        instance.extend = extension
        for name in instance.getDependence() or []:
            self.load_dependency(str(name))
        instance.init(extension)
        return instance

    def cached(self, path):
        with self.cache_lock:
            cached_path, response = self.cached_response
            return response if cached_path == path else None

    def store_cache(self, path, response):
        with self.cache_lock:
            self.cached_response = (path, response)

    def proxy_response(self, path, range_header=''):
        """Call the spider's localProxy and normalize its answer for serving.

        The answer is `[status, mime, body, headers?, base64?]` (or a net.stream dict, or a bare
        body). A streaming body — an upstream response, a stream, a generator — is passed on as an
        iterator and reaches the player as it arrives; only bytes the spider already holds, and
        playlists (whose placeholder proxy addresses are rebound), are buffered. An upstream error
        status is kept even when the spider labelled its answer 200, so a 403/404 body is never
        served to the player as media. The player's Range is forwarded as `params['range']` for
        spiders that ask upstream for the same slice; the handler slices a complete body itself
        when they don't."""
        params = dict(parse_qsl(urlsplit(path).query, keep_blank_values=True))
        if range_header:
            params.setdefault('range', range_header)
        with self._proxy_call_lock:
            result = self.spider.localProxy(params)
        status, mime, body, headers, encoded = self._unpack_proxy(result)
        # A net.stream dict as the body, and the upstream response/stream behind any body, carry
        # their own status, MIME type and headers.
        upstream = {}
        if isinstance(body, dict) and ('stream' in body or 'content' in body):
            upstream = {'status': body.get('code'), 'mime': body.get('contentType'),
                        'headers': body.get('headers') or {}}
            body = body.get('stream', body.get('content'))
        if isinstance(body, requests.Response):
            upstream = {'status': body.status_code, 'mime': body.headers.get('Content-Type'),
                        'headers': base._headers(body), 'url': body.url}
        elif hasattr(body, 'code') or hasattr(body, 'contentType'):  # base.spider's _Stream
            upstream = {'status': getattr(body, 'code', None), 'mime': getattr(body, 'contentType', None),
                        'headers': getattr(body, 'headers', None) or {}, 'url': getattr(body, 'url', None)}
        merged = {}
        for source in (upstream.get('headers'), headers):  # the spider's headers win over upstream's
            if isinstance(source, dict):
                merged.update({str(key).lower(): value for key, value in source.items()})
            elif isinstance(source, (list, tuple)):
                merged.update({str(key).lower(): value for key, value in source})
        headers = _clean_headers(merged, self.proxy_url)
        upstream_status = upstream.get('status')
        try:
            upstream_status = int(upstream_status) if upstream_status not in (None, '') else None
        except (TypeError, ValueError):
            upstream_status = None
        if upstream_status and status in (None, 200) and upstream_status != 200:
            status = upstream_status  # a 206 slice, a redirect, and above all a 403/404 stay theirs
        if status is None:
            status = 200 if body not in (None, b'', '') else 404
        if not 200 <= status <= 599:
            status = 502
        length = _header_value(merged, 'content-length')
        try:
            length = int(length) if length is not None and int(length) >= 0 else None
        except (TypeError, ValueError):
            length = None
        if encoded and isinstance(body, str):
            import base64
            body = base64.b64decode(body.split('base64,', 1)[-1])
        # MIME: a real label from the spider, its headers or upstream first; then an explicit
        # parameter hint; then what the first bytes announce; then the upstream name's extension.
        # That order rescues extensionless proxy media labelled octet-stream or text/plain.
        labelled = next((value for value in (mime, _header_value(merged, 'content-type'), upstream.get('mime'))
                         if _meaningful_mime(value) and not _weak_mime(value)
                         and not (status >= 400 and _mime_base(value).split('/')[0] in ('video', 'audio', 'image')
                                  or status >= 400 and _mime_base(value) in _MANIFEST_MIME)), None)
        hint = _param_mime_hint(params) if status < 400 else None
        weak = next((value for value in (mime, _header_value(merged, 'content-type'), upstream.get('mime'))
                     if _meaningful_mime(value)), None)  # text/plain and friends, if nothing better is found
        mime = labelled or hint
        buffered, iterator, close = None, None, None
        if body is None:
            buffered = b''
        elif isinstance(body, (bytes, bytearray, memoryview, str)):
            buffered = body.encode('utf-8') if isinstance(body, str) else bytes(body)
        elif isinstance(body, (list, tuple)):
            buffered = b''.join(_chunk_bytes(chunk) for chunk in body)
        elif isinstance(body, (int, float)):
            buffered = str(body).encode()
        else:
            iterator, close = _body_iterator(body)
        if buffered is not None:
            if b'127.0.0.1:-1' in buffered:  # a playlist or page naming placeholder proxy addresses
                buffered = bind_text(buffered.decode('utf-8', 'surrogateescape'),
                                     self.proxy_url).encode('utf-8', 'surrogateescape')
            if mime is None and status < 400:
                mime = _sniff_mime(buffered[:384]) or _mime_of_name(upstream.get('url') or '')
            return _ProxyResponse(status, self._proxy_mime(mime or weak, status, buffered), headers, buffered=buffered)
        if status < 400 and (mime is None or _mime_base(mime) in _MANIFEST_MIME):
            head, iterator = _peek(iterator)
            sniffed = _sniff_mime(head[:384]) if mime is None else None
            if sniffed:
                mime = sniffed
            if _mime_base(mime) in _MANIFEST_MIME:
                data, rest = _buffer_upto(iterator, _MANIFEST_CAP)
                if data is not None:
                    data = bind_text(data.decode('utf-8', 'surrogateescape'),
                                     self.proxy_url).encode('utf-8', 'surrogateescape')
                    if close:
                        close()
                    return _ProxyResponse(status, mime, headers, buffered=data)
                iterator, length = rest, None  # an oversized playlist streams; later addresses stay as sent
        if mime is None:
            mime = _mime_of_name(upstream.get('url') or '') if status < 400 else None
        return _ProxyResponse(status, self._proxy_mime(mime or weak, status), headers,
                              iterator=iterator, length=length, close=close)

    @staticmethod
    def _proxy_mime(mime, status, buffered=None):
        if status >= 400 and (_mime_base(mime).split('/')[0] in ('video', 'audio', 'image')
                              or _mime_base(mime) in _MANIFEST_MIME):
            return 'text/plain'  # an error body is not media, whatever it was labelled
        if _meaningful_mime(mime):
            return str(mime).replace('\r', ' ').replace('\n', ' ').strip()
        if status >= 400:
            return 'text/plain'
        return 'text/plain' if buffered is not None else 'application/octet-stream'

    @staticmethod
    def _unpack_proxy(result):
        """(status, mime, body, headers, base64?) from a localProxy answer of any shape spiders use."""
        if result is None or result == [] or result == '':
            return 404, 'text/plain', b'', {}, False
        if isinstance(result, dict):
            if 'stream' in result or 'content' in result or 'code' in result:
                return result.get('code'), result.get('contentType'), result, result.get('headers') or {}, False
            return 200, 'application/json', json.dumps(result, ensure_ascii=False), {}, False
        if isinstance(result, (list, tuple)):
            status = result[0] if result else None
            try:
                status = int(status) if status not in (None, '') else None
            except (TypeError, ValueError):
                status = None
            mime = str(result[1]) if len(result) > 1 and result[1] else None
            body = result[2] if len(result) > 2 else b''
            headers = result[3] if len(result) > 3 and isinstance(result[3], (dict, list, tuple)) else {}
            return status, mime, body, headers, len(result) > 4 and result[4] in (1, True)
        return 200, None, result, {}, False


    def call(self, params):
        spider = self.spider
        record_failure(None)
        if 'live' in params:
            # R32: TVBox live spiders (live_all.py) answer liveContent with
            # playlist text; wrap it so the host result stays a JSON object.
            # R44: some answer a dict/list instead of text — serialise it rather
            # than dropping to the slow on-demand walk.
            live = spider.liveContent(params.get('live') or '') or ''
            if not isinstance(live, str):
                live = json.dumps(live, ensure_ascii=False)
            result = {'live': live}
        elif 'play' in params:
            result = spider.playerContent(params.get('flag') or '', params['play'], [])
        elif 'ids' in params:
            result = spider.detailContent([params['ids']])
        elif 'wd' in params:
            page = params.get('pg') or '1'
            if accepts(spider.searchContent, 3):
                result = spider.searchContent(params['wd'], False, page)
            else:
                result = spider.searchContent(params['wd'], False)
        elif 't' in params:
            result = spider.categoryContent(params['t'], params.get('pg') or '1', True, json.loads(params.get('filters') or '{}'))
        else:
            result = parsed(spider.homeContent(True))
            if not result.get('list'):
                videos = parsed(spider.homeVideoContent())
                if videos.get('list'):
                    result['list'] = videos['list']
        if result is None or result == '' or result == {}:
            if recorded_failure():
                raise recorded_failure()
            result = {}
        # Placeholder proxy addresses a spider hardcoded become this session's real proxy address,
        # wherever they sit in the result (a play URL, a detail's play lines, nested values).
        result = bind_values(result, self.proxy_url)
        return {'result': result if isinstance(result, str) else json.dumps(result, ensure_ascii=False)}

    def close(self):
        try:
            self.spider.destroy()
        except Exception as error:
            log('PY_DESTROY_FAILED', error)
        net = self.spider.__dict__.get('_net')
        if net is not None:
            net.close()
        net = self.spider.__dict__.get('_net')
        if net is not None:
            net.close()
        if self.server:
            self.server.shutdown()
            self.server.server_close()


class _Slot:
    def __init__(self):
        self.lock = threading.Lock()  # a spider answers one request at a time
        self.session = None
        self.used = 0


_slots = {}
_slots_lock = threading.Lock()
_uses = 0
MAX_SESSIONS = 8


def handle(text):
    """One request from the app (iOS and tvOS): `session` names the source's spider, opened on first use
    from `script`, `cache`, `profile`, `api`, `key` and `ext`, and `params` is the TVBox call. Answers like
    `responses/<id>.json`. Requests for different sources run side by side."""
    global _shared, _uses
    _shared = False
    try:
        request = json.loads(text)
        if request.get('command'):
            return '{}'  # `cancel`: running Python can't be interrupted; the app stops waiting instead.
        key = str(request['session'])
        with _slots_lock:
            _uses += 1
            slot = _slots.get(key) or _slots.setdefault(key, _Slot())
            slot.used = _uses
            retired = _retire(keep=slot)
        for session in retired:
            session.close()
        with slot.lock:
            if slot.session is None:
                slot.session = Session(request)
            response = slot.session.call(request.get('params') or {})
    # SystemExit too: a spider's sys.exit() or exit() must not reach ApplePython.c, whose PyErr_Print
    # exits the whole app on it, with no crash report (issue #187).
    except (Exception, SystemExit) as error:
        response = envelope(error)
    return json.dumps(response, ensure_ascii=False)


def _retire(keep):
    """Closes the least recently used idle sources past MAX_SESSIONS. Call with `_slots_lock` held."""
    retired = []
    for key, slot in sorted(_slots.items(), key=lambda item: item[1].used):
        if len(_slots) <= MAX_SESSIONS:
            break
        if slot is keep or not slot.lock.acquire(blocking=False):
            continue
        try:
            del _slots[key]
            if slot.session:
                retired.append(slot.session)
                slot.session = None
        finally:
            slot.lock.release()
    return retired


def main(arguments):
    serving = arguments[:1] == ['--serve']
    with open(arguments[1 if serving else 0], encoding='utf-8') as stream:
        request = json.load(stream)
    cache = request['cache']
    try:
        os.makedirs(cache, exist_ok=True)
        os.chdir(cache)
        session = Session(request, process_wide=True)
        if serving:
            write_json(os.path.join(cache, 'ready.json'), {'ready': True})
            for line in sys.stdin:
                if not line.strip():
                    continue
                command = json.loads(line)
                if not re.fullmatch(r'[A-Za-z0-9-]{1,80}', str(command.get('id'))):
                    raise ValueError('Invalid request identifier')
                try:
                    response = session.call(command.get('params') or {})
                except Exception as error:
                    response = envelope(error)
                write_json(os.path.join(cache, 'responses', command['id'] + '.json'), response)
        else:
            print(json.dumps(session.call(request.get('params') or {}), ensure_ascii=False), flush=True)
        return 0
    except Exception as error:
        response = envelope(error)
        if serving:
            write_json(os.path.join(cache, 'ready.json'), response)
        else:
            print(json.dumps(response, ensure_ascii=False), flush=True)
        return 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
