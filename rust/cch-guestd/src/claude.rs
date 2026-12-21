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

/// Version 2 reports only CLI-confirmed identity and isolates unowned cache data.
/// Older hosts see a conservative boolean and no personal usage fields.
pub const STATUS_VERSION: u8 = 2;

pub fn status(
    auth: Option<Value>,
    cache: Option<Value>,
    browser: Option<BrowserSession>,
    now: u64,
) -> Value {
    let Some((auth, login)) = auth
        .as_ref()
        .and_then(|a| login_flag(a).map(|flag| (a, flag)))
    else {
        return json!({"claude_status_version": STATUS_VERSION, "auth_state":"unknown",
                      "logged_in":false, "source":"unavailable"});
    };
    let mut result = json!({"claude_status_version": STATUS_VERSION, "logged_in": login,
        "auth_state": if login {"logged_in"} else {"logged_out"}, "source": "claude_auth_status"});
    if !login {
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
    if let Some(email) = text(auth, &["email", "emailAddress"]).filter(|s| valid_browser_email(s)) {
        result["email"] = json!(email);
    }
    if let Some(plan) = text(auth, &["subscriptionType", "plan"]).and_then(|name| {
        BROWSER_PLANS
            .iter()
            .find(|label| label.eq_ignore_ascii_case(name))
    }) {
        result["plan"] = json!(plan);
    }

    // statusLine does not bind a sample to an identity. A reset timestamp bounds
    // display, never attribution. Do not populate the legacy top-level fields.
    if let Some(cache) = cache {
        let limits = cache.get("rate_limits").unwrap_or(&cache);
        for (key, duration) in [("five_hour", 5 * 3600), ("seven_day", 7 * 86400)] {
            let Some(window) = limits.get(key) else {
                continue;
            };
            let Some(reset) = window
                .get("resets_at")
                .and_then(Value::as_u64)
                .filter(|&t| now > 0 && t > now && t - now <= duration)
            else {
                continue;
            };
            let Some(pct) = window
                .get("used_percentage")
                .and_then(Value::as_f64)
                .filter(|pct| (0.0..=100.0).contains(pct))
            else {
                continue;
            };
            result["usage_cache"][key] = json!({"used_percentage":pct,"resets_at":reset});
        }
    }
    result
}

pub fn login_flag(value: &Value) -> Option<bool> {
    match (value.get("loggedIn"), value.get("logged_in")) {
        (Some(a), Some(b)) if a != b => None,
        (Some(v), _) | (None, Some(v)) => v.as_bool(),
        _ => None,
    }
}

fn text<'a>(value: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .filter_map(|key| value.get(key)?.as_str())
        .find(|s| !s.is_empty() && s.len() <= 320 && !s.chars().any(char::is_control))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_cli_fields_never_borrow_identity_or_personal_usage() {
        let output = status(
            Some(json!({"loggedIn":true})),
            Some(json!({"five_hour":{"used_percentage":26}})),
            account("web@example.invalid", "Pro"),
            100,
        );
        assert_eq!(output["logged_in"], true);
        for key in [
            "email",
            "plan",
            "rate_5h_pct",
            "usage_cache",
            "browser_email",
        ] {
            assert!(output.get(key).is_none(), "{key}");
        }
        for auth in [
            None,
            Some(json!({})),
            Some(json!({"loggedIn":true,"logged_in":false})),
            Some(json!({"oauthAccount":{"email":"stale@example.invalid"}})),
        ] {
            assert_eq!(
                status(auth, None, session(true), 100),
                json!({"claude_status_version":2, "logged_in":false,"auth_state":"unknown","source":"unavailable"})
            );
        }
    }

    #[test]
    fn checks_windows_independently_and_never_returns_credentials() {
        let output = status(
            Some(
                json!({"logged_in":true,"emailAddress":"example@example.invalid","subscriptionType":"pro","accessToken":"secret"}),
            ),
            Some(
                json!({"rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":201},
                "seven_day":{"used_percentage":90,"resets_at":99}}}),
            ),
            session(true),
            100,
        );
        assert_eq!(output["email"], "example@example.invalid");
        assert_eq!(output["plan"], "Pro");
        assert_eq!(
            output["usage_cache"],
            json!({"five_hour":{"used_percentage":42.5,"resets_at":201}})
        );
        assert!(output.get("rate_5h_pct").is_none());
        assert!(!output.to_string().contains("secret"));
        for window in [
            json!({"used_percentage":101,"resets_at":109}),
            json!({"resets_at":101}),
            json!({"used_percentage":27,"resets_at":20000}),
            json!({"used_percentage":3,"resets_at":100}),
        ] {
            let output = status(
                Some(json!({"loggedIn":true})),
                Some(json!({"five_hour":window})),
                None,
                100,
            );
            assert!(output.get("usage_cache").is_none());
        }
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
            let output = status(logged_in.clone(), None, browser.clone(), 1);
            assert_eq!(output["logged_in"], true);
            assert_eq!(output["email"], "a@example.invalid");
            for field in ["browser_logged_in", "browser_email", "browser_plan"] {
                assert!(output.get(field).is_none(), "{browser:?} {field}");
            }
        }
        for browser in [true, false] {
            let output = status(logged_out.clone(), None, session(browser), 1);
            assert_eq!(
                output,
                json!({"claude_status_version":2,"auth_state":"logged_out","logged_in": false, "source": "claude_auth_status", "browser_logged_in": browser})
            );
        }
        let output = status(logged_out, None, None, 1);
        assert_eq!(
            output,
            json!({"claude_status_version":2,"auth_state":"logged_out","logged_in": false, "source": "claude_auth_status"})
        );
    }

    #[test]
    fn browser_account_is_added_only_for_a_live_browser_session() {
        let logged_out = || Some(json!({"loggedIn": false}));
        let output = status(logged_out(), None, account("a@example.invalid", "Max"), 1);
        assert_eq!(
            output,
            json!({"claude_status_version":2,"auth_state":"logged_out","logged_in": false, "source": "claude_auth_status", "browser_logged_in": true,
                   "browser_email": "a@example.invalid", "browser_plan": "Max"})
        );
        let stale = Some(BrowserSession {
            logged_in: false,
            email: Some("a@example.invalid".into()),
            plan: Some("Max".into()),
        });
        assert_eq!(
            status(logged_out(), None, stale, 1),
            json!({"claude_status_version":2,"auth_state":"logged_out","logged_in": false, "source": "claude_auth_status", "browser_logged_in": false})
        );
        let only_plan = Some(BrowserSession {
            logged_in: true,
            email: None,
            plan: Some("Free".into()),
        });
        let output = status(logged_out(), None, only_plan, 1);
        assert_eq!(output["browser_plan"], "Free");
        assert!(output.get("browser_email").is_none());
        // Re-validated here even though the probe and `parse` already checked them.
        let output = status(
            logged_out(),
            None,
            account("a b@example.invalid", "Ultra"),
            1,
        );
        assert_eq!(
            output,
            json!({"claude_status_version":2,"auth_state":"logged_out","logged_in": false, "source": "claude_auth_status", "browser_logged_in": true})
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
