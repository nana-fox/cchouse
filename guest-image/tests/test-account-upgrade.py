import hashlib
import runpy
import tempfile
import unittest
from pathlib import Path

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


if __name__ == "__main__":
    unittest.main()
