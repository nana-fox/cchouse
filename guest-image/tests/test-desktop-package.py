import os
import runpy
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import ModuleType
from unittest.mock import patch

source = Path(__file__).resolve().parents[1] / "files/cch-desktop-package"
package = ModuleType("desktop_package")
# Exercise the helper shipped by maintenance and guestd, including on new disks.
upgrade = runpy.run_path(str(source.parents[1] / "cchbin/cch-upgrade"))
helper = upgrade["desktop_package"](source.read_bytes())
exec(compile(helper, str(source), "exec"), package.__dict__)


class Plans(unittest.TestCase):
    def recover_upgrade(self, name, current, status, *, older=True, old_version="1.0", journal=True, single=False):
        names = ["claude-desktop", "libmedia", "media-base", "media-good"]
        if single:
            names = names[:1]
        items = [{"name": n, "version": "2.0", "architecture": "arm64", "sha256": str(i) * 64}
                 for i, n in enumerate(names)]
        plan = {"manifest": {"packages": items, "base_packages": []}, "old_version": old_version}
        db = {(n, "arm64"): ("2.0", "install ok unpacked") for n in names}
        db[name, "arm64"] = current, status
        # Neither a foreign-architecture row nor an unrelated interrupted package belongs to this job.
        db[name, "amd64"] = db["unrelated", "arm64"] = "1.1", "install reinstreq half-installed"
        writes = []

        def command(args, **kwargs):
            if args[1] == "--compare-versions":
                self.assertEqual(args, ["/usr/bin/dpkg", "--compare-versions", current, "lt", "2.0"])
                return subprocess.CompletedProcess(args, 0 if older else 1)
            writes.append(args)

        with patch.object(Path, "iterdir", return_value=[Path("0001")] if journal else []), \
                patch.object(package, "command", side_effect=command), \
                patch.object(package, "set_repo_opt_out") as optout, patch.object(package, "divert") as divert:
            try:
                package.recover_dpkg(plan, items, db, Path("/work"))
            except package.Unverified:
                self.assertEqual(writes, [])
                optout.assert_not_called()
                divert.assert_not_called()
                raise
            if writes:
                optout.assert_called_once()
                divert.assert_called_once_with(True)
        return writes

    def test_interrupted_upgrade_reunpacks_only_verified_target_before_apt(self):
        for index, name in enumerate(("claude-desktop", "libmedia", "media-base", "media-good")):
            for state in ("half-configured", "unpacked", "half-installed"):
                with self.subTest(name=name, state=state):
                    old = "1.0" if index == 0 else "1.9-2"
                    writes = self.recover_upgrade(name, old, "install reinstreq " + state)
                    archive = Path("/work") / (str(index) * 64 + ".deb")
                    self.assertEqual(writes, [["/usr/bin/dpkg", "--unpack", archive]])

    def test_install_recovers_retained_dependencies_without_an_old_desktop(self):
        # A first install and a reinstall both have no previous Desktop in the job.
        # Only a retained dependency can have an old version during replacement.
        for state in ("half-configured", "unpacked", "half-installed"):
            status = "install reinstreq " + state
            with self.assertRaises(package.Unverified):
                self.recover_upgrade("claude-desktop", "1.0", status, old_version=None)
            for index, name in enumerate(("libmedia", "media-base", "media-good"), start=1):
                with self.subTest(name=name, state=state):
                    writes = self.recover_upgrade(name, "1.9-2", status, old_version=None)
                    archive = Path("/work") / (str(index) * 64 + ".deb")
                    self.assertEqual(writes, [["/usr/bin/dpkg", "--unpack", archive]])
        for status in ("hold reinstreq unpacked", "install ok half-configured", "install reinstreq triggers-pending"):
            with self.assertRaises(package.Unverified):
                self.recover_upgrade("libmedia", "1.0", status, old_version=None)
        with self.assertRaises(package.Unverified):
            self.recover_upgrade("libmedia", "3.0", "install reinstreq unpacked", old_version=None, older=False)

    def test_target_reinstreq_unpacked_replaces_only_the_affected_archive(self):
        for old in (None, "1.0"):
            for index, name in enumerate(("claude-desktop", "libmedia", "media-base", "media-good")):
                with self.subTest(old=old, name=name):
                    writes = self.recover_upgrade(name, "2.0", "install reinstreq unpacked", old_version=old)
                    archive = Path("/work") / (str(index) * 64 + ".deb")
                    self.assertEqual(writes, [["/usr/bin/dpkg", "--unpack", archive]])
        self.assertEqual(self.recover_upgrade("libmedia", "2.0", "install reinstreq unpacked", journal=False), [])

    def test_target_reinstreq_retry_rechecks_job_and_returns_to_apt(self):
        app = {"name": "claude-desktop", "version": "2.0", "architecture": "arm64", "sha256": "a" * 64}
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            optout = work / "optout"
            optout.write_bytes(b'CLAUDE_DESKTOP_ADD_REPO="false"\n')
            plan = {"job_id": "1" * 32, "old_version": "1.0", "work": tmp, "stage": tmp,
                    "manifest": {"packages": [app], "base_packages": []}, "permit": str(work / "permit"),
                    "expires": 1}
            key = ("claude-desktop", "arm64")
            db = {key: ("2.0", "install reinstreq unpacked")}
            attempts = []

            def command(args, **kwargs):
                output = b""
                if args[:2] == ["/usr/bin/dpkg", "--configure"]:
                    raise subprocess.CalledProcessError(1, args)
                if args[:2] == ["/usr/bin/dpkg", "--unpack"]:
                    self.assertEqual(len(args), 3)
                    self.assertEqual(args[2].name, app["sha256"] + ".deb")
                    attempts.append(args[1])
                    if len(attempts) == 1:
                        raise subprocess.CalledProcessError(1, args)
                    db[key] = "2.0", "install ok unpacked"
                elif args[:2] == ["/usr/bin/apt-get", "-s"]:
                    self.assertEqual(db[key], ("2.0", "install ok unpacked"))
                    output = b"Conf claude-desktop (2.0 localhost [arm64])\n"
                elif args[:2] == ["/usr/bin/apt-get", "-y"]:
                    db[key] = "2.0", "install ok installed"
                return subprocess.CompletedProcess(args, 0, stdout=output)

            with (
                patch.object(Path, "iterdir", return_value=[Path("0001")]),
                patch.object(package, "installed", side_effect=db.copy),
                patch.object(package, "configure_apt", return_value={}),
                patch.object(package, "conceal_runtime"),
                patch.object(package, "verify_recovery") as verify,
                patch.object(package, "make_repository") as repository,
                patch.object(package, "command", side_effect=command),
                patch.object(package, "verified_payload", return_value={}),
                patch.object(package, "atomic"),
                patch.object(package, "set_repo_opt_out"),
                patch.object(package, "divert"),
                patch.object(package, "OPTOUT", optout),
            ):
                repository.side_effect = package.Unverified
                with self.assertRaises(package.Unverified):
                    package.transaction(plan, recovering=True)
                self.assertEqual(attempts, [])
                repository.side_effect = None
                with self.assertRaises(subprocess.CalledProcessError):
                    package.transaction(plan, recovering=True)
                self.assertEqual(attempts, ["--unpack"])
                self.assertEqual(package.transaction(plan, recovering=True), {})
                self.assertEqual(attempts, ["--unpack", "--unpack"])
                self.assertEqual(verify.call_count, 3)
                self.assertEqual(repository.call_count, 3)

    def test_first_install_keeps_target_unpack_and_configure_paths(self):
        for state, action, operand in (
            ("install reinstreq half-installed", "--unpack", Path("/work") / ("0" * 64 + ".deb")),
            ("install ok unpacked", "--configure", "claude-desktop:arm64"),
        ):
            writes = self.recover_upgrade("claude-desktop", "2.0", state, old_version=None, single=True)
            self.assertEqual(writes, [["/usr/bin/dpkg", action, operand]])

    def test_main_only_upgrade_can_repeat_early_recovery_and_configure_after_late_stop(self):
        for state in ("half-configured", "unpacked", "half-installed"):
            early = self.recover_upgrade("claude-desktop", "1.0", "install reinstreq " + state, single=True)
            self.assertEqual(early, [["/usr/bin/dpkg", "--unpack", Path("/work") / ("0" * 64 + ".deb")]])
        late = self.recover_upgrade("claude-desktop", "2.0", "install ok unpacked", single=True)
        self.assertEqual(late, [["/usr/bin/dpkg", "--configure", "claude-desktop:arm64"]])
        clean = self.recover_upgrade("claude-desktop", "2.0", "install ok installed", single=True, journal=False)
        self.assertEqual(clean, [])

    def test_interrupted_upgrade_keeps_late_configuration_and_rejects_drift(self):
        writes = self.recover_upgrade("claude-desktop", "2.0", "install ok unpacked")
        self.assertEqual(writes, [["/usr/bin/dpkg", "--configure", "claude-desktop:arm64",
                                   "libmedia:arm64", "media-base:arm64", "media-good:arm64"]])
        early = "install reinstreq half-configured"
        self.assertEqual(self.recover_upgrade("libmedia", "1.0", early, journal=False), [])
        for name in ("claude-desktop", "libmedia"):
            for status in ("hold reinstreq unpacked", "install ok half-configured", "install ok half-installed",
                           "install ok unpacked", "install reinstreq triggers-pending", "install reinstreq triggers-awaited"):
                with self.subTest(name=name, status=status), self.assertRaises(package.Unverified):
                    self.recover_upgrade(name, "1.0", status)
            with self.assertRaises(package.Unverified):
                self.recover_upgrade(name, "3.0", early, old_version="3.0", older=False)
        with self.assertRaises(package.Unverified):
            self.recover_upgrade("claude-desktop", "0.9", early)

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

    def test_recovery_accepts_base_triggers_pending_only_in_manifest_precheck(self):
        base = {"name": "libgtk-3-0t64", "version": "3.24.49-3", "architecture": "arm64"}
        app = {"name": "claude-desktop", "version": "1.2.3-1", "architecture": "arm64",
               "size": 123, "sha256": "a" * 64}

        def run_tx(before_db, after_db, *, recovering, manifest=True, verified=True, audit=b"", check_fails=False):
            with tempfile.TemporaryDirectory() as root:
                work = Path(root)
                stage = work / "stage"
                stage.mkdir()
                optout = work / "optout"
                optout.write_bytes(b'CLAUDE_DESKTOP_ADD_REPO="false"\n')
                plan = {
                    "job_id": "1" * 32,
                    "work": str(work),
                    "stage": str(stage) if manifest else None,
                    "manifest": {"packages": [app], "base_packages": [base],
                                 "keyring_sha256": "b" * 64} if manifest else None,
                    "old_version": "1.2.3-1",
                    "expires": 9999999999,
                    "permit": str(work / "permit"),
                }
                dbs = [before_db, before_db, after_db] if recovering else [before_db, after_db]

                def fake_command(args, **kwargs):
                    if args[:2] == ["/usr/bin/dpkg", "--audit"]:
                        return subprocess.CompletedProcess(args, 0, stdout=audit)
                    if args[:2] == ["/usr/bin/apt-get", "check"] and check_fails:
                        raise subprocess.CalledProcessError(100, args)
                    return subprocess.CompletedProcess(args, 0, stdout=b"")

                with (
                    patch.object(package, "installed", side_effect=dbs),
                    patch.object(package, "configure_apt", return_value={}),
                    patch.object(package, "conceal_runtime"),
                    patch.object(package, "make_repository"),
                    patch.object(package, "verify_recovery", side_effect=None if verified else package.Unverified),
                    patch.object(package, "recover_dpkg"),
                    patch.object(package, "execute_apt"),
                    patch.object(package, "command", side_effect=fake_command),
                    patch.object(package, "verified_payload", return_value={"identities": [], "sandbox": "/bin/true"}),
                    patch.object(package, "atomic"),
                    patch.object(package, "divert"),
                    patch.object(package, "OPTOUT", optout),
                ):
                    return package.transaction(plan, recovering=recovering)

        base_key = (base["name"], base["architecture"])
        app_key = (app["name"], app["architecture"])
        clean_after = {
            base_key: (base["version"], "install ok installed"),
            app_key: (app["version"], "install ok installed"),
        }
        triggers_before = {
            base_key: (base["version"], "install ok triggers-pending"),
            app_key: (app["version"], "install ok unpacked"),
        }

        # Verified manifest install recovery accepts matching base triggers-pending before apt,
        # provided the final installed state is strictly install ok installed.
        result = run_tx(triggers_before, clean_after, recovering=True)
        self.assertEqual(result, {"identities": [], "sandbox": "/bin/true"})

        self.assertEqual(run_tx({base_key: clean_after[base_key]}, clean_after, recovering=False), result)
        with self.assertRaises(package.Unverified):
            run_tx(triggers_before, clean_after, recovering=True, verified=False)

        # Normal install must NOT accept triggers-pending on base packages.
        with self.assertRaises(package.Unverified):
            run_tx(triggers_before, clean_after, recovering=False)

        # Both the application and base packages must finish fully installed.
        for key in (base_key, app_key):
            pending = (clean_after[key][0], "install ok triggers-pending")
            with self.subTest(final=key), self.assertRaises(package.Unverified):
                run_tx(triggers_before, {**clean_after, key: pending}, recovering=True)

        # Other non-installed dpkg states (including half-configured) must be rejected.
        for bad_state in (
            "install ok half-configured",
            "install ok triggers-awaited",
            "install ok unpacked",
            "install ok half-installed",
            "deinstall ok config-files",
            "deinstall ok not-installed",
        ):
            with self.assertRaises(package.Unverified, msg=bad_state):
                run_tx({base_key: (base["version"], bad_state)}, clean_after, recovering=True)

        # Missing base package, wrong version, or wrong architecture must be rejected.
        for bad_before in (
            {},
            {base_key: ("3.24.49-4", "install ok triggers-pending")},
            {(base["name"], "amd64"): (base["version"], "install ok triggers-pending")},
        ):
            with self.assertRaises(package.Unverified):
                run_tx(bad_before, clean_after, recovering=True)

        # Uninstall recovery must NOT accept triggers-pending on claude-desktop.
        with self.assertRaises(package.Unverified):
            run_tx(
                {app_key: (app["version"], "install ok triggers-pending")},
                {app_key: (app["version"], "deinstall ok not-installed")},
                recovering=True,
                manifest=False,
            )

        # dpkg --audit and apt-get check remain enforced during recovery.
        with self.assertRaises(package.Unverified):
            run_tx(triggers_before, clean_after, recovering=True, audit=b"triggers-pending\n")
        with self.assertRaises(subprocess.CalledProcessError):
            run_tx(triggers_before, clean_after, recovering=True, check_fails=True)

    def test_recover_finishes_only_pending_base_triggers_when_apt_has_no_changes(self):
        app = {"name": "claude-desktop", "version": "1.0", "architecture": "arm64", "sha256": "a" * 64}
        base = [{"name": name, "version": "1", "architecture": arch}
                for name, arch in (("libglib2.0-0t64", "arm64"), ("data", "all"), ("done", "arm64"))]
        manifest = {"packages": [app], "base_packages": base}
        for journal in ([], [Path("0001")]):
            with self.subTest(journal=journal), tempfile.TemporaryDirectory() as tmp:
                work = Path(tmp)
                plan = {"manifest": manifest, "work": tmp, "stage": tmp, "permit": str(work / "permit"),
                        "expires": 1, "job_id": "1" * 32}
                optout = work / "optout"
                optout.write_bytes(b'CLAUDE_DESKTOP_ADD_REPO="false"\n')
                db = {("claude-desktop", "arm64"): ("1.0", "install ok installed"),
                      ("done", "arm64"): ("1", "install ok installed"),
                      ("data", "all"): ("1", "install ok triggers-pending"),
                      ("libglib2.0-0t64", "arm64"): ("1", "install ok triggers-pending")}
                triggers = []

                def command(args, **kwargs):
                    output = b""
                    if args[:2] == ["/usr/bin/dpkg", "--triggers-only"]:
                        triggers.append(args[2:])
                        self.assertEqual(args[2:], ["data", "libglib2.0-0t64:arm64"])
                        for key in (("data", "all"), ("libglib2.0-0t64", "arm64")):
                            db[key] = ("1", "install ok installed")
                    elif args[:2] == ["/usr/bin/dpkg", "--audit"] and not triggers:
                        output = b"triggers-pending\n"
                    return subprocess.CompletedProcess(args, 0, stdout=output)

                with (
                    patch.object(Path, "iterdir", return_value=journal),
                    patch.object(package, "installed", side_effect=db.copy),
                    patch.object(package, "configure_apt", return_value={}),
                    patch.object(package, "conceal_runtime"),
                    patch.object(package, "make_repository"),
                    patch.object(package, "verify_recovery"),
                    patch.object(package, "command", side_effect=command),
                    patch.object(package, "verified_payload", return_value={}),
                    patch.object(package, "atomic"),
                    patch.object(package, "set_repo_opt_out"),
                    patch.object(package, "divert"),
                    patch.object(package, "OPTOUT", optout),
                ):
                    self.assertEqual(package.transaction(plan, recovering=True), {})
                self.assertEqual(len(triggers), 1)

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
