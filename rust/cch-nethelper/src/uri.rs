use std::{collections::BTreeMap, net::IpAddr};

use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD},
};
use percent_encoding::percent_decode_str;
use serde::Deserialize;
use serde_json::Value;
use url::Url;

use crate::{Auth, Error, Node, Protocol, RenderRequest, Result, Security, Transport};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UriRequest {
    pub listen_port: u16,
    pub exit: String,
    #[serde(default)]
    pub front: Option<String>,
    #[serde(default)]
    pub user: Option<String>,
    #[serde(default)]
    pub pass: Option<String>,
}

impl TryFrom<UriRequest> for RenderRequest {
    type Error = Error;

    fn try_from(request: UriRequest) -> Result<Self> {
        let local_auth = match (request.user, request.pass) {
            (None, None) => None,
            (Some(username), Some(password)) => Some(Auth { username, password }),
            _ => {
                return Err(Error::Config(
                    "inbound credentials must be provided as a pair",
                ));
            }
        };
        Ok(Self {
            listen_port: request.listen_port,
            exit: parse_uri(&request.exit)?,
            front: request
                .front
                .as_deref()
                .filter(|s| !s.is_empty())
                .map(parse_uri)
                .transpose()?,
            local_auth,
        })
    }
}

fn invalid_uri() -> Error {
    Error::Config("invalid or unsupported proxy URI")
}

fn decode(input: &str) -> Result<Vec<u8>> {
    let input = input.trim_end_matches('=');
    STANDARD_NO_PAD
        .decode(input)
        .or_else(|_| URL_SAFE_NO_PAD.decode(input))
        .map_err(|_| invalid_uri())
}

fn unescape(input: &str) -> Result<String> {
    percent_decode_str(input)
        .decode_utf8()
        .map(|value| value.into_owned())
        .map_err(|_| invalid_uri())
}

type Params = BTreeMap<String, String>;

pub fn parse_uri(uri: &str) -> Result<Node> {
    let (scheme, tail) = uri.split_once("://").ok_or_else(invalid_uri)?;
    let scheme = scheme.to_ascii_lowercase();
    if scheme == "vmess" {
        return parse_vmess(tail);
    }
    if scheme == "ss" {
        return parse_shadowsocks(uri, tail);
    }
    let url = Url::parse(uri).map_err(|_| invalid_uri())?;
    let user = unescape(url.username())?;
    let pass = url.password().map(unescape).transpose()?;
    let mut params: Params = url.query_pairs().into_owned().collect();
    let (default_port, protocol) = match scheme.as_str() {
        "socks5" | "socks5h" | "socks" => (
            1080,
            Protocol::Socks5 {
                auth: credentials(user, pass)?,
            },
        ),
        "http" | "https" => (
            if scheme == "https" { 443 } else { 80 },
            Protocol::Http {
                auth: credentials(user, pass)?,
            },
        ),
        "trojan" => (
            443,
            Protocol::Trojan {
                password: single_credential(user, pass),
            },
        ),
        "hysteria2" | "hy2" => (
            443,
            Protocol::Hysteria2 {
                password: single_credential(user, pass),
            },
        ),
        "vless" => {
            if params.get("encryption").is_some_and(|s| s != "none") {
                return Err(Error::Config("unsupported VLESS encryption"));
            }
            (
                443,
                Protocol::Vless {
                    id: user,
                    flow: params.remove("flow").filter(|s| !s.is_empty()),
                },
            )
        }
        _ => return Err(invalid_uri()),
    };
    if matches!(scheme.as_str(), "https" | "trojan" | "hy2" | "hysteria2") {
        params
            .entry("security".into())
            .or_insert_with(|| "tls".into());
    }
    from_url(&url, default_port, protocol, params)
}

fn single_credential(user: String, pass: Option<String>) -> String {
    match pass {
        Some(pass) => format!("{user}:{pass}"),
        None => user,
    }
}

fn credentials(username: String, password: Option<String>) -> Result<Option<Auth>> {
    match (username.is_empty(), password) {
        (true, None) => Ok(None),
        (false, Some(password)) => Ok(Some(Auth { username, password })),
        _ => Err(invalid_uri()),
    }
}

fn parse_shadowsocks(uri: &str, tail: &str) -> Result<Node> {
    let url = if tail
        .split(['?', '#'])
        .next()
        .is_some_and(|s| s.contains('@'))
    {
        Url::parse(uri).map_err(|_| invalid_uri())?
    } else {
        let encoded = tail.split(['?', '#']).next().unwrap_or_default();
        let data = String::from_utf8(decode(encoded)?).map_err(|_| invalid_uri())?;
        let (credentials, endpoint) = data.rsplit_once('@').ok_or_else(invalid_uri)?;
        let safe = URL_SAFE_NO_PAD.encode(credentials);
        Url::parse(&format!("ss://{safe}@{endpoint}{}", &tail[encoded.len()..]))
            .map_err(|_| invalid_uri())?
    };
    let params: Params = url.query_pairs().into_owned().collect();
    if params.get("plugin").is_some_and(|s| !s.is_empty()) {
        return Err(Error::Config("Shadowsocks plugins are unsupported"));
    }
    let user = unescape(url.username())?;
    let (method, password) = if let Some(password) = url.password() {
        (user, unescape(password)?)
    } else {
        let plaintext = String::from_utf8(decode(&user)?).map_err(|_| invalid_uri())?;
        let (method, password) = plaintext.split_once(':').ok_or_else(invalid_uri)?;
        (method.to_owned(), password.to_owned())
    };
    from_url(
        &url,
        8388,
        Protocol::Shadowsocks { method, password },
        params,
    )
}

fn parse_vmess(tail: &str) -> Result<Node> {
    let (payload, extra) = tail.split_once('?').unwrap_or((tail, ""));
    let input = decode(payload.split('#').next().unwrap_or_default())?;
    let obj: Value = serde_json::from_slice(&input).map_err(|_| invalid_uri())?;
    let text = |key| obj.get(key).and_then(Value::as_str);
    let id = text("id").ok_or_else(invalid_uri)?.to_owned();
    let address = text("add").ok_or_else(invalid_uri)?.to_owned();
    let port = obj["port"]
        .as_u64()
        .and_then(|port| u16::try_from(port).ok())
        .or_else(|| text("port")?.parse().ok())
        .ok_or_else(invalid_uri)?;
    if text("aid").is_some_and(|s| s != "0" && !s.is_empty())
        || obj["aid"].as_u64().is_some_and(|id| id != 0)
    {
        return Err(Error::Config("legacy VMess alterId is unsupported"));
    }
    if text("type").is_some_and(|value| value == "http" && text("net") == Some("tcp")) {
        return Err(Error::Config("VMess raw HTTP camouflage is unsupported"));
    }
    let mut params: Params =
        url::form_urlencoded::parse(extra.split('#').next().unwrap_or_default().as_bytes())
            .into_owned()
            .collect();
    for (field, name) in [
        ("net", "type"),
        ("tls", "security"),
        ("path", "path"),
        ("host", "host"),
        ("sni", "sni"),
        ("alpn", "alpn"),
        ("fp", "fp"),
        ("dial_ip", "dial_ip"),
    ] {
        if let Some(value) = text(field).filter(|s| !s.is_empty()) {
            params
                .entry(name.into())
                .or_insert_with(|| value.to_owned());
        }
    }
    build_node(
        address,
        port,
        Protocol::Vmess {
            id,
            cipher: text("scy").filter(|s| !s.is_empty()).map(str::to_owned),
        },
        &params,
    )
}

fn from_url(url: &Url, default_port: u16, protocol: Protocol, params: Params) -> Result<Node> {
    let address = url
        .host_str()
        .ok_or_else(invalid_uri)?
        .trim_start_matches('[')
        .trim_end_matches(']')
        .to_owned();
    build_node(
        address,
        url.port().unwrap_or(default_port),
        protocol,
        &params,
    )
}

fn build_node(address: String, port: u16, protocol: Protocol, params: &Params) -> Result<Node> {
    let get = |key: &str| params.get(key).filter(|value| !value.is_empty()).cloned();
    if ["allowInsecure", "insecure"]
        .iter()
        .any(|key| get(key).is_some_and(|s| s == "1" || s == "true"))
    {
        return Err(Error::Config("unsafe TLS verification settings"));
    }
    if get("headerType").is_some_and(|s| s != "none") || get("obfs").is_some() {
        return Err(Error::Config("unsupported node transport options"));
    }
    let dial_ip = get("dial_ip")
        .map(|ip| ip.parse::<IpAddr>().map_err(|_| invalid_uri()))
        .transpose()?;
    let path = get("path").unwrap_or_else(|| "/".into());
    let host = get("host");
    let transport = match get("type").as_deref().unwrap_or("raw") {
        "tcp" | "raw" => Transport::Raw,
        "ws" => Transport::Websocket { path, host },
        "grpc" => Transport::Grpc {
            service_name: get("serviceName")
                .or_else(|| get("path"))
                .unwrap_or_default(),
        },
        "httpupgrade" => Transport::HttpUpgrade { path, host },
        "xhttp" | "splithttp" => Transport::Xhttp {
            path,
            host,
            mode: get("mode"),
        },
        _ => return Err(invalid_uri()),
    };
    let server_name = get("sni")
        .or_else(|| get("serverName"))
        .or_else(|| get("host"));
    let security = match get("security").as_deref().unwrap_or("none") {
        "none" => Security::None,
        "tls" => Security::Tls {
            server_name,
            fingerprint: get("fp"),
            alpn: get("alpn").map_or_else(Vec::new, |s| s.split(',').map(str::to_owned).collect()),
        },
        "reality" => Security::Reality {
            server_name: server_name.unwrap_or_else(|| address.clone()),
            public_key: get("pbk").ok_or_else(invalid_uri)?,
            fingerprint: get("fp"),
            short_id: get("sid").unwrap_or_default(),
            spider_x: get("spx"),
        },
        _ => return Err(invalid_uri()),
    };
    Ok(Node {
        address,
        port,
        dial_ip,
        protocol,
        transport,
        security,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trojan_and_hysteria2_preserve_colon_in_password() {
        let trojan_cases = [
            ("trojan://user:pass@example.com:443", "user:pass"),
            ("trojan://a:b:c@example.com:443", "a:b:c"),
            ("trojan://plain@example.com:443", "plain"),
        ];
        for (uri, expected) in trojan_cases {
            let node = parse_uri(uri).unwrap_or_else(|e| panic!("{uri} failed: {e:?}"));
            match node.protocol {
                Protocol::Trojan { password } => assert_eq!(password, expected, "uri: {uri}"),
                _ => panic!("expected Trojan protocol for {uri}"),
            }
        }

        let hy2_cases = [
            (
                "hy2://alice:s%40cret:123@example.com:443",
                "alice:s@cret:123",
            ),
            ("hysteria2://user:pass@example.com:443", "user:pass"),
            ("hy2://:onlypass@example.com:443", ":onlypass"),
        ];
        for (uri, expected) in hy2_cases {
            let node = parse_uri(uri).unwrap_or_else(|e| panic!("{uri} failed: {e:?}"));
            match node.protocol {
                Protocol::Hysteria2 { password } => assert_eq!(password, expected, "uri: {uri}"),
                _ => panic!("expected Hysteria2 protocol for {uri}"),
            }
        }
    }

    #[test]
    fn vmess_empty_scy_defaults_to_auto_and_renders_valid_config() {
        let make_vmess = |scy: Option<&str>| {
            let mut obj = serde_json::json!({
                "v": "2",
                "add": "198.51.100.10",
                "port": "443",
                "id": "11111111-2222-3333-4444-555555555555",
                "aid": "0",
                "net": "tcp",
                "tls": "tls"
            });
            if let Some(scy) = scy {
                obj["scy"] = serde_json::json!(scy);
            }
            format!("vmess://{}", STANDARD_NO_PAD.encode(obj.to_string()))
        };

        for scy in [None, Some("")] {
            let uri = make_vmess(scy);
            let node = parse_uri(&uri).expect("VMess URI with empty/missing scy must parse");
            match &node.protocol {
                Protocol::Vmess { cipher, .. } => assert_eq!(cipher.as_deref(), None),
                _ => panic!("expected VMess protocol"),
            }
            let rendered = crate::render(RenderRequest {
                listen_port: 10808,
                exit: node,
                front: None,
                local_auth: Some(Auth {
                    username: "fixture-user".into(),
                    password: "fixture-password".into(),
                }),
            })
            .expect("empty scy must default to auto and pass config validation");
            assert_eq!(rendered["outbounds"][1]["settings"]["security"], "auto");
        }

        let explicit = parse_uri(&make_vmess(Some("aes-128-gcm"))).unwrap();
        match &explicit.protocol {
            Protocol::Vmess { cipher, .. } => assert_eq!(cipher.as_deref(), Some("aes-128-gcm")),
            _ => panic!("expected VMess protocol"),
        }
        let rendered = crate::render(RenderRequest {
            listen_port: 10808,
            exit: explicit,
            front: None,
            local_auth: Some(Auth {
                username: "fixture-user".into(),
                password: "fixture-password".into(),
            }),
        })
        .unwrap();
        assert_eq!(
            rendered["outbounds"][1]["settings"]["security"],
            "aes-128-gcm"
        );

        let invalid = parse_uri(&make_vmess(Some("bogus"))).unwrap();
        assert!(
            crate::render(RenderRequest {
                listen_port: 10808,
                exit: invalid,
                front: None,
                local_auth: Some(Auth {
                    username: "fixture-user".into(),
                    password: "fixture-password".into(),
                }),
            })
            .is_err()
        );
    }

    #[test]
    fn vless_reality_fingerprint_passthrough_and_defaults() {
        let base = "vless://11111111-2222-3333-4444-555555555555@198.51.100.10:443?security=reality&sni=example.com&pbk=0123456789abcdef0123456789abcdef0123456789a&sid=abcd";
        let cases = [
            ("", "chrome"),
            ("&fp=", "chrome"),
            ("&fp=hellochrome_120", "hellochrome_120"),
            ("&fp=HelloChrome_120", "HelloChrome_120"),
            ("&fp=hellochrome%5F120", "hellochrome_120"),
            ("&fp=hellochrome_120&fp=", "chrome"),
            ("&fp=chrome&fp=hellochrome_120", "hellochrome_120"),
            ("&fp=bogus_fp_123", "bogus_fp_123"),
        ];

        for (query_suffix, expected_fp) in cases {
            let uri = format!("{base}{query_suffix}#node");
            let node = parse_uri(&uri).unwrap_or_else(|e| panic!("{uri} failed: {e:?}"));
            let rendered = crate::render(RenderRequest {
                listen_port: 10808,
                exit: node,
                front: None,
                local_auth: Some(Auth {
                    username: "fixture-user".into(),
                    password: "fixture-password".into(),
                }),
            })
            .unwrap_or_else(|e| panic!("{uri} render failed: {e:?}"));
            crate::config::validate(&rendered)
                .unwrap_or_else(|e| panic!("{uri} validate failed: {e:?}"));
            assert_eq!(
                rendered["outbounds"][1]["streamSettings"]["realitySettings"]["fingerprint"],
                expected_fp,
                "uri: {uri}"
            );
        }
    }
}
