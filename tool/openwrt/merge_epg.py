"""Supply the router's XMLTV with four supplemental channels."""
import gzip
import io
import time
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.request import Request, urlopen

PRIMARY_URL = "https://epg.zsdc.eu.org/t.xml.gz"
SUPPLEMENT_URL = "https://epg.163189.xyz/pp.xml.gz"
CHANNELS = {
    "CGTN纪录": ("CGTN纪录", "CGTN纪录"),
    "CGTN俄语": ("CGTN俄语", "CGTN俄语"),
    "CGTN阿语": ("CGTN阿拉伯语", "CGTN阿拉伯语"),
    "欢笑剧场": ("欢笑剧场4K", "多彩文体4K"),
}
LOCAL_TZ = timezone(timedelta(hours=8))
XMLTV_TIME = "%Y%m%d%H%M%S %z"
MAX_DOWNLOAD = 4 * 1024 * 1024
MAX_XML = 16 * 1024 * 1024
MIN_RETRY_SECONDS = 30


def download(url):
    request = Request(url, headers={"User-Agent": "Mozilla/5.0 (Linux) IPTV programme guide"})
    with urlopen(request, timeout=7) as response:
        payload = response.read(MAX_DOWNLOAD + 1)
    if len(payload) > MAX_DOWNLOAD:
        raise ValueError("XMLTV download exceeded size limit")
    with gzip.GzipFile(fileobj=io.BytesIO(payload)) as compressed:
        xml = compressed.read(MAX_XML + 1)
    if len(xml) > MAX_XML:
        raise ValueError("XMLTV document exceeded size limit")
    return xml


def parse_primary(xml):
    root = ET.fromstring(xml)
    if root.tag != "tv" or root.find("programme") is None:
        raise ValueError("Primary feed contains no XMLTV programmes")
    return root


def parse_supplement(xml):
    programmes = {target_id: [] for target_id, _ in CHANNELS.values()}
    nodes = ET.iterparse(io.BytesIO(xml), events=("start", "end"))
    _, root = next(nodes)
    if root.tag != "tv":
        raise ValueError("Supplement is not XMLTV")
    for event, element in nodes:
        if event != "end" or element.tag not in ("channel", "programme"):
            continue
        if element.tag == "programme":
            mapping = CHANNELS.get(element.get("channel"))
            if mapping is not None:
                title = element.findtext("title", "").strip()
                try:
                    start = datetime.strptime(element.get("start", ""), XMLTV_TIME)
                    stop = datetime.strptime(element.get("stop", ""), XMLTV_TIME)
                except ValueError:
                    pass
                else:
                    if start < stop and title:
                        target_id, _ = mapping
                        element.set("channel", target_id)
                        programmes[target_id].append((stop, element))
        root.clear()
    return programmes


def merge(primary, supplement, day_start):
    primary_ids = {row.get("channel") for row in primary.iterfind("programme")}
    declared_ids = {channel.get("id") for channel in primary.iterfind("channel")}
    rows = []
    channels = []
    added = []
    for channel_id, title in CHANNELS.values():
        if channel_id in primary_ids:
            continue
        schedule = [row for stop, row in supplement.get(channel_id, ()) if stop > day_start]
        if not schedule:
            continue
        if channel_id not in declared_ids:
            channel = ET.Element("channel", id=channel_id)
            ET.SubElement(channel, "display-name").text = title
            channels.append(channel)
        rows.extend(schedule)
        added.append((channel_id, len(schedule)))
    if channels:
        first_programme = list(primary).index(primary.find("programme"))
        primary[first_programme:first_programme] = channels
    primary.extend(rows)
    return added


FEED_ERRORS = (OSError, EOFError, ValueError, ET.ParseError)


class Guide:
    def __init__(self):
        self.body = None
        self.supplement = {}
        self.last_attempt = -MIN_RETRY_SECONDS

    def get(self):
        now = time.monotonic()
        if now - self.last_attempt < MIN_RETRY_SECONDS:
            return self.body
        self.last_attempt = now
        try:
            primary = parse_primary(download(PRIMARY_URL))
        except FEED_ERRORS as error:
            print(f"Primary XMLTV fetch failed: {error}", flush=True)
            return self.body

        day_start = datetime.now(LOCAL_TZ).replace(hour=0, minute=0, second=0, microsecond=0)
        try:
            fetched = parse_supplement(download(SUPPLEMENT_URL))
        except FEED_ERRORS as error:
            print(f"Supplemental XMLTV fetch failed: {error}", flush=True)
        else:
            for channel_id, schedule in fetched.items():
                current_rows = [(stop, row) for stop, row in schedule if stop > day_start]
                if current_rows:
                    self.supplement[channel_id] = current_rows

        added = merge(primary, self.supplement, day_start)
        self.body = gzip.compress(ET.tostring(primary, encoding="utf-8", xml_declaration=True), compresslevel=5, mtime=0)
        details = ", ".join(f"{channel_id} ({count})" for channel_id, count in added)
        print(f"Merged EPG refreshed, supplemental programmes: {details or 'none'}", flush=True)
        return self.body


class Handler(BaseHTTPRequestHandler):
    guide = Guide()

    def do_GET(self):
        if self.path != "/epg.xml.gz":
            self.send_error(404)
            return
        body = self.guide.get()
        if body is None:
            self.send_error(503, "Upstream EPG is temporarily unavailable")
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/gzip")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 5142), Handler) as server:
        server.serve_forever()
