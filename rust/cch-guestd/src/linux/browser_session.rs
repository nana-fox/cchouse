use super::user::{GuestUser, Spawn};
use crate::browser_session::{PYTHON, cookie_db, query, sqlite_uri};

/// Reports whether the Default Chromium profile holds an unexpired claude.ai session cookie.
/// Any unsafe path, missing tool, error, or timeout yields `None` so the field is omitted.
pub(crate) async fn probe(user: &GuestUser) -> Option<bool> {
    let path = cookie_db(&user.home, user.uid()).ok()?;
    let uri = sqlite_uri(&path)?;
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
    query(command, &uri).await
}
