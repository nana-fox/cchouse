use std::{fmt::Write as _, net::IpAddr};

use serde::Deserialize;
use serde_json::{Value, json};

use crate::{Error, Result, host_route};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RenderRequest {
    pub listen_port: u16,
    pub exit: Node,
    #[serde(default)]
    pub front: Option<Node>,
    /// Supply previously generated credentials for deterministic re-rendering.
    #[serde(default)]
    pub local_auth: Option<Auth>,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Auth {
    pub username: String,
    pub password: String,
}

impl Auth {
    pub fn random() -> Result<Self> {
        let mut bytes = [0; 48];
        getrandom::fill(&mut bytes).map_err(|_| Error::Entropy)?;
        fn encode(bytes: &[u8]) -> String {
            bytes
                .iter()
                .fold(String::with_capacity(bytes.len() * 2), |mut out, byte| {
                    write!(out, "{byte:02x}").expect("writing to a String");
                    out
                })
        }
        Ok(Self {
            username: encode(&bytes[..16]),
            password: encode(&bytes[16..]),
        })
    }

    pub(crate) fn check(&self) -> Result<()> {
        for field in [&self.username, &self.password] {
            if field.is_empty() || field.len() > 255 || field.contains('\0') {
                return Err(Error::Config("invalid proxy credentials"));
            }
        }
        Ok(())
    }
}

#[derive(Deserialize)]
pub struct Node {
    pub address: String,
    pub port: u16,
    /// Required for a named node to prevent host-side DNS. The name still supplies SNI.
    #[serde(default)]
    pub dial_ip: Option<IpAddr>,
    #[serde(flatten)]
    pub protocol: Protocol,
    #[serde(default)]
    pub transport: Transport,
    #[serde(default)]
    pub security: Security,
}

#[derive(Deserialize)]
#[serde(tag = "protocol", rename_all = "lowercase")]
pub enum Protocol {
    #[serde(alias = "socks")]
    Socks5 {
        #[serde(default)]
        auth: Option<Auth>,
    },
    Http {
        #[serde(default)]
        auth: Option<Auth>,
    },
    Vless {
        id: String,
        #[serde(default)]
        flow: Option<String>,
    },
    Vmess {
        id: String,
        #[serde(default)]
        cipher: Option<String>,
    },
    Trojan {
        password: String,
    },
    #[serde(alias = "ss")]
    Shadowsocks {
        method: String,
        password: String,
    },
    #[serde(alias = "hy2", alias = "hysteria")]
    Hysteria2 {
        password: String,
    },
}

#[derive(Default, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Transport {
    #[default]
    Raw,
    #[serde(alias = "ws")]
    Websocket {
        path: String,
        #[serde(default)]
        host: Option<String>,
    },
    Grpc {
        service_name: String,
    },
    #[serde(alias = "httpupgrade")]
    HttpUpgrade {
        path: String,
        #[serde(default)]
        host: Option<String>,
    },
    Xhttp {
        path: String,
        #[serde(default)]
        host: Option<String>,
        #[serde(default)]
        mode: Option<String>,
    },
}

#[derive(Default, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase", deny_unknown_fields)]
pub enum Security {
    #[default]
    None,
    Tls {
        #[serde(default)]
        server_name: Option<String>,
        #[serde(default)]
        alpn: Vec<String>,
        #[serde(default)]
        fingerprint: Option<String>,
    },
    Reality {
        server_name: String,
        public_key: String,
        #[serde(default)]
        short_id: String,
        #[serde(default)]
        fingerprint: Option<String>,
        #[serde(default)]
        spider_x: Option<String>,
    },
}

pub fn render(request: RenderRequest) -> Result<Value> {
    render_with_first_hop(request, host_route::first_hop_interface)
}

fn render_with_first_hop(
    mut request: RenderRequest,
    first_hop_interface: impl Fn(IpAddr) -> Result<Option<String>>,
) -> Result<Value> {
    let auth = match request.local_auth.take() {
        Some(auth) => auth,
        None => Auth::random()?,
    };
    auth.check()?;
    if request.listen_port == 0 {
        return Err(Error::Config("listen port must be nonzero"));
    }
    let mut outbounds = vec![json!({"tag": "reject", "protocol": "blackhole"})];
    if matches!(request.exit.protocol, Protocol::Hysteria2 { .. })
        && request
            .front
            .as_ref()
            .is_some_and(|node| matches!(node.protocol, Protocol::Http { .. }))
    {
        return Err(Error::Config(
            "a Hysteria2 exit requires a UDP-capable front",
        ));
    }
    outbounds.push(outbound(
        "exit",
        request.exit,
        request.front.is_some(),
        &first_hop_interface,
    )?);
    if let Some(front) = request.front {
        outbounds.push(outbound("front", front, false, &first_hop_interface)?);
    }
    let config = json!({
        "log": log(),
        "inbounds": [{
            "tag": "socks-in", "listen": "127.0.0.1", "port": request.listen_port, "protocol": "socks",
            "settings": {
                "auth": "password", "udp": false,
                "accounts": [{"user": auth.username, "pass": auth.password}],
            },
        }],
        "outbounds": outbounds,
        "routing": routing(),
    });
    validate(&config)?;
    Ok(config)
}

fn log() -> Value {
    // Supervisors must reduce Xray's stderr/stdout to fixed diagnostic categories.
    json!({"access": "none", "loglevel": "warning"})
}

fn routing() -> Value {
    json!({
        "domainStrategy": "AsIs",
        "rules": [{
            "type": "field", "network": "tcp",
            "inboundTag": ["socks-in"], "outboundTag": "exit",
        }],
    })
}

fn outbound(
    tag: &str,
    node: Node,
    chained: bool,
    first_hop_interface: &impl Fn(IpAddr) -> Result<Option<String>>,
) -> Result<Value> {
    let (address, pinned_domain) = match (node.address.parse::<IpAddr>(), node.dial_ip) {
        (Ok(ip), None) if valid_ip(ip) => (ip.to_string(), None),
        (Ok(ip), Some(bootstrap)) if ip == bootstrap && valid_ip(ip) => (ip.to_string(), None),
        (Err(_), Some(bootstrap)) if valid_dns_name(&node.address) && valid_ip(bootstrap) => {
            (bootstrap.to_string(), Some(node.address.as_str()))
        }
        // A named exit is passed to the front outbound and resolved there.
        (Err(_), None) if chained && valid_dns_name(&node.address) => (node.address.clone(), None),
        _ => {
            return Err(Error::Config(
                "invalid node endpoint or missing first-hop dial_ip",
            ));
        }
    };
    if node.port == 0 {
        return Err(Error::Config("invalid node endpoint"));
    }
    let mut stream = transport_settings(node.transport, pinned_domain)?;
    let mut settings = json!({"address": address, "port": node.port});
    let protocol = match node.protocol {
        Protocol::Socks5 { auth } => {
            add_credentials(&mut settings, auth)?;
            "socks"
        }
        Protocol::Http { auth } => {
            add_credentials(&mut settings, auth)?;
            "http"
        }
        Protocol::Vless { id, flow } => {
            validate_secret(&id)?;
            settings["id"] = json!(id);
            settings["encryption"] = json!("none");
            if let Some(flow) = flow {
                if !supports_vless_flow(&flow) {
                    return Err(Error::Config("unsupported VLESS flow"));
                }
                settings["flow"] = json!(flow);
            }
            "vless"
        }
        Protocol::Vmess { id, cipher } => {
            validate_secret(&id)?;
            settings["id"] = json!(id);
            settings["security"] = json!(cipher.as_deref().unwrap_or("auto"));
            "vmess"
        }
        Protocol::Trojan { password } => {
            validate_secret(&password)?;
            settings["password"] = json!(password);
            "trojan"
        }
        Protocol::Shadowsocks { method, password } => {
            validate_secret(&password)?;
            validate_secret(&method)?;
            settings["method"] = json!(method);
            settings["password"] = json!(password);
            "shadowsocks"
        }
        Protocol::Hysteria2 { password } => {
            validate_secret(&password)?;
            if stream["network"] != "raw" || matches!(node.security, Security::Reality { .. }) {
                return Err(Error::Config("Hysteria2 uses its native transport and TLS"));
            }
            stream = json!({"network": "hysteria", "hysteriaSettings": {"version": 2, "auth": password}});
            settings["version"] = json!(2);
            "hysteria"
        }
    };
    let security = match (protocol, node.security) {
        ("hysteria" | "trojan", Security::None) => Security::Tls {
            server_name: None,
            alpn: if protocol == "hysteria" {
                vec!["h3".into()]
            } else {
                Vec::new()
            },
            fingerprint: None,
        },
        (
            "hysteria",
            Security::Tls {
                server_name,
                mut alpn,
                fingerprint,
            },
        ) => {
            if alpn.is_empty() {
                alpn.push("h3".into());
            }
            if !alpn.iter().any(|entry| entry == "h3") {
                return Err(Error::Config("Hysteria2 requires HTTP/3 ALPN"));
            }
            Security::Tls {
                server_name,
                alpn,
                fingerprint,
            }
        }
        (_, security) => security,
    };
    add_security(&mut stream, security, &node.address)?;
    if chained {
        stream["sockopt"] = json!({"dialerProxy": "front"});
    } else if let Ok(ip) = address.parse()
        && let Some(interface) = first_hop_interface(ip)?
    {
        // Xray's Hysteria2 UDP socket can be dual-stack with only one family bound.
        if !supports_interface_binding(protocol) {
            return Err(Error::FirstHopBinding);
        }
        stream["sockopt"] = json!({"interface": interface});
    }
    Ok(json!({
        "tag": tag, "protocol": protocol, "settings": settings, "streamSettings": stream
    }))
}

fn supports_vless_flow(flow: &str) -> bool {
    matches!(flow, "xtls-rprx-vision" | "xtls-rprx-vision-udp443")
}

fn supports_interface_binding(protocol: &str) -> bool {
    matches!(
        protocol,
        "socks" | "http" | "vless" | "vmess" | "trojan" | "shadowsocks"
    )
}

fn transport_settings(transport: Transport, default_host: Option<&str>) -> Result<Value> {
    let settings = match transport {
        Transport::Raw => json!({"network": "raw"}),
        Transport::Websocket { path, host } => {
            json!({"network": "ws", "wsSettings": web_settings(path, host, default_host)?})
        }
        Transport::Grpc { service_name } => {
            validate_secret(&service_name)?;
            json!({"network": "grpc", "grpcSettings": {"serviceName": service_name}})
        }
        Transport::HttpUpgrade { path, host } => {
            json!({"network": "httpupgrade", "httpupgradeSettings": web_settings(path, host, default_host)?})
        }
        Transport::Xhttp { path, host, mode } => {
            let mut settings = web_settings(path, host, default_host)?;
            let mode = mode.as_deref().unwrap_or("auto");
            if !matches!(mode, "auto" | "packet-up" | "stream-up" | "stream-one") {
                return Err(Error::Config("invalid XHTTP mode"));
            }
            settings["mode"] = json!(mode);
            json!({"network":"xhttp","xhttpSettings":settings})
        }
    };
    Ok(settings)
}

fn web_settings(path: String, host: Option<String>, default_host: Option<&str>) -> Result<Value> {
    if !path.starts_with('/') || path.len() > 2048 || path.chars().any(char::is_control) {
        return Err(Error::Config("invalid transport path"));
    }
    let mut settings = json!({"path": path});
    if let Some(host) = host.as_deref().or(default_host) {
        if !valid_dns_name(host) {
            return Err(Error::Config("invalid transport host"));
        }
        settings["host"] = json!(host);
    }
    Ok(settings)
}

fn add_security(stream: &mut Value, security: Security, node_name: &str) -> Result<()> {
    match security {
        Security::None => {}
        Security::Tls {
            server_name,
            alpn,
            fingerprint,
        } => {
            let name = server_name.as_deref().unwrap_or(node_name);
            if !(valid_dns_name(name) || name.parse::<IpAddr>().is_ok())
                || alpn
                    .iter()
                    .any(|entry| !matches!(entry.as_str(), "h2" | "h3" | "http/1.1"))
            {
                return Err(Error::Config("invalid TLS settings"));
            }
            stream["security"] = json!("tls");
            stream["tlsSettings"] = json!({"serverName": name});
            if !alpn.is_empty() {
                stream["tlsSettings"]["alpn"] = json!(alpn);
            }
            if let Some(fp) = fingerprint {
                stream["tlsSettings"]["fingerprint"] = json!(fp);
            }
        }
        Security::Reality {
            server_name,
            public_key,
            short_id,
            fingerprint,
            spider_x,
        } => {
            if !valid_dns_name(&server_name)
                || public_key.len() != 43
                || !public_key
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
                || short_id.len() > 16
                || short_id.len() % 2 != 0
                || !short_id.bytes().all(|b| b.is_ascii_hexdigit())
            {
                return Err(Error::Config("invalid REALITY settings"));
            }
            stream["security"] = json!("reality");
            stream["realitySettings"] = json!({
                "serverName": server_name, "password": public_key, "shortId": short_id,
                "fingerprint": fingerprint.as_deref().unwrap_or("chrome"),
                "spiderX": spider_x.as_deref().unwrap_or("/"),
            });
        }
    }
    Ok(())
}

fn add_credentials(settings: &mut Value, auth: Option<Auth>) -> Result<()> {
    if let Some(auth) = auth {
        auth.check()?;
        settings["user"] = json!(auth.username);
        settings["pass"] = json!(auth.password);
    }
    Ok(())
}

fn valid_ip(address: IpAddr) -> bool {
    !address.is_unspecified()
        && !address.is_multicast()
        && !matches!(address, IpAddr::V4(ip) if ip.is_broadcast())
}

pub(crate) fn valid_dns_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 253
        && name.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && label.as_bytes()[0].is_ascii_alphanumeric()
                && label.as_bytes()[label.len() - 1].is_ascii_alphanumeric()
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

fn validate_secret(secret: &str) -> Result<()> {
    if secret.is_empty() || secret.len() > 4096 || secret.contains('\0') {
        return Err(Error::Config("invalid node parameters"));
    }
    Ok(())
}

/// Validate the restricted schema rendered by this crate. Other Xray facilities can
/// create listeners or choose alternate dialers and are outside this allowlist.
pub fn validate(config: &Value) -> Result<()> {
    fields(config, &["log", "inbounds", "outbounds", "routing"])?;
    if config["log"] != log() || config["routing"] != routing() {
        return Err(Error::Config("unsupported Xray routing or log policy"));
    }
    let inbounds = config["inbounds"]
        .as_array()
        .ok_or(Error::Config("missing inbounds"))?;
    let [inbound] = inbounds.as_slice() else {
        return Err(Error::Config("expected one SOCKS5 inbound"));
    };
    fields(inbound, &["tag", "listen", "port", "protocol", "settings"])?;
    if inbound["listen"] != "127.0.0.1"
        || inbound["tag"] != "socks-in"
        || inbound["protocol"] != "socks"
        || !valid_port(&inbound["port"])
    {
        return Err(Error::Config(
            "SOCKS5 inbound must listen on numeric IPv4 loopback",
        ));
    }
    let auth = &inbound["settings"];
    fields(auth, &["auth", "udp", "accounts"])?;
    if auth["auth"] != "password" || auth["udp"] != false {
        return Err(Error::Config(
            "SOCKS5 inbound must use password auth with UDP disabled",
        ));
    }
    let accounts = auth["accounts"]
        .as_array()
        .ok_or(Error::Config("missing inbound auth"))?;
    let [account] = accounts.as_slice() else {
        return Err(Error::Config("expected one inbound credential pair"));
    };
    fields(account, &["user", "pass"])?;
    validate_auth(account, true)?;

    let outbounds = config["outbounds"]
        .as_array()
        .ok_or(Error::Config("missing outbounds"))?;
    let (exit, front) = match outbounds.as_slice() {
        [first, exit] if first == &json!({"tag":"reject","protocol":"blackhole"}) => (exit, None),
        [first, exit, front] if first == &json!({"tag":"reject","protocol":"blackhole"}) => {
            (exit, Some(front))
        }
        _ => {
            return Err(Error::Config(
                "expected a reject default and one or two nodes",
            ));
        }
    };
    validate_outbound(exit, "exit", front.is_some())?;
    if let Some(front) = front {
        validate_outbound(front, "front", false)?;
        if exit["protocol"] == "hysteria" && front["protocol"] == "http" {
            return Err(Error::Config(
                "a Hysteria2 exit requires a UDP-capable front",
            ));
        }
    }
    Ok(())
}

fn fields(value: &Value, allowed: &[&str]) -> Result<()> {
    if !value
        .as_object()
        .is_some_and(|obj| obj.keys().all(|key| allowed.contains(&key.as_str())))
    {
        return Err(Error::Config("configuration contains unsupported fields"));
    }
    Ok(())
}

fn valid_port(value: &Value) -> bool {
    value
        .as_u64()
        .is_some_and(|port| (1..=65535).contains(&port))
}

fn validate_auth(settings: &Value, required: bool) -> Result<()> {
    match (settings.get("user"), settings.get("pass")) {
        (None, None) if !required => Ok(()),
        (Some(Value::String(user)), Some(Value::String(pass))) => Auth {
            username: user.clone(),
            password: pass.clone(),
        }
        .check(),
        _ => Err(Error::Config("invalid auth settings")),
    }
}

fn validate_outbound(node: &Value, tag: &str, chained: bool) -> Result<()> {
    fields(node, &["tag", "protocol", "settings", "streamSettings"])?;
    if node["tag"] != tag {
        return Err(Error::Config("unexpected outbound tag"));
    }
    let settings = &node["settings"];
    let stream = &node["streamSettings"];
    if !valid_port(&settings["port"])
        || !settings["address"].as_str().is_some_and(|address| {
            address
                .parse()
                .map_or_else(|_| chained && valid_dns_name(address), valid_ip)
        })
    {
        return Err(Error::Config("invalid outbound endpoint"));
    }
    let protocol = node["protocol"].as_str().unwrap_or_default();
    match protocol {
        "socks" | "http" => {
            fields(settings, &["address", "port", "user", "pass"])?;
            validate_auth(settings, false)?;
        }
        "vless" => {
            fields(settings, &["address", "port", "id", "encryption", "flow"])?;
            if settings["encryption"] != "none"
                || settings
                    .get("flow")
                    .is_some_and(|flow| !supports_vless_flow(flow.as_str().unwrap_or_default()))
            {
                return Err(Error::Config("invalid VLESS settings"));
            }
            validate_secret(settings["id"].as_str().unwrap_or_default())?;
        }
        "vmess" => {
            fields(settings, &["address", "port", "id", "security"])?;
            if !matches!(
                settings["security"].as_str(),
                Some("auto" | "aes-128-gcm" | "chacha20-poly1305" | "none" | "zero")
            ) {
                return Err(Error::Config("invalid VMess security"));
            }
            validate_secret(settings["id"].as_str().unwrap_or_default())?;
        }
        "trojan" => {
            fields(settings, &["address", "port", "password"])?;
            validate_secret(settings["password"].as_str().unwrap_or_default())?;
        }
        "shadowsocks" => {
            fields(settings, &["address", "port", "method", "password"])?;
            validate_secret(settings["method"].as_str().unwrap_or_default())?;
            validate_secret(settings["password"].as_str().unwrap_or_default())?;
        }
        "hysteria" => {
            fields(settings, &["address", "port", "version"])?;
            if settings["version"] != 2
                || stream["network"] != "hysteria"
                || stream["security"] != "tls"
            {
                return Err(Error::Config("invalid Hysteria2 transport"));
            }
        }
        _ => return Err(Error::Config("unsupported proxy outbound protocol")),
    }
    validate_stream(stream, chained, protocol, settings)
}

fn validate_stream(stream: &Value, chained: bool, protocol: &str, settings: &Value) -> Result<()> {
    let mut allowed = vec!["network"];
    if chained {
        allowed.push("sockopt");
        if stream["sockopt"] != json!({"dialerProxy": "front"}) {
            return Err(Error::Config("exit must use the configured front"));
        }
    } else if let Some(sockopt) = stream.get("sockopt") {
        allowed.push("sockopt");
        fields(sockopt, &["interface"])?;
        if !supports_interface_binding(protocol)
            || settings["address"]
                .as_str()
                .and_then(|address| address.parse().ok())
                .is_none_or(cch_gateway::is_reserved_ipv4)
            || !sockopt["interface"]
                .as_str()
                .is_some_and(host_route::is_ethernet_interface)
        {
            return Err(Error::Config("unsupported first-hop interface binding"));
        }
    }
    match stream["network"].as_str().unwrap_or_default() {
        "raw" => {}
        "ws" => {
            allowed.push("wsSettings");
            fields(&stream["wsSettings"], &["path", "host"])?;
        }
        "grpc" => {
            allowed.push("grpcSettings");
            fields(&stream["grpcSettings"], &["serviceName"])?;
        }
        "httpupgrade" => {
            allowed.push("httpupgradeSettings");
            fields(&stream["httpupgradeSettings"], &["path", "host"])?;
        }
        "xhttp" => {
            allowed.push("xhttpSettings");
            fields(&stream["xhttpSettings"], &["path", "host", "mode"])?;
        }
        "hysteria" if protocol == "hysteria" => {
            allowed.push("hysteriaSettings");
            let settings = &stream["hysteriaSettings"];
            fields(settings, &["version", "auth"])?;
            if settings["version"] != 2 {
                return Err(Error::Config("invalid Hysteria transport version"));
            }
            validate_secret(settings["auth"].as_str().unwrap_or_default())?;
        }
        _ => return Err(Error::Config("unsupported proxy transport")),
    }
    if let Some(security) = stream.get("security") {
        allowed.push("security");
        match security.as_str().unwrap_or_default() {
            "tls" => {
                allowed.push("tlsSettings");
                fields(
                    &stream["tlsSettings"],
                    &["serverName", "alpn", "fingerprint"],
                )?;
            }
            "reality" => {
                allowed.push("realitySettings");
                fields(
                    &stream["realitySettings"],
                    &[
                        "serverName",
                        "password",
                        "shortId",
                        "fingerprint",
                        "spiderX",
                    ],
                )?;
            }
            _ => return Err(Error::Config("unsupported transport security")),
        }
    }
    fields(stream, &allowed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn render_json(val: Value) -> Result<Value> {
        render(serde_json::from_value(val).unwrap())
    }

    fn node() -> Value {
        json!({"address": "198.51.100.10", "port": 1080, "protocol": "socks5"})
    }

    fn request() -> Value {
        json!({"listen_port": 10808, "exit": node(), "local_auth": {
            "username": "fixture-user", "password": "fixture-password"
        }})
    }

    fn vless_request() -> Value {
        let mut req = request();
        req["exit"]["protocol"] = json!("vless");
        req["exit"]["id"] = json!("11111111-2222-3333-4444-555555555555");
        req
    }

    #[test]
    fn renders_only_supported_vless_flows() {
        let mut req = vless_request();
        for flow in ["xtls-rprx-vision", "xtls-rprx-vision-udp443"] {
            req["exit"]["flow"] = json!(flow);
            let config = render_json(req.clone()).unwrap();
            assert_eq!(config["outbounds"][1]["settings"]["flow"], flow);
        }
        req["exit"]["flow"] = json!("xtls-rprx-vision-udp444");
        assert!(matches!(
            render_json(req),
            Err(Error::Config("unsupported VLESS flow"))
        ));
    }

    #[test]
    fn validates_only_supported_vless_flows() {
        let mut config = render_json(vless_request()).unwrap();
        for flow in ["xtls-rprx-vision", "xtls-rprx-vision-udp443"] {
            config["outbounds"][1]["settings"]["flow"] = json!(flow);
            validate(&config).unwrap();
        }
        for flow in [
            json!("xtls-rprx-vision-udp444"),
            json!(""),
            json!(null),
            json!(443),
        ] {
            config["outbounds"][1]["settings"]["flow"] = flow;
            assert!(validate(&config).is_err());
        }
    }

    #[test]
    fn renders_ipv6_first_hop_only_with_a_safe_route() {
        let mut val = request();
        val["exit"]["address"] = json!("2001:4860:4860::8844");
        let result = render_with_first_hop(serde_json::from_value(val.clone()).unwrap(), |_| {
            Err(Error::FirstHopBinding)
        });
        assert!(
            matches!(result, Err(Error::FirstHopBinding)),
            "IPv6 route error was skipped"
        );
        let ordinary =
            render_with_first_hop(serde_json::from_value(val).unwrap(), |_| Ok(None)).unwrap();
        assert!(
            ordinary["outbounds"][1]["streamSettings"]
                .get("sockopt")
                .is_none()
        );
    }

    #[test]
    fn rejects_hysteria_first_hop_when_route_requires_a_binding() {
        let mut val = request();
        val["exit"] = json!({
            "address": "8.8.8.8", "port": 443, "protocol": "hysteria2", "password": "synthetic"
        });
        for chained in [false, true] {
            let mut val = val.clone();
            if chained {
                val["front"] = val["exit"].clone();
                val["exit"] = node();
            }
            let result =
                render_with_first_hop(serde_json::from_value(val.clone()).unwrap(), |_| {
                    Ok(Some("en7".into()))
                });
            assert!(
                matches!(result, Err(Error::FirstHopBinding)),
                "Hysteria2 route was skipped"
            );
            let ordinary =
                render_with_first_hop(serde_json::from_value(val).unwrap(), |_| Ok(None)).unwrap();
            assert!(
                ordinary["outbounds"][if chained { 2 } else { 1 }]["streamSettings"]
                    .get("sockopt")
                    .is_none()
            );
        }
    }

    #[test]
    fn stable_with_supplied_auth_and_random_without_it() {
        let first = render_json(request()).unwrap();
        assert_eq!(first, render_json(request()).unwrap());
        assert_eq!(
            first["inbounds"][0]["settings"]["accounts"][0]["user"],
            "fixture-user"
        );
        let mut no_auth = request();
        no_auth.as_object_mut().unwrap().remove("local_auth");
        let a = render_json(no_auth.clone()).unwrap();
        let b = render_json(no_auth).unwrap();
        let first_account = &a["inbounds"][0]["settings"]["accounts"][0];
        let second_account = &b["inbounds"][0]["settings"]["accounts"][0];
        assert_ne!(first_account, second_account);
        assert_eq!(first_account["user"].as_str().unwrap().len(), 32);
        assert_eq!(second_account["pass"].as_str().unwrap().len(), 64);
    }

    #[test]
    fn rejects_all_direct_routes_and_other_listeners() {
        let config = render_json(request()).unwrap();
        for method in ["freedom", "direct", "DIRECT", "dns", "loopback"] {
            let mut invalid = config.clone();
            invalid["outbounds"][1]["protocol"] = json!(method);
            assert!(validate(&invalid).is_err());
        }
        for listen in ["0.0.0.0", "127.0.0.1:99", "::", "192.168.10.1", "localhost"] {
            let mut invalid = config.clone();
            invalid["inbounds"][0]["listen"] = json!(listen);
            assert!(validate(&invalid).is_err());
        }
        let mut direct = config.clone();
        direct["api"] = json!({"listen": "0.0.0.0:9000"});
        assert!(validate(&direct).is_err());
        direct = config.clone();
        direct["outbounds"][1]["streamSettings"]["sockopt"] = json!({"dialerProxy": "missing"});
        assert!(validate(&direct).is_err());
        direct = config.clone();
        direct["inbounds"][0]["settings"]["udp"] = json!(true);
        assert!(validate(&direct).is_err());
    }

    #[test]
    fn checks_bootstrap_and_dialer_proxy_without_downgrade() {
        let mut request = request();
        request["exit"]["address"] = json!("exit.example.invalid");
        assert!(render_json(request.clone()).is_err());
        request["front"] = node();
        let config = render_json(request.clone()).unwrap();
        assert_eq!(
            config["outbounds"][1]["settings"]["address"],
            "exit.example.invalid"
        );
        assert_eq!(
            config["outbounds"][1]["streamSettings"]["sockopt"]["dialerProxy"],
            "front"
        );
        request["front"]["address"] = json!("front.example.invalid");
        assert!(render_json(request.clone()).is_err());
        request["front"]["dial_ip"] = json!("198.51.100.11");
        let mut config = render_json(request).unwrap();
        assert_eq!(
            config["outbounds"][2]["settings"]["address"],
            "198.51.100.11"
        );
        config["outbounds"][1]["streamSettings"]
            .as_object_mut()
            .unwrap()
            .remove("sockopt");
        assert!(validate(&config).is_err());
    }

    #[test]
    fn pinned_domain_defaults_web_transport_host_without_overwriting_explicit_host() {
        for (transport_type, settings_key) in [
            ("ws", "wsSettings"),
            ("httpupgrade", "httpupgradeSettings"),
            ("xhttp", "xhttpSettings"),
        ] {
            for security in [json!({"type": "none"}), json!({"type": "tls"})] {
                let mut req = request();
                req["exit"] = json!({
                    "address": "ws.example.invalid",
                    "port": 443,
                    "dial_ip": "198.51.100.10",
                    "protocol": "vless",
                    "id": "11111111-2222-3333-4444-555555555555",
                    "transport": {"type": transport_type, "path": "/ray"},
                    "security": security,
                });
                let rendered =
                    render_with_first_hop(serde_json::from_value(req.clone()).unwrap(), |_| {
                        Ok(None)
                    })
                    .expect("pinned domain web transport renders cleanly");
                assert_eq!(
                    rendered["outbounds"][1]["settings"]["address"],
                    "198.51.100.10"
                );
                assert_eq!(
                    rendered["outbounds"][1]["streamSettings"][settings_key]["host"],
                    "ws.example.invalid",
                    "{transport_type} without explicit host must default to node.address"
                );

                // Explicit host must never be overwritten by node.address.
                req["exit"]["transport"]["host"] = json!("cdn.example.invalid");
                let explicit =
                    render_with_first_hop(serde_json::from_value(req).unwrap(), |_| Ok(None))
                        .unwrap();
                assert_eq!(
                    explicit["outbounds"][1]["streamSettings"][settings_key]["host"],
                    "cdn.example.invalid"
                );
            }
        }

        // IP-based nodes (with or without matching dial_ip) must not inject an IP as Host.
        for dial_ip in [Value::Null, json!("198.51.100.10")] {
            let mut req = request();
            req["exit"] = json!({
                "address": "198.51.100.10",
                "port": 80,
                "protocol": "vless",
                "id": "11111111-2222-3333-4444-555555555555",
                "transport": {"type": "ws", "path": "/ray"},
                "security": {"type": "none"},
            });
            if !dial_ip.is_null() {
                req["exit"]["dial_ip"] = dial_ip;
            }
            let rendered =
                render_with_first_hop(serde_json::from_value(req).unwrap(), |_| Ok(None)).unwrap();
            assert!(
                rendered["outbounds"][1]["streamSettings"]["wsSettings"]
                    .get("host")
                    .is_none()
            );
        }

        // Chained domain exit without dial_ip already keeps domain in settings.address.
        let mut chained = request();
        chained["front"] = node();
        chained["exit"] = json!({
            "address": "ws.example.invalid",
            "port": 80,
            "protocol": "vless",
            "id": "11111111-2222-3333-4444-555555555555",
            "transport": {"type": "ws", "path": "/ray"},
            "security": {"type": "none"},
        });
        let rendered =
            render_with_first_hop(serde_json::from_value(chained).unwrap(), |_| Ok(None)).unwrap();
        assert_eq!(
            rendered["outbounds"][1]["settings"]["address"],
            "ws.example.invalid"
        );
        assert!(
            rendered["outbounds"][1]["streamSettings"]["wsSettings"]
                .get("host")
                .is_none()
        );

        // End-to-end URI -> Xray JSON verification for non-TLS WS with dial_ip.
        let uri_node = crate::parse_uri(
            "vless://11111111-2222-3333-4444-555555555555@ws.example.invalid:80?type=ws&path=/ray&dial_ip=198.51.100.10",
        )
        .unwrap();
        let rendered = render_with_first_hop(
            RenderRequest {
                listen_port: 10808,
                exit: uri_node,
                front: None,
                local_auth: Some(Auth {
                    username: "fixture-user".into(),
                    password: "fixture-password".into(),
                }),
            },
            |_| Ok(None),
        )
        .unwrap();
        assert_eq!(
            rendered["outbounds"][1]["settings"]["address"],
            "198.51.100.10"
        );
        assert_eq!(
            rendered["outbounds"][1]["streamSettings"]["wsSettings"]["host"],
            "ws.example.invalid"
        );
    }
}
