import Foundation

/// Host-embedded guest shell commands for exporting and restoring logical account state
/// (`~/.claude*` and `~/.config/chromium`). Executed inside the guest as user `claude`
/// over PTY (`GuestExec`), without modifying guest disk scripts or `cchbin`.
public enum LogicalStateScripts {
    public static let claudeArchiveName = "claude-home.tgz"
    public static let browserArchiveName = "chromium-profile.tgz"
    /// Two LF-terminated records (Claude, Chromium): "<bytes> <sha256>" or "-" if absent.
    public static let archiveManifestName = "archives.manifest"

    /// Backup found neither Claude Code nor Chromium state (nothing to export).
    public static let nothingToKeep: Int32 = 3
    /// Source contains a symbolic link or unexpected file type.
    public static let unsafeSource: Int32 = 4
    /// Integrity verification (JSON / SQLite quick_check / credentials) failed.
    public static let verifyFailed: Int32 = 5
    /// Archive failed whitelist, symlink, traversal, or file-type inspection.
    public static let unsafeArchive: Int32 = 6
    /// Chromium Cookies / Login Data uses unportable `v11` keyring encryption.
    public static let unportableKeyring: Int32 = 7
    public static let claudeTooLarge: Int32 = 8
    public static let claudeTooMany: Int32 = 9
    public static let browserTooLarge: Int32 = 10
    public static let browserTooMany: Int32 = 11
    public static let claudeCompressedTooLarge: Int32 = 12
    public static let browserCompressedTooLarge: Int32 = 13
    public static let insufficientSpace: Int32 = 14
    /// A path would not fit the longer staging prefix used on restore.
    public static let claudePathTooLong: Int32 = 15
    public static let browserPathTooLong: Int32 = 16
    /// Files that existed before the copy kept moving, so some could be missing from every attempt.
    public static let claudeKeepsChanging: Int32 = 17
    /// The environment being exported has no room for the staged copy.
    public static let sourceDiskFull: Int32 = 18
    /// The Mac has no room for the archives in the transfer share.
    public static let hostDiskFull: Int32 = 19
    /// The sweep kept a stage because something in it changed after the script that made it.
    public static let leftoversKept: Int32 = 20
    /// An archive is missing or the disk it is on returned an error. The archive itself may be fine.
    public static let claudeUnreadable: Int32 = 21
    public static let browserUnreadable: Int32 = 22
    /// The archive was read, but it is not a complete gzip and tar stream.
    public static let claudeDamaged: Int32 = 23
    public static let browserDamaged: Int32 = 24

    public static let defaultMaxArchiveBytes: UInt64 = 4 << 30
    public static let defaultMaxArchiveEntries = 100_000
    /// Linux PATH_MAX without the trailing NUL.
    public static let defaultMaxPathBytes = 4095

    /// Removes stages whose script was killed. Every backup and restore holds a lock on `$HOME` until
    /// its last process is gone, so a stage is only ever judged once nobody can be writing to it.
    public static let sweepLeftovers = ["/usr/bin/python3", "-I", "-c", sweepScript, "3"]

    // Neither a rename nor anything the user writes moves the creation time, unlike mtime and ctime.
    private static let createdFunction = """
    def created(path, info):
        birth = getattr(info, "st_birthtime", None)
        if birth is None:
            birth = float(subprocess.check_output(["/usr/bin/stat", "-c", "%.6W", path]))
        if birth <= 0:
            raise OSError("no creation time")
        return birth
    """

    private static let sweepScript = """
    import fcntl, os, re, shutil, stat, subprocess, sys, time
    home = os.environ["HOME"]
    fd = int(sys.argv[2]) if len(sys.argv) > 2 else os.open(home, os.O_RDONLY)
    deadline = time.monotonic() + float(sys.argv[1])
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except OSError:
            if time.monotonic() >= deadline:
                sys.exit(0)
            time.sleep(0.05)
    def fail(error):
        raise error
    \(createdFunction)
    def touched(path, root, resumed):
        # A script runs for at most 600 seconds. ctime, unlike mtime, is not copied from the source.
        # An interrupted sweep refreshed the ctime of directories it deleted from, never that of anything else.
        limit = created(path, root) + 900
        for parent, dirs, files in os.walk(path, onerror=fail):
            for name in dirs + files:
                # `dirs` also lists links to directories.
                info = os.lstat(os.path.join(parent, name))
                if info.st_ctime > limit and not (resumed and stat.S_ISDIR(info.st_mode)):
                    return True
        return False
    layouts = {
        "backup": [{"claude", "chromium"}],
        # Up to 0.1.54, and since.
        "restore": [{"claude", "chromium", "old-chromium"}, {"state", "browser", "old-chromium"}],
    }
    doomed = 0o1700
    kept = False
    profile = os.path.join(home, ".config/chromium")
    for name in os.listdir(home):
        match = re.fullmatch("[.]cch-(backup|restore)[.][A-Za-z0-9]{6}", name)
        if not match:
            continue
        path = os.path.join(home, name)
        try:
            root = os.lstat(path)
            if not stat.S_ISDIR(root.st_mode) or root.st_uid != os.getuid() or root.st_mode & 0o077:
                continue
            entries = set(os.listdir(path))
            if (not any(entries <= layout for layout in layouts[match[1]])
                    or not all(stat.S_ISDIR(os.lstat(os.path.join(path, e)).st_mode) for e in entries)):
                continue
            # A stage already judged by an interrupted sweep carries a mark.
            resumed = stat.S_IMODE(root.st_mode) == doomed
            if touched(path, root, resumed):
                kept = True
                continue
            if not resumed:
                if "old-chromium" in entries:
                    # Killed between the two renames, the stage holds the only copy of the previous profile.
                    if not os.path.lexists(profile):
                        if not stat.S_ISDIR(os.lstat(os.path.dirname(profile)).st_mode):
                            raise NotADirectoryError(profile)
                        os.rename(os.path.join(path, "old-chromium"), profile)
                    elif entries & {"chromium", "browser"}:
                        # Never installed, so whatever is there now did not come from this restore.
                        kept = True
                        continue
                os.chmod(path, doomed)
        except (OSError, ValueError, subprocess.SubprocessError):
            kept = True
            continue
        shutil.rmtree(path, ignore_errors=True)
    sys.exit(\(leftoversKept) if kept else 0)
    """

    /// Takes the `$HOME` lock on fd 9, which every child inherits, then clears earlier leftovers.
    /// If something else holds the lock, carry on without sweeping instead of blocking the backup.
    private static let lockAndSweep = """
    exec 9<"$HOME"
    python3 -I - 30 9 <<'PY' || :
    \(sweepScript)
    PY
    """

    // Look at source entries without losing errno: `isfile` turns every error into "not a file".
    private static func sourceChecks(maxPathBytes: Int) -> String {
        """
        import errno, stat
        path_error = \(claudePathTooLong) if mode == "claude" else \(browserPathTooLong)
        def source_error(error):
            sys.exit({errno.ENAMETOOLONG: path_error, errno.ENOSPC: \(sourceDiskFull)}.get(error.errno, \(verifyFailed)))
        def uncaught(kind, error, trace):
            if isinstance(error, OSError):
                source_error(error)
            sys.exit(\(verifyFailed))
        sys.excepthook = uncaught
        def probe(path):
            try:
                return os.lstat(path)
            except FileNotFoundError:
                return None
            except OSError as error:
                source_error(error)
        def check_fits(staged):
            # 0.1.54 and earlier unpack below ".cch-restore.", one byte longer than this stage.
            if len(os.fsencode(staged)) + 1 > \(maxPathBytes):
                sys.exit(path_error)
        """
    }

    /// `on_target` runs a command that writes to the environment. FAILED tells a full disk from other errors.
    private static func onTarget(full: Int32) -> String {
        """
        on_target() {
          FAILED=0
          OUT=$(LC_ALL=C "$@" 2>&1) && return 0
          case "$OUT" in
            *"No space left on device"*|*"disk is full"*) FAILED=\(full) ;;
            *) FAILED=\(verifyFailed) ;;
          esac
          return 1
        }
        """
    }

    // Count the same members on the copy path, at tar emission and on extraction.
    private static func budget(maxBytes: UInt64, maxEntries: Int) -> String {
        """
        count = total = 0
        size_error = \(claudeTooLarge) if mode == "claude" else \(browserTooLarge)
        count_error = \(claudeTooMany) if mode == "claude" else \(browserTooMany)
        def charge(size):
            global count, total
            count += 1
            total += size
            if count > \(maxEntries):
                sys.exit(count_error)
            if size < 0 or total > \(maxBytes):
                sys.exit(size_error)
        """
    }

    public static let claudeCredentialFiles = [".claude.json", ".claude/.credentials.json"]
    public static let chromiumSQLiteRelativePaths = [
        "Default/Network/Cookies",
        "Default/Cookies",
        "Default/Login Data",
        "Default/Login Data For Account",
        "Default/Web Data",
    ]
    public static let chromiumKeyringDBPaths = [
        ("Default/Network/Cookies", "cookies", "encrypted_value"),
        ("Default/Cookies", "cookies", "encrypted_value"),
        ("Default/Login Data", "logins", "password_value"),
        ("Default/Login Data For Account", "logins", "password_value"),
    ]

    /// Command to query the installed Chromium package version inside the Debian guest.
    public static let chromiumVersionCommand = [
        "/bin/sh", "-c", "dpkg-query -W -f='${Version}\\n' chromium",
    ]

    /// Extracts the Chromium major version from a Debian `dpkg-query` version string
    /// (e.g. `"131.0.6778.204-1~deb13u1"` or `"1:135.0.7049.52-1"` → `131` / `135`).
    public static func parseChromiumMajor(_ dpkgVersion: String) -> Int? {
        var trimmed = dpkgVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let colon = trimmed.firstIndex(of: ":") {
            let epoch = trimmed[..<colon]
            guard !epoch.isEmpty, epoch.allSatisfy(\.isNumber) else { return nil }
            trimmed = String(trimmed[trimmed.index(after: colon)...])
        }
        guard let dot = trimmed.firstIndex(of: ".") else { return nil }
        let majorStr = trimmed[..<dot]
        guard !majorStr.isEmpty, majorStr.allSatisfy(\.isNumber), let major = Int(majorStr), major > 0 else {
            return nil
        }
        return major
    }

    /// Exports Claude Code (`claude-home.tgz`) and/or Chromium (`chromium-profile.tgz`) state
    /// into `dir`, using `VACUUM INTO` + `PRAGMA quick_check` for SQLite. The Claude stage is
    /// copied again if its JSON was caught half-written or existing files moved meanwhile.
    public static func backup(
        dir: String,
        includeBrowser: Bool = true,
        maxBytes: UInt64 = defaultMaxArchiveBytes,
        maxEntries: Int = defaultMaxArchiveEntries,
        maxCompressedBytes: UInt64 = BackupContainer.defaultMaxEntryBytes,
        maxPathBytes: Int = defaultMaxPathBytes
    ) -> [String] {
        let includeBrowserFlag = includeBrowser ? "1" : "0"
        return ["/bin/sh", "-c", """
        set -eu
        umask 077
        DEST=\(shellQuote(dir))
        INC_BROWSER=\(includeBrowserFlag)
        \(lockAndSweep)
        \(onTarget(full: sourceDiskFull))
        on_target mktemp -d "$HOME/.cch-backup.XXXXXX" || exit $FAILED
        STAGE=$OUT
        chmod 0700 "$STAGE"
        cleanup() {
          rm -rf "$STAGE"
          rm -f "$DEST/\(claudeArchiveName).part" "$DEST/\(browserArchiveName).part"
        }
        trap cleanup EXIT

        # `test -e` and `test -f` read any error as "absent" and would silently leave data out.
        present() {
          RC=0
          python3 -I - "$1" <<'PY' || RC=$?
        import os, sys
        try:
            os.lstat(sys.argv[1])
        except (FileNotFoundError, NotADirectoryError):
            sys.exit(3)
        except OSError:
            sys.exit(\(verifyFailed))
        PY
          case "$RC" in
            0) return 0 ;;
            3) return 1 ;;
            *) exit \(verifyFailed) ;;
          esac
        }

        # Existence, type and size of a database come from one look, so an error is never taken for "empty".
        has_data() {
          RC=0
          python3 -I - "$1" <<'PY' || RC=$?
        import os, stat, sys
        try:
            info = os.lstat(sys.argv[1])
        except (FileNotFoundError, NotADirectoryError):
            sys.exit(3)
        except OSError:
            sys.exit(\(verifyFailed))
        if not stat.S_ISREG(info.st_mode):
            sys.exit(\(unsafeSource))
        sys.exit(0 if info.st_size else 3)
        PY
          case "$RC" in
            0) return 0 ;;
            3) return 1 ;;
            \(unsafeSource)) exit \(unsafeSource) ;;
            *) exit \(verifyFailed) ;;
          esac
        }

        cd "$HOME"
        pack_tgz() {
          python3 -I - "$1" "$2" "$3" <<'PY'
        import errno, hashlib, io, os, sys, tarfile
        src_dir, out_tgz, mode = sys.argv[1:]
        def uncaught(kind, error, trace):
            full = isinstance(error, OSError) and error.errno == errno.ENOSPC
            sys.exit(\(hostDiskFull) if full else \(verifyFailed))
        sys.excepthook = uncaught
        \(budget(maxBytes: maxBytes, maxEntries: maxEntries))
        def checked(member):
            if not (member.isreg() or member.isdir()):
                sys.exit(\(unsafeSource))
            charge(member.size)
            return member
        def _fail(_err):
            sys.exit(\(verifyFailed))
        # Hash the compressed stream, including the gzip trailer, before publishing the file.
        class ArchiveWriter(io.BufferedWriter):
            def __init__(self, path):
                super().__init__(io.FileIO(path, "w"))
                self.digest = hashlib.sha256()
                self.size = 0

            def write(self, data):
                if self.size + len(data) > \(maxCompressedBytes):
                    sys.exit(\(claudeCompressedTooLarge) if mode == "claude" else \(browserCompressedTooLarge))
                n = super().write(data)
                if n != len(data):
                    sys.exit(\(verifyFailed))
                self.digest.update(data)
                self.size += n
                return n

        with ArchiveWriter(out_tgz) as output, tarfile.open(fileobj=output, mode="w:gz") as tf:
            for root, dirs, files in os.walk(src_dir, followlinks=False, onerror=_fail):
                dirs.sort()
                files.sort()
                dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(root, d))]
                rel = os.path.relpath(root, src_dir)
                if rel != ".":
                    tf.add(root, arcname=rel, recursive=False, filter=checked)
                tf.members.clear()
                for name in files:
                    fp = os.path.join(root, name)
                    arc = name if rel == "." else os.path.join(rel, name)
                    tf.add(fp, arcname=arc, recursive=False, filter=checked)
                    tf.members.clear()
        print(output.size, output.digest.hexdigest())
        PY
        }

        for f in .claude .claude.json .claude/.credentials.json; do
          if [ -L "$f" ]; then exit \(unsafeSource); fi
        done
        if [ -e .claude ] && [ ! -d .claude ]; then exit \(unsafeSource); fi
        if [ -e .claude.json ] && [ ! -f .claude.json ]; then exit \(unsafeSource); fi
        if [ -e .claude/.credentials.json ] && [ ! -f .claude/.credentials.json ]; then exit \(unsafeSource); fi

        CLAUDE_RECORD=-
        BROWSER_RECORD=-
        if present .claude.json || present .claude; then
          CLAUDE_STAGE="$STAGE/claude"
          pack_claude_stage() {
            STATUS=0
            rm -rf "$CLAUDE_STAGE"
            on_target mkdir -p "$CLAUDE_STAGE" || exit $FAILED
            if present "$HOME/.claude.json"; then
              [ "$(wc -c < "$HOME/.claude.json")" -le \(maxBytes) ] || exit \(claudeTooLarge)
              on_target cp -p "$HOME/.claude.json" "$CLAUDE_STAGE/.claude.json" || exit $FAILED
            fi
            if present "$HOME/.claude"; then
              python3 -I - "$HOME/.claude" "$CLAUDE_STAGE/.claude" <<'PY' || STATUS=$?
        import os, shutil, subprocess, sys, time
        started = time.time()
        src, dst = sys.argv[1], sys.argv[2]
        mode = "claude"
        \(budget(maxBytes: maxBytes, maxEntries: maxEntries))
        \(sourceChecks(maxPathBytes: maxPathBytes))
        config = os.path.join(os.path.dirname(dst), ".claude.json")
        if os.path.isfile(config):
            charge(os.stat(config).st_size)
        def _fail(err):
            if isinstance(err, FileNotFoundError) and getattr(err, "filename", None) != src:
                return
            source_error(err)
        staged = {}
        for root, dirs, files in os.walk(src, followlinks=False, onerror=_fail):
            here = probe(root)
            if here is None or not stat.S_ISDIR(here.st_mode):
                dirs[:] = []
                continue
            staged[root] = here
            dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(root, d))]
            rel = os.path.relpath(root, src)
            target_dir = dst if rel == "." else os.path.join(dst, rel)
            check_fits(target_dir)
            charge(0)
            os.makedirs(target_dir, mode=0o700, exist_ok=True)
            for name in files:
                sp = os.path.join(root, name)
                info = probe(sp)
                if info is None or not stat.S_ISREG(info.st_mode):
                    continue
                dp = os.path.join(target_dir, name)
                check_fits(dp)
                size = info.st_size
                charge(size)
                try:
                    shutil.copy2(sp, dp)
                    staged[sp] = info
                except FileNotFoundError:
                    count -= 1
                    total -= size
                    try:
                        os.unlink(dp)
                    except FileNotFoundError:
                        pass
                    continue

        \(createdFunction)
        # A rename during the copy can hide a file under both its names, or put it over one already copied.
        # Whatever is older than the copy and still there must itself have been staged under this name.
        # Files created meanwhile, or deleted, do not count.
        def copy_of(sp):
            return os.path.join(dst, os.path.relpath(sp, src))
        def same(old, info):
            return os.path.samestat(old, info) and stat.S_IFMT(old.st_mode) == stat.S_IFMT(info.st_mode)
        def saved_over(sp, info, birth):
            # A file written under a temporary name, copied under it, then renamed over one already copied.
            # Take the new version, not a second attempt: programs save like this all the time.
            global count, total
            old, temporary = staged.get(sp), files_staged.get((info.st_dev, info.st_ino))
            if (old is None or temporary is None or birth > temporary.st_ctime
                    or not stat.S_ISREG(old.st_mode) or not stat.S_ISREG(info.st_mode)):
                return False
            count -= 1
            total -= old.st_size
            charge(info.st_size)
            fresh = dst + ".fresh"
            try:
                shutil.copy2(sp, fresh)
            except FileNotFoundError:
                if os.path.lexists(fresh):
                    os.unlink(fresh)
                return False
            os.replace(fresh, copy_of(sp))
            staged[sp] = info
            return True
        files_staged = {(i.st_dev, i.st_ino): i for i in staged.values() if stat.S_ISREG(i.st_mode)}
        present, current = {src}, {}
        for root, dirs, files in os.walk(src, followlinks=False, onerror=_fail):
            for name in dirs + files:
                sp = os.path.join(root, name)
                info = probe(sp)
                if info is None or not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
                    continue
                present.add(sp)
                if sp not in staged or not same(staged[sp], info):
                    try:
                        birth = created(sp, info)
                    except (OSError, ValueError, subprocess.SubprocessError):
                        if probe(sp) is None:
                            continue
                        sys.exit(\(claudeKeepsChanging))
                    if birth <= started:
                        sys.exit(\(claudeKeepsChanging))
                    if not saved_over(sp, info, birth):
                        continue
                # Every name this object has now and was staged under. With a single link, one seen earlier is stale.
                names = current.setdefault((info.st_dev, info.st_ino), {})
                if stat.S_ISDIR(info.st_mode) or info.st_nlink == 1:
                    names.clear()
                names[sp] = info

        # The reverse: something moved after it was copied is also staged under a name it no longer has.
        # That name goes only if the copy under a current one has all of its content, and a current one is
        # never removed, so whatever moves from here on, nothing is lost. Deleted files stay as they were copied.
        def same_file(old, sp, info):
            if (old.st_size, old.st_mtime_ns) == (info.st_size, info.st_mtime_ns):
                return True
            # Or a new file that was given the number of a deleted one.
            try:
                return created(sp, info) <= old.st_ctime
            except (OSError, ValueError, subprocess.SubprocessError):
                return False
        def starts_with(path, other):
            # Files still being written grow at the end.
            with open(path, "rb") as whole, open(other, "rb") as part:
                while True:
                    block = part.read(1 << 20)
                    if not block:
                        return True
                    if whole.read(len(block)) != block:
                        return False
        keep = {sp for names in current.values() for sp in names}
        emptied = set()
        for sp, old in reversed(staged.items()):
            if sp in keep or (sp in present and os.path.lexists(sp)):
                continue
            names = current.get((old.st_dev, old.st_ino), {})
            if stat.S_ISDIR(old.st_mode):
                # Folders are listed before what is in them, so by now an old one is empty unless something stayed.
                if not names and sp not in emptied:
                    continue
                try:
                    os.rmdir(copy_of(sp))
                except OSError:
                    continue
            else:
                now, info = next(iter(names.items()), (None, None))
                if (now is None or not stat.S_ISREG(info.st_mode) or not same_file(old, now, info)
                        or not starts_with(copy_of(now), copy_of(sp))):
                    continue
                os.unlink(copy_of(sp))
            emptied.add(os.path.dirname(sp))
        PY
            fi
            case "$STATUS" in
              0|\(claudeKeepsChanging)) ;;
              *) exit "$STATUS" ;;
            esac
          }
          verify_claude_json() {
            for jf in "$CLAUDE_STAGE/.claude.json" "$CLAUDE_STAGE/.claude/.credentials.json"; do
              if [ -f "$jf" ]; then
                [ -s "$jf" ] || return 1
                python3 -I -m json.tool "$jf" >/dev/null 2>&1 || return 1
              fi
            done
            return 0
          }
          for ATTEMPT in 1 2 3; do
            [ "$ATTEMPT" = 1 ] || sleep 0.2
            pack_claude_stage
            [ "$STATUS" = 0 ] || continue
            verify_claude_json || STATUS=\(verifyFailed)
            [ "$STATUS" != 0 ] || break
          done
          [ "$STATUS" = 0 ] || exit "$STATUS"
          CLAUDE_RECORD=$(pack_tgz "$CLAUDE_STAGE" "$DEST/\(claudeArchiveName).part" claude)
        fi

        if [ "$INC_BROWSER" = "1" ] && present "$HOME/.config/chromium"; then
          if [ -L "$HOME/.config/chromium" ] || [ ! -d "$HOME/.config/chromium" ]; then exit \(unsafeSource); fi
          if [ -L "$HOME/.config/chromium/Default" ]; then exit \(unsafeSource); fi
          if [ -e "$HOME/.config/chromium/Default" ] && [ ! -d "$HOME/.config/chromium/Default" ]; then exit \(unsafeSource); fi

          PROF="$HOME/.config/chromium"
          BSTAGE="$STAGE/chromium"
          on_target mkdir -p "$BSTAGE" || exit $FAILED
          FOUND_BROWSER=0

          for rel in "Default/Network/Cookies" "Default/Cookies" "Default/Login Data" "Default/Login Data For Account" "Default/Web Data"; do
            src_db="$PROF/$rel"
            has_data "$src_db" || continue
            FOUND_BROWSER=1
            dst_db="$BSTAGE/$rel"
            on_target mkdir -p "$(dirname "$dst_db")" || exit $FAILED
            on_target sqlite3 "$src_db" "VACUUM INTO '$dst_db';" || exit $FAILED
            qc=$(sqlite3 "$dst_db" "PRAGMA quick_check;" | tr -d '\\r\\n')
            [ "$qc" = "ok" ] || exit \(verifyFailed)
          done

          python3 -I - "$BSTAGE" <<'PY'
        import sqlite3, sys
        base = sys.argv[1]
        checks = [
            ("Default/Network/Cookies", "cookies", "encrypted_value"),
            ("Default/Cookies", "cookies", "encrypted_value"),
            ("Default/Login Data", "logins", "password_value"),
            ("Default/Login Data For Account", "logins", "password_value"),
        ]
        import os
        for rel, table, col in checks:
            path = os.path.join(base, rel)
            if not os.path.isfile(path):
                continue
            con = sqlite3.connect(path)
            try:
                cur = con.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,))
                if cur.fetchone() is None:
                    continue
                cur = con.execute(f"SELECT 1 FROM {table} WHERE substr({col}, 1, 3) = X'763131' LIMIT 1")
                if cur.fetchone() is not None:
                    sys.exit(\(unportableKeyring))
            finally:
                con.close()
        PY

          python3 -I - "$PROF" "$BSTAGE" <<'PY'
        import os, shutil, sys
        src_root, dst_root = sys.argv[1], sys.argv[2]
        mode = "browser"
        \(budget(maxBytes: maxBytes, maxEntries: maxEntries))
        \(sourceChecks(maxPathBytes: maxPathBytes))
        # SQLite is counted after VACUUM, never by the source database or WAL size.
        for root, dirs, files in os.walk(dst_root):
            for name in dirs:
                charge(0)
            for name in files:
                charge(os.stat(os.path.join(root, name)).st_size)
        def ensure_dir(path):
            if not os.path.isdir(path):
                ensure_dir(os.path.dirname(path))
                check_fits(path)
                charge(0)
                os.mkdir(path, 0o700)
        plain_files = [
            "Local State",
            "Default/Preferences",
            "Default/Secure Preferences",
            "Default/Bookmarks",
        ]
        plain_dirs = [
            "Default/Local Storage",
            "Default/Session Storage",
            "Default/IndexedDB",
            "Default/Extension State",
            "Default/Local Extension Settings",
            "Default/Extensions",
        ]
        forbidden_names = {"SingletonLock", "SingletonSocket", "SingletonCookie", "RunningChromeVersion", "lockfile"}
        copied = False
        for rel in plain_files:
            sp = os.path.join(src_root, rel)
            info = probe(sp)
            if info and stat.S_ISLNK(info.st_mode):
                sys.exit(\(unsafeSource))
            if info and stat.S_ISREG(info.st_mode):
                dp = os.path.join(dst_root, rel)
                ensure_dir(os.path.dirname(dp))
                charge(info.st_size)
                shutil.copy2(sp, dp)
                copied = True
        for rel in plain_dirs:
            sp = os.path.join(src_root, rel)
            info = probe(sp)
            if info and stat.S_ISLNK(info.st_mode):
                sys.exit(\(unsafeSource))
            if info and stat.S_ISDIR(info.st_mode):
                dp = os.path.join(dst_root, rel)
                for root, dirs, files in os.walk(sp, followlinks=False, onerror=source_error):
                    dirs[:] = [d for d in dirs if d not in forbidden_names and not os.path.islink(os.path.join(root, d))]
                    r = os.path.relpath(root, sp)
                    td = dp if r == "." else os.path.join(dp, r)
                    ensure_dir(td)
                    for name in files:
                        if name in forbidden_names:
                            continue
                        fp = os.path.join(root, name)
                        info = probe(fp)
                        if info is None or not stat.S_ISREG(info.st_mode):
                            continue
                        dp_file = os.path.join(td, name)
                        check_fits(dp_file)
                        charge(info.st_size)
                        shutil.copy2(fp, dp_file)
                        copied = True
        if copied:
            open(os.path.join(dst_root, ".has_items"), "w").close()
        PY

          if [ "$FOUND_BROWSER" = "1" ] || [ -f "$BSTAGE/.has_items" ]; then
            rm -f "$BSTAGE/.has_items"
            BROWSER_RECORD=$(pack_tgz "$BSTAGE" "$DEST/\(browserArchiveName).part" browser)
          fi
        fi

        # The share is on the Mac's disk, not the environment's.
        on_share() {
          on_target "$@" && return 0
          [ "$FAILED" != \(sourceDiskFull) ] || FAILED=\(hostDiskFull)
          exit $FAILED
        }
        # Not the shell's own printf, which reports a full disk as a plain I/O error.
        write_manifest() { /usr/bin/printf '%s\\n' "$CLAUDE_RECORD" "$BROWSER_RECORD" > "$DEST/\(archiveManifestName)"; }
        if [ "$CLAUDE_RECORD" != - ]; then on_share mv -f "$DEST/\(claudeArchiveName).part" "$DEST/\(claudeArchiveName)"; fi
        if [ "$BROWSER_RECORD" != - ]; then on_share mv -f "$DEST/\(browserArchiveName).part" "$DEST/\(browserArchiveName)"; fi
        on_share write_manifest
        sync
        [ "$CLAUDE_RECORD$BROWSER_RECORD" != "--" ] || exit \(nothingToKeep)
        """]
    }

    /// Validates and extracts `claude-home.tgz` and (optionally) `chromium-profile.tgz` from `dir`
    /// into `$HOME`, enforcing strict path whitelists, no links/devices/traversal, size/entry caps,
    /// JSON validity, and SQLite `PRAGMA quick_check`. An archive the caller requires must be readable:
    /// otherwise the script fails before touching the environment instead of restoring the other one only.
    public static func restore(
        dir: String,
        restoreBrowser: Bool = true,
        requireClaude: Bool = false,
        requireBrowser: Bool = false,
        maxBytes: UInt64 = defaultMaxArchiveBytes,
        maxEntries: Int = defaultMaxArchiveEntries
    ) -> [String] {
        let restoreBrowserFlag = restoreBrowser ? "1" : "0"
        return ["/bin/sh", "-c", """
        set -eu
        umask 077
        SRC=\(shellQuote(dir))
        DO_BROWSER=\(restoreBrowserFlag)
        NEED_CLAUDE=\(requireClaude ? "1" : "0")
        NEED_BROWSER=\(requireBrowser ? "1" : "0")
        CLAUDE_TGZ="$SRC/\(claudeArchiveName)"
        BROWSER_TGZ="$SRC/\(browserArchiveName)"
        \(lockAndSweep)
        \(onTarget(full: insufficientSpace))
        on_target mktemp -d "$HOME/.cch-restore.XXXXXX" || exit $FAILED
        RSTAGE=$OUT
        trap 'rm -rf "$RSTAGE"' EXIT
        on_target chmod 0700 "$RSTAGE" || exit $FAILED

        inspect_and_extract() {
          python3 -I - "$1" "$2" "$3" <<'PY'
        import errno, gzip, os, posixpath, stat, sys, tarfile

        archive_path, target_dir, mode = sys.argv[1:]
        \(budget(maxBytes: maxBytes, maxEntries: maxEntries))
        unreadable = \(claudeUnreadable) if mode == "claude" else \(browserUnreadable)
        damaged = \(claudeDamaged) if mode == "claude" else \(browserDamaged)
        try:
            if not stat.S_ISREG(os.lstat(archive_path).st_mode):
                sys.exit(\(unsafeArchive))
            archive = open(archive_path, "rb")
        except OSError:
            sys.exit(unreadable)

        browser_file_exact = {
            "Local State",
            "Default/Preferences",
            "Default/Secure Preferences",
            "Default/Bookmarks",
            "Default/Network/Cookies",
            "Default/Cookies",
            "Default/Login Data",
            "Default/Login Data For Account",
            "Default/Web Data",
        }
        browser_dir_prefixes = (
            "Default",
            "Default/Network",
            "Default/Local Storage",
            "Default/Session Storage",
            "Default/IndexedDB",
            "Default/Extension State",
            "Default/Local Extension Settings",
            "Default/Extensions",
        )
        forbidden_names = {"SingletonLock", "SingletonSocket", "SingletonCookie", "RunningChromeVersion", "lockfile"}

        def norm_rel(name):
            if name.startswith("/") or name.startswith("\\\\"):
                return None
            parts = [p for p in name.split("/") if p not in ("", ".")]
            if not parts:
                return "."
            if ".." in parts:
                return None
            return "/".join(parts)

        def allowed_claude(rel, is_dir):
            if rel == ".":
                return is_dir
            return rel == ".claude.json" or (rel == ".claude" and is_dir) or rel.startswith(".claude/")

        def allowed_browser(rel, is_dir):
            if rel == ".":
                return is_dir
            base = posixpath.basename(rel)
            if base in forbidden_names:
                return False
            if is_dir:
                return any(rel == p or rel.startswith(p + "/") for p in browser_dir_prefixes)
            if rel in browser_file_exact:
                return True
            return any(rel.startswith(p + "/") for p in browser_dir_prefixes[2:])

        # tarfile can otherwise treat a bad next header as EOF or allocate a
        # whole extended header based on an unchecked length. v1 emits PAX tar.
        class Reader(gzip.GzipFile):
            # Only forward reads. Limit the sum of chained metadata records too.
            boundary = 131072

            def tell(self):
                return super().seek(0, os.SEEK_CUR)

            def seek(self, offset, whence=0):
                if whence or offset != self.tell():
                    sys.exit(damaged)
                return offset

            def read(self, size=-1):
                if not 0 <= size <= 131072 or self.tell() + size > self.boundary:
                    sys.exit(damaged)
                try:
                    block = super().read(size)
                except gzip.BadGzipFile:
                    sys.exit(damaged)
                except OSError:
                    # Not the new environment's disk, whatever the errno says.
                    sys.exit(unreadable)
                if size == 512:
                    self.header = block
                return block

        try:
            os.makedirs(target_dir, mode=0o700, exist_ok=True)
            with Reader(None, "rb", fileobj=archive) as stream, tarfile.open(fileobj=stream, mode="r:") as tf:
                while True:
                    stream.boundary = stream.tell() + 131072
                    m = tf.next()
                    if m is None:
                        # Check tar termination, gzip trailer and CRC with a bounded read.
                        tail = stream.read(10241)
                        if stream.header != bytes(512) or len(tail) > 10240 or any(tail):
                            sys.exit(damaged)
                        break
                    tf.members.clear()
                    if not (m.isreg() or m.isdir()) or m.sparse is not None or (m.isdir() and m.size):
                        sys.exit(\(unsafeArchive))
                    rel = norm_rel(m.name)
                    if rel is None:
                        sys.exit(\(unsafeArchive))
                    ok = allowed_claude(rel, m.isdir()) if mode == "claude" else allowed_browser(rel, m.isdir())
                    if not ok:
                        sys.exit(\(unsafeArchive))
                    charge(m.size)
                    stream.boundary = stream.tell() + m.size + (-m.size % 512)
                    if rel == ".":
                        continue
                    out_path = os.path.join(target_dir, rel)
                    if m.isdir():
                        os.makedirs(out_path, mode=0o700, exist_ok=True)
                    else:
                        os.makedirs(os.path.dirname(out_path), mode=0o700, exist_ok=True)
                        src_f = tf.extractfile(m)
                        if src_f is None:
                            sys.exit(damaged)
                        remaining = m.size
                        with src_f, open(out_path, "wb") as dst_f:
                            while True:
                                buf = src_f.read(131072)
                                if not buf:
                                    break
                                remaining -= len(buf)
                                if remaining < 0 or dst_f.write(buf) != len(buf):
                                    sys.exit(damaged)
                        padding = -m.size % 512
                        if remaining or stream.read(padding) != bytes(padding):
                            sys.exit(damaged)
                        os.chmod(out_path, 0o700 if (m.mode & 0o111) else 0o600)
        except OSError as error:
            # Reading the archive has exited above. What is left is writing to the new environment.
            sys.exit(\(insufficientSpace) if error.errno == errno.ENOSPC else \(verifyFailed))
        except Exception:
            sys.exit(damaged)
        PY
        }

        install_staged_claude() {
          python3 -I - "$1" "$2" <<'PY'
        import errno, os, shutil, stat, sys
        src_root, dst_root = sys.argv[1], sys.argv[2]

        def fail_write(error):
            sys.exit(\(insufficientSpace) if error.errno == errno.ENOSPC else \(verifyFailed))

        def _fail(_err):
            sys.exit(\(verifyFailed))

        space = os.statvfs(dst_root)
        required = 0
        def check_dest_no_symlink(rel):
            cur = dst_root
            if os.path.islink(cur):
                sys.exit(\(unsafeSource))
            parts = [p for p in rel.split("/") if p]
            for idx, part in enumerate(parts):
                cur = os.path.join(cur, part)
                if os.path.islink(cur):
                    sys.exit(\(unsafeSource))
                if idx < len(parts) - 1 and os.path.exists(cur) and not os.path.isdir(cur):
                    sys.exit(\(unsafeSource))

        for root, dirs, files in os.walk(src_root, followlinks=False, onerror=_fail):
            rel_dir = os.path.relpath(root, src_root)
            if rel_dir != ".":
                check_dest_no_symlink(rel_dir)
                target_dir = os.path.join(dst_root, rel_dir)
                if os.path.exists(target_dir) and not os.path.isdir(target_dir):
                    sys.exit(\(unsafeSource))
            for name in files:
                rel_file = name if rel_dir == "." else os.path.join(rel_dir, name)
                check_dest_no_symlink(rel_file)
                try:
                    required += os.stat(os.path.join(root, name)).st_blocks * 512
                except OSError as error:
                    _fail(error)
                target_file = os.path.join(dst_root, rel_file)
                if os.path.isdir(target_file):
                    sys.exit(\(unsafeSource))

        # Claude is copied while both staged trees are still on the same filesystem.
        if required > space.f_bavail * space.f_frsize:
            sys.exit(\(insufficientSpace))

        try:
            for root, dirs, files in os.walk(src_root, followlinks=False, onerror=_fail):
                rel_dir = os.path.relpath(root, src_root)
                target_dir = dst_root if rel_dir == "." else os.path.join(dst_root, rel_dir)
                try:
                    os.makedirs(target_dir, mode=0o700, exist_ok=True)
                except OSError as error:
                    fail_write(error)
                for name in files:
                    sp = os.path.join(root, name)
                    dp = os.path.join(target_dir, name)
                    mode = 0o700 if (os.stat(sp).st_mode & 0o111) else 0o600
                    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
                    if hasattr(os, "O_NOFOLLOW"):
                        flags |= os.O_NOFOLLOW
                    try:
                        fd = os.open(dp, flags, mode)
                    except OSError as error:
                        fail_write(error)
                    try:
                        try:
                            os.fchmod(fd, mode)
                        except OSError as error:
                            fail_write(error)
                        with open(sp, "rb") as sf:
                            while True:
                                buf = sf.read(131072)
                                if not buf:
                                    break
                                view = memoryview(buf)
                                while view:
                                    try:
                                        written = os.write(fd, view)
                                    except OSError as error:
                                        fail_write(error)
                                    if written <= 0:
                                        sys.exit(\(verifyFailed))
                                    view = view[written:]
                    finally:
                        # A delayed write error on close must not replace the original failure.
                        failed = sys.exc_info()[0] is not None
                        try:
                            os.close(fd)
                        except OSError as error:
                            if not failed:
                                fail_write(error)
        except OSError:
            # Errors on the new environment have exited above. What is left is reading the stage.
            sys.exit(\(verifyFailed))
        PY
        }

        DID_WORK=0
        HAVE_CLAUDE_STAGE=0
        HAVE_BROWSER_STAGE=0
        # Shorter than the names used on export, so 4069-byte paths exported by 0.1.54 unpack too.
        CLAUDE_STAGE="$RSTAGE/state"
        BROWSER_STAGE="$RSTAGE/browser"
        PROF="$HOME/.config/chromium"

        # Both archives are unpacked and checked before either is installed.
        if [ "$NEED_CLAUDE" = "1" ] || [ -e "$CLAUDE_TGZ" ]; then
          DID_WORK=1
          HAVE_CLAUDE_STAGE=1
          inspect_and_extract "$CLAUDE_TGZ" "$CLAUDE_STAGE" "claude"
          for cf in "$CLAUDE_STAGE/.claude.json" "$CLAUDE_STAGE/.claude/.credentials.json"; do
            if [ -e "$cf" ]; then
              if [ -L "$cf" ] || [ ! -f "$cf" ] || [ ! -s "$cf" ] || [ ! -r "$cf" ]; then
                exit \(verifyFailed)
              fi
              python3 -I -m json.tool "$cf" >/dev/null 2>&1 || exit \(verifyFailed)
            fi
          done
        fi

        if [ "$DO_BROWSER" = "1" ] && { [ "$NEED_BROWSER" = "1" ] || [ -e "$BROWSER_TGZ" ]; }; then
          DID_WORK=1
          HAVE_BROWSER_STAGE=1
          if [ -L "$HOME/.config" ] || [ -L "$PROF" ]; then exit \(unsafeSource); fi
          inspect_and_extract "$BROWSER_TGZ" "$BROWSER_STAGE" "browser"
          rm -f "$BROWSER_STAGE/SingletonLock" "$BROWSER_STAGE/SingletonSocket" "$BROWSER_STAGE/SingletonCookie" "$BROWSER_STAGE/RunningChromeVersion" "$BROWSER_STAGE/lockfile"
          for rel in "Default/Network/Cookies" "Default/Cookies" "Default/Login Data" "Default/Login Data For Account" "Default/Web Data"; do
            db="$BROWSER_STAGE/$rel"
            if [ -e "$db" ]; then
              if [ -L "$db" ] || [ ! -f "$db" ] || [ ! -s "$db" ] || [ ! -r "$db" ]; then
                exit \(verifyFailed)
              fi
              qc=$(sqlite3 "$db" "PRAGMA quick_check;" | tr -d '\\r\\n')
              [ "$qc" = "ok" ] || exit \(verifyFailed)
            fi
          done
        fi

        [ "$DID_WORK" = "1" ] || exit \(unsafeArchive)

        if [ "$HAVE_CLAUDE_STAGE" = "1" ]; then
          install_staged_claude "$CLAUDE_STAGE" "$HOME"
        fi

        if [ "$HAVE_BROWSER_STAGE" = "1" ]; then
          if [ -L "$HOME/.config" ] || [ -L "$PROF" ]; then exit \(unsafeSource); fi
          on_target mkdir -p "$HOME/.config" || exit $FAILED
          on_target chmod 0700 "$HOME/.config" || exit $FAILED
          HAD_OLD_PROF=0
          if [ -e "$PROF" ]; then
            on_target mv "$PROF" "$RSTAGE/old-chromium" || exit $FAILED
            HAD_OLD_PROF=1
            # From here the stage holds the only copy. Delete it only once a profile is back in place.
            trap - EXIT
          fi
          if ! on_target mv "$BROWSER_STAGE" "$PROF"; then
            if [ "$HAD_OLD_PROF" = "1" ] && [ -e "$RSTAGE/old-chromium" ] && [ ! -e "$PROF" ]; then
              if mv "$RSTAGE/old-chromium" "$PROF"; then trap 'rm -rf "$RSTAGE"' EXIT; fi
            fi
            exit $FAILED
          fi
          trap 'rm -rf "$RSTAGE"' EXIT
          on_target chmod 0700 "$PROF" || exit $FAILED
        fi
        sync
        """]
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
