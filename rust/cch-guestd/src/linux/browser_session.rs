use super::user::{GuestUser, Spawn};
use crate::browser_session::{BrowserSession, PYTHON, cookie_db, probe_args, query, sqlite_uri};

/// Reports whether the Default Chromium profile holds an unexpired claude.ai session cookie and,
/// only then, the account it belongs to when that can be verified offline.
/// Any unsafe path, missing tool, error, or timeout yields `None` so the field is omitted.
pub(crate) async fn probe(user: &GuestUser) -> Option<BrowserSession> {
    let path = cookie_db(&user.home, user.uid()).ok()?;
    let uri = sqlite_uri(&path)?;
    let args = probe_args(&uri, &user.home, user.uid())?;
    // Drop privileges and isolate the network before Python opens a user-controlled file.
    let command = user
        .command(
            PYTHON,
            Spawn {
                offline: true,
                ..Spawn::default()
            },
        )
        .ok()?;
    query(command, args).await
}
