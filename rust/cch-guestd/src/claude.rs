use serde_json::{Value, json};

use crate::browser_session::BrowserSession;

/// Short plan labels the browser probe may report; anything else is dropped.
pub const BROWSER_PLANS: [&str; 7] = [
    "Free",
    "Pro",
    "Max",
    "Max 5x",
    "Max 20x",
    "Team",
    "Enterprise",
];

/// Unicode bidi controls that could reorder how an address renders.
const BIDI: [char; 12] = [
    '\u{061C}', '\u{200E}', '\u{200F}', '\u{202A}', '\u{202B}', '\u{202C}', '\u{202D}', '\u{202E}',
    '\u{2066}', '\u{2067}', '\u{2068}', '\u{2069}',
];

/// One `@` between a non-empty local part and domain, at most 320 UTF-8 bytes, and no
/// whitespace, control or bidi formatting characters.
pub fn valid_browser_email(email: &str) -> bool {
    let Some((local, domain)) = email.split_once('@') else {
        return false;
    };
    !local.is_empty()
        && !domain.is_empty()
        && !domain.contains('@')
        && email.len() <= 320
        && !email
            .chars()
            .any(|c| c.is_whitespace() || c.is_control() || BIDI.contains(&c))
}

pub fn valid_browser_plan(plan: &str) -> bool {
    BROWSER_PLANS.contains(&plan)
}

/// Extracts public account metadata and previously collected rate-limit fields.
///
/// `browser` reports a local claude.ai browser session and is only surfaced while Claude Code
/// itself is logged out, so it never changes the meaning of `logged_in`. Its email and plan are
/// added only for a live browser session.
pub fn status(
    auth: Option<Value>,
    local: Option<Value>,
    cache: Option<Value>,
    browser: Option<BrowserSession>,
    now: u64,
) -> Value {
    let passive = local
        .as_ref()
        .and_then(|v| v.get("oauthAccount"))
        .filter(|v| v.is_object());
    let active = auth
        .as_ref()
        .filter(|v| boolean(v, &["loggedIn", "logged_in"]).is_some());
    let (logged_in, source) = if let Some(auth) = active {
        (
            boolean(auth, &["loggedIn", "logged_in"]).unwrap_or(false),
            "claude_auth_status",
        )
    } else if let Some(account) = passive {
        (
            text(account, &["emailAddress", "email", "accountUuid"]).is_some(),
            "claude_json",
        )
    } else {
        (false, "unavailable")
    };
    let mut result = json!({"logged_in": logged_in, "source": source});
    if !logged_in {
        if let Some(browser) = browser {
            result["browser_logged_in"] = json!(browser.logged_in);
            if browser.logged_in {
                if let Some(email) = browser.email.filter(|e| valid_browser_email(e)) {
                    result["browser_email"] = json!(email);
                }
                if let Some(plan) = browser.plan.filter(|p| valid_browser_plan(p)) {
                    result["browser_plan"] = json!(plan);
                }
            }
        }
        return result;
    }
    let email_fields = ["email", "emailAddress"];
    let plan_fields = ["subscriptionType", "plan", "billingType"];
    for (field, keys) in [
        ("email", email_fields.as_slice()),
        ("plan", plan_fields.as_slice()),
    ] {
        let entry = active
            .and_then(|v| text(v, keys))
            .or_else(|| passive.and_then(|v| text(v, keys)));
        if let Some(entry) = entry {
            result[field] = json!(entry);
        }
    }

    let limits = cache
        .as_ref()
        .and_then(|value| value.get("rate_limits").or(Some(value)));
    let mut has_rate = false;
    for (window, pct_field, reset_field) in [
        ("five_hour", "rate_5h_pct", "rate_5h_reset"),
        ("seven_day", "rate_7d_pct", "rate_7d_reset"),
    ] {
        if let Some(summary) = limits.and_then(|obj| obj.get(window)) {
            let time = summary.get("resets_at").and_then(Value::as_u64);
            // Expired cache entries must not appear as current usage.
            if time.is_some_and(|time| time <= now) {
                continue;
            }
            if let Some(pct) = summary
                .get("used_percentage")
                .and_then(Value::as_f64)
                .filter(|pct| (0.0..=100.0).contains(pct))
            {
                result[pct_field] = json!(pct);
                has_rate = true;
            }
            if let Some(time) = time {
                result[reset_field] = json!(time);
                has_rate = true;
            }
        }
    }
    if has_rate {
        result["source"] = json!(format!("{source}+local_rate_cache"));
    }
    result
}

fn text<'a>(value: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .filter_map(|key| value.get(key)?.as_str())
        .find(|s| !s.is_empty() && s.len() <= 320 && !s.chars().any(char::is_control))
}

fn boolean(value: &Value, keys: &[&str]) -> Option<bool> {
    keys.iter().find_map(|key| value.get(key)?.as_bool())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_logout_beats_stale_auth_cache() {
        let output = status(
            Some(json!({"loggedIn": false})),
            Some(json!({"oauthAccount":{"emailAddress":"old@example.invalid"}})),
            None,
            None,
            2,
        );
        assert_eq!(
            output,
            json!({"logged_in": false, "source": "claude_auth_status"})
        );
    }

    #[test]
    fn skips_expired_windows_and_never_returns_credentials() {
        let output = status(
            None,
            Some(json!({"oauthAccount":{
                "emailAddress":"example@example.invalid", "subscriptionType":"pro", "accessToken":"secret"
            }})),
            Some(json!({"rate_limits": {
                "five_hour":{"used_percentage":42.5,"resets_at":201},
                "seven_day":{"used_percentage":90,"resets_at":99},
            }})),
            session(true),
            100,
        );
        assert_eq!(output["email"], "example@example.invalid");
        assert_eq!(output["plan"], "pro");
        assert_eq!(output["rate_5h_pct"], 42.5);
        assert_eq!(output["rate_5h_reset"], 201);
        assert!(output.get("rate_7d_pct").is_none());
        assert!(!output.to_string().contains("secret"));
        assert!(output.get("browser_logged_in").is_none());
    }

    fn session(logged_in: bool) -> Option<BrowserSession> {
        Some(BrowserSession {
            logged_in,
            ..BrowserSession::default()
        })
    }

    fn account(email: &str, plan: &str) -> Option<BrowserSession> {
        Some(BrowserSession {
            logged_in: true,
            email: Some(email.into()),
            plan: Some(plan.into()),
        })
    }

    #[test]
    fn browser_session_is_reported_only_while_claude_code_is_logged_out() {
        let logged_in = Some(json!({"loggedIn": true, "email": "a@example.invalid"}));
        let logged_out = Some(json!({"loggedIn": false}));
        for browser in [
            session(true),
            session(false),
            None,
            account("b@example.invalid", "Max"),
        ] {
            let output = status(logged_in.clone(), None, None, browser.clone(), 1);
            assert_eq!(output["logged_in"], true);
            assert_eq!(output["email"], "a@example.invalid");
            for field in ["browser_logged_in", "browser_email", "browser_plan"] {
                assert!(output.get(field).is_none(), "{browser:?} {field}");
            }
        }
        for browser in [true, false] {
            let output = status(logged_out.clone(), None, None, session(browser), 1);
            assert_eq!(
                output,
                json!({"logged_in": false, "source": "claude_auth_status", "browser_logged_in": browser})
            );
        }
        let output = status(logged_out, None, None, None, 1);
        assert_eq!(
            output,
            json!({"logged_in": false, "source": "claude_auth_status"})
        );
        let output = status(None, None, None, session(true), 1);
        assert_eq!(
            output,
            json!({"logged_in": false, "source": "unavailable", "browser_logged_in": true})
        );
    }

    #[test]
    fn browser_account_is_added_only_for_a_live_browser_session() {
        let logged_out = || Some(json!({"loggedIn": false}));
        let output = status(
            logged_out(),
            None,
            None,
            account("a@example.invalid", "Max"),
            1,
        );
        assert_eq!(
            output,
            json!({"logged_in": false, "source": "claude_auth_status", "browser_logged_in": true,
                   "browser_email": "a@example.invalid", "browser_plan": "Max"})
        );
        let stale = Some(BrowserSession {
            logged_in: false,
            email: Some("a@example.invalid".into()),
            plan: Some("Max".into()),
        });
        assert_eq!(
            status(logged_out(), None, None, stale, 1),
            json!({"logged_in": false, "source": "claude_auth_status", "browser_logged_in": false})
        );
        let only_plan = Some(BrowserSession {
            logged_in: true,
            email: None,
            plan: Some("Free".into()),
        });
        let output = status(logged_out(), None, None, only_plan, 1);
        assert_eq!(output["browser_plan"], "Free");
        assert!(output.get("browser_email").is_none());
        // Re-validated here even though the probe and `parse` already checked them.
        let output = status(
            logged_out(),
            None,
            None,
            account("a b@example.invalid", "Ultra"),
            1,
        );
        assert_eq!(
            output,
            json!({"logged_in": false, "source": "claude_auth_status", "browser_logged_in": true})
        );
    }

    #[test]
    fn browser_email_validation() {
        let long_local = "a".repeat(320 - "@example.invalid".len());
        // The `@` rule counts scalars, so a combining mark after it is just a domain character
        // (the host app counts the same way).
        for email in [
            "a@example.invalid",
            "ü@例え.テスト",
            "a@\u{301}b",
            long_local.as_str(),
        ] {
            let email = if email == long_local {
                format!("{email}@example.invalid")
            } else {
                email.to_string()
            };
            assert!(valid_browser_email(&email), "{email}");
        }
        let too_long = format!("{long_local}a@example.invalid");
        assert_eq!(too_long.len(), 321);
        for email in [
            "",
            "no-at.invalid",
            "@example.invalid",
            "a@",
            "a@b@example.invalid",
            "a@\u{301}@b",
            "a b@example.invalid",
            "a@example.invalid\n",
            "a\t@example.invalid",
            "a\u{0}@example.invalid",
            "a\u{85}@example.invalid",
            "a\u{2028}@example.invalid",
            "a\u{3000}@example.invalid",
            too_long.as_str(),
        ] {
            assert!(!valid_browser_email(email), "{email:?}");
        }
        for bidi in BIDI {
            assert!(
                !valid_browser_email(&format!("a{bidi}@example.invalid")),
                "{bidi:?}"
            );
        }
        for plan in BROWSER_PLANS {
            assert!(valid_browser_plan(plan));
        }
        for plan in ["", "free", "max", "Max 10x", "Claude Pro", "Pro ", "Ultra"] {
            assert!(!valid_browser_plan(plan), "{plan:?}");
        }
    }

    #[test]
    fn browser_cookie_query_never_reads_cookie_values() {
        let section = crate::browser_session::cookie_section().to_ascii_lowercase();
        assert!(!section.contains("value"));
        assert!(!section.contains("encrypted"));
    }
}
