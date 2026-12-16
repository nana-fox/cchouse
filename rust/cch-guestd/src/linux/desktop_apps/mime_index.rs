use std::{
    collections::BTreeSet,
    ffi::{CStr, CString},
    fs::{self, File},
    io::{self, Read},
    os::{
        fd::AsRawFd,
        unix::{ffi::OsStrExt, fs::MetadataExt},
    },
    path::{Path, PathBuf},
    process::Stdio,
};

use serde::Deserialize;

use super::{process, session, store, wire};
use crate::linux::{
    fs_safe::{self, DirSync, Replace, TempName},
    plugins::fs as safe_fs,
    user::GuestUser,
};

const SYS_APPS_DIR: &str = "/usr/share/applications";
const LOCAL_APPS_DIR: &str = "/usr/local/share/applications";
const CLAUDE_DESKTOP_FILE: &CStr = c"com.anthropic.Claude.desktop";
const MIMEINFO_CACHE_FILE: &CStr = c"mimeinfo.cache";
const SESSION_JSON_FILE: &CStr = c"session.json";
const ENVIRON_FILE: &CStr = c"environ";

const MIME_CACHE_HEADER: &str = "[MIME Cache]";
const CLAUDE_MIME: &str = "x-scheme-handler/claude";
const CLAUDE_DESKTOP_ID: &str = "com.anthropic.Claude.desktop";
const CCH_DESKTOP_ID: &str = "cch-desktop.desktop";
const TARGET_CLAUDE_LINE: &str = "x-scheme-handler/claude=com.anthropic.Claude.desktop;\n";
const MINIMAL_MIME_CACHE: &str =
    "[MIME Cache]\nx-scheme-handler/claude=com.anthropic.Claude.desktop;\n";

const MAX_DESKTOP_BYTES: u64 = 256 * 1024;
const MAX_CACHE_BYTES: u64 = 1024 * 1024;
const MAX_SESSION_BYTES: u64 = 1024;
const MAX_ENVIRON_BYTES: u64 = 1024 * 1024;

const SYS_TEMP: TempName<'static> = TempName {
    prefix: ".mimeinfo.cache.cch.",
    suffix: ".tmp",
};

const LOCAL_TEMP: TempName<'static> = TempName {
    prefix: ".mimeinfo.cache.cch.",
    suffix: ".tmp",
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum DiagCode {
    GateBlocked,
    SysAppsDirUntrusted,
    DesktopEntryMissing,
    DesktopEntryUntrusted,
    DesktopEntryInvalidUtf8,
    DesktopEntryInvalidExec,
    DesktopEntryDbusActivatable,
    WrapperUntrusted,
    WrapperMismatch,
    DiversionMissing,
    SysMimeCacheUntrusted,
    SysMimeCacheWriteFailed,
    LocalAppsDirUntrusted,
    LocalMimeCacheUntrusted,
    LocalMimeCacheWriteFailed,
    UserMimeFileUntrusted,
    MergedRegistryMismatch,
    PortalMissingXdgCurrentDesktop,
    PortalEnvironUnreadable,
    PermissionStoreResidual,
}

impl DiagCode {
    pub(super) fn code(self) -> &'static str {
        match self {
            Self::GateBlocked => "gate_blocked",
            Self::SysAppsDirUntrusted => "sys_apps_dir_untrusted",
            Self::DesktopEntryMissing => "desktop_entry_missing",
            Self::DesktopEntryUntrusted => "desktop_entry_untrusted",
            Self::DesktopEntryInvalidUtf8 => "desktop_entry_invalid_utf8",
            Self::DesktopEntryInvalidExec => "desktop_entry_invalid_exec",
            Self::DesktopEntryDbusActivatable => "desktop_entry_dbus_activatable",
            Self::WrapperUntrusted => "wrapper_untrusted",
            Self::WrapperMismatch => "wrapper_mismatch",
            Self::DiversionMissing => "diversion_missing",
            Self::SysMimeCacheUntrusted => "sys_mime_cache_untrusted",
            Self::SysMimeCacheWriteFailed => "sys_mime_cache_write_failed",
            Self::LocalAppsDirUntrusted => "local_apps_dir_untrusted",
            Self::LocalMimeCacheUntrusted => "local_mime_cache_untrusted",
            Self::LocalMimeCacheWriteFailed => "local_mime_cache_write_failed",
            Self::UserMimeFileUntrusted => "user_mime_file_untrusted",
            Self::MergedRegistryMismatch => "merged_registry_mismatch",
            Self::PortalMissingXdgCurrentDesktop => "portal_missing_xdg_current_desktop",
            Self::PortalEnvironUnreadable => "portal_environ_unreadable",
            Self::PermissionStoreResidual => "permission_store_residual",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum CacheAction {
    Unchanged,
    Written,
    Removed,
    Refused,
    GateBlocked,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Report {
    pub(super) sys_action: Option<CacheAction>,
    pub(super) local_action: Option<CacheAction>,
    pub(super) writes: usize,
    pub(super) diagnostics: Vec<DiagCode>,
}

impl Report {
    fn diag(&mut self, code: DiagCode) {
        eprintln!("cch-guestd: desktop mime_index: {}", code.code());
        self.diagnostics.push(code);
    }
}

pub(super) struct Paths {
    pub(super) sys_apps_dir: PathBuf,
    pub(super) local_apps_dir: PathBuf,
    pub(super) user_apps_dir: PathBuf,
    pub(super) user_mimeapps: PathBuf,
    pub(super) entry_path: PathBuf,
    pub(super) real_entry_path: PathBuf,
    pub(super) session_dir: PathBuf,
    pub(super) proc_root: PathBuf,
    pub(super) root_uid: u32,
    pub(super) root_gid: u32,
    pub(super) user_uid: u32,
}

impl Paths {
    pub(super) fn system(user: &GuestUser) -> Self {
        Self {
            sys_apps_dir: PathBuf::from(SYS_APPS_DIR),
            local_apps_dir: PathBuf::from(LOCAL_APPS_DIR),
            user_apps_dir: user.home.join(".local/share/applications"),
            user_mimeapps: user.home.join(".config/mimeapps.list"),
            entry_path: PathBuf::from(store::ENTRY),
            real_entry_path: PathBuf::from(store::REAL_ENTRY),
            session_dir: session::user_runtime(user).join("cch-desktop"),
            proc_root: PathBuf::from("/proc"),
            root_uid: 0,
            root_gid: 0,
            user_uid: user.uid(),
        }
    }
}

pub(super) struct WriteGuard<'a>(Option<Box<dyn FnOnce() + 'a>>);

impl<'a> WriteGuard<'a> {
    pub(super) fn new(on_drop: impl FnOnce() + 'a) -> Self {
        Self(Some(Box::new(on_drop)))
    }
}

impl Drop for WriteGuard<'_> {
    fn drop(&mut self) {
        if let Some(release) = self.0.take() {
            release();
        }
    }
}

pub(super) trait WriteGate {
    fn is_open(&self) -> bool;
    fn begin_write(&self) -> Option<WriteGuard<'_>>;
}

pub(super) fn reconcile_system(
    user: &GuestUser,
    installed: bool,
    gate: &dyn WriteGate,
) -> Report {
    let paths = Paths::system(user);
    reconcile(&paths, installed, gate, &|| {
        probe_permission_store_system(user)
    })
}

pub(super) fn reconcile(
    paths: &Paths,
    installed: bool,
    gate: &dyn WriteGate,
    permission_store_probe: &dyn Fn() -> Option<bool>,
) -> Report {
    let mut report = Report::default();

    if !gate.is_open() {
        report.sys_action = Some(CacheAction::GateBlocked);
        report.local_action = Some(CacheAction::GateBlocked);
        report.diag(DiagCode::GateBlocked);
        return report;
    }

    // Step 1 (I-16 & I-17): Verify preconditions and update or revoke /usr/share/applications/mimeinfo.cache.
    match open_trusted_dir(&paths.sys_apps_dir, paths.root_uid, paths.root_gid) {
        Ok(sys_dir) => {
            if installed {
                match verify_preconditions(&sys_dir, paths) {
                    Ok(()) => {
                        let action = set_sys_mime_cache(&sys_dir, paths, gate, &mut report);
                        report.sys_action = Some(action);
                    }
                    Err(code) => {
                        report.diag(code);
                        let action = revoke_sys_mime_cache(&sys_dir, paths, gate, &mut report);
                        report.sys_action = Some(action);
                    }
                }
            } else {
                let action = revoke_sys_mime_cache(&sys_dir, paths, gate, &mut report);
                report.sys_action = Some(action);
            }
        }
        Err(_) => {
            report.sys_action = Some(CacheAction::Refused);
            if installed {
                report.diag(DiagCode::SysAppsDirUntrusted);
            }
        }
    }

    // Step 2 (I-18): Clean conflicting cch-desktop.desktop from /usr/local/share/applications/mimeinfo.cache.
    let local_action = clean_local_mime_cache(paths, gate, &mut report);
    report.local_action = Some(local_action);

    // Step 3 (I-18): Read-only merged registration diagnostic (only check strict singleton when installed).
    if installed {
        check_merged_registration(paths, &mut report);
    }

    // Step 4 (I-18): Portal /proc/<pid>/environ & PermissionStore read-only diagnostics.
    if let Some(portal_pid) = read_verified_portal_pid(paths) {
        check_portal_environ(paths, portal_pid, &mut report);
        if let Some(true) = permission_store_probe() {
            report.diag(DiagCode::PermissionStoreResidual);
        }
    }

    report
}

fn open_trusted_dir(path: &Path, expected_uid: u32, expected_gid: u32) -> io::Result<File> {
    let dir = safe_fs::open_absolute(path)?;
    let meta = dir.metadata()?;
    if !meta.is_dir()
        || meta.uid() != expected_uid
        || meta.gid() != expected_gid
        || meta.mode() & 0o022 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "untrusted applications directory",
        ));
    }
    Ok(dir)
}

fn verify_preconditions(sys_dir: &File, paths: &Paths) -> Result<(), DiagCode> {
    // I-16.1: com.anthropic.Claude.desktop must be regular file, uid == root, nlink == 1, <= 256 KiB, valid UTF-8.
    let desktop_file = match fs_safe::open_leaf(sys_dir, CLAUDE_DESKTOP_FILE) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            return Err(DiagCode::DesktopEntryMissing);
        }
        Err(_) => return Err(DiagCode::DesktopEntryUntrusted),
    };
    let meta = desktop_file
        .metadata()
        .map_err(|_| DiagCode::DesktopEntryUntrusted)?;
    if !meta.is_file()
        || meta.uid() != paths.root_uid
        || meta.mode() & 0o022 != 0
        || meta.nlink() != 1
        || meta.len() > MAX_DESKTOP_BYTES
    {
        return Err(DiagCode::DesktopEntryUntrusted);
    }
    let mut bytes = Vec::new();
    desktop_file
        .take(MAX_DESKTOP_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| DiagCode::DesktopEntryUntrusted)?;
    if bytes.len() as u64 > MAX_DESKTOP_BYTES {
        return Err(DiagCode::DesktopEntryUntrusted);
    }
    let desktop_text =
        std::str::from_utf8(&bytes).map_err(|_| DiagCode::DesktopEntryInvalidUtf8)?;

    // I-16.2: [Desktop Entry] Exec first token and no DBusActivatable=true.
    verify_desktop_entry_content(desktop_text)?;

    // I-16.3: /usr/bin/claude-desktop wrapper regular file (non-symlink), uid == root, exact bytes,
    // and /usr/bin/claude-desktop.cch-real diversion present.
    verify_wrapper_and_diversion(paths)?;

    Ok(())
}

fn verify_desktop_entry_content(content: &str) -> Result<(), DiagCode> {
    let mut saw_section = false;
    let mut in_section = false;
    let mut exec_count = 0usize;
    let mut exec_valid = false;

    for raw in content.split('\n') {
        let line = raw.strip_suffix('\r').unwrap_or(raw);
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            if trimmed == "[Desktop Entry]" {
                if saw_section {
                    // Reject duplicate [Desktop Entry] sections as ambiguous.
                    return Err(DiagCode::DesktopEntryInvalidExec);
                }
                saw_section = true;
                in_section = true;
            } else {
                in_section = false;
            }
            continue;
        }
        if !in_section {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim();
        if key.eq_ignore_ascii_case("DBusActivatable") {
            // Fail-closed: GLib parses both "true" and "1" as TRUE; allow only explicit "false" or "0".
            if !matches!(value.trim(), "false" | "0") {
                return Err(DiagCode::DesktopEntryDbusActivatable);
            }
        } else if key == "Exec" {
            exec_count += 1;
            if exec_count > 1 {
                return Err(DiagCode::DesktopEntryInvalidExec);
            }
            let Some(program) = parse_exec_first_token(value) else {
                return Err(DiagCode::DesktopEntryInvalidExec);
            };
            exec_valid = program == "claude-desktop" || program == "/usr/bin/claude-desktop";
        }
    }

    if !saw_section || exec_count != 1 || !exec_valid {
        return Err(DiagCode::DesktopEntryInvalidExec);
    }
    Ok(())
}

/// Parses the first token of a Desktop Entry `Exec=` value, supporting optional double quotes.
fn parse_exec_first_token(value: &str) -> Option<String> {
    let trimmed = value.trim_start_matches([' ', '\t']);
    if trimmed.is_empty() {
        return None;
    }
    let mut chars = trimmed.chars();
    if trimmed.starts_with('"') {
        chars.next();
        let mut token = String::new();
        let mut closed = false;
        while let Some(ch) = chars.next() {
            match ch {
                '\\' => {
                    let escaped = chars.next()?;
                    match escaped {
                        '"' | '`' | '$' | '\\' => token.push(escaped),
                        _ => return None,
                    }
                }
                '"' => {
                    closed = true;
                    break;
                }
                _ => token.push(ch),
            }
        }
        if !closed || token.is_empty() {
            return None;
        }
        // After the closing quote, only EOF or whitespace is allowed for a standalone first token.
        if let Some(next) = chars.next()
            && !matches!(next, ' ' | '\t')
        {
            return None;
        }
        Some(token)
    } else {
        let mut token = String::new();
        for ch in chars {
            if matches!(ch, ' ' | '\t') {
                break;
            }
            if matches!(ch, '"' | '\'' | '\\') {
                return None;
            }
            token.push(ch);
        }
        if token.is_empty() { None } else { Some(token) }
    }
}

fn verify_wrapper_and_diversion(paths: &Paths) -> Result<(), DiagCode> {
    let entry_parent = paths
        .entry_path
        .parent()
        .ok_or(DiagCode::WrapperUntrusted)?;
    let entry_name = paths
        .entry_path
        .file_name()
        .and_then(|name| CString::new(name.as_bytes()).ok())
        .ok_or(DiagCode::WrapperUntrusted)?;
    let entry_dir = open_trusted_dir(entry_parent, paths.root_uid, paths.root_gid)
        .map_err(|_| DiagCode::WrapperUntrusted)?;
    let wrapper_file =
        fs_safe::open_leaf(&entry_dir, &entry_name).map_err(|_| DiagCode::WrapperUntrusted)?;
    let meta = wrapper_file
        .metadata()
        .map_err(|_| DiagCode::WrapperUntrusted)?;
    if !meta.is_file()
        || meta.uid() != paths.root_uid
        || meta.gid() != paths.root_gid
        || meta.mode() & 0o022 != 0
        || meta.nlink() != 1
    {
        return Err(DiagCode::WrapperUntrusted);
    }
    let expected = store::ENTRY_WRAPPER;
    if meta.len() != expected.len() as u64 {
        return Err(DiagCode::WrapperMismatch);
    }
    let mut bytes = Vec::with_capacity(expected.len() + 1);
    wrapper_file
        .take(expected.len() as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| DiagCode::WrapperUntrusted)?;
    if bytes.as_slice() != expected {
        return Err(DiagCode::WrapperMismatch);
    }

    // Check diversion presence without traversing symlinks in the parent directory.
    let real_parent = paths
        .real_entry_path
        .parent()
        .ok_or(DiagCode::DiversionMissing)?;
    let real_name = paths
        .real_entry_path
        .file_name()
        .and_then(|name| CString::new(name.as_bytes()).ok())
        .ok_or(DiagCode::DiversionMissing)?;
    let real_dir = open_trusted_dir(real_parent, paths.root_uid, paths.root_gid)
        .map_err(|_| DiagCode::DiversionMissing)?;
    let real_node =
        safe_fs::open_node(&real_dir, &real_name).map_err(|_| DiagCode::DiversionMissing)?;
    let real_meta = real_node
        .metadata()
        .map_err(|_| DiagCode::DiversionMissing)?;
    if real_meta.is_file() {
        if real_meta.uid() != paths.root_uid {
            return Err(DiagCode::DiversionMissing);
        }
    } else if real_meta.file_type().is_symlink() {
        let target_meta =
            fs::metadata(&paths.real_entry_path).map_err(|_| DiagCode::DiversionMissing)?;
        if !target_meta.is_file() || target_meta.uid() != paths.root_uid {
            return Err(DiagCode::DiversionMissing);
        }
    } else {
        return Err(DiagCode::DiversionMissing);
    }

    Ok(())
}

enum ExistingCache {
    Missing,
    Present(String),
}

fn read_trusted_cache(dir: &File, expected_uid: u32) -> Result<ExistingCache, ()> {
    let file = match fs_safe::open_leaf(dir, MIMEINFO_CACHE_FILE) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(ExistingCache::Missing),
        Err(_) => return Err(()),
    };
    let meta = file.metadata().map_err(|_| ())?;
    if !meta.is_file()
        || meta.uid() != expected_uid
        || meta.nlink() != 1
        || meta.len() > MAX_CACHE_BYTES
    {
        return Err(());
    }
    let mut bytes = Vec::new();
    file.take(MAX_CACHE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| ())?;
    if bytes.len() as u64 > MAX_CACHE_BYTES {
        return Err(());
    }
    String::from_utf8(bytes)
        .map(ExistingCache::Present)
        .map_err(|_| ())
}

fn replace_options<'a>(paths: &Paths, temp: TempName<'a>) -> Replace<'a> {
    // SAFETY: geteuid() has no preconditions.
    let chown_to = if paths.root_uid == 0 && paths.root_gid == 0 && unsafe { libc::geteuid() } == 0
    {
        Some((0, 0))
    } else {
        None
    };
    Replace {
        temp,
        mode: 0o644,
        chown_to,
        dir_sync: DirSync::Required,
    }
}

fn unlink_cache(dir: &File) -> io::Result<()> {
    // SAFETY: dir is a verified, open directory fd and MIMEINFO_CACHE_FILE is a single NUL-terminated component.
    match fs_safe::checked(unsafe {
        libc::unlinkat(dir.as_raw_fd(), MIMEINFO_CACHE_FILE.as_ptr(), 0)
    }) {
        Ok(()) => dir.sync_all(),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

fn set_sys_mime_cache(
    sys_dir: &File,
    paths: &Paths,
    gate: &dyn WriteGate,
    report: &mut Report,
) -> CacheAction {
    let existing = match read_trusted_cache(sys_dir, paths.root_uid) {
        Ok(existing) => existing,
        Err(()) => {
            report.diag(DiagCode::SysMimeCacheUntrusted);
            return CacheAction::Refused;
        }
    };
    let (target, unchanged) = match existing {
        ExistingCache::Missing => (MINIMAL_MIME_CACHE.to_owned(), false),
        ExistingCache::Present(current) => {
            let next = edit_set_claude_handler(&current);
            let same = next == current;
            (next, same)
        }
    };
    if unchanged {
        return CacheAction::Unchanged;
    }
    let Some(_write_guard) = gate.begin_write() else {
        report.diag(DiagCode::GateBlocked);
        return CacheAction::GateBlocked;
    };
    match fs_safe::replace_file(
        sys_dir,
        MIMEINFO_CACHE_FILE,
        target.as_bytes(),
        &replace_options(paths, SYS_TEMP),
    ) {
        Ok(()) => {
            report.writes += 1;
            CacheAction::Written
        }
        Err(_) => {
            report.diag(DiagCode::SysMimeCacheWriteFailed);
            CacheAction::Refused
        }
    }
}

fn revoke_sys_mime_cache(
    sys_dir: &File,
    paths: &Paths,
    gate: &dyn WriteGate,
    report: &mut Report,
) -> CacheAction {
    let current = match read_trusted_cache(sys_dir, paths.root_uid) {
        Ok(ExistingCache::Missing) => return CacheAction::Unchanged,
        Ok(ExistingCache::Present(current)) => current,
        Err(()) => {
            report.diag(DiagCode::SysMimeCacheUntrusted);
            return CacheAction::Refused;
        }
    };
    let Some(next) = edit_remove_claude_handler(&current) else {
        return CacheAction::Unchanged;
    };
    let Some(_write_guard) = gate.begin_write() else {
        report.diag(DiagCode::GateBlocked);
        return CacheAction::GateBlocked;
    };
    if is_empty_minimal_mime_cache(&next) {
        match unlink_cache(sys_dir) {
            Ok(()) => {
                report.writes += 1;
                CacheAction::Removed
            }
            Err(_) => {
                report.diag(DiagCode::SysMimeCacheWriteFailed);
                CacheAction::Refused
            }
        }
    } else {
        match fs_safe::replace_file(
            sys_dir,
            MIMEINFO_CACHE_FILE,
            next.as_bytes(),
            &replace_options(paths, SYS_TEMP),
        ) {
            Ok(()) => {
                report.writes += 1;
                CacheAction::Written
            }
            Err(_) => {
                report.diag(DiagCode::SysMimeCacheWriteFailed);
                CacheAction::Refused
            }
        }
    }
}

fn clean_local_mime_cache(
    paths: &Paths,
    gate: &dyn WriteGate,
    report: &mut Report,
) -> CacheAction {
    let local_dir = match open_trusted_dir(&paths.local_apps_dir, paths.root_uid, paths.root_gid) {
        Ok(dir) => dir,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return CacheAction::Unchanged,
        Err(_) => {
            report.diag(DiagCode::LocalAppsDirUntrusted);
            return CacheAction::Refused;
        }
    };
    let current = match read_trusted_cache(&local_dir, paths.root_uid) {
        Ok(ExistingCache::Missing) => return CacheAction::Unchanged,
        Ok(ExistingCache::Present(current)) => current,
        Err(()) => {
            report.diag(DiagCode::LocalMimeCacheUntrusted);
            return CacheAction::Refused;
        }
    };
    let Some(next) = edit_strip_cch_desktop(&current) else {
        return CacheAction::Unchanged;
    };
    let Some(_write_guard) = gate.begin_write() else {
        report.diag(DiagCode::GateBlocked);
        return CacheAction::GateBlocked;
    };
    if next.trim().is_empty() || is_empty_minimal_mime_cache(&next) {
        match unlink_cache(&local_dir) {
            Ok(()) => {
                report.writes += 1;
                CacheAction::Removed
            }
            Err(_) => {
                report.diag(DiagCode::LocalMimeCacheWriteFailed);
                CacheAction::Refused
            }
        }
    } else {
        match fs_safe::replace_file(
            &local_dir,
            MIMEINFO_CACHE_FILE,
            next.as_bytes(),
            &replace_options(paths, LOCAL_TEMP),
        ) {
            Ok(()) => {
                report.writes += 1;
                CacheAction::Written
            }
            Err(_) => {
                report.diag(DiagCode::LocalMimeCacheWriteFailed);
                CacheAction::Refused
            }
        }
    }
}

fn line_body(raw: &str) -> &str {
    let without_lf = raw.strip_suffix('\n').unwrap_or(raw);
    without_lf.strip_suffix('\r').unwrap_or(without_lf)
}

fn is_section_header(body: &str) -> Option<&str> {
    let trimmed = body.trim();
    if trimmed.starts_with('[') && trimmed.ends_with(']') {
        Some(trimmed)
    } else {
        None
    }
}

fn is_claude_mime_line(body: &str) -> Option<&str> {
    let (key, val) = body.split_once('=')?;
    (key.trim() == CLAUDE_MIME).then_some(val)
}

fn is_empty_minimal_mime_cache(content: &str) -> bool {
    matches!(
        content,
        "[MIME Cache]\n" | "[MIME Cache]\r\n" | "[MIME Cache]"
    )
}

/// Exact line-level edit: updates or appends `x-scheme-handler/claude=com.anthropic.Claude.desktop;`
/// inside `[MIME Cache]`, preserving every other section and every other MIME line byte-for-byte.
fn edit_set_claude_handler(current: &str) -> String {
    let mut out = String::with_capacity(current.len() + MINIMAL_MIME_CACHE.len());
    let mut saw_mime_section = false;
    let mut in_mime_section = false;
    let mut wrote_claude_line = false;

    for raw in current.split_inclusive('\n') {
        let body = line_body(raw);
        if let Some(header) = is_section_header(body) {
            if in_mime_section && !wrote_claude_line {
                if !out.is_empty() && !out.ends_with('\n') {
                    out.push('\n');
                }
                out.push_str(TARGET_CLAUDE_LINE);
                wrote_claude_line = true;
            }
            if header == MIME_CACHE_HEADER {
                saw_mime_section = true;
                in_mime_section = true;
            } else {
                in_mime_section = false;
            }
            out.push_str(raw);
            continue;
        }
        if in_mime_section && is_claude_mime_line(body).is_some() {
            if !wrote_claude_line {
                out.push_str(TARGET_CLAUDE_LINE);
                wrote_claude_line = true;
            }
            continue;
        }
        out.push_str(raw);
    }

    if saw_mime_section {
        if !wrote_claude_line {
            if !out.is_empty() && !out.ends_with('\n') {
                out.push('\n');
            }
            out.push_str(TARGET_CLAUDE_LINE);
        }
    } else {
        if !out.is_empty() && !out.ends_with('\n') {
            out.push('\n');
        }
        out.push_str(MINIMAL_MIME_CACHE);
    }

    out
}

/// Removes `x-scheme-handler/claude=` line(s) from `[MIME Cache]`, preserving all other lines
/// byte-for-byte. Returns `None` if nothing changed.
fn edit_remove_claude_handler(current: &str) -> Option<String> {
    let mut out = String::with_capacity(current.len());
    let mut in_mime_section = false;
    let mut changed = false;

    for raw in current.split_inclusive('\n') {
        let body = line_body(raw);
        if let Some(header) = is_section_header(body) {
            in_mime_section = header == MIME_CACHE_HEADER;
            out.push_str(raw);
            continue;
        }
        if in_mime_section && is_claude_mime_line(body).is_some() {
            changed = true;
            continue;
        }
        out.push_str(raw);
    }

    changed.then_some(out)
}

/// Strips `cch-desktop.desktop` entries from `x-scheme-handler/claude=` inside `[MIME Cache]`,
/// dropping the line if it becomes empty. Returns `None` if nothing changed.
fn edit_strip_cch_desktop(current: &str) -> Option<String> {
    let mut out = String::with_capacity(current.len());
    let mut in_mime_section = false;
    let mut changed = false;

    for raw in current.split_inclusive('\n') {
        let body = line_body(raw);
        if let Some(header) = is_section_header(body) {
            in_mime_section = header == MIME_CACHE_HEADER;
            out.push_str(raw);
            continue;
        }
        if in_mime_section && let Some(val) = is_claude_mime_line(body) {
            let entries: Vec<&str> = val
                .split(';')
                .map(str::trim)
                .filter(|item| !item.is_empty())
                .collect();
            if entries.contains(&CCH_DESKTOP_ID) {
                changed = true;
                let remaining: Vec<&str> = entries
                    .into_iter()
                    .filter(|&item| item != CCH_DESKTOP_ID)
                    .collect();
                if !remaining.is_empty() {
                    out.push_str(CLAUDE_MIME);
                    out.push('=');
                    out.push_str(&remaining.join(";"));
                    out.push_str(";\n");
                }
                continue;
            }
        }
        out.push_str(raw);
    }

    changed.then_some(out)
}

fn read_optional_regular_utf8(
    parent_path: &Path,
    leaf_name: &CStr,
    max_bytes: u64,
) -> Result<Option<String>, ()> {
    let dir = match safe_fs::open_absolute(parent_path) {
        Ok(dir) => dir,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(()),
    };
    let file = match fs_safe::open_leaf(&dir, leaf_name) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(()),
    };
    let meta = file.metadata().map_err(|_| ())?;
    if !meta.is_file() || meta.len() > max_bytes {
        return Err(());
    }
    let mut bytes = Vec::new();
    file.take(max_bytes + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| ())?;
    if bytes.len() as u64 > max_bytes {
        return Err(());
    }
    String::from_utf8(bytes).map(Some).map_err(|_| ())
}

fn parse_mime_section_entries(content: &str, target_section: &str, mime: &str) -> Vec<String> {
    let mut entries = Vec::new();
    let mut in_section = false;
    for raw in content.split('\n') {
        let body = raw.strip_suffix('\r').unwrap_or(raw);
        let trimmed = body.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some(header) = is_section_header(body) {
            in_section = header == target_section;
            continue;
        }
        if !in_section {
            continue;
        }
        if let Some((key, val)) = body.split_once('=')
            && key.trim() == mime
        {
            for item in val.split(';').map(str::trim).filter(|s| !s.is_empty()) {
                entries.push(item.to_owned());
            }
        }
    }
    entries
}

fn check_merged_registration(paths: &Paths, report: &mut Report) {
    let mut registered = BTreeSet::new();

    for cache_dir in [
        &paths.sys_apps_dir,
        &paths.local_apps_dir,
        &paths.user_apps_dir,
    ] {
        match read_optional_regular_utf8(cache_dir, MIMEINFO_CACHE_FILE, MAX_CACHE_BYTES) {
            Ok(Some(content)) => {
                for id in parse_mime_section_entries(&content, MIME_CACHE_HEADER, CLAUDE_MIME) {
                    registered.insert(id);
                }
            }
            Ok(None) => {}
            Err(()) => {
                if cache_dir == &paths.user_apps_dir {
                    report.diag(DiagCode::UserMimeFileUntrusted);
                }
            }
        }
    }

    if let (Some(parent), Some(name)) = (
        paths.user_mimeapps.parent(),
        paths
            .user_mimeapps
            .file_name()
            .and_then(|n| CString::new(n.as_bytes()).ok()),
    ) {
        match read_optional_regular_utf8(parent, &name, MAX_CACHE_BYTES) {
            Ok(Some(content)) => {
                for id in
                    parse_mime_section_entries(&content, "[Added Associations]", CLAUDE_MIME)
                {
                    registered.insert(id);
                }
                for id in
                    parse_mime_section_entries(&content, "[Removed Associations]", CLAUDE_MIME)
                {
                    registered.remove(&id);
                }
            }
            Ok(None) => {}
            Err(()) => report.diag(DiagCode::UserMimeFileUntrusted),
        }
    }

    let expected = BTreeSet::from([CLAUDE_DESKTOP_ID.to_owned()]);
    if registered != expected {
        report.diag(DiagCode::MergedRegistryMismatch);
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SessionRecord {
    token: String,
    #[allow(dead_code)]
    keyring: bool,
    portal: i32,
    #[allow(dead_code)]
    gtk: i32,
    #[allow(dead_code)]
    secret: i32,
    #[allow(dead_code)]
    dbus: i32,
    #[allow(dead_code)]
    ibus: i32,
}

fn read_verified_portal_pid(paths: &Paths) -> Option<i32> {
    let dir = safe_fs::open_absolute(&paths.session_dir).ok()?;
    let dir_meta = dir.metadata().ok()?;
    if !dir_meta.is_dir()
        || dir_meta.uid() != paths.user_uid
        || dir_meta.mode() & 0o7777 != 0o700
    {
        return None;
    }
    let file = fs_safe::open_leaf(&dir, SESSION_JSON_FILE).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file()
        || meta.uid() != paths.user_uid
        || meta.mode() & 0o7777 != 0o600
        || meta.len() > MAX_SESSION_BYTES
    {
        return None;
    }
    let mut bytes = Vec::new();
    file.take(MAX_SESSION_BYTES + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() as u64 > MAX_SESSION_BYTES {
        return None;
    }
    let record: SessionRecord = serde_json::from_slice(&bytes).ok()?;
    if !wire::hex(&record.token, 32) || record.portal < 1 {
        return None;
    }
    let proc_dir = paths.proc_root.join(record.portal.to_string());
    let proc_meta = fs::metadata(&proc_dir).ok()?;
    if !proc_meta.is_dir() || proc_meta.uid() != paths.user_uid {
        return None;
    }
    let exe = fs::read_link(proc_dir.join("exe")).ok()?;
    if exe.file_name().is_none_or(|name| name != "xdg-desktop-portal") {
        return None;
    }
    if paths.proc_root == Path::new("/proc") {
        let group = process::cgroup(record.portal).ok()?;
        if process::under(&group, &process::slice(paths.user_uid)) {
            return None;
        }
    }
    Some(record.portal)
}

fn check_portal_environ(paths: &Paths, portal_pid: i32, report: &mut Report) {
    let proc_dir_path = paths.proc_root.join(portal_pid.to_string());
    let Ok(proc_dir) = safe_fs::open_absolute(&proc_dir_path) else {
        report.diag(DiagCode::PortalEnvironUnreadable);
        return;
    };
    let Ok(file) = fs_safe::open_leaf(&proc_dir, ENVIRON_FILE) else {
        report.diag(DiagCode::PortalEnvironUnreadable);
        return;
    };
    let mut bytes = Vec::new();
    if file
        .take(MAX_ENVIRON_BYTES + 1)
        .read_to_end(&mut bytes)
        .is_err()
        || bytes.len() as u64 > MAX_ENVIRON_BYTES
    {
        report.diag(DiagCode::PortalEnvironUnreadable);
        return;
    }
    if !environ_has_openbox_desktop(&bytes) {
        report.diag(DiagCode::PortalMissingXdgCurrentDesktop);
    }
}

fn environ_has_openbox_desktop(environ: &[u8]) -> bool {
    environ
        .split(|&byte| byte == 0)
        .any(|entry| entry == b"XDG_CURRENT_DESKTOP=Openbox")
}

/// Read-only bounded query of `xdg-permission-store` for `desktop-used-apps` / `x-scheme-handler/claude`.
/// Returns `Some(true)` if a non-`cch-desktop` preference exists, `Some(false)` if clean, or `None` on probe error.
fn probe_permission_store_system(user: &GuestUser) -> Option<bool> {
    if !Path::new("/usr/bin/busctl").is_file() {
        return None;
    }
    let output = session::user_command(user, "/usr/bin/timeout")
        .args([
            "2",
            "/usr/bin/busctl",
            "--user",
            "--json=short",
            "call",
            "org.freedesktop.impl.portal.PermissionStore",
            "/org/freedesktop/impl/portal/PermissionStore",
            "org.freedesktop.impl.portal.PermissionStore",
            "Lookup",
            "ss",
            "desktop-used-apps",
            CLAUDE_MIME,
        ])
        .stdout(Stdio::piped())
        .output()
        .ok()?;
    if !output.status.success() {
        // NotFound / No table / service unavailable is normal when no preference is stored.
        return Some(false);
    }
    parse_permission_store_lookup(&output.stdout)
}

/// Parses `busctl --json=short call ... PermissionStore.Lookup` output (`{"type":"a{sas}v","data":[{...}, ...]}`).
/// Returns `Some(true)` when any stored preference for `x-scheme-handler/claude` chooses an app other than `cch-desktop`.
fn parse_permission_store_lookup(stdout: &[u8]) -> Option<bool> {
    let value: serde_json::Value = serde_json::from_slice(stdout).ok()?;
    let perms_map = value.get("data")?.as_array()?.first()?.as_object()?;
    for entry in perms_map.values() {
        let Some(chosen) = entry
            .as_array()
            .and_then(|arr| arr.first())
            .and_then(|item| item.as_str())
        else {
            continue;
        };
        let normalized = chosen.strip_suffix(".desktop").unwrap_or(chosen);
        if !normalized.is_empty() && normalized != "cch-desktop" {
            return Some(true);
        }
    }
    Some(false)
}

#[cfg(test)]
mod tests {
    use std::{
        fs::{self, Permissions},
        os::unix::fs::{MetadataExt, PermissionsExt, symlink},
        sync::atomic::{AtomicU64, Ordering},
    };

    use super::*;

    static TEST_SEQ: AtomicU64 = AtomicU64::new(0);

    struct TestGate(bool);

    impl WriteGate for TestGate {
        fn is_open(&self) -> bool {
            self.0
        }

        fn begin_write(&self) -> Option<WriteGuard<'_>> {
            self.0.then(|| WriteGuard::new(|| {}))
        }
    }

    const OPEN_GATE: TestGate = TestGate(true);
    const CLOSED_GATE: TestGate = TestGate(false);

    struct Fixture {
        root: PathBuf,
        paths: Paths,
    }

    impl Fixture {
        fn new(label: &str) -> Self {
            let seq = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
            let raw = std::env::temp_dir().join(format!(
                "cch-mime-index-{label}-{}-{seq}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&raw);
            fs::create_dir_all(&raw).unwrap();
            let root = fs::canonicalize(&raw).unwrap();
            // SAFETY: geteuid() and getegid() have no preconditions.
            let (uid, gid) = unsafe { (libc::geteuid(), libc::getegid()) };

            let sys_apps_dir = root.join("usr/share/applications");
            let local_apps_dir = root.join("usr/local/share/applications");
            let user_apps_dir = root.join("home/user/.local/share/applications");
            let user_config_dir = root.join("home/user/.config");
            let bin_dir = root.join("usr/bin");
            let session_dir = root.join("run/user/cch-desktop");
            let proc_root = root.join("proc");

            for dir in [
                &sys_apps_dir,
                &local_apps_dir,
                &user_apps_dir,
                &user_config_dir,
                &bin_dir,
                &proc_root,
            ] {
                fs::create_dir_all(dir).unwrap();
                fs::set_permissions(dir, Permissions::from_mode(0o755)).unwrap();
            }
            fs::create_dir_all(&session_dir).unwrap();
            fs::set_permissions(&session_dir, Permissions::from_mode(0o700)).unwrap();

            let paths = Paths {
                sys_apps_dir,
                local_apps_dir,
                user_apps_dir,
                user_mimeapps: user_config_dir.join("mimeapps.list"),
                entry_path: bin_dir.join("claude-desktop"),
                real_entry_path: bin_dir.join("claude-desktop.cch-real"),
                session_dir,
                proc_root,
                root_uid: uid,
                root_gid: gid,
                user_uid: uid,
            };
            Self { root, paths }
        }

        fn install_valid_claude(&self) {
            self.write_desktop(
                "[Desktop Entry]\nName=Claude\nExec=/usr/bin/claude-desktop %u\nMimeType=x-scheme-handler/claude;\n",
            );
            fs::write(&self.paths.entry_path, store::ENTRY_WRAPPER).unwrap();
            fs::set_permissions(&self.paths.entry_path, Permissions::from_mode(0o755)).unwrap();
            fs::write(&self.paths.real_entry_path, b"#!/bin/sh\necho real\n").unwrap();
            fs::set_permissions(&self.paths.real_entry_path, Permissions::from_mode(0o755))
                .unwrap();
        }

        fn write_desktop(&self, content: &str) {
            let path = self.paths.sys_apps_dir.join("com.anthropic.Claude.desktop");
            let _ = fs::remove_file(&path);
            fs::write(&path, content).unwrap();
            fs::set_permissions(&path, Permissions::from_mode(0o644)).unwrap();
        }

        fn sys_cache_path(&self) -> PathBuf {
            self.paths.sys_apps_dir.join("mimeinfo.cache")
        }

        fn local_cache_path(&self) -> PathBuf {
            self.paths.local_apps_dir.join("mimeinfo.cache")
        }

        fn setup_portal(&self, pid: i32, environ: &[u8]) {
            let session_json = self.paths.session_dir.join("session.json");
            let body = serde_json::json!({
                "token": "a".repeat(32),
                "keyring": true,
                "portal": pid,
                "gtk": pid + 1,
                "secret": pid + 2,
                "dbus": pid + 3,
                "ibus": pid + 4,
            });
            fs::write(&session_json, serde_json::to_vec(&body).unwrap()).unwrap();
            fs::set_permissions(&session_json, Permissions::from_mode(0o600)).unwrap();

            let proc_pid = self.paths.proc_root.join(pid.to_string());
            fs::create_dir_all(&proc_pid).unwrap();
            fs::set_permissions(&proc_pid, Permissions::from_mode(0o755)).unwrap();
            let fake_portal_bin = self.root.join("usr/libexec/xdg-desktop-portal");
            fs::create_dir_all(fake_portal_bin.parent().unwrap()).unwrap();
            fs::write(&fake_portal_bin, b"").unwrap();
            symlink(&fake_portal_bin, proc_pid.join("exe")).unwrap();
            fs::write(proc_pid.join("environ"), environ).unwrap();
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    // I-16: All four non-compliant precondition categories refuse to write and revoke existing entries.
    #[test]
    fn i16_rejects_and_revokes_on_bad_exec_dbus_wrapper_and_links() {
        // 1. Bad Exec (arbitrary program) -> revokes existing mimeinfo.cache entry.
        let fx = Fixture::new("i16-exec");
        fx.install_valid_claude();
        fs::write(
            fx.sys_cache_path(),
            "[MIME Cache]\ntext/html=chromium.desktop;\nx-scheme-handler/claude=com.anthropic.Claude.desktop;\n",
        )
        .unwrap();
        fx.write_desktop("[Desktop Entry]\nName=Claude\nExec=/var/evil %U\n");
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::DesktopEntryInvalidExec));
        assert_eq!(report.sys_action, Some(CacheAction::Written));
        assert_eq!(
            fs::read_to_string(fx.sys_cache_path()).unwrap(),
            "[MIME Cache]\ntext/html=chromium.desktop;\n"
        );

        // 2. DBusActivatable=true (case/whitespace insensitive) -> refuses and revokes.
        let fx = Fixture::new("i16-dbus");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        fx.write_desktop(
            "[Desktop Entry]\nName=Claude\nExec=\"claude-desktop\" %u\nDBusActivatable = True \r\n",
        );
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(
            report
                .diagnostics
                .contains(&DiagCode::DesktopEntryDbusActivatable)
        );
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());

        // 3a. Wrapper byte mismatch -> refuses and revokes.
        let fx = Fixture::new("i16-wrapper-bytes");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        fs::write(&fx.paths.entry_path, b"#!/bin/sh\nexec /bin/evil \"$@\"\n").unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::WrapperMismatch));
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());

        // 3b. Wrapper is a symlink -> refuses and revokes.
        let fx = Fixture::new("i16-wrapper-symlink");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        let decoy = fx.root.join("decoy-wrapper");
        fs::write(&decoy, store::ENTRY_WRAPPER).unwrap();
        fs::remove_file(&fx.paths.entry_path).unwrap();
        symlink(&decoy, &fx.paths.entry_path).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::WrapperUntrusted));
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());

        // 3c. Missing diversion /usr/bin/claude-desktop.cch-real -> refuses and revokes.
        let fx = Fixture::new("i16-no-diversion");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        fs::remove_file(&fx.paths.real_entry_path).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::DiversionMissing));
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());

        // 4a. .desktop is a symlink -> refuses and revokes.
        let fx = Fixture::new("i16-desktop-symlink");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        let target = fx.root.join("real.desktop");
        fs::write(
            &target,
            "[Desktop Entry]\nExec=/usr/bin/claude-desktop %u\n",
        )
        .unwrap();
        let desktop = fx.paths.sys_apps_dir.join("com.anthropic.Claude.desktop");
        fs::remove_file(&desktop).unwrap();
        symlink(&target, &desktop).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::DesktopEntryUntrusted));
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());

        // 4b. .desktop is a hardlink (nlink > 1) -> refuses and revokes.
        let fx = Fixture::new("i16-desktop-hardlink");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        let desktop = fx.paths.sys_apps_dir.join("com.anthropic.Claude.desktop");
        fs::hard_link(&desktop, fx.root.join("extra-link.desktop")).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::DesktopEntryUntrusted));
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());
    }

    #[test]
    fn i16_accepts_quoted_and_unquoted_exec_variants_and_rejects_ambiguous_entries() {
        for valid in [
            "[Desktop Entry]\nExec=claude-desktop %U\nDBusActivatable=false\n",
            "[Desktop Entry]\nExec=claude-desktop %U\nDBusActivatable=0\n",
            "[Desktop Entry]\nExec=/usr/bin/claude-desktop %u\n",
            "[Desktop Entry]\nExec=\"claude-desktop\" %u\n",
            "[Desktop Entry]\nExec=\"/usr/bin/claude-desktop\"\n",
        ] {
            assert_eq!(verify_desktop_entry_content(valid), Ok(()), "case: {valid}");
        }
        for bad_dbus in [
            "[Desktop Entry]\nExec=claude-desktop %U\nDBusActivatable=1\n",
            "[Desktop Entry]\nExec=claude-desktop %U\nDBusActivatable=yes\n",
            "[Desktop Entry]\nExec=claude-desktop %U\nDBusActivatable=true\n",
            "[Desktop Entry]\nExec=claude-desktop %U\nDBusActivatable=True\n",
            "[Desktop Entry]\nExec=claude-desktop %U\nDBusActivatable=\n",
        ] {
            assert_eq!(
                verify_desktop_entry_content(bad_dbus),
                Err(DiagCode::DesktopEntryDbusActivatable),
                "case: {bad_dbus}"
            );
        }
        for invalid in [
            "[Desktop Entry]\nExec=\"/usr/bin/claude-desktop\"evil %u\n",
            "[Desktop Entry]\nExec=\"/usr/bin/claude-desktop\n",
            "[Desktop Entry]\nExec=env claude-desktop %u\n",
            "[Desktop Entry]\nExec=claude-desktop\nExec=/var/evil\n",
            "[Desktop Entry]\nExec=claude-desktop\n[Desktop Entry]\nExec=/var/evil\n",
            "[Desktop Action Foo]\nExec=claude-desktop\n",
        ] {
            assert_eq!(
                verify_desktop_entry_content(invalid),
                Err(DiagCode::DesktopEntryInvalidExec),
                "case: {invalid}"
            );
        }
    }

    // I-17: Symlink/hardlink refusal, byte-for-byte preservation, uninstall cleanup, and idempotency.
    #[test]
    fn i17_refuses_symlink_and_hardlink_mimeinfo_cache_without_overwriting() {
        // Symlinked mimeinfo.cache -> refuse to write, target untouched.
        let fx = Fixture::new("i17-symlink");
        fx.install_valid_claude();
        let outside = fx.root.join("outside.cache");
        fs::write(&outside, b"do-not-touch\n").unwrap();
        symlink(&outside, fx.sys_cache_path()).unwrap();

        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(report.sys_action, Some(CacheAction::Refused));
        assert_eq!(report.writes, 0);
        assert!(report.diagnostics.contains(&DiagCode::SysMimeCacheUntrusted));
        assert!(fs::symlink_metadata(fx.sys_cache_path()).unwrap().file_type().is_symlink());
        assert_eq!(fs::read(&outside).unwrap(), b"do-not-touch\n");

        // Hardlinked mimeinfo.cache (nlink == 2) -> refuse to write, untouched.
        let fx = Fixture::new("i17-hardlink");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), b"[MIME Cache]\ntext/html=chromium.desktop;\n").unwrap();
        fs::hard_link(fx.sys_cache_path(), fx.root.join("mime-hardlink")).unwrap();

        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(report.sys_action, Some(CacheAction::Refused));
        assert_eq!(report.writes, 0);
        assert!(report.diagnostics.contains(&DiagCode::SysMimeCacheUntrusted));
        assert_eq!(
            fs::read_to_string(fx.sys_cache_path()).unwrap(),
            "[MIME Cache]\ntext/html=chromium.desktop;\n"
        );
    }

    #[test]
    fn i17_preserves_other_lines_handles_uninstall_and_is_zero_write_idempotent() {
        // Mixed file: preserves other sections & MIME lines byte-for-byte, mode 0644, idempotent 2nd run.
        let fx = Fixture::new("i17-mixed");
        fx.install_valid_claude();
        let initial = "# header comment\n[MIME Cache]\ntext/html=chromium.desktop;\nimage/png=viewer.desktop;\n\n[Other Section]\nx-scheme-handler/claude=untouched.desktop;\n";
        fs::write(fx.sys_cache_path(), initial).unwrap();

        let first = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(first.sys_action, Some(CacheAction::Written));
        assert_eq!(first.writes, 1);
        assert!(first.diagnostics.is_empty());
        let expected = "# header comment\n[MIME Cache]\ntext/html=chromium.desktop;\nimage/png=viewer.desktop;\n\nx-scheme-handler/claude=com.anthropic.Claude.desktop;\n[Other Section]\nx-scheme-handler/claude=untouched.desktop;\n";
        assert_eq!(fs::read_to_string(fx.sys_cache_path()).unwrap(), expected);
        let meta1 = fs::symlink_metadata(fx.sys_cache_path()).unwrap();
        assert_eq!(meta1.mode() & 0o7777, 0o644);

        // Second run must be completely zero-write (same inode and 0 writes).
        let second = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(second.sys_action, Some(CacheAction::Unchanged));
        assert_eq!(second.writes, 0);
        let meta2 = fs::symlink_metadata(fx.sys_cache_path()).unwrap();
        assert_eq!(meta1.ino(), meta2.ino());

        // Uninstall cleanup on mixed file preserves all other lines byte-for-byte.
        let uninstall = reconcile(&fx.paths, false, &OPEN_GATE, &|| Some(false));
        assert_eq!(uninstall.sys_action, Some(CacheAction::Written));
        assert_eq!(uninstall.writes, 1);
        assert_eq!(fs::read_to_string(fx.sys_cache_path()).unwrap(), initial);

        // Fresh install creates minimal file; uninstall deletes minimal file completely.
        let fx_min = Fixture::new("i17-minimal");
        fx_min.install_valid_claude();
        let created = reconcile(&fx_min.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(created.sys_action, Some(CacheAction::Written));
        assert_eq!(created.writes, 1);
        assert_eq!(
            fs::read_to_string(fx_min.sys_cache_path()).unwrap(),
            MINIMAL_MIME_CACHE
        );
        let meta_a = fs::symlink_metadata(fx_min.sys_cache_path()).unwrap();
        let noop = reconcile(&fx_min.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(noop.writes, 0);
        assert_eq!(meta_a.ino(), fs::symlink_metadata(fx_min.sys_cache_path()).unwrap().ino());

        let removed = reconcile(&fx_min.paths, false, &OPEN_GATE, &|| Some(false));
        assert_eq!(removed.sys_action, Some(CacheAction::Removed));
        assert_eq!(removed.writes, 1);
        assert!(!fx_min.sys_cache_path().exists());

        // Second uninstall on already-absent file does 0 writes.
        let removed_again = reconcile(&fx_min.paths, false, &OPEN_GATE, &|| Some(false));
        assert_eq!(removed_again.sys_action, Some(CacheAction::Unchanged));
        assert_eq!(removed_again.writes, 0);
    }

    // I-18: Local conflict cleanup, merged registration uniqueness, Portal environ, and PermissionStore diagnostics.
    #[test]
    fn i18_cleans_local_conflict_and_reports_merged_portal_and_permission_store_diagnostics() {
        // 1a. Local mimeinfo.cache with only cch-desktop.desktop; is removed cleanly.
        let fx = Fixture::new("i18-local-remove");
        fx.install_valid_claude();
        fs::write(
            fx.local_cache_path(),
            "[MIME Cache]\nx-scheme-handler/claude=cch-desktop.desktop;\n",
        )
        .unwrap();
        // Ensure cch-desktop.desktop itself is never touched.
        let cch_desktop = fx.paths.local_apps_dir.join("cch-desktop.desktop");
        fs::write(&cch_desktop, "[Desktop Entry]\nName=cch\n").unwrap();
        let cch_ino = fs::symlink_metadata(&cch_desktop).unwrap().ino();

        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(report.local_action, Some(CacheAction::Removed));
        assert!(!fx.local_cache_path().exists());
        assert!(report.diagnostics.is_empty());
        assert_eq!(fs::symlink_metadata(&cch_desktop).unwrap().ino(), cch_ino);

        // 1b. Local mimeinfo.cache with mixed MIME lines keeps other entries byte-for-byte.
        let fx = Fixture::new("i18-local-mixed");
        fx.install_valid_claude();
        fs::write(
            fx.local_cache_path(),
            "[MIME Cache]\ntext/plain=editor.desktop;\nx-scheme-handler/claude=cch-desktop.desktop;extra.desktop;\n",
        )
        .unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(report.local_action, Some(CacheAction::Written));
        assert_eq!(
            fs::read_to_string(fx.local_cache_path()).unwrap(),
            "[MIME Cache]\ntext/plain=editor.desktop;\nx-scheme-handler/claude=extra.desktop;\n"
        );
        // Because extra.desktop remains registered alongside com.anthropic.Claude.desktop, merged diagnostic fires.
        assert!(
            report
                .diagnostics
                .contains(&DiagCode::MergedRegistryMismatch)
        );

        // 2. User-dir dual registration and Portal missing XDG_CURRENT_DESKTOP=Openbox + PermissionStore residual.
        let fx = Fixture::new("i18-diag");
        fx.install_valid_claude();
        let user_cache = fx.paths.user_apps_dir.join("mimeinfo.cache");
        fs::write(
            &user_cache,
            "[MIME Cache]\nx-scheme-handler/claude=custom-claude.desktop;\n",
        )
        .unwrap();
        let user_cache_before = fs::read(&user_cache).unwrap();
        fx.setup_portal(4242, b"HOME=/home/claude\0DISPLAY=:0\0");

        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(true));
        assert!(
            report
                .diagnostics
                .contains(&DiagCode::MergedRegistryMismatch)
        );
        assert!(
            report
                .diagnostics
                .contains(&DiagCode::PortalMissingXdgCurrentDesktop)
        );
        assert!(
            report
                .diagnostics
                .contains(&DiagCode::PermissionStoreResidual)
        );
        // Never writes under user home!
        assert_eq!(fs::read(&user_cache).unwrap(), user_cache_before);

        // 3. Healthy Portal environ + clean user dir + clean PermissionStore -> zero diagnostics.
        let fx = Fixture::new("i18-healthy");
        fx.install_valid_claude();
        fx.setup_portal(
            4243,
            b"HOME=/home/claude\0XDG_CURRENT_DESKTOP=Openbox\0DISPLAY=:0\0",
        );
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.is_empty());

        // 4. ~/.config/mimeapps.list [Removed Associations] removing Claude triggers MergedRegistryMismatch.
        fs::write(
            &fx.paths.user_mimeapps,
            "[Removed Associations]\nx-scheme-handler/claude=com.anthropic.Claude.desktop;\n",
        )
        .unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(
            report
                .diagnostics
                .contains(&DiagCode::MergedRegistryMismatch)
        );
    }

    #[test]
    fn permission_store_lookup_parser_detects_non_cch_desktop_residuals() {
        let residual = br#"{"type":"a{sas}v","data":[{"":["com.anthropic.Claude","1","3"]},{"type":"b","data":false}]}"#;
        assert_eq!(parse_permission_store_lookup(residual), Some(true));

        let clean = br#"{"type":"a{sas}v","data":[{"":["cch-desktop","1","3"]},{"type":"b","data":false}]}"#;
        assert_eq!(parse_permission_store_lookup(clean), Some(false));

        let clean_suffix = br#"{"type":"a{sas}v","data":[{"":["cch-desktop.desktop","1","3"]},{"type":"b","data":false}]}"#;
        assert_eq!(parse_permission_store_lookup(clean_suffix), Some(false));

        let empty = br#"{"type":"a{sas}v","data":[{},{"type":"b","data":false}]}"#;
        assert_eq!(parse_permission_store_lookup(empty), Some(false));
    }

    // I-17 / I-19 Gate: zero writes when gate is closed.
    #[test]
    fn gate_closed_refuses_all_disk_writes() {
        let fx = Fixture::new("gate-closed");
        fx.install_valid_claude();
        fs::write(
            fx.local_cache_path(),
            "[MIME Cache]\nx-scheme-handler/claude=cch-desktop.desktop;\n",
        )
        .unwrap();

        let report = reconcile(&fx.paths, true, &CLOSED_GATE, &|| Some(false));
        assert_eq!(report.writes, 0);
        assert_eq!(report.sys_action, Some(CacheAction::GateBlocked));
        assert_eq!(report.local_action, Some(CacheAction::GateBlocked));
        assert_eq!(report.diagnostics, vec![DiagCode::GateBlocked]);
        assert!(!fx.sys_cache_path().exists());
        assert!(fx.local_cache_path().exists());
    }

    #[test]
    fn i16_i17_i18_reject_wrong_uid_world_writable_dir_oversized_invalid_utf8_and_added_assoc() {
        // World-writable /usr/share/applications -> refused without creating mimeinfo.cache.
        let fx = Fixture::new("dir-mode");
        fx.install_valid_claude();
        fs::set_permissions(&fx.paths.sys_apps_dir, Permissions::from_mode(0o777)).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(report.sys_action, Some(CacheAction::Refused));
        assert!(report.diagnostics.contains(&DiagCode::SysAppsDirUntrusted));
        assert!(!fx.sys_cache_path().exists());
        fs::set_permissions(&fx.paths.sys_apps_dir, Permissions::from_mode(0o755)).unwrap();

        // Wrong owner (simulated via mismatched root_uid) -> refused.
        let mut fx = Fixture::new("wrong-uid");
        fx.install_valid_claude();
        fx.paths.root_uid = fx.paths.root_uid.wrapping_add(1);
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(report.sys_action, Some(CacheAction::Refused));
        assert!(report.diagnostics.contains(&DiagCode::SysAppsDirUntrusted));
        assert!(!fx.sys_cache_path().exists());

        // Oversized (> 256 KiB) and invalid UTF-8 .desktop -> revoked.
        let fx = Fixture::new("desktop-bad-payload");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        let big = format!(
            "[Desktop Entry]\nExec=/usr/bin/claude-desktop %u\n# {}\n",
            "x".repeat(MAX_DESKTOP_BYTES as usize)
        );
        fx.write_desktop(&big);
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::DesktopEntryUntrusted));
        assert!(!fx.sys_cache_path().exists());

        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        fs::write(
            fx.paths.sys_apps_dir.join("com.anthropic.Claude.desktop"),
            b"[Desktop Entry]\nExec=/usr/bin/claude-desktop\n\xff\xfe\n",
        )
        .unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::DesktopEntryInvalidUtf8));
        assert!(!fx.sys_cache_path().exists());

        // Symlinked /usr/local/share/applications/mimeinfo.cache -> refused, untouched.
        let fx = Fixture::new("local-symlink");
        fx.install_valid_claude();
        let outside = fx.root.join("outside-local");
        fs::write(
            &outside,
            "[MIME Cache]\nx-scheme-handler/claude=cch-desktop.desktop;\n",
        )
        .unwrap();
        symlink(&outside, fx.local_cache_path()).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(report.local_action, Some(CacheAction::Refused));
        assert!(report.diagnostics.contains(&DiagCode::LocalMimeCacheUntrusted));
        assert_eq!(
            fs::read_to_string(&outside).unwrap(),
            "[MIME Cache]\nx-scheme-handler/claude=cch-desktop.desktop;\n"
        );

        // ~/.config/mimeapps.list [Added Associations] introducing second handler -> MergedRegistryMismatch.
        let fx = Fixture::new("added-assoc");
        fx.install_valid_claude();
        fs::write(
            &fx.paths.user_mimeapps,
            "[Added Associations]\nx-scheme-handler/claude=other.desktop;\n",
        )
        .unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(
            report
                .diagnostics
                .contains(&DiagCode::MergedRegistryMismatch)
        );
    }

    #[test]
    fn p1_1_dbus_activatable_numeric_and_non_false_values_reject_and_revoke() {
        for bad_val in ["1", "yes"] {
            let fx = Fixture::new("p1-1-dbus-bad");
            fx.install_valid_claude();
            fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
            fx.write_desktop(&format!(
                "[Desktop Entry]\nExec=/usr/bin/claude-desktop %u\nDBusActivatable={bad_val}\n"
            ));
            let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
            assert!(
                report
                    .diagnostics
                    .contains(&DiagCode::DesktopEntryDbusActivatable),
                "DBusActivatable={bad_val} must be rejected"
            );
            assert_eq!(report.sys_action, Some(CacheAction::Removed));
            assert!(!fx.sys_cache_path().exists());
        }

        // DBusActivatable=0 is explicitly false and allowed.
        let fx = Fixture::new("p1-1-dbus-zero");
        fx.install_valid_claude();
        fx.write_desktop(
            "[Desktop Entry]\nExec=/usr/bin/claude-desktop %u\nDBusActivatable=0\n",
        );
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert_eq!(report.sys_action, Some(CacheAction::Written));
        assert!(report.diagnostics.is_empty());
        assert_eq!(
            fs::read_to_string(fx.sys_cache_path()).unwrap(),
            MINIMAL_MIME_CACHE
        );
    }

    #[test]
    fn p2_1_and_p2_2_reject_writable_desktop_and_writable_hardlinked_wrapper() {
        // P2-2: group/world-writable .desktop rejected and revokes mimeinfo.cache.
        let fx = Fixture::new("p2-2-desktop-mode");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        let desktop = fx.paths.sys_apps_dir.join("com.anthropic.Claude.desktop");
        fs::set_permissions(&desktop, Permissions::from_mode(0o664)).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::DesktopEntryUntrusted));
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());

        // P2-1a: group-writable wrapper (0o775) rejected and revokes mimeinfo.cache.
        let fx = Fixture::new("p2-1-wrapper-mode");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        fs::set_permissions(&fx.paths.entry_path, Permissions::from_mode(0o775)).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::WrapperUntrusted));
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());

        // P2-1b: hardlinked wrapper (nlink == 2) rejected and revokes mimeinfo.cache.
        let fx = Fixture::new("p2-1-wrapper-hardlink");
        fx.install_valid_claude();
        fs::write(fx.sys_cache_path(), MINIMAL_MIME_CACHE).unwrap();
        fs::hard_link(&fx.paths.entry_path, fx.root.join("wrapper-hardlink")).unwrap();
        let report = reconcile(&fx.paths, true, &OPEN_GATE, &|| Some(false));
        assert!(report.diagnostics.contains(&DiagCode::WrapperUntrusted));
        assert_eq!(report.sys_action, Some(CacheAction::Removed));
        assert!(!fx.sys_cache_path().exists());
    }
}
