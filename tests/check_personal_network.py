"""Exercise the personal-network selector and SOCKS5 routing in an isolated core."""

from copy import deepcopy
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
from urllib.parse import quote

from check_failover import ROOT, UnixHTTP, fetch, template, wait_for


class MockSocks5(socketserver.StreamRequestHandler):
    def handle(self):
        version, methods = self.rfile.read(2)
        assert version == 5
        self.rfile.read(methods)
        self.wfile.write(b'\x05\x00')
        self.wfile.flush()
        version, command, _, address_type = self.rfile.read(4)
        assert (version, command, address_type) == (5, 1, 1)
        address = socket.inet_ntoa(self.rfile.read(4))
        port = struct.unpack('!H', self.rfile.read(2))[0]
        self.server.destinations.append((address, port))
        self.wfile.write(b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00')
        self.wfile.flush()
        self.rfile.readline()
        while self.rfile.readline() not in (b'\r\n', b'\n', b''):
            pass
        self.wfile.write(b'HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\neasyTier')


class DirectHTTP(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Length', '6')
        self.end_headers()
        self.wfile.write(b'direct')

    def log_message(self, *args):
        pass


def select(sock, node):
    connection = UnixHTTP(str(sock), timeout=2)
    try:
        connection.request('PUT', '/proxies/' + quote('个人组网'),
                           body=json.dumps({'name': node}),
                           headers={'Host': 'localhost', 'Content-Type': 'application/json'})
        response = connection.getresponse()
        assert response.status == 204, (response.status, response.read())
    finally:
        connection.close()


def request_via_proxy(proxy_port, address, port):
    connection = http.client.HTTPConnection('127.0.0.1', proxy_port, timeout=3)
    try:
        connection.request('GET', f'http://{address}:{port}/test')
        response = connection.getresponse()
        assert response.status == 200, response.status
        return response.read()
    finally:
        connection.close()


def run(binary):
    pool = deepcopy(template['proxy-providers']['个人组网节点池'])
    assert pool['payload'] == [{'name': 'EasyTier-本地', 'type': 'socks5',
                                'server': '127.0.0.1', 'port': 12808, 'udp': False}]
    personal = deepcopy(next(g for g in template['proxy-groups'] if g['name'] == '个人组网'))
    ordinary = deepcopy(next(g for g in template['proxy-groups'] if g['name'] == '默认手动'))
    ordinary.update(name='普通手动测试', proxies=['DIRECT'])
    rules = [rule for rule in template['rules'] if ',个人组网,' in rule]
    assert len(rules) == 2

    socks = socketserver.ThreadingTCPServer(('127.0.0.1', 0), MockSocks5)
    socks.daemon_threads = True
    socks.destinations = []
    direct = ThreadingHTTPServer(('127.0.0.1', 0), DirectHTTP)
    for server in (socks, direct):
        threading.Thread(target=server.serve_forever, daemon=True).start()
    # Use an ephemeral fixture port, never bind to the user's actual 12808 service.
    pool['payload'][0]['port'] = socks.server_address[1]
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        mixed_port = listener.getsockname()[1]
    process = None
    try:
        with tempfile.TemporaryDirectory(prefix='.mihomo-personal-', dir=ROOT / 'tests') as directory:
            root = Path(directory)
            sock = root / 'controller.sock'
            config = {
                'mixed-port': mixed_port, 'bind-address': '127.0.0.1',
                'log-level': 'error', 'ipv6': False,
                'proxies': [{'name': '普通测试', 'type': 'http', 'server': '127.0.0.1', 'port': 9}],
                'proxy-providers': {'个人组网节点池': pool},
                'proxy-groups': [personal, ordinary],
                'rules': rules + ['IP-CIDR,10.0.0.0/8,DIRECT,no-resolve', 'MATCH,DIRECT'],
            }
            source = root / 'config.json'
            source.write_text(json.dumps(config, ensure_ascii=False))
            subprocess.run([binary, '-t', '-d', directory, '-f', str(source)],
                           check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            with (root / 'core.log').open('w+') as log:
                process = subprocess.Popen([
                    binary, '-d', directory, '-f', str(source), '-ext-ctl-unix', str(sock),
                ], stdout=log, stderr=subprocess.STDOUT)
                try:
                    proxies = wait_for(sock, {'个人组网': 'DIRECT'}, process)
                    assert proxies['个人组网']['all'] == ['DIRECT', 'EasyTier-本地']
                    assert proxies['普通手动测试']['all'] == ['DIRECT', '普通测试']
                    assert request_via_proxy(mixed_port, '127.0.0.1', direct.server_port) == b'direct'
                    assert socks.destinations == []

                    select(sock, 'EasyTier-本地')
                    wait_for(sock, {'个人组网': 'EasyTier-本地'}, process)
                    for address in ('10.66.254.253', '10.10.110.253'):
                        assert request_via_proxy(mixed_port, address, 80) == b'easyTier'
                    assert socks.destinations == [('10.66.254.253', 80), ('10.10.110.253', 80)]
                    assert request_via_proxy(mixed_port, '127.0.0.1', direct.server_port) == b'direct'
                    assert len(socks.destinations) == 2

                    select(sock, 'DIRECT')
                    wait_for(sock, {'个人组网': 'DIRECT'}, process)
                    assert fetch(sock, '/proxies')['proxies']['普通手动测试']['now'] == 'DIRECT'
                except Exception:
                    log.flush()
                    log.seek(0)
                    print(log.read(), file=sys.stderr)
                    raise
    finally:
        if process is not None and process.poll() is None:
            process.terminate()
            process.wait(timeout=5)
        for server in (socks, direct):
            server.shutdown()
            server.server_close()


if __name__ == '__main__':
    run(sys.argv[1] if len(sys.argv) > 1 else 'mihomo')
    print('PASS: DIRECT default, local SOCKS5 selection, both ranges, normal traffic and node-pool isolation')
