#!/usr/bin/env python3
"""Exercise emitted configs using an installed Xray-core binary and local sockets."""
import base64
import contextlib
import json
import platform
import queue
import socket
import socketserver
import struct
import subprocess
import sys
import threading
import time
from urllib.parse import quote, urlencode

HELPER, XRAY = sys.argv[1:]
CREDENTIALS = {"username": "fixture-user", "password": "fixture-password"}
TARGET = ("192.0.2.20", 4400)
UUID = "5783a3e7-e373-51cd-8642-c83782b807c5"
REALITY_PUBLIC_KEY = base64.urlsafe_b64encode(bytes(range(32))).decode().rstrip("=")
SS2022_KEY = base64.b64encode(bytes(range(16))).decode()


def helper(command, request):
    wire = json.dumps(request).encode()
    return json.loads(subprocess.run([HELPER, command], input=wire, capture_output=True,
                                     timeout=5, check=True).stdout)


def node(protocol, address="127.0.0.1", port=2443, **options):
    return {"protocol": protocol, "address": address, "port": port, **options}


def config(port, exit_node, front_node=None):
    value = helper("render", {"listen_port": port, "exit": exit_node, "front": front_node,
                              "local_auth": CREDENTIALS})
    assert helper("validate", value) == {"ok": True}
    return value


def check_matrix():
    nodes = [
        node("socks5", auth=CREDENTIALS), node("http", auth=CREDENTIALS),
        node("vless", id=UUID, security={"type": "tls", "server_name": "example.invalid"}),
        node("vmess", id=UUID, transport={"type": "ws", "path": "/proxy"}),
        node("trojan", password="fixture-password", security={"type": "tls"}),
        node("ss", method="aes-128-gcm", password="fixture-password"),
        node("hysteria2", password="fixture-password"),
    ]
    for exit_node in nodes:
        for front in (None, node("socks5", port=2999)):
            wire = json.dumps(config(2888, exit_node, front)).encode()
            process = subprocess.run([XRAY, "run", "-test", "-format", "json", "-config", "stdin:"],
                                     input=wire, capture_output=True, timeout=5)
            assert process.returncode == 0, (exit_node["protocol"], front is not None, process.stderr)
    legacy = helper("xray-config", {"listen_port": 2888, "exit": "socks5://127.0.0.1:2443",
                                    "front": None, "user": "fixture-user", "pass": "fixture-password"})
    assert legacy == config(2888, node("socks5"))
    print("Xray -test accepted 14 protocol/topology combinations; Swift URI adapter matched structured output")


def check_uri_contract():
    reality_params = urlencode({"type": "tcp", "security": "reality",
                                "sni": "example.invalid", "fp": "chrome",
                                "pbk": REALITY_PUBLIC_KEY, "sid": "00112233",
                                "flow": "xtls-rprx-vision"})
    vless = f"vless://{UUID}@192.0.2.1:443?{reality_params}"
    trojan = "trojan://synthetic@192.0.2.2:443?sni=example.invalid"
    ss2022 = f"ss://2022-blake3-aes-128-gcm:{quote(SS2022_KEY, safe='')}@192.0.2.3:443"
    socks5 = "socks5://fixture-user:fixture-password@192.0.2.4:1080"
    for label, exit_uri, front_uri in [
        ("vless-reality", vless, None),
        ("trojan", trojan, None),
        ("ss2022", ss2022, None),
        ("socks5", socks5, None),
        ("vless-reality -> socks5", socks5, vless),
    ]:
        value = helper("xray-config", {"listen_port": 2888, "exit": exit_uri, "front": front_uri})
        assert helper("validate", value) == {"ok": True}
        if front_uri:
            assert value["outbounds"][1]["streamSettings"]["sockopt"] == {"dialerProxy": "front"}
        if exit_uri == vless or front_uri == vless:
            stream = value["outbounds"][-1]["streamSettings"]
            assert stream["network"] == "raw" and stream["security"] == "reality"
            assert stream["realitySettings"]["password"] == REALITY_PUBLIC_KEY
        process = subprocess.run([XRAY, "run", "-test", "-format", "json", "-config", "stdin:"],
                                 input=json.dumps(value).encode(), capture_output=True, timeout=5)
        assert process.returncode == 0, f"Xray rejected {label} URI contract"
        print(f"Xray -test accepted {label} URI contract")


def check_first_hop_binding():
    address = "8.8.8.8"  # route lookup only; -test never connects
    expected = None
    if platform.system() == "Darwin":
        def route(target):
            output = subprocess.check_output(["/sbin/route", "-n", "get", "-inet", target],
                                             text=True, timeout=5)
            return dict(line.strip().split(": ", 1) for line in output.splitlines() if ": " in line)

        node_route = route(address)
        if (node_route.get("interface", "").startswith("utun")
                and node_route.get("gateway", "").startswith(("198.18.", "198.19."))):
            expected = route("default")["interface"]
            assert expected.startswith("en"), "Fake-IP TUN has no physical default interface"

    nodes = [
        node("socks5", address, auth=CREDENTIALS), node("http", address, auth=CREDENTIALS),
        node("vless", address, id=UUID, flow="xtls-rprx-vision",
             security={"type": "reality", "server_name": "example.invalid",
                       "public_key": REALITY_PUBLIC_KEY, "short_id": "00112233"}),
        node("vmess", address, id=UUID), node("trojan", address, password="synthetic"),
        node("ss", address, method="2022-blake3-aes-128-gcm", password=SS2022_KEY),
    ]
    for front in nodes:
        for chained in (False, True):
            value = (config(2888, node("socks5"), front) if chained else config(2888, front))
            first_hop_stream = value["outbounds"][-1]["streamSettings"]
            if chained:
                assert value["outbounds"][1]["streamSettings"]["sockopt"] == {"dialerProxy": "front"}
            assert first_hop_stream.get("sockopt") == ({"interface": expected} if expected else None)
            # Test the bound schema on every host, even when its current route needs no binding.
            first_hop_stream["sockopt"] = {"interface": expected or "en0"}
            assert helper("validate", value) == {"ok": True}
            chk = subprocess.run([XRAY, "run", "-test", "-format", "json", "-config", "stdin:"],
                                 input=json.dumps(value).encode(), capture_output=True, timeout=5)
            assert chk.returncode == 0, f"Xray rejected interface binding for {front['protocol']}"
    print("Xray -test accepted single-hop and chained-front interface binding across all six protocols")


def exactly(stream, size):
    result = bytearray()
    while len(result) < size:
        part = stream.read(size - len(result))
        if not part:
            raise EOFError
        result.extend(part)
    return bytes(result)


class Proxy(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, to=None):
        self.target = to or TARGET
        self.forward = to is not None
        self.seen = queue.Queue()
        super().__init__(("127.0.0.1", 0), Handler)


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            hello = exactly(self.rfile, 2)
            assert hello[0] == 5 and 0 in exactly(self.rfile, hello[1])
            self.wfile.write(b"\x05\x00")
            connect = exactly(self.rfile, 10)
            assert connect[:4] == b"\x05\x01\x00\x01"
            dest = (socket.inet_ntoa(connect[4:8]), struct.unpack("!H", connect[8:])[0])
            self.server.seen.put(dest)
            assert dest == self.server.target
            self.wfile.write(b"\x05\x00\x00\x01" + bytes(6))
            if self.server.forward:
                with socket.create_connection(dest, timeout=3) as upstream:
                    shuttle(self.connection, upstream)
            else:
                while data := self.connection.recv(4096):
                    self.connection.sendall(data)
        except (EOFError, OSError):
            pass


def shuttle(client, upstream):
    def copy(source, destination):
        try:
            while data := source.recv(4096):
                destination.sendall(data)
        except OSError:
            pass
        try:
            destination.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    back = threading.Thread(target=copy, args=(upstream, client), daemon=True)
    back.start()
    copy(client, upstream)
    back.join(3)


@contextlib.contextmanager
def local_proxy(to=None):
    with Proxy(to) as proxy:
        thread = threading.Thread(target=proxy.serve_forever, kwargs={"poll_interval": 0.02})
        thread.start()
        try:
            yield proxy
        finally:
            proxy.shutdown()
            thread.join()


@contextlib.contextmanager
def xray_running(port, value):
    with subprocess.Popen([XRAY, "run", "-format", "json", "-config", "stdin:"], stdin=subprocess.PIPE,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as process:
        try:
            process.stdin.write(json.dumps(value).encode())
            process.stdin.close()
            deadline = time.monotonic() + 3
            while True:
                assert process.poll() is None, "Xray terminated"
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                        break
                except OSError:
                    assert time.monotonic() < deadline, "Xray did not open its loopback listener"
                    time.sleep(0.01)
            yield
        finally:
            process.terminate()
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def exchange(port, expected):
    with socket.create_connection(("127.0.0.1", port), timeout=3) as client:
        with client.makefile("rb", buffering=0) as response:
            client.sendall(b"\x05\x01\x00")
            assert exactly(response, 2) == b"\x05\xff", "unauthenticated SOCKS5 accepted"
    with socket.create_connection(("127.0.0.1", port), timeout=3) as client:
        with client.makefile("rb", buffering=0) as response:
            client.sendall(b"\x05\x01\x02")
            assert exactly(response, 2) == b"\x05\x02"
            user = CREDENTIALS["username"].encode()
            pwd = CREDENTIALS["password"].encode()
            client.sendall(bytes([1, len(user)]) + user + bytes([len(pwd)]) + pwd)
            assert exactly(response, 2) == b"\x01\x00"
            client.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(TARGET[0]) + struct.pack("!H", TARGET[1]))
            try:
                reply = exactly(response, 10)
                echoed = None
                if reply[:2] == b"\x05\x00":
                    client.sendall(b"local proxy echo")
                    echoed = exactly(response, 16)
            except (EOFError, OSError):
                echoed = None
            assert (echoed == b"local proxy echo") == expected


def check_runtime():
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
    with local_proxy() as exit_proxy:
        exit_node = node("socks5", port=exit_proxy.server_address[1])
        with xray_running(port, config(port, exit_node)):
            exchange(port, True)
            assert exit_proxy.seen.get(timeout=1) == TARGET
        if platform.system() == "Darwin":
            # Inject a nonexistent interface to exercise the kernel binding
            # failure in Xray itself, using a local upstream that would work unbound.
            bad_binding = config(port, exit_node)
            bad_binding["outbounds"][1]["streamSettings"]["sockopt"] = {"interface": "en999999"}
            with xray_running(port, bad_binding):
                exchange(port, False)
                assert exit_proxy.seen.empty(), "Xray retried with an unbound socket"
        with local_proxy(exit_proxy.server_address) as front:
            front_node = node("socks5", port=front.server_address[1])
            payload = config(port, exit_node, front_node)
            with xray_running(port, payload):
                exchange(port, True)
                assert front.seen.get(timeout=1) == exit_proxy.server_address
                assert exit_proxy.seen.get(timeout=1) == TARGET
        with xray_running(port, payload):
            exchange(port, False)
            assert exit_proxy.seen.empty(), "Xray bypassed the failed front"
    print("Xray runtime verified local password auth, one/two-hop echo, and fail-closed front outage")


check_matrix()
check_uri_contract()
check_first_hop_binding()
check_runtime()
