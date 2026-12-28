#!/usr/bin/env python3
"""Real Xray SOCKS5 relay acceptance; retains all configs, steps and logs.

XRAY_BIN=/path/xray E2E_CURL=/path/curl python3 lab/socks_relay_e2e.py --output /path/new-artifacts
Failure modes: auth/noauth mismatch, credential escaping and byte limits, UDP
association, IPv6 addressing, SS switching, disabled/renamed routes, accidental
direct fallback, secret export, cancelled writes, and actual restart rollback.
"""
import argparse
import json
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True
from runtime_e2e import Acceptance, free_port, service_control


def udp_roundtrip(suite, client_port):
    """Use the real client's SOCKS5 UDP ASSOCIATE and a real UDP echo target."""
    payload = b'vpn-nat-socks-udp:' + bytes(range(256)) * 4
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as target:
        target.bind(('127.0.0.1', 0))
        target.settimeout(10)
        received = []
        def echo():
            try:
                data, peer = target.recvfrom(65535)
                received.append(data)
                target.sendto(data, peer)
            except OSError as exc:
                received.append(str(exc))
        worker = threading.Thread(target=echo, daemon=True)
        worker.start()
        with socket.create_connection(('127.0.0.1', client_port), 3) as control:
            control.settimeout(8)
            control.sendall(b'\x05\x01\x00')
            assert control.recv(2) == b'\x05\x00', 'local SOCKS handshake'
            control.sendall(b'\x05\x03\x00\x01' + b'\x00' * 6)
            response = control.recv(64)
            assert response[:4] == b'\x05\x00\x00\x01', response.hex()
            endpoint = (socket.inet_ntoa(response[4:8]), struct.unpack('!H', response[8:10])[0])
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
                client.settimeout(10)
                packet = b'\x00\x00\x00\x01' + socket.inet_aton('127.0.0.1') + struct.pack('!H', target.getsockname()[1]) + payload
                client.sendto(packet, endpoint)
                reply, _ = client.recvfrom(65535)
                assert reply[:4] == b'\x00\x00\x00\x01', reply.hex()
                assert reply[10:] == payload
        worker.join(timeout=2)
        assert received == [payload], received
    (suite.output / 'udp-evidence.json').write_text(json.dumps(dict(
        association_reply=response.hex(), sent_bytes=len(payload), received_bytes=len(reply) - 10,
        actual_target_received=True), indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    suite = Acceptance(args.output.resolve(), Path(os.environ['XRAY_BIN']).resolve())
    folder = suite.output / 'relay'
    folder.mkdir(); suite.folders.append(folder)
    landing = suite.output / 'socks-landing'
    landing.mkdir(); suite.folders.append(landing)
    user, password = 'relay 测试\'"/@:%', 'pa ss 测试\\\'"$@:/%&=+'
    auth_port, open_port, v6_port = free_port(), free_port(), free_port()
    config = dict(log=dict(loglevel='warning', access=str(landing / 'access.log')), inbounds=[
        dict(tag='SocksAuth', listen='127.0.0.1', port=auth_port, protocol='socks',
             settings=dict(auth='password', accounts=[dict(user=user, **{'pass': password})], udp=True)),
        dict(tag='SocksOpen', listen='127.0.0.1', port=open_port, protocol='socks',
             settings=dict(auth='noauth', udp=True)),
        dict(tag='SocksIPv6', listen='::1', port=v6_port, protocol='socks',
             settings=dict(auth='password', accounts=[dict(user=user, **{'pass': password})], udp=True)),
    ], outbounds=[dict(tag='LandingDirect', protocol='freedom')])
    (landing / 'config.json').write_text(json.dumps(config, indent=2))
    with (suite.output / 'REPRODUCE.md').open('a') as record:
        record.write('\nSOCKS acceptance entry point: `XRAY_BIN=%s E2E_CURL=%s python3 lab/socks_relay_e2e.py --output /private/tmp/vpn-nat-socks-next`.\n' %
                     (suite.binary, os.environ.get('E2E_CURL', 'curl')))

    def install(name, profile, upstream_port, username=None, host='127.0.0.1'):
        lines = [name, '2', '1', str(profile), '2', str(free_port()), '1']
        if profile == 2:
            lines += ['/socks-' + name, 'auto']
        elif profile == 3:
            lines += ['socks' + name]
        lines += ['2', host, str(upstream_port), '1' if username else '2']
        if username:
            lines += [username, password]
        lines += ['127.0.0.1']
        return suite.command(folder, 'xray-installer.sh', text='\n'.join(lines) + '\n')

    def edit(name, upstream_port, username=None, secret=password, host='127.0.0.1'):
        lines = ['7', '2', host, str(upstream_port), '1' if username else '2']
        if username:
            lines += [username, secret]
        return suite.manager(folder, 'edit', name, '\n'.join(lines) + '\n')

    def outbound(name):
        return next(o for o in json.loads((folder / 'config.json').read_text())['outbounds'] if o.get('tag') == name + 'Out')

    def files():
        return ((folder / 'config.json').read_text(), (folder / 'manager-state.json').read_text())

    try:
        assert service_control(landing, 'start') == 0
        install('SocksXhttp', 2, auth_port, user)
        suite.traffic(folder, 'SocksXhttp')
        assert outbound('SocksXhttp')['settings']['servers'][0]['users'] == [dict(user=user, **{'pass': password})]
        assert 'SocksAuth' in (landing / 'access.log').read_text()
        suite.record('XHTTP Reality -> authenticated SOCKS5 -> real HTTP: escaped Unicode credentials, 2 MiB uploads/downloads, 8 concurrent streams')
        exported, _ = suite.export(folder, 'SocksXhttp')
        proc, local_port = suite.client(exported)
        try:
            udp_roundtrip(suite, local_port)
        finally:
            proc.terminate(); proc.wait(timeout=5)
        suite.record('real UDP echo through VLESS XHTTP and authenticated SOCKS5 UDP ASSOCIATE')
        for name, profile, port, username in [('SocksRaw', 1, open_port, None), ('SocksGrpc', 3, auth_port, user)]:
            install(name, profile, port, username)
            suite.traffic(folder, name)
            suite.record(('TCP Vision' if profile == 1 else 'gRPC Reality') + ' -> real SOCKS5 landing -> bidirectional concurrent traffic')
        # Downstream clients never need the private credentials of the landing.
        for fmt in ('uri', 'subscription', 'xray', 'singbox', 'mihomo'):
            path, _ = suite.export(folder, 'SocksRaw', fmt)
            assert 'SocksOpen' not in path.read_text()
        assert user not in exported.read_text() and password not in exported.read_text()
        suite.record('downstream export matrix retains VLESS entry and excludes landing credentials')
        original = next(i for i in json.loads(files()[0])['inbounds'] if i['tag'] == 'SocksXhttp')
        edit('SocksXhttp', auth_port, user, secret='wrong-password')
        path, _ = suite.export(folder, 'SocksXhttp')
        proc, port = suite.client(path)
        try:
            suite.request(port, ok=False)
        finally:
            proc.terminate(); proc.wait(timeout=5)
        suite.record('incorrect SOCKS5 authentication fails without direct fallback')
        edit('SocksXhttp', open_port)
        assert 'users' not in outbound('SocksXhttp')['settings']['servers'][0]
        suite.traffic(folder, 'SocksXhttp')
        suite.record('manager changes authenticated SOCKS5 to noauth and removes credentials')
        edit('SocksXhttp', v6_port, user, host='::1')
        suite.traffic(folder, 'SocksXhttp')
        suite.record('manager changes noauth to authenticated IPv6 SOCKS5 landing')
        # Cover current flat settings imported from newer Xray configurations.
        config = json.loads(files()[0])
        current = next(o for o in config['outbounds'] if o.get('tag') == 'SocksXhttpOut')
        server = current['settings']['servers'][0]
        current['settings'] = dict(address=server['address'], port=server['port'], user=user, **{'pass': password})
        (folder / 'config.json').write_text(json.dumps(config, indent=2))
        edit('SocksXhttp', auth_port, user)
        assert 'servers' not in outbound('SocksXhttp')['settings']
        suite.traffic(folder, 'SocksXhttp')
        suite.record('manager edits current flat SOCKS5 configuration without changing its schema')
        before = files()
        for text in ('7\n0\n', '7\n2\n\n', '7\n2\n127.0.0.1\n%d\n1\n\n' % auth_port):
            suite.manager(folder, 'edit', 'SocksXhttp', text)
            assert files() == before
        too_long = 'a' * 256
        suite.manager(folder, 'edit', 'SocksXhttp', '7\n2\n127.0.0.1\n%d\n1\n%s\nx\n' % (auth_port, too_long), ok=False)
        assert files() == before
        suite.manager(folder, 'edit', 'SocksXhttp', '7\n2\n127.0.0.1\n01080\n', ok=False)
        assert files() == before
        suite.record('cancelled edits, oversized SOCKS5 credentials and invalid ports preserve config/state')
        ss_port = free_port()
        suite.install(folder, 'SocksTestSS', None, ss_port, 'landing', '2022-blake3-aes-128-gcm')
        ss = json.loads((folder / 'manager-state.json').read_text())['nodes']['SocksTestSS']['inbound']
        suite.manager(folder, 'edit', 'SocksXhttp', '7\n1\n127.0.0.1\n%d\n2022-blake3-aes-128-gcm\n%s\n' % (ss_port, ss['settings']['password']))
        suite.traffic(folder, 'SocksXhttp')
        edit('SocksXhttp', auth_port, user)
        suite.traffic(folder, 'SocksXhttp')
        assert next(i for i in json.loads(files()[0])['inbounds'] if i['tag'] == 'SocksXhttp') == original
        suite.record('SOCKS5 <-> SS2022 switching preserves VLESS/XHTTP entry, route and real transfer')
        before = files()
        (folder / 'fail-next-start').write_text('actual one-time bind failure')
        suite.manager(folder, 'edit', 'SocksXhttp', '7\n2\n127.0.0.1\n%d\n2\n' % open_port, ok=False)
        assert files() == before
        suite.traffic(folder, 'SocksXhttp')
        suite.record('real Xray start failure rolls SOCKS5 config/state back and restores traffic')
        suite.manager(folder, 'disable', 'SocksXhttp')
        suite.manager(folder, 'rename', 'SocksXhttp', 'SocksRenamed\n')
        edit('SocksRenamed', open_port)
        suite.manager(folder, 'enable', 'SocksRenamed')
        suite.traffic(folder, 'SocksRenamed')
        assert outbound('SocksRenamed')['protocol'] == 'socks'
        suite.record('disabled SOCKS5 relay can be renamed, edited and enabled with route intact')
        # Existing SS relay installation still uses its prior default protocol.
        suite.install(folder, 'SSRegression', 2, free_port(), 'relay', '2022-blake3-aes-128-gcm', (ss_port, ss['settings']['password']))
        suite.traffic(folder, 'SSRegression')
        suite.record('existing Shadowsocks 2022 relay installation and real transfer still pass')
        # Generate real traffic while an interactive edit is awaiting input.
        # Commit must sample those bytes before restarting/resetting StatsService.
        suite.manager(folder, 'enable_stats', 'SocksRenamed')
        path, _ = suite.export(folder, 'SocksRenamed')
        client, port = suite.client(path)
        initial = json.loads(files()[1])['nodes']['SocksRenamed']
        env = dict(suite.env, XRAY_DIR=str(folder), CONFIG=str(folder / 'config.json'),
                   STATE=str(folder / 'manager-state.json'), LOG_DIR=str(folder / 'logs'))
        editor = subprocess.Popen(['dash', str(suite.output / 'xray-manager.sh'), '--action', 'edit', 'SocksRenamed'],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        prompt = b''
        try:
            deadline = time.monotonic() + 15
            while b'\xe9\x80\x89\xe6\x8b\xa9\xe9\x85\x8d\xe7\xbd\xae\xe9\xa1\xb9\xe7\x9b\xae' not in prompt:
                assert time.monotonic() < deadline and editor.poll() is None, prompt.decode(errors='replace')
                readable, _, _ = select.select([editor.stderr], [], [], 1)
                if readable:
                    prompt += os.read(editor.stderr.fileno(), 4096)
            suite.request(port, '/large')
            suite.request(port, '/echo', suite.target.payload)
            output, error = editor.communicate(b'8\n/stats-commit\nauto\n', timeout=30)
            (suite.output / 'stats-during-prompt.log').write_bytes(prompt + output + error)
            assert editor.returncode == 0, error.decode()
            current = json.loads(files()[1])['nodes']['SocksRenamed']
            up = current['upload_bytes'] - initial.get('upload_bytes', 0)
            down = current['download_bytes'] - initial.get('download_bytes', 0)
            assert up >= len(suite.target.payload) and down >= 2 * len(suite.target.payload), (up, down)
            (suite.output / 'stats-during-prompt.json').write_text(json.dumps(dict(upload_delta=up, download_delta=down), indent=2))
        finally:
            if editor.poll() is None:
                editor.terminate(); editor.wait(timeout=10)
            client.terminate(); client.wait(timeout=5)
        suite.traffic(folder, 'SocksRenamed')
        suite.record('traffic accumulated during interactive prompt is sampled before real service restart')
    except Exception as exc:
        suite.results.append(dict(name='SOCKS5 relay acceptance', status='failed', detail=str(exc)))
        raise
    finally:
        suite.close()
    print('Artifacts:', suite.output)


if __name__ == '__main__':
    main()
