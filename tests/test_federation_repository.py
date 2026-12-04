#!/usr/bin/env python3
"""Exercise competing GitHub contents writes without a real repository."""
import base64
import json
import unittest
from urllib.error import HTTPError
from unittest.mock import patch

from test_federation_telegram import load_helper


class RepositoryTests(unittest.TestCase):
    def setUp(self):
        self.ns = load_helper()['repo_read'].__globals__
        self.state = {'version': 1, 'records': {}}
        self.version = 1
        self.other = ('198.51.100.2', 100, 3)
        self.ticket = ('203.0.113.4', 100, 3)

    def api(self, path, payload=None):
        self.assertEqual(path, 'contents/bans.json')
        sha = f'{self.version:040x}'
        if payload is None:
            return dict(sha=sha, encoding='base64', content=base64.b64encode(json.dumps(self.state).encode()))
        self.assertEqual(payload['sha'], sha)
        self.version += 1
        if self.version == 2:
            self.ns['_publish'](self.state, [self.other])
            raise HTTPError('https://api.github.com/', 409, 'Stale SHA', {}, None)
        self.state = json.loads(base64.b64decode(payload['content']))

    def test_conflict_release_and_reban(self):
        publish = lambda ticket: self.ns['repo_mutate'](lambda state: self.ns['_publish'](state, [ticket]))
        with patch.dict(self.ns, _github=self.api), patch('time.sleep'), patch('time.time', return_value=110.2):
            publish(self.ticket)
            ip = self.ticket[0]
            self.assertEqual(set(self.state['records']), {self.other[0], ip})
            old = self.state['records'][ip]['id']
            self.assertEqual(self.ns['release'](old, '42'), (True, ip))
            publish(self.ticket)
            self.assertTrue(self.state['records'][ip]['released_at'])
            publish((ip, 110.5, 3))
            new = self.state['records'][ip]['id']
            self.assertNotEqual(old, new)
            self.assertEqual(self.ns['release'](old, '42'), (False, ip))
            self.assertFalse(self.state['records'][ip]['released_at'])
            self.assertEqual(self.state['history'][old]['ip'], ip)
            _, bindings = publish((ip, 109.5, 3))
            self.assertEqual(bindings[(ip, 109.5)], old)


if __name__ == '__main__':
    unittest.main()
