"""Use the real Debian Secret Service under a disposable non-root UID."""

import importlib.machinery
import importlib.util
import os
import subprocess
import tempfile
import time
from pathlib import Path

from gi.repository import Gio, GLib

assert os.getenv("CCH_TEST_DESKTOP_KEYRING") == "1"
assert os.geteuid() != 0
script = Path(__file__).resolve().parents[1] / "files/cch-desktop-session-probe"
loader = importlib.machinery.SourceFileLoader("session_probe", str(script))
spec = importlib.util.spec_from_loader(loader.name, loader)
probe = importlib.util.module_from_spec(spec)
loader.exec_module(probe)

with tempfile.TemporaryDirectory() as root:
    directory = Path(root)
    home = directory / "home"
    home.mkdir(mode=0o700)
    runtime = directory / "run"
    runtime.mkdir(mode=0o700)
    service = directory / "dbus.conf"
    address = f"unix:path={runtime}/bus"
    service.write_text(f"""<busconfig>
<type>session</type><listen>{address}</listen><auth>EXTERNAL</auth>
<standard_session_servicedirs/>
<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/></policy>
</busconfig>""")
    os.environ.update(HOME=str(home), XDG_RUNTIME_DIR=str(runtime), DBUS_SESSION_BUS_ADDRESS=address)
    bus = subprocess.Popen(["/usr/bin/dbus-daemon", "--nofork", f"--config-file={service}"],
                           stdout=subprocess.DEVNULL)
    try:
        for _ in range(40):
            if (runtime / "bus").is_socket():
                break
            time.sleep(0.05)
        connection = Gio.DBusConnection.new_for_address_sync(
            address, Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT |
            Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)
        assert probe.keyring(connection)
        existing = {p.name for p in (home / ".local/share/keyrings").iterdir()}
        assert existing
        collection = connection.call_sync(
            probe.BUS, probe.ROOT, probe.SERVICE, "ReadAlias", GLib.Variant("(s)", ("default",)),
            None, Gio.DBusCallFlags.NONE, 1500, None).unpack()[0]
        connection.call_sync(
            probe.BUS, probe.ROOT, probe.SERVICE, "Lock", GLib.Variant("(ao)", ([collection],)),
            None, Gio.DBusCallFlags.NONE, 1500, None)
        assert probe.keyring(connection)
        assert {p.name for p in (home / ".local/share/keyrings").iterdir()} == existing
    finally:
        bus.terminate()
        bus.wait(timeout=3)
