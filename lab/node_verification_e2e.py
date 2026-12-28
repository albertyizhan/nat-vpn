#!/usr/bin/env python3
"""Exercise the node menu and exact client export against real Xray processes.

The forwarding socket reproduces distinct external/internal TCP ports, not
provider NAT. The HTTPS observer returns the real peer IP. On macOS only the
listener inspector is swapped from ss/proc to lsof and the lab service PID.
"""

import argparse
import http.server
import json
import os
from pathlib import Path
import select
import shlex
import socket
import socketserver
import ssl
import subprocess
import sys
import threading
import uuid

sys.dont_write_bytecode = True
from runtime_e2e import Acceptance, ROOT, free_port, service_control


class Observer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        body = (self.client_address[0] + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class TlsServer(http.server.ThreadingHTTPServer):
    def finish_request(self, request, client_address):
        request.settimeout(8)
        try:
            with self.tls.wrap_socket(request, server_side=True) as secure:
                super().finish_request(secure, client_address)
        except OSError:
            pass


class Forward(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            with socket.create_connection(("127.0.0.1", self.server.internal), 3) as internal:
                while ready := select.select([self.request, internal], [], [], 12)[0]:
                    for peer in ready:
                        data = peer.recv(32768)
                        if not data:
                            return
                        (internal if peer is self.request else self.request).sendall(data)
        except OSError:
            return


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if not ssl.HAS_TLSv1_3:
        parser.error("The lab needs a Python build with TLS 1.3 (for the local REALITY target).")
    suite = Acceptance(args.output.resolve(), Path(os.environ["XRAY_BIN"]).resolve())
    landing_source = os.environ.get("E2E_LANDING_SOURCE")
    environment = {"XRAY_BIN": str(suite.binary)}
    for name in ("E2E_LANDING_SOURCE", "E2E_CURL"):
        if name in os.environ:
            environment[name] = os.environ[name]
    reproduce = " ".join(f"{name}={shlex.quote(value)}" for name, value in environment.items())
    with (suite.output / "REPRODUCE.md").open("a") as record:
        record.write(
            "\n## Node verification\n\n"
            f"`{reproduce} {shlex.quote(sys.executable)} lab/node_verification_e2e.py "
            "--output /private/tmp/node-verification-next`.\n\n"
            "The lab uses a local TCP forwarder and a private HTTPS observer. "
            "The optional E2E_LANDING_SOURCE must be a second IP assigned to the test host.\n"
        )
    if sys.platform == "darwin":
        manager = suite.output / "xray-manager.sh"
        manager.write_text(manager.read_text().removesuffix('main "$@"\n') + '''
verify_listener() {
  lsof -nP -iTCP:"$1" -sTCP:LISTEN -t | grep -Fx "$(cat "$XRAY_DIR/pid")" >/dev/null
}
main "$@"
''')

    certificate = suite.output / "observer.crt"
    key = suite.output / "observer.key"
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
         "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1",
         "-keyout", key, "-out", certificate],
        check=True, capture_output=True, env=suite.env,
    )
    suite.env["CURL_CA_BUNDLE"] = str(certificate)
    web = TlsServer(("127.0.0.1", 0), Observer)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_3
    tls.load_cert_chain(certificate, key)
    web.tls = tls
    cover = TlsServer(("127.0.0.1", 0), Observer)
    reality_tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    reality_tls.minimum_version = ssl.TLSVersion.TLSv1_3
    reality_tls.load_cert_chain(certificate, key)
    reality_tls.set_alpn_protocols(["h2"])
    reality_tls.set_ecdh_curve("X25519")
    cover.tls = reality_tls
    url = f"https://127.0.0.1:{web.server_port}/ip"
    node_port, socks_port = free_port(), free_port()
    nat = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Forward)
    nat.daemon_threads = True
    nat.internal = node_port
    public_port = nat.server_address[1]
    for server in (web, cover, nat):
        threading.Thread(target=server.serve_forever, daemon=True).start()

    keys = subprocess.check_output([suite.binary, "x25519"], text=True)
    private = next(line.split(": ", 1)[1] for line in keys.splitlines() if line.startswith("PrivateKey:"))
    node_id = str(uuid.uuid4())
    inbound = {
        "tag": "Delivery", "listen": "127.0.0.1", "port": node_port, "protocol": "vless",
        "settings": {"decryption": "none", "clients": [{"id": node_id, "flow": "xtls-rprx-vision"}]},
        "streamSettings": {
            "network": "raw", "security": "reality",
            "realitySettings": {"target": f"127.0.0.1:{cover.server_port}", "serverNames": ["localhost"],
                                "privateKey": private, "shortIds": ["a123456789abcdef"]},
        },
    }
    folder, landing = suite.output / "node", suite.output / "landing"
    for path in (folder, landing):
        path.mkdir()
        suite.folders.append(path)
    state = folder / "manager-state.json"
    config = folder / "config.json"
    state.write_text(json.dumps({"nodes": {"Delivery": {"public_host": "127.0.0.1", "public_port": public_port}}}))
    username, password = "验:收 @%", "te:st / @%"
    direct = {"protocol": "freedom", "tag": "DeliveryOut"}
    relay = {"protocol": "socks", "tag": "DeliveryOut", "settings": {"servers": [{
        "address": "127.0.0.1", "port": socks_port,
        "users": [{"user": username, "pass": password}],
    }]}}
    def start_landing(source=None):
        (landing / "config.json").write_text(json.dumps({
            "inbounds": [{"tag": "SOCKS", "protocol": "socks", "listen": "127.0.0.1", "port": socks_port,
                          "settings": {"auth": "password", "accounts": [{"user": username, "pass": password}]}}],
            "outbounds": [{"protocol": "freedom", **({"sendThrough": source} if source else {})}],
        }))
        assert service_control(landing, "restart") == 0, (landing / "runtime.log").read_text()

    def start_node(outbound):
        config.write_text(json.dumps({
            "log": {"loglevel": "debug"},
            "inbounds": [inbound],
            "outbounds": [outbound],
            "routing": {"rules": [{"type": "field", "inboundTag": ["Delivery"], "outboundTag": "DeliveryOut"}]},
        }))
        assert service_control(folder, "restart") == 0, (folder / "runtime.log").read_text()

    def menu(label):
        before = config.read_bytes(), state.read_bytes(), (folder / "pid").read_text()
        run = suite.command(folder, "xray-manager.sh", text=f"1\nDelivery\n16\n{url}\n0\n0\n")
        assert "验收客户端链路" in run.stdout and "外部 TCP 和客户端请求：未验证" in run.stdout, run.stdout
        assert "操作未完成" not in run.stdout, run.stdout
        assert before == (config.read_bytes(), state.read_bytes(), (folder / "pid").read_text())
        assert all(secret not in run.stdout + run.stderr for secret in (username, password, node_id, private))
        command = next(line for line in run.stdout.splitlines() if line.startswith("  python3 xray-verify-client.py"))
        (suite.output / (label + "-server.txt")).write_text(run.stdout)
        return shlex.split(command), run.stdout

    def client(label, command, cfg, code, *messages):
        result = subprocess.run(
            [sys.executable, ROOT / "xray-verify-client.py", cfg, *command[3:]],
            capture_output=True, text=True, timeout=30, env=suite.env,
        )
        output = result.stdout + result.stderr
        (suite.output / (label + "-client.txt")).write_text(output)
        assert result.returncode == code and all(msg in output for msg in messages), output
        assert all(secret not in output for secret in (username, password, node_id, private)), output
        suite.record(label, code=code)

    os.environ["XRAY_BIN"] = str(suite.binary)
    try:
        start_node(direct)
        command, _ = menu("direct")
        exported, _ = suite.export(folder, "Delivery")
        client("direct", command, exported, 0, "TCP 可连接", "完成了代理 HTTPS")

        bad_port = list(command)
        bad_port[4] = str(free_port())
        client("mismatched-export", bad_port, exported, 1, "地址或端口与本次验收不一致")
        cfg = json.loads(exported.read_text())
        cfg["outbounds"][0]["settings"]["vnext"][0]["port"] = int(bad_port[4])
        wrong_port = folder / "wrong-port.json"
        wrong_port.write_text(json.dumps(cfg))
        client("wrong-mapping", bad_port, wrong_port, 1, "TCP 无法连接", "不能区分 NAT 与防火墙")
        cfg["outbounds"][0]["settings"]["vnext"][0].update(port=public_port)
        cfg["outbounds"][0]["settings"]["vnext"][0]["users"][0]["id"] = str(uuid.uuid4())
        wrong_uuid = folder / "wrong-uuid.json"
        wrong_uuid.write_text(json.dumps(cfg))
        client("wrong-client-credential", command, wrong_uuid, 1, "TCP 可连接", "未通过节点完成 HTTPS")

        start_landing(landing_source)
        start_node(relay)
        command, server_report = menu("relay")
        assert "用当前 SOCKS5 设置完成了 HTTPS 请求" in server_report, server_report
        if landing_source:
            client("relay-distinct-egress", command, exported, 0, "与中转机直出基准不同")
            start_node(direct)
            client("relay-egress-mismatch", command, exported, 1, "与中转机直出一致")
            start_landing()
            start_node(relay)
            command, _ = menu("relay-shared-egress")
        client("relay-shared-egress", command, exported, 2, "完成了代理 HTTPS", "缺少可区分")

        relay["settings"] = {
            "address": "127.0.0.1", "port": socks_port, "user": username, "pass": "wrong",
        }
        start_node(relay)
        command, server_report = menu("wrong-socks-credential")
        assert "SOCKS5 落地拒绝用户名/密码" in server_report, server_report
        client("wrong-socks-credential", command, exported, 1, "TCP 可连接", "未通过节点完成 HTTPS")
    finally:
        for server in (web, cover, nat):
            server.shutdown()
            server.server_close()
        suite.close()


if __name__ == "__main__":
    main()
