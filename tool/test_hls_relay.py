"""Offline tests for live-only direct segment URLs."""
import unittest

from aiohttp import web

from hls_relay import Manifest, Relay


class DirectSegmentsTest(unittest.TestCase):
    def setUp(self):
        self.relay = Relay('http://example.invalid', 'http://cache.example',
                           '127.0.0.0/8', '192.0.2.0/24')
        self.media = Manifest('#EXTM3U\n#EXTINF:10,\n1.ts?fmt=ts\n',
                              'http://192.0.2.1/PLTV/1/list.m3u8', 0, 0, 0, 10, ())

    def test_only_live_opt_in_is_direct(self):
        self.assertIn('http://192.0.2.1/PLTV/1/1.ts?fmt=ts',
                      self.relay.rewrite(self.media, direct=True))
        for options in ({}, {'direct': True, 'uncached': True}):
            self.assertIn('http://cache.example/media/', self.relay.rewrite(self.media, **options))

    def test_master_keeps_child_on_relay_and_propagates_mode(self):
        master = Manifest('#EXTM3U\nlist.m3u8\n', self.media.base_url, 0, 0, 0, None,
                          (self.media.base_url,))
        self.assertRegex(self.relay.rewrite(master, direct=True),
                         r'http://cache.example/hls/[0-9a-f]+\.m3u8\?direct=1\n')
        self.assertNotIn('?direct', self.relay.rewrite(master))

    def test_disallowed_destination_is_rejected(self):
        self.media.text = '#EXTM3U\nhttp://198.51.100.1/other.ts\n'
        with self.assertRaises(web.HTTPBadGateway):
            self.relay.rewrite(self.media, direct=True)


if __name__ == '__main__':
    unittest.main()
