import importlib.machinery
import importlib.util
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

source = Path(__file__).resolve().parents[1] / "files/cch-desktop-package"
loader = importlib.machinery.SourceFileLoader("desktop_package", str(source))
spec = importlib.util.spec_from_loader(loader.name, loader)
package = importlib.util.module_from_spec(spec)
loader.exec_module(package)


class Plans(unittest.TestCase):
    def test_debian_arm64_simulation_diagnostics(self):
        # Debian's four-component upstream version resembles an IPv4 address.
        version = ".".join(("4", "4", "0", "1")) + "-3"
        apt = f"Inst gcr4 ({version} localhost [arm64]) []"
        expected = {("gcr4", version, "arm64")}
        package.verify_plan(apt, expected, set())
        package.verify_plan(apt.replace("[]", "[libgcr-4-4:arm64 ]"), expected, set())
        for invalid in (
            apt.replace("[arm64]", "[amd64]"),
            apt.replace(version, version[:-1] + "4"),
            apt + " extra",
            apt.replace("[]", "[[nested]]"),
        ):
            with self.assertRaises(package.Unverified):
                package.verify_plan(invalid, expected, set())

    def test_autostart_parent_created_on_an_existing_disk(self):
        root = Path("/etc/xdg/autostart")
        allowed = root / "gnome-keyring-secrets.desktop"
        directory = stat.S_IFDIR | 0o755, 0, 0
        regular = stat.S_IFREG | 0o644, 0, 0, "package-content"
        with patch.object(package, "listing", return_value={allowed}), patch.object(
            Path, "lstat", return_value=os.stat_result((regular[0],) + (0,) * 9)
        ):
            package.verify_units({root: None}, {root: directory, allowed: regular}, {"gnome-keyring"})
            for after in (
                {root: (stat.S_IFDIR | 0o777, 0, 0)},
                {root: (stat.S_IFDIR | 0o755, 1000, 0)},
                {root: (stat.S_IFLNK | 0o755, 0, 0, "/tmp")},
                {root: directory, root / "vendor.desktop": regular},
            ):
                with self.assertRaises(package.Unverified):
                    package.verify_units({root: None}, after, {"gnome-keyring"})
            with self.assertRaises(package.Unverified):
                package.verify_units({root: None}, {root: directory, allowed: regular}, set())

    def test_uninstall_allows_only_verified_vendor_keyring_deletion(self):
        vendor = package.KEYRING
        other = vendor.parent / "debian-archive-keyring.gpg"
        sha = "a" * 64
        original = (stat.S_IFREG | 0o644, 0, 0, sha)
        prior = {vendor: original, other: original}
        current = {other: original}
        package.verify_apt((prior, "config", "sources"), (current, "config", "sources"),
                           None, removed_keyring=sha)
        self.assertEqual(prior[vendor], original)
        for before, after, config, approved in (
            (prior, current, "different", sha),
            (prior, {}, "config", sha),
            (prior, current, "config", "b" * 64),
            ({**prior, vendor: (stat.S_IFREG | 0o666, 0, 0, sha)}, current, "config", sha),
            (prior, {**current, vendor: (*original[:3], "b" * 64)}, "config", sha),
        ):
            with self.assertRaises(package.Unverified):
                package.verify_apt((before, "config", "sources"), (after, config, "sources"),
                                   None, removed_keyring=approved)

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
