#!/usr/bin/env python3
"""Exercise the guest IME bridge without GI or an IBus daemon."""

import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import socket
import stat
import sys
import tempfile
import threading
import unittest


sys.dont_write_bytecode = True
source = Path(__file__).resolve().parents[1] / "files" / "cch-ime-bridge"
loader = importlib.machinery.SourceFileLoader("ime_bridge", str(source))
spec = importlib.util.spec_from_loader(loader.name, loader)
bridge = importlib.util.module_from_spec(spec)
sys.modules[loader.name] = bridge
loader.exec_module(bridge)


class FakeEngine:
    def __init__(self):
        self.calls = []

    def update_preedit(self, text, begin, end):
        self.calls.append(("preedit", text, begin, end))

    def commit(self, text):
        self.calls.append(("commit", text))

    def reset(self):
        self.calls.append(("reset",))


class ProtocolTests(unittest.TestCase):
    def setUp(self):
        self.controller = bridge.BridgeController()
        self.engine = FakeEngine()
        self.controller.attach_engine(self.engine)
        self.controller.on_focus_in()

    def send(self, op, **args):
        return self.controller.handle_line(json.dumps({"id": "1", "op": op, **args}).encode())

    def test_utf8_byte_limit_for_preedit_and_commit(self):
        boundary = "🙂" * (64 * 1024 // 4)
        for text, expected in ((boundary, True), (boundary + "中", False)):
            self.assertEqual(self.send("ime_commit", text=text)["ok"], expected)
            self.assertEqual(
                self.send("ime_preedit", text=text, cursor_begin=0, cursor_end=len(text))["ok"],
                expected,
            )
        self.assertFalse(self.send("ime_commit", text="")["ok"])
        self.assertTrue(self.send("ime_preedit", text="", cursor_begin=0, cursor_end=0)["ok"])

    def test_unicode_scalar_indices_and_invalid_frames(self):
        # JSON emits a surrogate pair for the emoji, but it occupies one scalar.
        self.assertTrue(self.send("ime_preedit", text="中🙂", cursor_begin=1, cursor_end=2)["ok"])
        for begin, end in ((0, 3), (2, 1), (-1, 0), (False, 1), (0, 1.0)):
            with self.subTest(begin=begin, end=end):
                reply = self.send("ime_preedit", text="中🙂", cursor_begin=begin, cursor_end=end)
                self.assertFalse(reply["ok"])
        self.assertFalse(self.send("ime_commit", text="\ud83d")["ok"])
        self.assertFalse(self.controller.handle_line(b'{"text":"\xff"}')["ok"])
        self.assertFalse(self.send("other")["ok"])

    def test_dispatch_and_password_focus(self):
        for purpose in (8, 9):
            self.assertTrue(bridge.is_password_purpose(purpose))
        for purpose in (0, 7, 10, None, "8", True):
            self.assertFalse(bridge.is_password_purpose(purpose))
        self.assertEqual(self.send("ime_preedit", text="拼🙂", cursor_begin=1, cursor_end=2),
                         {"id": "1", "ok": True})
        self.assertTrue(self.send("ime_commit", text="拼🙂")["ok"])
        self.assertTrue(self.send("ime_reset")["ok"])
        self.assertEqual(self.engine.calls, [("preedit", "拼🙂", 1, 2), ("commit", "拼🙂"), ("reset",)])
        self.controller.on_content_type(8)
        self.assertTrue(self.controller.snapshot().password)
        self.assertFalse(self.controller.snapshot().active)
        self.assertEqual(self.engine.calls[-1], ("reset",))
        self.assertFalse(self.send("ime_commit", text="test")["ok"])
        self.assertFalse(self.send("ime_preedit", text="p", cursor_begin=0, cursor_end=1)["ok"])
        self.controller.on_focus_out()
        self.assertEqual(self.controller.snapshot(), bridge.ImeState())
        self.assertFalse(self.send("ime_commit", text="test")["ok"])
        self.assertFalse(self.send("ime_preedit", text="p", cursor_begin=0, cursor_end=1)["ok"])
        self.assertTrue(self.send("ime_reset")["ok"])

    def test_focus_is_rechecked_when_a_queued_command_runs(self):
        def while_switching_to_password(command):
            self.controller.on_content_type(9)
            return command()

        self.controller = bridge.BridgeController(dispatch=while_switching_to_password)
        self.controller.attach_engine(self.engine)
        self.controller.on_focus_in()
        self.assertFalse(self.send("ime_commit", text="test")["ok"])
        self.assertEqual(self.engine.calls, [("reset",)])

    def test_engine_failure_does_not_echo_text(self):
        def fail(text):
            raise RuntimeError(text)

        self.engine.commit = fail
        self.assertEqual(self.send("ime_commit", text="synthetic-private-input"),
                         {"id": "1", "ok": False, "error": "IME bridge operation failed"})


class SocketTests(unittest.TestCase):
    def connect(self, server):
        client = socket.socket(socket.AF_UNIX)
        self.addCleanup(client.close)
        client.settimeout(1)
        client.connect(str(server.socket_path))
        reader = client.makefile("rb")
        self.addCleanup(reader.close)
        return client, reader

    def test_new_client_snapshot_debounce_and_round_trip(self):
        with tempfile.TemporaryDirectory(dir=os.path.realpath("/tmp")) as temp:
            controller = bridge.BridgeController()
            engine = FakeEngine()
            controller.attach_engine(engine)
            server = bridge.UnixBridgeServer(Path(temp), controller, debounce_seconds=0.15)
            server.bind()
            server.mark_ready()
            self.assertEqual(stat.S_IMODE(server.ime_dir.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(server.socket_path.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(server.ready_path.stat().st_mode), 0o600)
            runner = threading.Thread(target=server.serve_forever)
            runner.start()
            try:
                first, first_reader = self.connect(server)
                self.assertEqual(json.loads(first_reader.readline()), bridge.ImeState().to_event())
                controller.on_focus_in()
                controller.on_cursor_location(3, 5, 1, 12)
                controller.on_cursor_location(420, 680, 2, 20)
                _, second_reader = self.connect(server)
                state = bridge.ImeState(active=True, x=420, y=680, width=2, height=20).to_event()
                self.assertEqual(json.loads(second_reader.readline()), state)
                self.assertEqual(json.loads(first_reader.readline()), state)

                first.sendall(b'{"id":"7","op":"ime_preedit","text":"ni",')
                first.sendall(b'"cursor_begin":0,"cursor_end":2}\n{"id":"8","op":"ime_reset"}\n')
                self.assertEqual(json.loads(first_reader.readline()), {"id": "7", "ok": True})
                self.assertEqual(json.loads(first_reader.readline()), {"id": "8", "ok": True})
                self.assertEqual(engine.calls, [("preedit", "ni", 0, 2), ("reset",)])
                controller.on_focus_out()
                self.assertEqual(json.loads(second_reader.readline()), bridge.ImeState().to_event())
            finally:
                server.stop()
                runner.join(2)
            self.assertFalse(runner.is_alive())
            self.assertFalse(server.socket_path.exists())
            self.assertFalse(server.ready_path.exists())


if __name__ == "__main__":
    unittest.main()
