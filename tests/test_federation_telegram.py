#!/usr/bin/env python3
"""Regression checks for the Telegram audit and generation-scoped release button."""
import os
from pathlib import Path
import re
import runpy
import sqlite3
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch


def load_helper():
    override = os.environ.get('FEDERATION_HELPER')
    if override:
        return runpy.run_path(override)
    script = (Path(__file__).resolve().parents[1] / 'vps-mgr.sh').read_text()
    start = script.index('write_federation_helper()')
    body = script[start:]
    delimiter = re.search(r"<<'([a-zA-Z_0-9]+)'", body).group(1)
    end = body.index('\n' + delimiter + '\n') + len(delimiter) + 2
    function = body[:end] + '}\n'
    source = subprocess.check_output(['bash', '-c', function + '\nwrite_federation_helper'])
    with tempfile.TemporaryDirectory() as directory:
        helper = Path(directory) / 'helper.py'
        helper.write_bytes(source)
        return runpy.run_path(str(helper))


class TelegramTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_helper()

    def setUp(self):
        cls = self.module['FederationTelegram']
        self.db = sqlite3.connect(':memory:')
        self.addCleanup(self.db.close)
        self.worker = cls(self.db, '123:abc', -100123, 42, {99})
        self.worker.api = Mock(return_value={'message_id': 17})
        self.ip = '192.0.2.1'
        self.record = dict(id='a'*32, source='vps1', failures=3, released_at=0)
        self.query = {'id':'q1', 'from':{'id':99}, 'message':{'chat':{'id':-100123},
                      'message_thread_id':42, 'message_id':17}, 'data':'f2b:' + self.record['id']}
        self.worker.notify(self.ip, self.record)
        self.release = Mock(return_value=(True,self.ip))
        patcher = patch.dict(cls.callback.__globals__, release=self.release)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_notices_and_callbacks(self):
        self.worker.notify(self.ip, self.record)
        self.assertEqual(self.worker.api.call_count, 1)
        fields = self.worker.api.call_args[1]
        self.assertEqual(fields['message_thread_id'], 42)
        self.assertEqual(fields['reply_markup']['inline_keyboard'][0][0]['callback_data'], self.query['data'])
        self.assertTrue(self.worker.callback(self.query))
        self.release.assert_called_once_with(self.record['id'], '99')
        self.record.update(released_at=10,released_by='99')
        self.worker.notify(self.ip, self.record)
        self.assertEqual(self.worker.api.call_args[0][0], 'editMessageText')
        self.assertEqual(self.worker.api.call_args[1]['reply_markup'], {'inline_keyboard': []})
        self.worker.callback(self.query)
        self.assertEqual(self.release.call_count, 1)

    def test_wrong_user_or_message_cannot_release(self):
        invalid = [{'from':{'id':4}}, {'data':'f2b:'+'b'*32}]
        for fields in ({'message_thread_id':43},{'chat':{'id':-100456}}, {'message_id':55}):
            invalid.append({'message':dict(self.query['message'], **fields)})
        for changed in invalid:
            self.worker.callback(dict(self.query, **changed))
        self.release.assert_not_called()

    def test_failed_write_is_retried_before_acknowledging_offset(self):
        update = {'update_id':78,'callback_query':self.query}
        self.worker.api.side_effect = lambda method, **kw: [update] if method == 'getUpdates' else True
        self.release.side_effect = RuntimeError('temporary failure')
        with self.assertRaises(RuntimeError):
            self.worker.poll()
        self.assertIsNone(self.db.execute('SELECT pos FROM cursors').fetchone())
        self.release.side_effect = None
        self.assertTrue(self.worker.poll())
        self.assertEqual(self.db.execute('SELECT pos FROM cursors').fetchone()[0], 79)


if __name__ == '__main__':
    unittest.main()
