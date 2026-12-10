import importlib.machinery
import importlib.util
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path

source = Path(__file__).resolve().parents[1] / "files/cch-desktop-shutdown"
loader = importlib.machinery.SourceFileLoader("desktop_shutdown", str(source))
spec = importlib.util.spec_from_loader(loader.name, loader)
shutdown = importlib.util.module_from_spec(spec)
loader.exec_module(shutdown)


class Shutdown(unittest.TestCase):
    def test_refused_connection_holds_until_deadline(self):
        with tempfile.TemporaryDirectory() as root:
            deadline = time.monotonic() + 0.15
            self.assertFalse(shutdown.wait_for_clear(str(Path(root) / "missing.sock"), deadline))
            self.assertGreaterEqual(time.monotonic(), deadline)

    def test_retries_eof_unknown_and_partial_receipt(self):
        with tempfile.TemporaryDirectory() as root, socket.socket(socket.AF_UNIX) as server:
            path = str(Path(root) / "shutdown.sock")
            server.bind(path)
            server.listen()
            server.settimeout(2)
            requests = []

            def serve():
                for chunks in ((), (b"unknown\n",), (b"clear",), (b"clear\nx",), (b"cl", b"ear\n")):
                    with server.accept()[0] as client:
                        requests.append(client.recv(16))
                        for chunk in chunks:
                            client.sendall(chunk)

            peer = threading.Thread(target=serve)
            peer.start()
            try:
                self.assertTrue(shutdown.wait_for_clear(path, time.monotonic() + 2))
            finally:
                peer.join()
            self.assertEqual(requests, [b"stop\n"] * 5)

    def test_silent_peer_does_not_extend_budget(self):
        with tempfile.TemporaryDirectory() as root, socket.socket(socket.AF_UNIX) as server:
            path = str(Path(root) / "shutdown.sock")
            server.bind(path)
            server.listen()
            deadline = time.monotonic() + 0.15
            self.assertFalse(shutdown.wait_for_clear(path, deadline))
            self.assertGreaterEqual(time.monotonic(), deadline)
            self.assertLess(time.monotonic() - deadline, 1)


if __name__ == "__main__":
    unittest.main()
