import hashlib
import json
import runpy
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

upgrade = runpy.run_path(str(Path(__file__).resolve().parents[1] / "cchbin/cch-upgrade"))


class UpgradeTests(unittest.TestCase):
    def test_only_known_defaults_are_replaceable(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root).resolve() / "default"
            path.write_bytes(b"old")
            path.chmod(0o644)
            info = path.stat()
            files = {path: (b"new", 0o644, info.st_uid, info.st_gid, hashlib.sha256(b"old").hexdigest())}
            self.assertEqual(upgrade["pending_files"](files), [path])
            path.write_bytes(b"new")
            self.assertEqual(upgrade["pending_files"](files), [])
            path.chmod(0o600)
            with self.assertRaises(ValueError):
                upgrade["pending_files"](files)
            path.unlink()
            with self.assertRaises(ValueError):
                upgrade["pending_files"](files)

    def test_modified_file_skips_entire_plan(self):
        with tempfile.TemporaryDirectory() as root:
            first, second = Path(root).resolve() / "missing", Path(root).resolve() / "preferences"
            second.write_bytes(b"user edit")
            second.chmod(0o644)
            files = {first: (b"default", 0o644, 0, 0, None),
                     second: (b"default", 0o644, second.stat().st_uid, second.stat().st_gid, None)}
            with self.assertRaises(ValueError):
                upgrade["pending_files"](files)
            self.assertEqual(second.read_bytes(), b"user edit")
            self.assertFalse(first.exists())

    def test_pending_paths_checks_directory_and_link(self):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root).resolve() / "managed"
            link = directory / "link"
            pending = upgrade["pending_paths"]
            with patch.dict(pending.__globals__, DIRECTORIES=(directory,), LINKS={link: "expected"}):
                self.assertEqual(pending({}), [directory, link])
                directory.mkdir(mode=0o755)
                directory.chmod(0o755)
                link.symlink_to("expected")
                # Emulate guest root ownership on an unprivileged test host.
                lstat = Path.lstat

                def owned(path):
                    info = lstat(path)
                    return SimpleNamespace(st_mode=info.st_mode, st_uid=0, st_gid=0)

                with patch.object(Path, "lstat", owned):
                    self.assertEqual(pending({}), [])
                    directory.chmod(0o700)
                    with self.assertRaises(ValueError):
                        pending({})
                    directory.chmod(0o755)
                    link.unlink()
                    link.symlink_to("changed")
                    with self.assertRaises(ValueError):
                        pending({})
                    link.unlink()
                    link.write_bytes(b"file")
                    with self.assertRaises(ValueError):
                        pending({})

    def test_pending_paths_rejects_symlink_parent(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root).resolve()
            parent = base / "alias"
            parent.symlink_to(base)
            pending = upgrade["pending_paths"]
            with patch.dict(pending.__globals__, DIRECTORIES=(parent / "missing",), LINKS={}):
                with self.assertRaises(ValueError):
                    pending({})

    def test_packages_rejects_non_chromium_change(self):
        with tempfile.TemporaryDirectory() as root:
            manifest = {"deb_packages": [{"name": "other", "version": "2", "arch": "arm64"}]}
            (Path(root) / "runtime-manifest.json").write_text(json.dumps(manifest))
            packages = upgrade["packages"]
            with patch.dict(packages.__globals__, ROOT=Path(root)), self.assertRaises(ValueError):
                packages({"installed": dict, "exact": lambda before, key: False})

    def test_guest_space_reports_rounded_shortfall_before_writes(self):
        update = upgrade["update"]
        for missing, gb in ((1, 1), (1_000_000_000, 1), (1 << 30, 2)):
            with patch.dict(update.__globals__, isolation=lambda: None, step=lambda _: None), \
                    patch("shutil.disk_usage", return_value=SimpleNamespace(free=(1 << 30) - missing)), \
                    self.assertRaises(upgrade["DiskShortfall"]) as caught:
                update({})
            self.assertEqual(caught.exception.gb, gb)


if __name__ == "__main__":
    unittest.main()
