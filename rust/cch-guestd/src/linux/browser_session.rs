use std::time::Duration;

use super::user::{GuestUser, Spawn, bounded_output};
use crate::browser_session::{cookie_db, parse, sqlite_args, sqlite_uri};

/// Reports whether the Default Chromium profile holds an unexpired claude.ai session cookie.
/// Any unsafe path, missing tool, error, or timeout yields `None` so the field is omitted.
pub(crate) async fn probe(user: &GuestUser) -> Option<bool> {
    let path = cookie_db(&user.home, user.uid()).ok()?;
    let uri = sqlite_uri(&path)?;
    // Drop privileges and isolate the network before sqlite3 opens a user-controlled file.
    let mut command = user
        .command(
            "sqlite3",
            Spawn {
                offline: true,
                ..Spawn::default()
            },
        )
        .ok()?;
    command.args(sqlite_args(&uri));
    let (status, text) = bounded_output(command, 64, Duration::from_millis(1000))
        .await
        .ok()?;
    if !status.success() {
        return None;
    }
    parse(&text)
}
