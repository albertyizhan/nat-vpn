#!/usr/bin/env python3
"""Consume a runtime_e2e artifact using actual sing-box and Mihomo clients.

XRAY_BIN=/path/xray SINGBOX_BIN=/path/sing-box MIHOMO_BIN=/path/mihomo \
  python3 lab/client_formats_e2e.py --source /path/runtime-artifacts --output /path/new-artifacts
"""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import time

sys.dont_write_bytecode = True
from runtime_e2e import Acceptance, free_port, service_control


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--clients', nargs='+', choices=['singbox', 'mihomo'], default=['singbox', 'mihomo'])
    args = parser.parse_args()
    suite = Acceptance(args.output.resolve(), Path(os.environ['XRAY_BIN']).resolve())
    with (suite.output / 'REPRODUCE.md').open('a') as record:
        record.write('\nNative-client acceptance entry point (use the binaries recorded in *-version.txt):\n\n'
                     '```sh\nXRAY_BIN=/path/xray SINGBOX_BIN=/path/sing-box MIHOMO_BIN=/path/mihomo \\\n'
                     'python3 lab/client_formats_e2e.py --source %s --clients %s --output /private/tmp/vpn-nat-native-next\n```\n' %
                     (args.source.resolve(), ' '.join(args.clients)))
    folder = suite.output / 'native-server'
    folder.mkdir()
    suite.folders.append(folder)
    for name in ('config.json', 'manager-state.json'):
        shutil.copy2(args.source / 'multi' / name, folder / name)
    config = json.loads((folder / 'config.json').read_text())
    state = json.loads((folder / 'manager-state.json').read_text())
    # Keep this server independent of the source or any continued acceptance run.
    ports = {}
    for inbound in config['inbounds']:
        old = inbound['port']
        port = free_port()
        while port in ports.values():
            port = free_port()
        ports[old] = port
        inbound['port'] = port
    for inbound in config['inbounds']:
        reality = inbound.get('streamSettings', {}).get('realitySettings')
        if reality and reality.get('dest', '').startswith('127.0.0.1:'):
            reality['dest'] = '127.0.0.1:%d' % ports[int(reality['dest'].rsplit(':', 1)[1])]
        if inbound.get('tag') in state['nodes']:
            state['nodes'][inbound['tag']]['inbound'] = inbound
            state['nodes'][inbound['tag']]['public_port'] = inbound['port']
    for outbound in config.get('outbounds', []):
        for server in outbound.get('settings', {}).get('servers', []):
            if server['address'] == '127.0.0.1' and server['port'] in ports:
                server['port'] = ports[server['port']]
    (folder / 'manager-state.json').write_text(json.dumps(state, indent=2))
    if config.get('log', {}).get('access') not in (None, 'none', ''):
        (folder / 'logs').mkdir()
        config['log']['access'] = str(folder / 'logs' / 'access.log')
    (folder / 'config.json').write_text(json.dumps(config, indent=2))
    try:
        assert service_control(folder, 'start') == 0, 'server could not start; check for active source test processes'
        for fmt, envkey in [('singbox', 'SINGBOX_BIN'), ('mihomo', 'MIHOMO_BIN')]:
            if fmt not in args.clients:
                continue
            binary = Path(os.environ[envkey]).resolve()
            version = subprocess.check_output([str(binary), 'version' if fmt == 'singbox' else '-v'], text=True)
            (suite.output / (fmt + '-version.txt')).write_text(version)
            for name in ('Raw', 'Grpc', 'SS', 'ChaCha', 'SS2022', 'SS256'):
                source, _ = suite.export(folder, name, fmt)
                config = json.loads(source.read_text())
                port = free_port()
                home = suite.output / (fmt + '-' + name)
                home.mkdir()
                if fmt == 'singbox':
                    config['inbounds'][0]['listen_port'] = port
                    check = [str(binary), 'check', '-c']
                    launch = [str(binary), 'run', '-D', str(home), '-c']
                else:
                    config['mixed-port'] = port
                    check = [str(binary), '-t', '-d', str(home), '-f']
                    launch = [str(binary), '-d', str(home), '-f']
                client = home / 'client.json'
                client.write_text(json.dumps(config, indent=2))
                check_result = subprocess.run(check + [str(client)], capture_output=True, text=True, timeout=30)
                (home / 'validation.log').write_text(check_result.stdout + check_result.stderr)
                assert check_result.returncode == 0, (home / 'validation.log').read_text()
                with (home / 'runtime.log').open('wb') as log:
                    proc = subprocess.Popen(launch + [str(client)], stdout=log, stderr=log)
                suite.children.append(proc)
                try:
                    for _ in range(60):
                        if proc.poll() is not None:
                            raise AssertionError((home / 'runtime.log').read_text())
                        try:
                            with socket.create_connection(('127.0.0.1', port), .1):
                                break
                        except OSError:
                            time.sleep(.1)
                    else:
                        raise AssertionError('native client did not listen')
                    suite.request(port, '/large')
                    suite.request(port, '/echo', suite.target.payload)
                    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                        list(pool.map(lambda _: suite.request(port), range(4)))
                finally:
                    if proc.poll() is None:
                        proc.terminate()
                    proc.wait(timeout=10)
                suite.record(fmt + ' ' + name + ': actual config validation and bidirectional transfer')
    except Exception as exc:
        suite.results.append(dict(name='native client acceptance', status='failed', detail=str(exc)))
        raise
    finally:
        suite.close()
    print('Artifacts:', suite.output)


if __name__ == '__main__':
    main()
