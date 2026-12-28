#!/usr/bin/env python3
"""Use the exact Xray JSON being delivered to verify a TCP/Reality/Vision node."""

import argparse
import ipaddress
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit


class VerificationError(Exception):
    pass


def endpoint_host(host):
    try:
        return str(ipaddress.ip_address(host))
    except ValueError:
        return host.lower().rstrip(".")


def client_listener(contents, host, port):
    # Restrict the probe to the singular, no-fallback export produced by this
    # project. In particular, never treat a custom direct routing rule as proof.
    try:
        config = json.loads(contents)
        if set(config) != {"log", "inbounds", "outbounds"} or config["log"] != {"loglevel": "warning"}:
            raise ValueError
        inbound, = config["inbounds"]
        local_port = inbound["port"]
        if type(local_port) is not int or not 1 <= local_port <= 65535:
            raise ValueError
        if inbound != {
            "tag": "local", "listen": "127.0.0.1", "port": local_port, "protocol": "socks",
            "settings": {"auth": "noauth", "udp": True},
        }:
            raise ValueError
        outbound, = config["outbounds"]
        if set(outbound) != {"tag", "protocol", "settings", "streamSettings"}:
            raise ValueError
        if outbound["tag"] != "proxy" or outbound["protocol"] != "vless":
            raise ValueError
        settings = outbound["settings"]
        server, = settings["vnext"]
        user, = server["users"]
        if set(settings) != {"vnext"} or set(server) != {"address", "port", "users"}:
            raise ValueError
        if user["flow"] != "xtls-rprx-vision":
            raise ValueError
        stream = outbound["streamSettings"]
        if (set(stream) != {"network", "security", "realitySettings"}
                or stream["network"] not in ("tcp", "raw") or stream["security"] != "reality"):
            raise ValueError
        if endpoint_host(server["address"]) != endpoint_host(host) or server["port"] != port:
            raise VerificationError("客户端 JSON 的地址或端口与本次验收不一致；请重新导出节点配置。")
        return local_port
    except (ValueError, TypeError, AttributeError, KeyError) as exc:
        raise VerificationError("请使用菜单 13 导出的单节点 TCP / Reality / Vision Xray JSON。") from exc


def require_tcp(host, port):
    address = f"[{host}]:{port}" if ":" in host else f"{host}:{port}"
    try:
        with socket.create_connection((host, port), timeout=4):
            pass
    except socket.gaierror as exc:
        raise VerificationError(f"无法解析客户端地址 {host}；请先检查节点地址和客户端 DNS。") from exc
    except OSError as exc:
        raise VerificationError(
            f"客户端 TCP 无法连接 {address}；请核对外部端口 → 内部端口映射和防火墙。"
            "仅凭此测试不能区分 NAT 与防火墙。"
        ) from exc
    print(f"通过：客户端 TCP 可连接 {address}。", flush=True)


def check_https(curl, local_port, url):
    result = subprocess.run(
        [curl, "-q", "--proxy", f"socks5h://127.0.0.1:{local_port}", "--noproxy", "",
         "--proto", "=https", "--globoff", "--fail", "--silent",
         "--connect-timeout", "10", "--max-time", "15", "--max-filesize", "256",
         "--write-out", "\n%{http_code}", "--", url],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=18,
    )
    body, _, code = result.stdout.rpartition(b"\n")
    if result.returncode or len(code) != 3 or code[:1] != b"2":
        raise VerificationError(
            "外部 TCP 已通，但未通过节点完成 HTTPS 请求。"
            "请核对客户端 UUID / Reality 参数；若使用中转，查看服务器端的 SOCKS5 结果。"
            "也请确认回显 URL 从预期出口可用。"
        )
    try:
        return ipaddress.ip_address(body.strip().decode("ascii"))
    except ValueError as exc:
        raise VerificationError("回显服务的 HTTPS 请求已返回，但正文不是单个 IP；请修正回显服务。") from exc


def probe(xray, curl, contents, local_port, url):
    try:
        with socket.create_connection(("127.0.0.1", local_port), timeout=.3):
            raise VerificationError(f"本机 SOCKS 端口 {local_port} 已占用。关闭占用它的客户端后重试。")
    except ConnectionRefusedError:
        pass
    # The private copy freezes the exact bytes checked above for both Xray runs.
    with tempfile.TemporaryDirectory(prefix="xray-verify-") as folder:
        snapshot = Path(folder) / "client.json"
        snapshot.write_bytes(contents)
        command = [xray, "run", "-format", "json", "-config", str(snapshot)]
        output = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if subprocess.run([*command, "-test"], timeout=8, **output).returncode:
            raise VerificationError("当前客户端 Xray 不接受该配置；请检查客户端内核版本及配置。")
        proc = subprocess.Popen(command, **output)
        try:
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and proc.poll() is None:
                try:
                    with socket.create_connection(("127.0.0.1", local_port), timeout=.2):
                        break
                except OSError:
                    time.sleep(.05)
            else:
                raise VerificationError("本地 Xray 客户端未能启动 SOCKS 监听。")
            observed = check_https(curl, local_port, url)
            if proc.poll() is not None:
                raise VerificationError("本地 Xray 客户端在验收期间退出；请检查内核版本和本地端口。")
            return observed
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("config", type=Path)
    parser.add_argument("host")
    parser.add_argument("port", type=int)
    parser.add_argument("url")
    parser.add_argument("--relay", action="store_true", help="此节点是 SOCKS5 中转")
    parser.add_argument("--egress", nargs=2, metavar=("SOCKS_IP", "DIRECT_IP"), type=ipaddress.ip_address)
    args = parser.parse_args()
    try:
        url = urlsplit(args.url)
        if (url.scheme != "https" or not url.hostname or url.username is not None
                or url.query or url.fragment or not 1 <= (url.port or 443) <= 65535
                or not 1 <= args.port <= 65535 or args.egress and not args.relay):
            parser.error("需要合法的外部端口和不含账号、查询参数或片段的 HTTPS 回显 URL。")
    except ValueError:
        parser.error("HTTPS 回显 URL 无效。")

    try:
        contents = args.config.read_bytes()
        local_port = client_listener(contents, args.host, args.port)
        require_tcp(args.host, args.port)
        observed = probe(os.environ.get("XRAY_BIN", "xray"), "curl", contents, local_port, args.url)
    except VerificationError as exc:
        print(f"失败：{exc}", file=sys.stderr)
        return 1
    except FileNotFoundError as exc:
        print(f"无法读取或启动：{exc.filename}", file=sys.stderr)
        return 1
    except (OSError, subprocess.TimeoutExpired):
        print("失败：读取客户端文件或运行本地检查时出错。", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130

    print(f"通过：该 Xray JSON 完成了代理 HTTPS 请求；回显来源 IP：{observed}。")
    if not args.relay:
        return 0
    if not args.egress or args.egress[0] == args.egress[1]:
        print("未验证：缺少可区分的 SOCKS5 落地与中转机直出基准。")
        return 2
    landing, direct = args.egress
    if observed != landing:
        route = "与中转机直出一致" if observed == direct else "与落地基准不一致"
        print(f"失败：回显来源 IP {route}；请检查实际出站路由。")
        return 1
    print("通过：回显来源与 SOCKS5 落地基准一致，且与中转机直出基准不同。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
