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
import time
import unittest
from unittest.mock import patch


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
        self.controller.on_focus_in(self.engine)
        self.generation = self.controller.snapshot().generation
        self.assertGreaterEqual(self.generation, 1)

    def send(self, op, **args):
        return self.controller.handle_line(json.dumps({
            "id": "1", "op": op, "generation": self.generation, **args,
        }).encode())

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
        self.assertEqual(self.controller.snapshot().to_event()["generation"], 0)
        self.assertEqual(self.engine.calls[-1], ("reset",))
        self.assertFalse(self.send("ime_commit", text="test")["ok"])
        self.assertFalse(self.send("ime_preedit", text="p", cursor_begin=0, cursor_end=1)["ok"])
        self.assertEqual(self.send("ime_reset")["error"], "IME focus changed")
        self.controller.on_content_type(0)
        self.assertGreater(self.controller.snapshot().to_event()["generation"], self.generation)
        self.controller.on_focus_out()
        self.assertEqual(self.controller.snapshot(), bridge.ImeState())
        self.assertFalse(self.send("ime_commit", text="test")["ok"])
        self.assertFalse(self.send("ime_preedit", text="p", cursor_begin=0, cursor_end=1)["ok"])
        self.assertEqual(self.send("ime_reset")["error"], "IME focus changed")

    def test_old_generation_cannot_touch_a_new_engine(self):
        self.assertEqual(self.controller.snapshot().generation, self.generation)
        self.controller.on_focus_out()
        new_engine = FakeEngine()
        self.controller.on_focus_in(new_engine)
        new_generation = self.controller.snapshot().generation
        self.assertGreater(new_generation, self.generation)
        self.assertTrue(self.send(
            "ime_preedit", generation=new_generation, text="new", cursor_begin=0, cursor_end=3,
        )["ok"])
        for op, args in (
            ("ime_preedit", {"text": "old", "cursor_begin": 0, "cursor_end": 3}),
            ("ime_preedit", {"text": "", "cursor_begin": 0, "cursor_end": 0}),
            ("ime_commit", {"text": "old"}),
            ("ime_reset", {}),
        ):
            with self.subTest(op=op, args=args):
                self.assertEqual(self.send(op, **args),
                                 {"id": "1", "ok": False, "error": "IME focus changed"})
        self.assertEqual(new_engine.calls, [("preedit", "new", 0, 3)])

    def test_invalid_generations_and_nul_leave_preedit_intact(self):
        self.assertTrue(self.send("ime_preedit", text="keep", cursor_begin=0, cursor_end=4)["ok"])
        self.assertFalse(self.controller.handle_line(b'{"id":"1","op":"ime_reset"}')["ok"])
        for generation in (0, -1, True, 1.0, "1", 1 << 64):
            with self.subTest(generation=generation):
                self.assertFalse(self.send("ime_reset", generation=generation)["ok"])
        self.assertFalse(self.send("ime_preedit", text="a\x00b", cursor_begin=0, cursor_end=3)["ok"])
        self.assertFalse(self.send("ime_commit", text="a\x00b")["ok"])
        self.assertEqual(self.engine.calls, [("preedit", "keep", 0, 4)])

    def test_restarted_controller_does_not_reuse_generation(self):
        self.controller = bridge.BridgeController()
        self.controller.on_focus_in(self.engine)
        self.assertGreater(self.controller.snapshot().generation, self.generation)
        self.assertEqual(self.send("ime_commit", text="old")["error"], "IME focus changed")
        self.assertEqual(self.engine.calls, [])

    def test_focus_is_rechecked_when_a_queued_command_runs(self):
        def while_switching_to_password(command, *, settle_ms):
            self.controller.on_content_type(9)
            return command()

        self.controller = bridge.BridgeController(dispatch=while_switching_to_password)
        self.controller.on_focus_in(self.engine)
        generation = self.controller.snapshot().generation
        self.assertEqual(self.send("ime_commit", text="test", generation=generation)["error"],
                         "IME focus changed")
        self.assertEqual(self.engine.calls, [("reset",)])

    def test_engine_failure_does_not_echo_text(self):
        def fail(text):
            raise RuntimeError(text)

        self.engine.commit = fail
        self.assertEqual(self.send("ime_commit", text="synthetic-private-input"),
                         {"id": "1", "ok": False, "error": "IME bridge operation failed"})


class FakeGLib:
    def __init__(self):
        self.idle_callback = None
        self.timer = None
        self.removed = []

    def idle_add(self, callback):
        self.idle_callback = callback
        return 1

    def timeout_add(self, delay_ms, callback):
        self.timer = (delay_ms, callback)
        return 2

    def source_remove(self, source):
        self.removed.append(source)


class DispatchTests(unittest.TestCase):
    def test_expired_command_cannot_run_later(self):
        glib = FakeGLib()
        calls = []
        with self.assertRaisesRegex(bridge.ProtocolError, "IBus request timed out"):
            bridge.dispatch_on_main(glib, lambda: calls.append("commit"), start_timeout=0)
        self.assertEqual(glib.removed, [1])
        self.assertFalse(glib.idle_callback())
        self.assertEqual(calls, [])

    def test_started_commit_waits_for_settle_callback_after_timeout(self):
        glib = FakeGLib()
        engine = FakeEngine()
        controller = bridge.BridgeController(
            dispatch=lambda command, *, settle_ms: bridge.dispatch_on_main(
                glib, command, settle_ms=settle_ms, start_timeout=0
            ),
            commit_settle_ms=25,
        )
        controller.on_focus_in(engine)
        generation = controller.snapshot().generation
        future = bridge.Future()
        original_result = future.result

        def result(timeout):
            if timeout == 0:
                # The command starts just before the initial wait expires.
                self.assertFalse(glib.idle_callback())
                self.assertEqual(engine.calls, [("commit", "ni")])
                return original_result(timeout=0)
            delay_ms, callback = glib.timer
            self.assertEqual(delay_ms, 25)
            self.assertFalse(callback())
            return original_result(timeout=timeout)

        with (
            patch.object(future, "result", side_effect=result),
            patch.object(bridge, "Future", return_value=future),
        ):
            reply = controller.handle_line(json.dumps(
                {"id": "1", "op": "ime_commit", "text": "ni", "generation": generation}
            ).encode())
        self.assertEqual(reply, {"id": "1", "ok": True})
        self.assertEqual(glib.removed, [])

    def test_started_commit_does_not_fail_when_settle_exceeds_grace_window(self):
        settled_done = threading.Event()

        class DelayedSettleGLib(FakeGLib):
            def idle_add(self, callback):
                self.idle_callback = callback
                callback()
                return 1

            def timeout_add(self, delay_ms, callback):
                self.timer = (delay_ms, callback)

                def run():
                    time.sleep(0.35)
                    callback()
                    settled_done.set()

                threading.Thread(target=run, daemon=True).start()
                return 2

        glib = DelayedSettleGLib()
        engine = FakeEngine()
        stop_event = threading.Event()
        controller = bridge.BridgeController(
            dispatch=lambda command, *, settle_ms: bridge.dispatch_on_main(
                glib, command, settle_ms=settle_ms, start_timeout=0, stop_event=stop_event
            ),
            commit_settle_ms=25,
        )
        controller.on_focus_in(engine)
        generation = controller.snapshot().generation
        reply = controller.handle_line(json.dumps(
            {"id": "1", "op": "ime_commit", "text": "ni", "generation": generation}
        ).encode())
        self.assertTrue(settled_done.is_set())
        self.assertEqual(reply, {"id": "1", "ok": True})
        self.assertEqual(engine.calls, [("commit", "ni")])
        self.assertEqual(glib.removed, [])

    def test_started_commit_aborts_on_shutdown_stop_event(self):
        class NeverSettlingGLib(FakeGLib):
            def idle_add(self, callback):
                self.idle_callback = callback
                callback()
                return 1

        glib = NeverSettlingGLib()
        stop_event = threading.Event()
        threading.Timer(0.05, stop_event.set).start()
        with self.assertRaisesRegex(bridge.ProtocolError, "IME bridge shutting down"):
            bridge.dispatch_on_main(
                glib, lambda: True, settle_ms=25, start_timeout=0, stop_event=stop_event
            )

    def test_callback_timeout_error_propagates_without_spinning(self):
        class SyncGLib(FakeGLib):
            def idle_add(self, callback):
                self.idle_callback = callback
                callback()
                return 1

        glib = SyncGLib()

        def fail_timeout():
            raise bridge.TimeoutError("dbus timed out")

        with self.assertRaisesRegex(bridge.TimeoutError, "dbus timed out"):
            bridge.dispatch_on_main(glib, fail_timeout, start_timeout=1.5)

        stop_event = threading.Event()
        timer = threading.Timer(0.2, stop_event.set)
        timer.daemon = True
        timer.start()
        try:
            with self.assertRaisesRegex(bridge.TimeoutError, "dbus timed out"):
                bridge.dispatch_on_main(glib, fail_timeout, start_timeout=0, stop_event=stop_event)
        finally:
            timer.cancel()

    def test_commit_settle_ms_is_clamped_within_rpc_budget(self):
        self.assertEqual(bridge.BridgeController(commit_settle_ms=2500)._commit_settle_ms, bridge.MAX_COMMIT_SETTLE_MS)
        self.assertEqual(bridge.BridgeController(commit_settle_ms=-10)._commit_settle_ms, 0)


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
                controller.on_focus_in(engine)
                generation = controller.snapshot().generation
                controller.on_cursor_location(3, 5, 1, 12)
                controller.on_cursor_location(420, 680, 2, 20)
                _, second_reader = self.connect(server)
                state = bridge.ImeState(
                    active=True, generation=generation, x=420, y=680, width=2, height=20
                ).to_event()
                self.assertEqual(json.loads(second_reader.readline()), state)
                self.assertEqual(json.loads(first_reader.readline()), state)

                first.sendall(b'{"id":"7","op":"ime_preedit","text":"ni",')
                first.sendall(
                    (f'"cursor_begin":0,"cursor_end":2,"generation":{generation}}}\n'
                     f'{{"id":"8","op":"ime_reset","generation":{generation}}}\n').encode()
                )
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
