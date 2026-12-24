import os
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

files = Path(__file__).resolve().parents[1] / "files"
provision = (files / "cch-provision.sh").read_text().splitlines()


class Seed(unittest.TestCase):
    def test_only_gtk_portal_gets_the_chooser_dropin(self):
        commands = [shlex.split(line) for line in provision
                    if line.startswith("install ") and '"$F/cch-portal-gtk.conf"' in line]
        self.assertEqual([cmd[-1] for cmd in commands], [
            "/etc/systemd/user/xdg-desktop-portal-gtk.service.d/90-cch-desktop.conf"
        ])
        self.assertFalse(any(line.startswith("for unit in ") and
                             "xdg-desktop-portal-gtk" in line for line in provision))
        self.assertNotIn("SystemCallFilter", (files / "cch-session-slice.conf").read_text())

    def test_logind_override_after_debian_unattended_upgrades(self):
        drops = [
            shlex.split(line)[-1]
            for line in provision if line.startswith("install ") and '"$F/cch-logind.conf"' in line
        ]
        self.assertEqual(drops, ["/etc/systemd/logind.conf.d/zz-cch-desktop.conf"])
        self.assertIn("InhibitDelayMaxSec=8s", (files / "cch-logind.conf").read_text().splitlines())

    @unittest.skipUnless(shutil.which("xdg-mime") and shutil.which("gio"), "requires Debian MIME tools")
    def test_openbox_defaults_win_over_electron_generic_registration(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp)
            config = home / ".config"
            applications = home / ".local/share/applications"
            config.mkdir()
            applications.mkdir(parents=True)
            for line in provision:
                if line.startswith("install ") and '"$F/cch-desktop-mimeapps.list"' in line:
                    destination = shlex.split(line)[-1].replace("$H", str(home))
                    if Path(destination).parent == config:
                        shutil.copyfile(files / "cch-desktop-mimeapps.list", destination)
            entry = ("[Desktop Entry]\nType=Application\nName=Fixture\nExec=/bin/true %u\n"
                     "MimeType=x-scheme-handler/claude;\n")
            (applications / "cch-desktop.desktop").write_text(entry)
            (applications / "com.anthropic.Claude.desktop").write_text(entry)
            (config / "mimeapps.list").write_text(
                "[Default Applications]\nx-scheme-handler/claude=com.anthropic.Claude.desktop;\n")
            env = {"HOME": str(home), "PATH": os.defpath, "XDG_CURRENT_DESKTOP": "Openbox", "LC_ALL": "C"}
            self.assertEqual(subprocess.check_output(
                ["xdg-mime", "query", "default", "x-scheme-handler/claude"], env=env),
                b"cch-desktop.desktop\n")
            self.assertIn(b": cch-desktop.desktop\n", subprocess.check_output(
                ["gio", "mime", "x-scheme-handler/claude"], env=env))


if __name__ == "__main__":
    unittest.main()
