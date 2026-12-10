import importlib.machinery
import importlib.util
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

source = Path(__file__).resolve().parents[1] / "files/cch-desktop-package"
loader = importlib.machinery.SourceFileLoader("desktop_package", str(source))
spec = importlib.util.spec_from_loader(loader.name, loader)
package = importlib.util.module_from_spec(spec)
loader.exec_module(package)


class Plans(unittest.TestCase):
    def test_exact_package_versions_and_architectures(self):
        arch = ("claude-desktop", "1:2.0~rc1-1", "arm64")
        common = ("desktop-common", "3", "all")
        plan = "Inst claude-desktop (1:2.0~rc1-1 localhost [arm64])\n"
        plan += "Inst desktop-common (3 localhost [all])\n"
        plan += "Conf claude-desktop (1:2.0~rc1-1 localhost [arm64])\n"
        package.verify_plan(plan, {arch, common}, set())
        for invalid in (
            plan.replace("[arm64]", "[amd64]"),
            plan.replace("3 localhost", "4 localhost"),
            plan + "Remv unrelated [3]\n",
            plan + "Inst unplanned (3 localhost [all])\n",
            plan.replace("Inst desktop-common", "Unknown desktop-common"),
        ):
            with self.assertRaises(package.Unverified):
                package.verify_plan(invalid, {arch, common}, set())
        package.verify_plan("Remv claude-desktop [1:2.0~rc1-1]\n", set(), {"claude-desktop"})

    def test_only_exact_repo_opt_out_is_accepted(self):
        self.assertIn(b'CLAUDE_DESKTOP_ADD_REPO="false"\n', package.repo_opt_out(b"# stock\n"))
        for invalid in (b'CLAUDE_DESKTOP_ADD_REPO=true\n', b'CLAUDE_DESKTOP_ADD_REPO=$(true)\n',
                        b'CLAUDE_DESKTOP_ADD_REPO=false\nCLAUDE_DESKTOP_ADD_REPO=true\n'):
            with self.assertRaises(package.Unverified):
                package.repo_opt_out(invalid)

    @unittest.skipUnless(os.geteuid() == 0 and shutil.which("dpkg-deb"), "requires root and Debian package tooling")
    def test_signed_digest_fixture_fails_debian_package_metadata(self):
        digest = "97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"
        with tempfile.TemporaryDirectory() as root:
            stage = Path(root)
            path = stage / f"{digest}.deb"
            path.write_bytes(b"test deb\n")
            self.assertEqual(package.digest(path), digest)
            with self.assertRaises(subprocess.CalledProcessError):
                package.make_repository(stage, [{
                    "name": "claude-desktop", "version": "1:2.0~rc1-1", "architecture": "arm64",
                    "size": 9, "sha256": digest,
                }], stage)


if __name__ == "__main__":
    unittest.main()
