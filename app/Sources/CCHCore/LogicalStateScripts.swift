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
    /// Archive exceeded uncompressed byte count or member count limits.
    public static let archiveTooLarge: Int32 = 8

    public static let defaultMaxArchiveBytes: UInt64 = 2 * 1024 * 1024 * 1024
    public static let defaultMaxArchiveEntries = 50_000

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
    /// into `dir`, using `VACUUM INTO` + `PRAGMA quick_check` for SQLite and retrying JSON checks once.
    public static func backup(dir: String, includeBrowser: Bool = true) -> [String] {
        let includeBrowserFlag = includeBrowser ? "1" : "0"
        return ["/bin/sh", "-c", """
        set -eu
        umask 077
        DEST=\(shellQuote(dir))
        INC_BROWSER=\(includeBrowserFlag)
        STAGE=$(mktemp -d "$HOME/.cch-backup.XXXXXX")
        chmod 0700 "$STAGE"
        trap 'rm -rf "$STAGE"' EXIT

        cd "$HOME"
        pack_tgz() {
          python3 -I - "$1" "$2" <<'PY'
        import hashlib, io, os, sys, tarfile
        src_dir, out_tgz = sys.argv[1], sys.argv[2]
        def _fail(_err):
            sys.exit(\(verifyFailed))
        # Hash the compressed stream, including the gzip trailer, before publishing the file.
        class ArchiveWriter(io.BufferedWriter):
            def __init__(self, path):
                super().__init__(io.FileIO(path, "w"))
                self.digest = hashlib.sha256()
                self.size = 0

            def write(self, data):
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
                    tf.add(root, arcname=rel, recursive=False)
                for name in files:
                    fp = os.path.join(root, name)
                    if os.path.islink(fp) or not os.path.isfile(fp):
                        continue
                    arc = name if rel == "." else os.path.join(rel, name)
                    tf.add(fp, arcname=arc, recursive=False)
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
        if [ -f .claude.json ] || [ -d .claude ]; then
          CLAUDE_STAGE="$STAGE/claude"
          mkdir -p "$CLAUDE_STAGE"
          pack_claude_stage() {
            rm -rf "$CLAUDE_STAGE"
            mkdir -p "$CLAUDE_STAGE"
            if [ -f "$HOME/.claude.json" ]; then
              cp -p "$HOME/.claude.json" "$CLAUDE_STAGE/.claude.json"
            fi
            if [ -d "$HOME/.claude" ]; then
              python3 -I - "$HOME/.claude" "$CLAUDE_STAGE/.claude" <<'PY'
        import os, shutil, sys
        src, dst = sys.argv[1], sys.argv[2]
        def _fail(err):
            if isinstance(err, FileNotFoundError) and getattr(err, "filename", None) != src:
                return
            sys.exit(\(verifyFailed))
        for root, dirs, files in os.walk(src, followlinks=False, onerror=_fail):
            dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(root, d))]
            rel = os.path.relpath(root, src)
            target_dir = dst if rel == "." else os.path.join(dst, rel)
            os.makedirs(target_dir, mode=0o700, exist_ok=True)
            for name in files:
                sp = os.path.join(root, name)
                if os.path.islink(sp) or not os.path.isfile(sp):
                    continue
                dp = os.path.join(target_dir, name)
                try:
                    shutil.copy2(sp, dp)
                except FileNotFoundError:
                    try:
                        os.unlink(dp)
                    except FileNotFoundError:
                        pass
                    continue
        PY
            fi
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
          pack_claude_stage
          if ! verify_claude_json; then
            sleep 0.2
            pack_claude_stage
            verify_claude_json || exit \(verifyFailed)
          fi
          CLAUDE_RECORD=$(pack_tgz "$CLAUDE_STAGE" "$DEST/\(claudeArchiveName).part")
          mv -f "$DEST/\(claudeArchiveName).part" "$DEST/\(claudeArchiveName)"
        fi

        if [ "$INC_BROWSER" = "1" ] && [ -e "$HOME/.config/chromium" ]; then
          if [ -L "$HOME/.config/chromium" ] || [ ! -d "$HOME/.config/chromium" ]; then exit \(unsafeSource); fi
          if [ -L "$HOME/.config/chromium/Default" ]; then exit \(unsafeSource); fi
          if [ -e "$HOME/.config/chromium/Default" ] && [ ! -d "$HOME/.config/chromium/Default" ]; then exit \(unsafeSource); fi

          PROF="$HOME/.config/chromium"
          BSTAGE="$STAGE/chromium"
          mkdir -p "$BSTAGE"
          FOUND_BROWSER=0

          for rel in "Default/Network/Cookies" "Default/Cookies" "Default/Login Data" "Default/Login Data For Account" "Default/Web Data"; do
            src_db="$PROF/$rel"
            if [ -L "$src_db" ]; then exit \(unsafeSource); fi
            if [ -e "$src_db" ] && [ ! -f "$src_db" ]; then exit \(unsafeSource); fi
            if [ -f "$src_db" ] && [ -s "$src_db" ]; then
              FOUND_BROWSER=1
              dst_db="$BSTAGE/$rel"
              mkdir -p "$(dirname "$dst_db")"
              sqlite3 "$src_db" "VACUUM INTO '$dst_db';" || exit \(verifyFailed)
              qc=$(sqlite3 "$dst_db" "PRAGMA quick_check;" | tr -d '\\r\\n')
              [ "$qc" = "ok" ] || exit \(verifyFailed)
            fi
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
        def _fail(_err):
            sys.exit(\(verifyFailed))
        for rel in plain_files:
            sp = os.path.join(src_root, rel)
            if os.path.islink(sp):
                sys.exit(\(unsafeSource))
            if os.path.isfile(sp):
                dp = os.path.join(dst_root, rel)
                os.makedirs(os.path.dirname(dp), mode=0o700, exist_ok=True)
                shutil.copy2(sp, dp)
                copied = True
        for rel in plain_dirs:
            sp = os.path.join(src_root, rel)
            if os.path.islink(sp):
                sys.exit(\(unsafeSource))
            if os.path.isdir(sp):
                dp = os.path.join(dst_root, rel)
                for root, dirs, files in os.walk(sp, followlinks=False, onerror=_fail):
                    dirs[:] = [d for d in dirs if d not in forbidden_names and not os.path.islink(os.path.join(root, d))]
                    r = os.path.relpath(root, sp)
                    td = dp if r == "." else os.path.join(dp, r)
                    os.makedirs(td, mode=0o700, exist_ok=True)
                    for name in files:
                        if name in forbidden_names:
                            continue
                        fp = os.path.join(root, name)
                        if os.path.islink(fp) or not os.path.isfile(fp):
                            continue
                        shutil.copy2(fp, os.path.join(td, name))
                        copied = True
        if copied:
            open(os.path.join(dst_root, ".has_items"), "w").close()
        PY

          if [ "$FOUND_BROWSER" = "1" ] || [ -f "$BSTAGE/.has_items" ]; then
            rm -f "$BSTAGE/.has_items"
            BROWSER_RECORD=$(pack_tgz "$BSTAGE" "$DEST/\(browserArchiveName).part")
            mv -f "$DEST/\(browserArchiveName).part" "$DEST/\(browserArchiveName)"
          fi
        fi

        printf '%s\\n' "$CLAUDE_RECORD" "$BROWSER_RECORD" > "$DEST/\(archiveManifestName)"
        sync
        [ "$CLAUDE_RECORD$BROWSER_RECORD" != "--" ] || exit \(nothingToKeep)
        """]
    }

    /// Validates and extracts `claude-home.tgz` and (optionally) `chromium-profile.tgz` from `dir`
    /// into `$HOME`, enforcing strict path whitelists, no links/devices/traversal, size/entry caps,
    /// JSON validity, and SQLite `PRAGMA quick_check`.
    public static func restore(
        dir: String,
        restoreBrowser: Bool = true,
        maxBytes: UInt64 = defaultMaxArchiveBytes,
        maxEntries: Int = defaultMaxArchiveEntries
    ) -> [String] {
        let restoreBrowserFlag = restoreBrowser ? "1" : "0"
        return ["/bin/sh", "-c", """
        set -eu
        umask 077
        SRC=\(shellQuote(dir))
        DO_BROWSER=\(restoreBrowserFlag)
        CLAUDE_TGZ="$SRC/\(claudeArchiveName)"
        BROWSER_TGZ="$SRC/\(browserArchiveName)"
        RSTAGE=$(mktemp -d "$HOME/.cch-restore.XXXXXX")
        chmod 0700 "$RSTAGE"
        trap 'rm -rf "$RSTAGE"' EXIT

        inspect_and_extract() {
          python3 -I - "$1" "$2" "$3" "\(maxBytes)" "\(maxEntries)" <<'PY'
        import os, posixpath, stat, sys, tarfile

        archive_path, target_dir, mode, max_bytes, max_entries = (
            sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
        )
        if os.path.islink(archive_path) or not os.path.isfile(archive_path):
            sys.exit(\(unsafeArchive))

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

        try:
            tf = tarfile.open(archive_path, "r|gz")
        except Exception:
            sys.exit(\(unsafeArchive))

        total_bytes = 0
        count = 0
        os.makedirs(target_dir, mode=0o700, exist_ok=True)
        try:
            with tf:
                for m in tf:
                    if not (m.isreg() or m.isdir()):
                        sys.exit(\(unsafeArchive))
                    rel = norm_rel(m.name)
                    if rel is None:
                        sys.exit(\(unsafeArchive))
                    ok = allowed_claude(rel, m.isdir()) if mode == "claude" else allowed_browser(rel, m.isdir())
                    if not ok:
                        sys.exit(\(unsafeArchive))
                    count += 1
                    if count > max_entries:
                        sys.exit(\(archiveTooLarge))
                    if m.isreg():
                        declared = int(m.size)
                        if declared < 0 or total_bytes + declared > max_bytes:
                            sys.exit(\(archiveTooLarge))
                    if rel == ".":
                        continue
                    out_path = os.path.join(target_dir, rel)
                    if m.isdir():
                        os.makedirs(out_path, mode=0o700, exist_ok=True)
                    else:
                        os.makedirs(os.path.dirname(out_path), mode=0o700, exist_ok=True)
                        src_f = tf.extractfile(m)
                        if src_f is None:
                            sys.exit(\(unsafeArchive))
                        with src_f, open(out_path, "wb") as dst_f:
                            while True:
                                buf = src_f.read(131072)
                                if not buf:
                                    break
                                total_bytes += len(buf)
                                if total_bytes > max_bytes:
                                    sys.exit(\(archiveTooLarge))
                                dst_f.write(buf)
                        os.chmod(out_path, 0o700 if (m.mode & 0o111) else 0o600)
        except SystemExit:
            raise
        except Exception:
            sys.exit(\(unsafeArchive))
        PY
        }

        install_staged_claude() {
          python3 -I - "$1" "$2" <<'PY'
        import os, shutil, stat, sys
        src_root, dst_root = sys.argv[1], sys.argv[2]

        def _fail(_err):
            sys.exit(\(verifyFailed))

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
                target_file = os.path.join(dst_root, rel_file)
                if os.path.isdir(target_file):
                    sys.exit(\(unsafeSource))

        for root, dirs, files in os.walk(src_root, followlinks=False, onerror=_fail):
            rel_dir = os.path.relpath(root, src_root)
            target_dir = dst_root if rel_dir == "." else os.path.join(dst_root, rel_dir)
            os.makedirs(target_dir, mode=0o700, exist_ok=True)
            for name in files:
                sp = os.path.join(root, name)
                dp = os.path.join(target_dir, name)
                mode = 0o700 if (os.stat(sp).st_mode & 0o111) else 0o600
                flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
                if hasattr(os, "O_NOFOLLOW"):
                    flags |= os.O_NOFOLLOW
                fd = os.open(dp, flags, mode)
                try:
                    os.fchmod(fd, mode)
                    with open(sp, "rb") as sf:
                        while True:
                            buf = sf.read(131072)
                            if not buf:
                                break
                            view = memoryview(buf)
                            while view:
                                written = os.write(fd, view)
                                if written <= 0:
                                    sys.exit(\(verifyFailed))
                                view = view[written:]
                finally:
                    os.close(fd)
        PY
        }

        DID_WORK=0
        HAVE_CLAUDE_STAGE=0
        HAVE_BROWSER_STAGE=0
        CLAUDE_STAGE="$RSTAGE/claude"
        BROWSER_STAGE="$RSTAGE/chromium"
        PROF="$HOME/.config/chromium"

        if [ -e "$CLAUDE_TGZ" ]; then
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

        if [ "$DO_BROWSER" = "1" ] && [ -e "$BROWSER_TGZ" ]; then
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
          mkdir -p "$HOME/.config"
          chmod 0700 "$HOME/.config"
          HAD_OLD_PROF=0
          if [ -e "$PROF" ]; then
            mv "$PROF" "$RSTAGE/old-chromium"
            HAD_OLD_PROF=1
          fi
          if ! mv "$BROWSER_STAGE" "$PROF"; then
            if [ "$HAD_OLD_PROF" = "1" ] && [ -e "$RSTAGE/old-chromium" ] && [ ! -e "$PROF" ]; then
              mv "$RSTAGE/old-chromium" "$PROF" || true
            fi
            exit \(verifyFailed)
          fi
          chmod 0700 "$PROF"
        fi
        sync
        """]
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
