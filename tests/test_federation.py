"""Exercise both sides of a release with two real, isolated Fail2Ban daemons."""
import json
import ipaddress
import os
import runpy
import shutil
import subprocess
import tempfile
import time
import unittest
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import patch


class FederationTest(unittest.TestCase):
    def test_two_nodes(self):
        script = Path(__file__).resolve().parents[1] / 'vps-mgr.sh'
        with tempfile.TemporaryDirectory() as temp, ExitStack() as stack:
            root = Path(temp)
            helper = root / 'helper.py'
            with helper.open('w') as handle:
                subprocess.run(['bash', '-c', 'source <(sed \'/^main "\\$@"$/d\' "$1"); write_federation_helper', 'test', str(script)], stdout=handle, check=True)
            api = runpy.run_path(str(helper))['sync'].__globals__
            state_file = root / 'bans.json'
            state_file.write_text('{"version":1,"records":{}}')

            def read():
                return json.loads(state_file.read_text()), '0' * 40

            def mutate(callback):
                state, _ = read()
                changed, result = callback(state)
                if changed:
                    state_file.write_text(json.dumps(state))
                return result

            stack.enter_context(patch.dict(api, repo_read=read, repo_mutate=mutate))
            nodes = []
            for name in ('source', 'peer'):
                node = root / name
                node.mkdir()
                config, sock = node / 'config', str(node / 'sock')
                shutil.copytree('/etc/fail2ban', config)
                log = node / 'ssh.log'
                log.touch()
                (config / 'fail2ban.local').write_text(f'[Definition]\ndbfile=None\nlogtarget={node}/daemon.log\n')
                (config / 'filter.d/test-login.conf').write_text('[Definition]\nfailregex=^ bad login from <HOST>$\ndatepattern=^EPOCH\n')
                (config / 'action.d/test-report.conf').write_text(f'[Definition]\nactionban=F2B_STATE_DIR={node}/state python3 {helper} report <ip> <failures> <time>\nnorestored=1\n')
                (config / 'jail.local').write_text(f'[DEFAULT]\nbackend=polling\nbantime=-1\nmaxretry=1\nusedns=no\n[sshd]\nenabled=true\nfilter=test-login\nlogpath={log}\naction=dummy[target={node}/sshd.rules]\n       test-report\n[vps-mgr-federation]\nenabled=true\nfilter=test-login\nlogpath={node}/empty.log\naction=dummy[target={node}/federation.rules]\n')
                (node / 'empty.log').touch()
                client = ['fail2ban-client', '-c', str(config), '-s', sock, '-p', str(node / 'pid')]
                subprocess.run(client + ['start'], check=True, stdout=subprocess.DEVNULL)
                stack.callback(subprocess.run, client + ['stop'], stdout=subprocess.DEVNULL)
                nodes.append((node, client))

            def sync(i):
                node, client = nodes[i]
                def f2b(*args):
                    return subprocess.check_output(client + list(args), text=True).strip()
                with patch.dict(api, _f2b=f2b), patch.dict(os.environ, F2B_STATE_DIR=str(node/'state'), F2B_NODE_NAME=node.name):
                    api['sync']()

            def unreachable():
                raise ConnectionError('repository offline')

            def banned(i, jail):
                return set(subprocess.check_output(nodes[i][1] + ['get', jail, 'banip'], text=True).split())

            ip = '192.0.2.115'
            with (nodes[0][0]/'ssh.log').open('a') as log:
                log.write(f'{int(time.time())} bad login from {ip}\n')
            for _ in range(100):
                if (nodes[0][0]/'state/tickets.sqlite3').exists():
                    sync(0)
                    if ip in read()[0]['records']:
                        break
                time.sleep(0.1)
            record = read()[0]['records'][ip]
            self.assertEqual(record['source'], 'source')
            self.assertIn(ip, banned(0, 'sshd'))
            sync(1)
            self.assertIn(ip, banned(1, 'vps-mgr-federation'))
            with patch.dict(api, repo_read=unreachable):
                with self.assertRaises(ConnectionError):
                    sync(1)
            self.assertIn(ip, banned(1, 'vps-mgr-federation'))
            with patch.dict(api, _allowed_networks=lambda: [ipaddress.ip_network('192.0.2.0/24')]):
                sync(1)
                self.assertFalse(banned(1, 'vps-mgr-federation'))
            sync(1)
            self.assertIn(ip, banned(1, 'vps-mgr-federation'))
            self.assertTrue(api['release'](record['id'], '123')[0])
            sync(0)
            sync(1)
            self.assertFalse(banned(0, 'sshd'))
            self.assertFalse(banned(0, 'vps-mgr-federation'))
            self.assertFalse(banned(1, 'vps-mgr-federation'))
            self.assertFalse(api['release'](record['id'], '123')[0])


if __name__ == '__main__':
    unittest.main()
