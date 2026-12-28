#!/usr/bin/env python3
"""Real Xray server/client acceptance on macOS or Linux, without host service writes.

XRAY_BIN=/absolute/path/to/xray python3 lab/runtime_e2e.py --output /absolute/artifacts
The platform adapters replace package/init/ownership operations only. All Xray
validation, listener processes, TLS/REALITY, exports and proxied traffic are real.
Artifacts contain throwaway credentials and are kept in a private directory.
"""
import argparse
import base64
import concurrent.futures
import http.server
import json
import os
from pathlib import Path
import signal
import shutil
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse

ROOT = Path(__file__).resolve().parents[1]
ADAPTER = r'''
need_root() { :; }
id() { printf '0\n'; }
trusted_path() { case "$1" in "$LAB_ROOT"|"$LAB_ROOT"/*|"$XRAY_BIN") ;; *) die "E2E refuses host path: $1" ;; esac; }
detect_platform() { INIT=lab; }
install_deps() { detect_platform; PUBLIC_HOST=127.0.0.1; }
enable_bbr() { :; }
service_file_path() { SERVICE_FILE="$XRAY_DIR/xray.service"; }
write_service() {
  SERVICE_FILE="$XRAY_DIR/xray.service"
  printf '%s\n' "$XRAY_BIN run -config $XRAY_DIR/config.json" > "$SERVICE_FILE"
  [ "${LAB_REGISTER_FAIL:-0}" != 1 ] || return 1
}
service_enable() { :; }
service_action() { "$LAB_PYTHON" "$LAB_CONTROL" "$XRAY_DIR" "$2"; }
service_diagnostics() { tail -n 15 "$XRAY_DIR/runtime.log" >&2 || true; }
ensure_cron() { :; }
stat() {
  if [ "$(uname -s)" = Darwin ] && [ "$1" = -c ] && [ "$2" = %i ]; then
    command stat -f %i "$3"
  else command stat "$@"; fi
}
'''


def free_port():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


def alive(pid):
    try:
        os.kill(pid, 0)
        result = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True)
        return bool(result.stdout.strip()) and not result.stdout.strip().startswith('Z')
    except ProcessLookupError:
        return False


def service_control(folder, action):
    """An isolated service adapter backed by an actual official Xray process."""
    folder = Path(folder)
    pidfile = folder / 'pid'
    pid = int(pidfile.read_text()) if pidfile.exists() else 0
    if action == 'status':
        return 0 if pid and alive(pid) else 1
    if action in ('stop', 'restart') and pid and alive(pid):
        os.kill(pid, signal.SIGTERM)
        for _ in range(60):
            if not alive(pid):
                break
            time.sleep(.05)
    if action == 'stop':
        return 0
    if action in ('start', 'restart'):
        # Concrete failure injection: start the real process with a conflicting
        # OS listener, or fail registration before it. No simulated Xray result.
        config = json.loads((folder / 'config.json').read_text())
        # New Xray blocks loopback destinations by default. Permit exactly our
        # local HTTP target in a runtime-only copy, keeping deployment files and
        # their default policy unchanged. All transport/auth/filter rules persist.
        for outbound in config.get('outbounds', []):
            if outbound['protocol'] == 'freedom' and outbound.get('tag') != 'reality-filter-direct':
                outbound.setdefault('settings', {})['finalRules'] = [dict(action='allow', ip=['127.0.0.1/32'])]
        fault = folder / 'fail-next-start'
        if fault.exists():
            fault.rename(folder / 'failed-start-used')
            config['inbounds'].append(dict(tag='LabUnassigned', listen='192.0.2.123', port=free_port(),
                                           protocol='dokodemo-door', settings=dict(address='127.0.0.1', port=80)))
        runtime = folder / 'runtime-lab.json'
        runtime.write_text(json.dumps(config, indent=2))
        with (folder / 'runtime.log').open('ab') as log:
            proc = subprocess.Popen([os.environ['XRAY_BIN'], 'run', '-config', str(runtime)],
                                    stdout=log, stderr=log, start_new_session=True)
        pidfile.write_text(str(proc.pid))
        time.sleep(.3)
        return 0 if proc.poll() is None else 1
    return 1


class Target(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def do_GET(self):
        body = self.server.payload if self.path == '/large' else b'vpn-nat-real-e2e\n'
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Acceptance:
    def __init__(self, output, binary):
        self.output = output
        output.mkdir(parents=True, exist_ok=False)
        output.chmod(0o700)
        self.binary = binary
        self.results = []
        self.children = []
        self.folders = []
        self.step = 0
        self.target = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Target)
        self.target.daemon_threads = True
        self.target.payload = bytes(range(256)) * 8192
        threading.Thread(target=self.target.serve_forever, daemon=True).start()
        self.target_url = 'http://127.0.0.1:%d' % self.target.server_port
        self.env = dict(os.environ, XRAY_BIN=str(binary), LAB_ROOT=str(output),
                        LAB_PYTHON=sys.executable, LAB_CONTROL=str(Path(__file__).resolve()),
                        PYTHONUNBUFFERED='1')
        self.sni = os.environ.get('E2E_SNI', 'www.nvidia.com')
        self.env['SERVER_NAME'] = self.sni
        for name in ('xray-installer.sh', 'xray-manager.sh'):
            source = (ROOT / name).read_text()
            assert source.endswith('main "$@"\n')
            (output / name).write_text(source.removesuffix('main "$@"\n') + ADAPTER + '\nmain "$@"\n')
        # cron is deliberately kept inside the sandbox. The real sampler and
        # actual StatsService are exercised, not a fixture stats response.
        tools = output / 'tools'
        tools.mkdir()
        if os.environ.get('E2E_CURL'):
            (tools / 'curl').symlink_to(Path(os.environ['E2E_CURL']).resolve())
        crontab = tools / 'crontab'
        crontab.write_text('#!/bin/sh\nif [ "$1" = -l ]; then cat "$XRAY_DIR/crontab" 2>/dev/null; else cat > "$XRAY_DIR/crontab"; fi\n')
        crontab.chmod(0o700)
        openssl3 = Path('/opt/homebrew/opt/openssl@3/bin')
        extra_tools = str(openssl3) + os.pathsep if openssl3.exists() else ''
        self.env['PATH'] = str(tools) + os.pathsep + extra_tools + os.environ['PATH']
        version = subprocess.check_output([str(binary), 'version'], text=True)
        (output / 'version.txt').write_text(version)
        (output / 'REPRODUCE.md').write_text(
            '# Reproduce\n\nRun from the repository root with the same official binary:\n\n'
            '```sh\nXRAY_BIN=%s E2E_SNI=%s E2E_CURL=%s python3 lab/runtime_e2e.py --output /private/tmp/vpn-nat-next-run\n```\n\n'
            'Each numbered log records arguments, terminal input and output. Configurations, client exports, '
            'server logs and results.json are retained. Only package management, init integration, cron installation '
            'and root-path checks use a platform adapter. A runtime-only config copy allows exactly 127.0.0.1/32 '
            'in freedom finalRules for the local HTTP target; deployment files retain default policies. '
            'Transport, authentication, fallback rules, networking and Xray validation run unchanged.\n' %
            (binary, self.sni, os.environ.get('E2E_CURL', 'curl')))

    def record(self, name, **details):
        self.results.append(dict(name=name, status='passed', **details))
        print('PASS', name, flush=True)

    def command(self, folder, script, args=(), text='', ok=True, **extra):
        self.step += 1
        env = dict(self.env, XRAY_DIR=str(folder), CONFIG=str(folder / 'config.json'),
                   STATE=str(folder / 'manager-state.json'), LOG_DIR=str(folder / 'logs'), **extra)
        cmd = ['dash', str(self.output / script), *args]
        proc = subprocess.run(cmd, input=text, capture_output=True, text=True, env=env, timeout=140)
        (self.output / ('%03d-%s.log' % (self.step, script))).write_text(
            json.dumps(dict(args=args, input=text, returncode=proc.returncode), ensure_ascii=False) +
            '\nSTDOUT\n' + proc.stdout + '\nSTDERR\n' + proc.stderr)
        if ok and proc.returncode:
            raise AssertionError('Command failed: %s\n%s\n%s' % (args, proc.stdout, proc.stderr))
        if not ok and not proc.returncode:
            raise AssertionError('Expected failure: %s\n%s' % (args, proc.stdout))
        assert not (folder / '.manager.lock').exists(), 'transaction lock leaked'
        return proc

    def install(self, folder, name, profile, port, role='direct', method='aes-128-gcm', upstream=None, tls=None):
        if not folder.exists():
            folder.mkdir()
            self.folders.append(folder)
        lines = [name, '1' if role == 'direct' else '2']
        if role != 'direct':
            lines.append('1' if role == 'relay' else '2')
        if role != 'landing':
            lines.append(str(profile))
        lines += ['2', str(port)]
        if role != 'landing':
            if profile == 4:
                lines += ['vpn.e2e.test', str(tls[0]), str(tls[1])]
            else:
                lines += ['1']  # actual TLS verification of speed.cloudflare.com
            if profile in (2, 4):
                lines += ['/runtime-' + name, 'auto']
            if profile == 3:
                lines += ['runtime' + name]
            if role == 'relay':
                lines += ['1', '127.0.0.1', str(upstream[0]), method, upstream[1]]
        else:
            lines += [method]
        lines += ['127.0.0.1']
        return self.command(folder, 'xray-installer.sh', text='\n'.join(lines) + '\n')

    def manager(self, folder, action, tag, text='', ok=True):
        return self.command(folder, 'xray-manager.sh', ['--action', action, tag], text, ok)

    def export(self, folder, tag, fmt='xray', ok=True):
        proc = self.command(folder, 'xray-manager.sh', ['--export', fmt, tag], 'y\n', ok)
        path = folder / ('export-%s-%s.json' % (tag, fmt))
        path.write_text(proc.stdout)
        return path, proc

    def client(self, path, mutate=None):
        cfg = json.loads(path.read_text())
        port = free_port()
        cfg['inbounds'][0]['port'] = port
        if mutate:
            mutate(cfg)
        dest = path.with_name(path.stem + '-runtime-%d.json' % port)
        dest.write_text(json.dumps(cfg, indent=2))
        log = dest.with_suffix('.log').open('wb')
        proc = subprocess.Popen([str(self.binary), 'run', '-config', str(dest)], stdout=log, stderr=log)
        log.close()
        self.children.append(proc)
        for _ in range(50):
            if proc.poll() is not None:
                raise AssertionError('Client exited: ' + dest.with_suffix('.log').read_text())
            try:
                with socket.create_connection(('127.0.0.1', port), .1):
                    return proc, port
            except OSError:
                time.sleep(.1)
        raise AssertionError('Client not listening')

    def request(self, port, path='/', body=None, ok=True):
        cmd = ['curl', '--noproxy', '', '--proxy', 'socks5h://127.0.0.1:%d' % port,
               '--silent', '--show-error', '--fail', '--connect-timeout', '4', '--max-time', '20']
        if body is not None:
            cmd += ['--data-binary', '@-']
        proc = subprocess.run(cmd + [self.target_url + path], input=body, capture_output=True, timeout=25)
        if ok:
            assert proc.returncode == 0, proc.stderr.decode()
            expected = body if body is not None else self.target.payload if path == '/large' else b'vpn-nat-real-e2e\n'
            assert proc.stdout == expected, 'proxied data mismatch'
        else:
            assert proc.returncode != 0, 'invalid client unexpectedly connected'
        return len(proc.stdout)

    def traffic(self, folder, name, tls_cert=None):
        path, _ = self.export(folder, name)
        mutate = None
        if tls_cert:
            def mutate(cfg):
                cfg['outbounds'][0]['streamSettings']['tlsSettings']['certificates'] = [
                    dict(usage='verify', certificateFile=str(tls_cert))]
        proc, port = self.client(path, mutate)
        try:
            self.request(port)
            self.request(port, '/large')
            self.request(port, '/echo', self.target.payload)
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
                sizes = list(pool.map(lambda _: self.request(port, '/large'), range(8)))
            assert sum(sizes) == 8 * len(self.target.payload)
        finally:
            proc.terminate()
            proc.wait(timeout=5)

    def fallback(self, port):
        evidence = {}
        for name, hostname, allowed in [('exact', self.sni, True),
                                         ('unknown', 'example.org', False), ('no-sni', None, False)]:
            context = ssl.create_default_context()
            if not hostname:
                context.check_hostname = False
            success = False
            try:
                with socket.create_connection(('127.0.0.1', port), 4) as sock:
                    sock.settimeout(8)
                    with context.wrap_socket(sock, server_hostname=hostname) as secure:
                        success = True
                        evidence[name] = secure.version()
            except (OSError, ssl.SSLError) as exc:
                evidence[name] = str(exc)
            assert success == allowed, 'fallback %s: %s' % (name, evidence[name])
        with socket.create_connection(('127.0.0.1', port), 4) as sock:
            sock.settimeout(5)
            sock.sendall(('GET / HTTP/1.1\r\nHost: %s\r\n\r\n' % self.sni).encode())
            try:
                answer = sock.recv(4096)
            except ConnectionResetError:
                answer = b''
            assert not answer, 'plaintext fallback leaked to upstream'
        (self.output / 'fallback-evidence.json').write_text(json.dumps(evidence, indent=2))

    def foundation(self):
        folder = self.output / 'multi'
        rawport = free_port()
        self.install(folder, 'Raw', 1, rawport)
        self.traffic(folder, 'Raw')
        self.fallback(rawport)
        self.record('TCP Vision transfer and exact/no/unknown-SNI fallback')
        self.install(folder, 'Xhttp', 2, free_port())
        self.traffic(folder, 'Xhttp')
        self.record('XHTTP Reality auto: 2 MiB upload/download and 8 concurrent downloads')
        for mode in ('packet-up', 'stream-up', 'stream-one'):
            self.manager(folder, 'edit', 'Xhttp', '8\n/mode-' + mode + '\n' + mode + '\n')
            self.traffic(folder, 'Xhttp')
            self.record('XHTTP Reality ' + mode)
        self.install(folder, 'Grpc', 3, free_port())
        self.traffic(folder, 'Grpc')
        self.record('gRPC Reality real transfer')
        for name, method in [('SS', 'aes-128-gcm'), ('ChaCha', 'chacha20-ietf-poly1305'),
                             ('SS2022', '2022-blake3-aes-128-gcm'), ('SS256', '2022-blake3-aes-256-gcm')]:
            self.install(folder, name, None, free_port(), 'landing', method)
            self.traffic(folder, name)
            for fmt in ('singbox', 'mihomo', 'uri', 'subscription'):
                path, _ = self.export(folder, name, fmt)
                if fmt in ('singbox', 'mihomo'):
                    json.loads(path.read_text())
                if fmt == 'subscription':
                    assert base64.b64decode(path.read_text()).startswith(b'ss://')
            self.record(method + ' real transfer and exports')
        cfg = json.loads((folder / 'config.json').read_text())
        landing = next(i for i in cfg['inbounds'] if i['tag'] == 'SS2022')
        self.install(folder, 'Relay', 2, free_port(), 'relay', '2022-blake3-aes-128-gcm',
                     (landing['port'], landing['settings']['password']))
        self.traffic(folder, 'Relay')
        self.record('XHTTP Reality -> real Shadowsocks 2022 landing -> HTTP target')
        for name in ('Raw', 'Grpc'):
            for fmt in ('singbox', 'mihomo'):
                path, _ = self.export(folder, name, fmt)
                json.loads(path.read_text())
        for fmt in ('singbox', 'mihomo'):
            self.export(folder, 'Xhttp', fmt, ok=False)
        self.record('export matrix, XHTTP unsupported format rejection')
        path, _ = self.export(folder, 'Xhttp')
        def wrong_uuid(cfg):
            cfg['outbounds'][0]['settings']['vnext'][0]['users'][0]['id'] = '00000000-0000-4000-8000-000000000001'
        proc, port = self.client(path, wrong_uuid)
        self.request(port, ok=False)
        proc.terminate(); proc.wait(timeout=5)
        def wrong_path(cfg):
            cfg['outbounds'][0]['streamSettings']['xhttpSettings']['path'] = '/wrong-path'
        proc, port = self.client(path, wrong_path)
        self.request(port, ok=False)
        proc.terminate(); proc.wait(timeout=5)
        self.record('wrong UUID and XHTTP path are rejected by real server')
        self.manager(folder, 'rename', 'Xhttp', 'Renamed\n')
        self.manager(folder, 'disable', 'Renamed')
        state = json.loads((folder / 'manager-state.json').read_text())
        assert state['nodes']['Renamed']['disabled']
        self.manager(folder, 'enable', 'Renamed')
        self.traffic(folder, 'Renamed')
        self.manager(folder, 'max', 'Renamed', '1\n', ok=False)
        self.record('rename/disable/enable retain XHTTP; Mux soft limit rejected')
        before = (folder / 'config.json').read_text(), (folder / 'manager-state.json').read_text()
        self.manager(folder, 'edit', 'Raw', '4\nfoo.cloudflare.com\n', ok=False)
        assert before == ((folder / 'config.json').read_text(), (folder / 'manager-state.json').read_text())
        self.record('invalid SNI leaves original files intact')
        # A real occupied socket must be rejected before restarting any nodes.
        with socket.socket() as occupied:
            occupied.bind(('0.0.0.0', 0)); occupied.listen()
            port = occupied.getsockname()[1]
            self.manager(folder, 'edit', 'Raw', '1\n%d\n' % port, ok=False)
        assert before == ((folder / 'config.json').read_text(), (folder / 'manager-state.json').read_text())
        self.record('real occupied port rejected before interrupting working nodes')
        # Force exactly one actual Xray process to fail to bind an unassigned IP.
        # Recovery must start a real process using the original deployment again.
        (folder / 'fail-next-start').write_text('bind failure, once')
        self.manager(folder, 'disable', 'SS256', ok=False)
        assert before == ((folder / 'config.json').read_text(), (folder / 'manager-state.json').read_text())
        self.traffic(folder, 'Raw')
        self.record('actual process bind failure restores configuration, state and live traffic')
        # Absent state is a distinct recovery condition.
        absent = self.output / 'absent-state'
        absent.mkdir(); self.folders.append(absent)
        (absent / 'config.json').write_text(json.dumps(dict(inbounds=[], outbounds=[dict(protocol='freedom')])))
        self.command(absent, 'xray-manager.sh', ['--action', 'enable', 'NoSuchNode'], ok=False)
        assert not (absent / 'manager-state.json').exists()
        self.record('missing node/absent state does not create state file')
    def finish(self, phase='tls'):
        folder = self.output / 'multi'
        # TLS uses a throwaway CA; only the isolated client trusts it. No insecure flag.
        if phase == 'tls':
            cert, key = self.output / 'tls-cert.pem', self.output / 'tls-key.pem'
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
                            '-nodes', '-keyout', str(key), '-out', str(cert), '-days', '2', '-subj', '/CN=vpn.e2e.test',
                            '-addext', 'subjectAltName=DNS:vpn.e2e.test'], check=True, capture_output=True, env=self.env)
            self.install(folder, 'Tls', 4, free_port(), tls=(cert, key))
            self.traffic(folder, 'Tls', cert)
            self.record('XHTTP TLS own-certificate transfer with real trust validation')
            self.manager(folder, 'enable_stats', 'Raw')
            self.traffic(folder, 'Raw')
            self.command(folder, 'xray-manager.sh', ['--sample'])
            state = json.loads((folder / 'manager-state.json').read_text())
            assert state['nodes']['Raw']['download_bytes'] > 2 * 1024 * 1024
            assert state['nodes']['Raw']['upload_bytes'] > 2 * 1024 * 1024
            self.record('real StatsService samples actual uploaded/downloaded bytes')
        self.manager(folder, 'enable_logs', 'Raw', 'y\n')
        self.traffic(folder, 'Raw')
        self.command(folder, 'xray-manager.sh', ['--sample'])
        assert 'target=' in (folder / 'logs' / 'Raw-connections.log').read_text()
        self.record('real Xray access log parsed into node connection log')
        self.manager(folder, 'quota', 'Raw', '1\n31\ny\n')
        state = json.loads((folder / 'manager-state.json').read_text())
        node = state['nodes']['Raw']
        node['download_bytes'] = node.get('quota_base_bytes', 0) + 2 * 1073741824
        (folder / 'manager-state.json').write_text(json.dumps(state))
        self.command(folder, 'xray-manager.sh', ['--sample'])
        state = json.loads((folder / 'manager-state.json').read_text())
        assert state['nodes']['Raw']['disabled_reason'] == 'monthly_quota'
        self.manager(folder, 'enable', 'Raw', ok=False)
        self.manager(folder, 'quota', 'Raw', '0\n')
        self.traffic(folder, 'Raw')
        self.record('quota enforcement, exhausted enable rejection and quota cancellation recovery')
        # IPv6 export must not confuse host colons and port delimiter.
        self.manager(folder, 'edit', 'Raw', '3\n2001:db8::1\n')
        uri_path, _ = self.export(folder, 'Raw', 'uri')
        uri = urllib.parse.urlsplit(uri_path.read_text().strip())
        assert uri.hostname == '2001:db8::1'
        self.manager(folder, 'edit', 'Raw', '3\n127.0.0.1\n')
        self.record('IPv6 URI round trip')
        # Failed service registration must roll back before declaring success.
        failed = self.output / 'registration-failure'
        failed.mkdir(); self.folders.append(failed)
        proc = self.command(failed, 'xray-installer.sh', text='Fail\n2\n2\n2\n%d\naes-128-gcm\n127.0.0.1\n' % free_port(),
                            ok=False, LAB_REGISTER_FAIL='1')
        assert not (failed / 'config.json').exists() and not (failed / 'manager-state.json').exists(), proc.stderr
        assert not (failed / 'xray.service').exists()
        self.record('first-install registration failure removes only newly created deployment files')

    def close(self):
        for proc in self.children:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)
        for folder in self.folders:
            service_control(folder, 'stop')
        self.target.shutdown()
        (self.output / 'results.json').write_text(json.dumps(self.results, indent=2, ensure_ascii=False))


def main():
    if len(sys.argv) == 3 and sys.argv[2] in ('start', 'stop', 'restart', 'status'):
        raise SystemExit(service_control(sys.argv[1], sys.argv[2]))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--resume', type=Path, help='Reuse a completed foundation and continue TLS/stats/quota acceptance')
    parser.add_argument('--resume-phase', choices=['tls', 'telemetry'], default='tls')
    args = parser.parse_args()
    binary = Path(os.environ['XRAY_BIN']).resolve()
    suite = Acceptance(args.output.resolve(), binary)
    try:
        if args.resume:
            previous = json.loads((args.resume / 'results.json').read_text())
            assert any(r['name'] == 'missing node/absent state does not create state file' and r['status'] == 'passed'
                       for r in previous), 'source has no completed foundation'
            folder = suite.output / 'multi'
            folder.mkdir()
            suite.folders.append(folder)
            for name in ('config.json', 'manager-state.json'):
                shutil.copy2(args.resume / 'multi' / name, folder / name)
            config = json.loads((folder / 'config.json').read_text())
            if config.get('log', {}).get('access') not in (None, 'none', ''):
                (folder / 'logs').mkdir()
                config['log']['access'] = str(folder / 'logs' / 'access.log')
                (folder / 'config.json').write_text(json.dumps(config, indent=2))
            for path in (args.resume / 'multi').glob('client-*.json'):
                shutil.copy2(path, folder / path.name)
            suite.results.extend(dict(r, evidence_source=str(args.resume.resolve())) for r in previous if r['status'] == 'passed')
            with (suite.output / 'REPRODUCE.md').open('a') as record:
                record.write('\nFoundation reused from %s; this run used --resume %s.\n' % (args.resume, args.resume))
            assert service_control(folder, 'start') == 0
        else:
            suite.foundation()
        suite.finish(args.resume_phase)
    except Exception as exc:
        suite.results.append(dict(name='acceptance interrupted', status='failed', detail=str(exc)))
        raise
    finally:
        suite.close()
    print('Artifacts:', args.output)


if __name__ == '__main__':
    main()
