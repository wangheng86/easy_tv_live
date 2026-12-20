"""Refresh a fixed IPTV subscription in memory and relay its HLS streams on the LAN."""

import argparse
import asyncio
import hashlib
import ipaddress
import re
import secrets
import time
from collections import Counter, OrderedDict, deque
from contextlib import asynccontextmanager
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urljoin, urlsplit

from aiohttp import ClientError, ClientSession, ClientTimeout, DummyCookieJar, TCPConnector, web
from yarl import URL

MANIFEST_LIMIT = 256 * 1024
RESOURCE_LIMIT = 20_000
RESOURCE_LIFETIME = 240
DEMAND_LIFETIME = 60
URI_ATTRIBUTE = re.compile(r'(?<=\bURI=")[^"]+')
TARGET_DURATION = re.compile(r'^#EXT-X-TARGETDURATION:(\d+)', re.M)
SEGMENT_DURATION = re.compile(r'^#EXTINF:(\d{1,9}(?:\.\d+)?),', re.M)
PLAYSEEK = re.compile(r'\d{14}-\d{14}\Z')
RESPONSE_HEADERS = ('Content-Type', 'Content-Length', 'Content-Range', 'Accept-Ranges', 'Content-Encoding')


@dataclass
class Manifest:
    text: str
    base_url: str
    received: float
    refresh: float
    expires: float
    target: int | None
    children: tuple[str, ...]


class Relay:
    def __init__(self, subscription, public_url, network, upstream_network, prewarm_ids=None):
        self.subscription = subscription
        self.public_url = public_url.rstrip('/')
        self.network = ipaddress.ip_network(network)
        self.upstream_network = ipaddress.ip_network(upstream_network)
        self.salt = secrets.token_bytes(32)
        self.manifests = OrderedDict()
        self.pending = {}
        self.channels = {}
        self.prewarm_ids = prewarm_ids
        self.prewarmed_urls = set()
        self.demand_until = {}
        self.workers = {}
        self.resources = OrderedDict()
        self.counters = Counter()
        self.requests = deque()
        self.background_slots = asyncio.Semaphore(8)
        self.media_slots = asyncio.Semaphore(8)
        self.catalog_lock = asyncio.Lock()

    def allowed_upstream(self, url, *, catalog=False):
        if catalog and url == self.subscription:
            return True
        parts = urlsplit(url)
        try:
            host = ipaddress.ip_address(parts.hostname or '')
            port = parts.port
        except ValueError:
            return False
        return (parts.scheme in ('http', 'https') and host in self.upstream_network
                and not parts.username and port in (None, 80, 443, 8080))

    def request_count(self):
        now = time.monotonic()
        while self.requests and self.requests[0] <= now - 60:
            self.requests.popleft()
        return len(self.requests)

    @asynccontextmanager
    async def upstream(self, url, kind, headers=None, *, catalog=False):
        for _ in range(6):
            if not self.allowed_upstream(url, catalog=catalog):
                raise web.HTTPBadGateway(text='Unsupported upstream address')
            self.requests.append(time.monotonic())
            self.request_count()
            self.counters[kind + '_requests'] += 1
            timeout = ClientTimeout(total=None, connect=5, sock_read=10) if kind == 'media' else ClientTimeout(total=7)
            async with self.client.get(URL(url, encoded=True), headers=headers, timeout=timeout,
                                       allow_redirects=False) as response:
                if response.status in (301, 302, 303, 307, 308) and response.headers.get('Location'):
                    url = urljoin(url, response.headers['Location'])
                    continue
                yield response
                return
        raise web.HTTPBadGateway(text='Too many upstream redirects')

    async def text_response(self, response):
        if response.status != 200:
            self.counters[f'upstream_http_{response.status}'] += 1
            raise web.HTTPBadGateway(text='Upstream playlist unavailable')
        data = bytearray()
        async for part in response.content.iter_chunked(16 * 1024):
            data.extend(part)
            if len(data) > MANIFEST_LIMIT:
                raise web.HTTPBadGateway(text='Upstream playlist too large')
        try:
            text = bytes(data).decode('utf-8-sig')
        except UnicodeDecodeError:
            raise web.HTTPBadGateway(text='Invalid upstream playlist') from None
        if not text.startswith('#EXTM3U'):
            raise web.HTTPBadGateway(text='Invalid upstream playlist')
        return text

    def token(self, url):
        return hashlib.blake2b(url.encode(), key=self.salt, digest_size=16).hexdigest()

    def channel_id(self, url):
        parts = urlsplit(url)
        address = f'{parts.scheme}://{parts.netloc}{parts.path}'
        return hashlib.sha256(address.encode()).hexdigest()[:32]

    def remember_resource(self, url, uncached, channel_id, lifetime=RESOURCE_LIFETIME):
        if not self.allowed_upstream(url):
            raise web.HTTPBadGateway(text='Unsupported HLS resource address')
        scope = 'catchup' if uncached else channel_id
        token = self.token(f'{scope}:{url}')
        expires = time.monotonic() + lifetime
        previous = self.resources.get(token)
        if previous is not None:
            expires = max(expires, previous[3])
        self.resources[token] = (url, uncached, channel_id, expires)
        self.resources.move_to_end(token)
        while len(self.resources) > RESOURCE_LIMIT:
            self.resources.popitem(last=False)
        return token

    def manifest_timing(self, text, headers, previous, now):
        match = TARGET_DURATION.search(text)
        target = int(match[1]) if match else None
        stable = previous is not None and previous.text == text
        refresh_interval = max(1, target / (2 if stable else 1)) if target else 120
        lifetime = min(max(2, 2 * target), 45) if target else 180
        directives = {}
        for part in headers.get('Cache-Control', '').lower().split(','):
            name, _, value = part.strip().partition('=')
            directives[name] = value.strip('"')
        if any(name in directives for name in ('no-store', 'private', 'no-cache')) or headers.get('Vary'):
            lifetime = 0
        for key in ('s-maxage', 'max-age'):
            if key in directives:
                value = directives[key]
                age = headers.get('Age', '0')
                lifetime = min(lifetime, max(0, int(value) - int(age))) if value.isdigit() and age.isdigit() else 0
                break
        if 'Expires' in headers and not any(k in directives for k in ('s-maxage', 'max-age')):
            lifetime = 0
        return target, now + min(refresh_interval, lifetime or 30), now + lifetime

    async def fetch_manifest(self, url, previous, warm):
        async with self.upstream(url, 'manifest') as response:
            text = await self.text_response(response)
            base = str(response.url)
            now = time.monotonic()
            target, refresh, expires = self.manifest_timing(text, response.headers, previous, now)
        children = ()
        if '#EXT-X-STREAM-INF:' in text:
            children = tuple(urljoin(base, line.strip()) for line in text.splitlines()
                             if line.strip() and not line.startswith('#'))
        record = Manifest(text, base, now, refresh, expires, target, children)
        if expires > now and warm:
            self.manifests[url] = record
            self.manifests.move_to_end(url)
            while len(self.manifests) > 1024:
                self.manifests.popitem(last=False)
        elif warm:
            self.manifests.pop(url, None)
        return record

    async def get_manifest(self, url, *, warm=False, uncached=False):
        cached = self.manifests.get(url) if not uncached else None
        now = time.monotonic()
        if cached and now < (min(cached.refresh, cached.expires) if warm else cached.expires):
            if not warm:
                self.counters['manifest_cache_hits'] += 1
            return cached, 'HIT'
        if uncached:
            return await self.fetch_manifest(url, None, False), 'BYPASS'
        future = self.pending.get(url)
        if future is None:
            async def fetch():
                try:
                    return await self.fetch_manifest(url, cached, True)
                finally:
                    self.pending.pop(url, None)
            future = self.pending[url] = asyncio.create_task(fetch())
        return await asyncio.shield(future), 'MISS'

    def ensure_worker(self, url, offset=0):
        current = self.workers.get(url)
        if current is None or current.done():
            worker = asyncio.create_task(self.warm_channel(url, offset))
            self.workers[url] = worker
            worker.add_done_callback(lambda task: self.remove_worker(url, task))

    def remove_worker(self, url, task):
        if self.workers.get(url) is task:
            self.workers.pop(url)
            self.demand_until.pop(url, None)

    def touch_channel(self, channel_id):
        url = self.channels.get(channel_id)
        if url and url not in self.prewarmed_urls:
            self.demand_until[url] = time.monotonic() + DEMAND_LIFETIME
            self.ensure_worker(url)

    async def warm_channel(self, url, offset):
        await asyncio.sleep(offset)
        consecutive_errors = 0
        while url in self.prewarmed_urls or self.demand_until.get(url, 0) > time.monotonic():
            try:
                async with self.background_slots:
                    master, _ = await self.get_manifest(url, warm=True)
                    next_refresh = master.refresh
                    if master.children and master.expires > master.received:
                        # The current subscription supplies one variant per master.
                        media, _ = await self.get_manifest(master.children[0], warm=True)
                        next_refresh = min(next_refresh, media.refresh)
                consecutive_errors = 0
                delay = max(1, next_refresh - time.monotonic())
            except (ClientError, TimeoutError, web.HTTPException):
                self.counters['refresh_errors'] += 1
                consecutive_errors += 1
                delay = min(60, 3 * 2 ** min(consecutive_errors, 4))
            if url not in self.prewarmed_urls:
                delay = min(delay, max(0, self.demand_until.get(url, 0) - time.monotonic()))
            await asyncio.sleep(delay)

    async def update_catalog(self):
        async with self.catalog_lock:
            async with self.upstream(self.subscription, 'catalog', catalog=True) as response:
                text = await self.text_response(response)
            lines = text.splitlines()
            urls = [line.strip() for line in lines if line and not line.startswith('#')]
            if not urls or len(urls) > 200 or not all(self.allowed_upstream(url) for url in urls):
                raise web.HTTPBadGateway(text='Unexpected upstream channel list')
            channels = {self.channel_id(url): url for url in urls}
            if len(channels) != len(urls):
                raise web.HTTPBadGateway(text='Duplicate upstream channel addresses')
            old_urls = set(self.channels.values())
            new_urls = set(channels.values())
            for url in old_urls - new_urls:
                worker = self.workers.pop(url, None)
                if worker is not None:
                    worker.cancel()
                self.demand_until.pop(url, None)
            self.channels = channels
            self.prewarmed_urls = {
                url for channel_id, url in channels.items()
                if self.prewarm_ids is None or channel_id in self.prewarm_ids
            }
            for index, url in enumerate(url for url in urls if url in self.prewarmed_urls):
                self.ensure_worker(url, index / 8)
            return '\n'.join(
                f'{self.public_url}/PLTV/{self.channel_id(line.strip())}/index.m3u8'
                if line and not line.startswith('#') else line for line in lines
            ) + '\n'

    async def refresh_catalog(self):
        while True:
            try:
                await self.update_catalog()
                await asyncio.sleep(120)
            except (ClientError, TimeoutError, web.HTTPException):
                self.counters['catalog_errors'] += 1
                await asyncio.sleep(15)

    def rewrite(self, record, *, uncached=False, channel_id=None, direct=False):
        lines = record.text.splitlines()
        segment_lifetime = RESOURCE_LIFETIME
        if uncached and '#EXT-X-ENDLIST' in lines:
            # A catch-up playlist can publish every segment at once without reloading.
            segment_lifetime += sum(map(float, SEGMENT_DURATION.findall(record.text)))

        def replace(uri, playlist=False, *, segment=False):
            url = urljoin(record.base_url, uri)
            playlist = playlist or urlsplit(url).path.lower().endswith('.m3u8')
            # Opt-in for live TS only. Keep keys, catch-up, init maps and other
            # resources on the existing relay. Never emit a non-allowlisted URL.
            if (direct and not uncached and segment and not playlist
                    and urlsplit(url).path.lower().endswith('.ts')):
                if not self.allowed_upstream(url):
                    raise web.HTTPBadGateway(text='Unsupported live segment address')
                return url
            prefix = 'hls' if playlist else 'media'
            suffix = '.m3u8' if playlist else ''
            lifetime = RESOURCE_LIFETIME if playlist else segment_lifetime
            token = self.remember_resource(url, uncached, channel_id, lifetime)
            mode = '?direct=1' if direct and playlist and not uncached else ''
            return f'{self.public_url}/{prefix}/{token}{suffix}{mode}'

        result = []
        for line in lines:
            if line.startswith('#'):
                child = line.startswith(('#EXT-X-MEDIA:', '#EXT-X-I-FRAME-STREAM-INF:', '#EXT-X-RENDITION-REPORT:'))
                line = URI_ATTRIBUTE.sub(lambda match: replace(match[0], child), line)
            elif line.strip():
                line = replace(line.strip(), bool(record.children), segment=True)
            result.append(line)
        return '\n'.join(result) + '\n'

    async def report(self, request):
        now = time.monotonic()
        media_ages = []
        fresh_roots = 0
        for url in self.channels.values():
            root = self.manifests.get(url)
            if not root or root.expires <= now:
                continue
            fresh_roots += 1
            media = self.manifests.get(root.children[0]) if root.children else root
            if media and media.target and media.expires > now:
                media_ages.append(now - media.received)
        return web.json_response({
            'channels': len(self.channels), 'fresh_master': fresh_roots,
            'prewarmed_channels': len(self.prewarmed_urls),
            'on_demand_warm_channels': sum(expiry > now for expiry in self.demand_until.values()),
            'fresh_media': len(media_ages), 'oldest_media_seconds': round(max(media_ages), 2) if media_ages else None,
            'upstream_requests_last_minute': self.request_count(), **self.counters,
        }, headers={'Cache-Control': 'no-store'})

    async def playlist(self, request):
        return web.Response(text=await self.update_catalog(), content_type='application/vnd.apple.mpegurl',
                            headers={'Cache-Control': 'no-store'})

    async def channel(self, request):
        channel_id = request.match_info['token']
        url = self.channels.get(channel_id)
        if url is None:
            raise web.HTTPNotFound()
        seek = request.query.get('playseek')
        if seek is not None:
            if not PLAYSEEK.fullmatch(seek):
                raise web.HTTPBadRequest(text='Invalid playback range')
            url += ('&' if '?' in url else '?') + 'playseek=' + seek
            return await self.serve_manifest(url, uncached=True)
        return await self.serve_manifest(url, channel_id=channel_id,
                                         direct=request.query.get('direct') == '1')

    def resource(self, request):
        token = request.match_info['token']
        match = self.resources.get(token)
        now = time.monotonic()
        if match is None or match[3] <= now:
            self.resources.pop(token, None)
            raise web.HTTPNotFound()
        url, uncached, channel_id, expires = match
        # Players keep reloading the same media playlist URL throughout playback.
        self.resources[token] = (url, uncached, channel_id, max(expires, now + RESOURCE_LIFETIME))
        self.resources.move_to_end(token)
        return url, uncached, channel_id

    async def serve_manifest(self, url, *, uncached=False, channel_id=None, direct=False):
        manifest, result = await self.get_manifest(url, uncached=uncached)
        self.touch_channel(channel_id)
        return web.Response(text=self.rewrite(manifest, uncached=uncached, channel_id=channel_id, direct=direct),
                            content_type='application/vnd.apple.mpegurl',
                            headers={'Cache-Control': 'no-store', 'X-HLS-Cache': result})

    async def child(self, request):
        url, uncached, channel_id = self.resource(request)
        return await self.serve_manifest(url, uncached=uncached, channel_id=channel_id,
                                         direct=not uncached and request.query.get('direct') == '1')

    async def media(self, request):
        url, _, channel_id = self.resource(request)
        self.touch_channel(channel_id)
        headers = {key: request.headers[key] for key in ('Range', 'If-Range') if key in request.headers}
        async with self.media_slots, self.upstream(url, 'media', headers) as source:
            selected = {key: source.headers[key] for key in RESPONSE_HEADERS if key in source.headers}
            selected['Cache-Control'] = 'no-store'
            stream = web.StreamResponse(status=source.status, headers=selected)
            await stream.prepare(request)
            try:
                async for part in source.content.iter_chunked(64 * 1024):
                    await stream.write(part)
                await stream.write_eof()
            except (ConnectionResetError, ClientError, TimeoutError):
                self.counters['media_stream_interruptions'] += 1
                stream.force_close()
                if request.transport is not None:
                    request.transport.close()
            return stream

    @web.middleware
    async def middleware(self, request, handler):
        try:
            address = ipaddress.ip_address(request.remote or '')
        except ValueError:
            raise web.HTTPForbidden() from None
        if address not in self.network and not address.is_loopback:
            raise web.HTTPForbidden()
        try:
            return await handler(request)
        except (ClientError, TimeoutError):
            self.counters['request_errors'] += 1
            raise web.HTTPBadGateway(text='IPTV request failed') from None

    async def run_tasks(self, app):
        connector = TCPConnector(limit=32, limit_per_host=12, keepalive_timeout=20)
        async with ClientSession(connector=connector, cookie_jar=DummyCookieJar(),
                                 auto_decompress=False, headers={'User-Agent': 'ExoPlayer',
                                                                  'Accept-Encoding': 'identity'}) as client:
            self.client = client
            catalog_task = asyncio.create_task(self.refresh_catalog())
            yield
            tasks = [catalog_task, *self.workers.values(), *self.pending.values()]
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    def app(self):
        app = web.Application(middlewares=[self.middleware])
        app.cleanup_ctx.append(self.run_tasks)
        app.add_routes([
            web.get('/status', self.report), web.get('/playlist.m3u', self.playlist),
            web.get('/PLTV/{token}/index.m3u8', self.channel),
            web.get('/hls/{token}.m3u8', self.child), web.get('/media/{token}', self.media),
        ])
        return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--subscription', required=True)
    parser.add_argument('--listen', required=True)
    parser.add_argument('--network', required=True)
    parser.add_argument('--upstream-network', required=True)
    parser.add_argument('--port', type=int, default=5142)
    parser.add_argument('--prewarm-file', type=Path, help='Prewarm these channel IDs, one per line')
    args = parser.parse_args()
    prewarm_ids = None
    if args.prewarm_file is not None:
        prewarm_ids = set(args.prewarm_file.read_text().split())
        if any(not re.fullmatch(r'[0-9a-f]{32}', channel_id) for channel_id in prewarm_ids):
            parser.error('Invalid channel ID in prewarm file')
    relay = Relay(args.subscription, f'http://{args.listen}:{args.port}', args.network,
                  args.upstream_network, prewarm_ids)
    web.run_app(relay.app(), host=args.listen, port=args.port, access_log=None, print=None)
