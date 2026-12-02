use serde_json::{Value, json};

/// Extracts public account metadata and previously collected rate-limit fields.
pub fn status(auth: Option<Value>, local: Option<Value>, cache: Option<Value>, now: u64) -> Value {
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
            100,
        );
        assert_eq!(output["email"], "example@example.invalid");
        assert_eq!(output["plan"], "pro");
        assert_eq!(output["rate_5h_pct"], 42.5);
        assert_eq!(output["rate_5h_reset"], 201);
        assert!(output.get("rate_7d_pct").is_none());
        assert!(!output.to_string().contains("secret"));
    }
}
