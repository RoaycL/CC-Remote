use hbb_common::{
    anyhow::{anyhow, bail, Context},
    bytes::Bytes,
    config::{Config, LocalConfig, RENDEZVOUS_PORT},
    protobuf::Message,
    rendezvous_proto::{rendezvous_message::Union, AccountGateResponse, RendezvousMessage},
    sodiumoxide::{
        self,
        crypto::{auth, box_, sealedbox, sign},
    },
    try_into_v4, ResultType, Stream, TargetAddr,
};

const DOMAIN: &[u8] = b"mydesk-hbbs-account-v1";
const MAX_TOKEN: usize = 4096;
const CHALLENGE_REQUEST: &[u8] = &[0; 160];
const SIGNED_OUT: &[u8] = &[1; 160];
pub const LOGIN_REQUIRED: &str = "mydesk-login-required";
pub const UNAVAILABLE: &str = "mydesk-account-service-unavailable";

pub fn is_udp_server_reply(expected: &TargetAddr<'_>, source: &TargetAddr<'_>) -> bool {
    let normalize = |addr| {
        let addr = try_into_v4(addr);
        (addr.ip(), addr.port())
    };
    matches!(
        (expected, source),
        (TargetAddr::Ip(expected), TargetAddr::Ip(source))
            if normalize(*expected) == normalize(*source)
    )
}

pub fn matches_endpoint(configured: &str, host: &str) -> bool {
    use std::net::SocketAddr;

    fn with_port(host: &str) -> String {
        if host.starts_with('[') && host.ends_with(']') {
            return format!("{host}:{RENDEZVOUS_PORT}");
        }
        crate::check_port(host, RENDEZVOUS_PORT)
    }

    if configured.is_empty() || host.is_empty() {
        return false;
    }
    let (configured, host) = (with_port(configured), with_port(host));
    if let (Ok(configured), Ok(host)) =
        (configured.parse::<SocketAddr>(), host.parse::<SocketAddr>())
    {
        return configured == host;
    }
    let (Some((name, port)), Some((host, host_port))) =
        (configured.rsplit_once(':'), host.rsplit_once(':'))
    else {
        return false;
    };
    name.trim_end_matches('.')
        .eq_ignore_ascii_case(host.trim_end_matches('.'))
        && port
            .parse::<u16>()
            .ok()
            .zip(host_port.parse::<u16>().ok())
            .is_some_and(|(a, b)| a == b)
}

fn issuer_matches(actual: &str, expected: &str) -> bool {
    let (Ok(actual), Ok(expected)) = (url::Url::parse(actual), url::Url::parse(expected)) else {
        return false;
    };
    actual.origin() == expected.origin()
        && actual.path().trim_end_matches('/') == expected.path().trim_end_matches('/')
        && actual.query().is_none()
        && actual.fragment().is_none()
        && actual.username().is_empty()
        && actual.password().is_none()
}

pub fn configured(host: &str) -> bool {
    !option_env!("MYDESK_API_SERVER")
        .unwrap_or_default()
        .is_empty()
        && matches_endpoint(built_in_server(), host)
}

pub fn built_in_server() -> &'static str {
    option_env!("MYDESK_RENDEZVOUS_SERVER").unwrap_or_default()
}

pub fn public_key() -> Option<sign::PublicKey> {
    option_env!("MYDESK_RS_PUB_KEY").and_then(crate::common::get_rs_pk)
}

pub fn rendezvous_key(host: &str, key: String) -> String {
    if matches_endpoint(built_in_server(), host) {
        if let Some(pinned) = option_env!("MYDESK_RS_PUB_KEY").filter(|key| !key.is_empty()) {
            return pinned.to_owned();
        }
    }
    key
}

pub(crate) fn token() -> String {
    use base::config::keys::{OPTION_API_SERVER, OPTION_CUSTOM_RENDEZVOUS_SERVER};

    let Some(issuer) = option_env!("MYDESK_API_SERVER").filter(|value| !value.is_empty()) else {
        return String::new();
    };
    let api = if crate::is_server() {
        crate::get_api_server(
            Config::get_option(OPTION_API_SERVER),
            Config::get_option(OPTION_CUSTOM_RENDEZVOUS_SERVER),
        )
    } else {
        crate::ui_interface::get_api_server()
    };
    if !issuer_matches(&api, issuer) {
        return String::new();
    }
    #[cfg(windows)]
    if crate::is_server() && crate::platform::is_root() {
        return crate::platform::account_token_for_server_session().unwrap_or_default();
    }
    // The UI and the rendezvous mediator can be separate processes.
    LocalConfig::get_option_from_file("access_token")
}

pub fn logged_in() -> bool {
    let token = token();
    #[cfg(feature = "flutter")]
    if registration_error(&Config::get_rendezvous_server(), &token) == LOGIN_REQUIRED {
        return false;
    }
    !token.is_empty()
}

fn proof_field(msg: &mut RendezvousMessage) -> Option<&mut Bytes> {
    match msg.union.as_mut()? {
        Union::RegisterPeer(m) => Some(&mut m.account_proof),
        Union::RegisterPk(m) => Some(&mut m.account_proof),
        Union::PunchHoleRequest(m) => Some(&mut m.account_proof),
        Union::RequestRelay(m) => Some(&mut m.account_proof),
        _ => None,
    }
}

pub fn prepare(msg: &mut RendezvousMessage, host: &str, challenge: &[u8]) -> ResultType<()> {
    if !configured(host) {
        return Ok(());
    }
    let token = token();
    let field = proof_field(msg).context("Invalid MyDesk hbbs account request")?;
    *field = Bytes::new();
    if token.is_empty() || token.len() > MAX_TOKEN {
        if challenge.is_empty() {
            *field = Bytes::from_static(SIGNED_OUT);
            return Ok(());
        }
        return Err(crate::md_relay::RelayFailure::LoginRequired.into());
    }
    if challenge.is_empty() {
        *field = Bytes::from_static(CHALLENGE_REQUEST);
        return Ok(());
    }
    let key = public_key().context("Missing pinned MyDesk hbbs public key")?;
    *msg = seal_request(msg, challenge, &key, &token)?;
    Ok(())
}

fn seal_request(
    msg: &RendezvousMessage,
    challenge: &[u8],
    key: &sign::PublicKey,
    token: &str,
) -> ResultType<RendezvousMessage> {
    seal_request_for_domain(msg, challenge, key, token, DOMAIN)
}

fn seal_request_for_domain(
    msg: &RendezvousMessage,
    challenge: &[u8],
    key: &sign::PublicKey,
    token: &str,
    domain: &[u8],
) -> ResultType<RendezvousMessage> {
    let assertion = sign::verify(challenge, key)
        .map_err(|_| anyhow!("Invalid MyDesk hbbs challenge signature"))?;
    let assertion = assertion
        .strip_prefix(domain)
        .context("Invalid MyDesk hbbs challenge domain")?;
    if assertion.len() != box_::PUBLICKEYBYTES + auth::TAGBYTES {
        bail!("Invalid MyDesk hbbs challenge length");
    }
    let (key, cookie) = assertion.split_at(box_::PUBLICKEYBYTES);
    let key = box_::PublicKey::from_slice(key).context("Invalid MyDesk hbbs challenge key")?;

    let mut inner = msg.clone();
    *proof_field(&mut inner).context("Invalid MyDesk hbbs account request")? = Bytes::new();
    match inner.union.as_mut() {
        Some(Union::RegisterPeer(reg)) => {
            reg.same_account_registration = crate::md_same_account::registration_binding(token);
            reg.same_account_https_supported = true;
        }
        Some(Union::RegisterPk(reg)) => {
            reg.same_account_registration = crate::md_same_account::registration_binding(token);
            reg.same_account_https_supported = true;
        }
        _ => {}
    }
    let message = inner.write_to_bytes()?;
    let length = u16::try_from(token.len())?.to_be_bytes();
    let plaintext = [cookie, &length, token.as_bytes(), &message].concat();
    let ciphertext = sealedbox::seal(&plaintext, &key);
    let mut wrapped = RendezvousMessage::new();
    wrapped.union = Some(match msg.union {
        Some(Union::RegisterPeer(_)) => Union::RegisterPeer(Default::default()),
        Some(Union::RegisterPk(_)) => Union::RegisterPk(Default::default()),
        Some(Union::PunchHoleRequest(_)) => Union::PunchHoleRequest(Default::default()),
        Some(Union::RequestRelay(_)) => Union::RequestRelay(Default::default()),
        _ => bail!("Invalid MyDesk hbbs account request"),
    });
    *proof_field(&mut wrapped).context("Invalid MyDesk hbbs account request")? = ciphertext.into();
    Ok(wrapped)
}

pub fn prepare_handoff(
    msg: &RendezvousMessage,
    challenge: &[u8],
    host: &str,
) -> ResultType<RendezvousMessage> {
    if !configured(host) {
        bail!("MyDesk relay hand-off requires the configured account gate");
    }
    let token = token();
    if token.is_empty() || token.len() > MAX_TOKEN {
        return Err(crate::md_relay::RelayFailure::LoginRequired.into());
    }
    let key = public_key().context("Missing pinned MyDesk hbbs public key")?;
    seal_request_for_domain(msg, challenge, &key, &token, b"mydesk-hbbs-relay-offer-v1")
}

pub fn check_response(response: &AccountGateResponse, host: &str) -> ResultType<()> {
    if !configured(host) {
        return Ok(());
    }
    match response.error.as_str() {
        LOGIN_REQUIRED => Err(crate::md_relay::RelayFailure::LoginRequired.into()),
        UNAVAILABLE => Err(crate::md_relay::RelayFailure::AccountServiceUnavailable.into()),
        _ => Ok(()),
    }
}

pub async fn respond(
    socket: &mut Stream,
    msg: &RendezvousMessage,
    response: &AccountGateResponse,
    host: &str,
) -> ResultType<bool> {
    check_response(response, host)?;
    if !configured(host) || response.challenge.is_empty() {
        return Ok(false);
    }
    let mut msg = msg.clone();
    prepare(&mut msg, host, &response.challenge)?;
    socket.send(&msg).await?;
    Ok(true)
}

#[cfg(feature = "flutter")]
pub fn notify_registration_rejected(host: &str, code: &str) -> bool {
    publish_state(host, code);
    let event = serde_json::json!({"name": code, "type": code, "server": host});
    crate::flutter::push_global_event(crate::flutter::APP_TYPE_MAIN, event.to_string())
        == Some(true)
}

#[cfg(not(feature = "flutter"))]
pub fn notify_registration_rejected(_: &str, _: &str) -> bool {
    false
}

#[cfg(feature = "flutter")]
static REGISTRATION_ERROR: std::sync::Mutex<Option<RegistrationError>> =
    std::sync::Mutex::new(None);

#[cfg(feature = "flutter")]
#[derive(PartialEq)]
struct RegistrationError {
    host: String,
    token: sodiumoxide::crypto::hash::sha256::Digest,
    code: String,
}

#[cfg(feature = "flutter")]
fn registration_error(host: &str, token: &str) -> String {
    REGISTRATION_ERROR
        .lock()
        .unwrap()
        .as_ref()
        .filter(|error| {
            matches_endpoint(&error.host, host)
                && error.token == sodiumoxide::crypto::hash::sha256::hash(token.as_bytes())
        })
        .map(|error| error.code.clone())
        .unwrap_or_default()
}

#[cfg(feature = "flutter")]
static SERVICE_STATE: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

#[cfg(feature = "flutter")]
pub fn local_state() -> String {
    let host = Config::get_rendezvous_server();
    let required = configured(&host);
    let token = token();
    let error = registration_error(&host, &token);
    serde_json::json!({
        "required": required,
        "logged_in": !token.is_empty() && error != LOGIN_REQUIRED,
        "error": if required { error.as_str() } else { "" },
    })
    .to_string()
}

#[cfg(feature = "flutter")]
pub fn state() -> String {
    let state = SERVICE_STATE
        .lock()
        .unwrap()
        .clone()
        .unwrap_or_else(local_state);
    let state: serde_json::Value = serde_json::from_str(&state).unwrap_or_default();
    serde_json::json!({
        "required": state["required"].as_bool().unwrap_or(false),
        "logged_in": state["logged_in"].as_bool().unwrap_or(false),
    })
    .to_string()
}

#[cfg(feature = "flutter")]
pub fn service_state(state: String) {
    let mut current = SERVICE_STATE.lock().unwrap();
    if current.as_ref() != Some(&state) {
        *current = Some(state.clone());
        drop(current);
        emit_state(&state);
    }
}

#[cfg(feature = "flutter")]
fn emit_state(state: &str) {
    if let Ok(serde_json::Value::Object(mut event)) = serde_json::from_str(state) {
        event.insert("name".into(), "md-account-gate".into());
        crate::flutter::push_global_event(
            crate::flutter::APP_TYPE_MAIN,
            serde_json::Value::Object(event).to_string(),
        );
    }
}

#[cfg(feature = "flutter")]
pub fn publish_state(host: &str, code: &str) {
    let next = (!code.is_empty()).then(|| RegistrationError {
        host: host.to_owned(),
        token: sodiumoxide::crypto::hash::sha256::hash(token().as_bytes()),
        code: code.to_owned(),
    });
    {
        let mut error = REGISTRATION_ERROR.lock().unwrap();
        if *error == next {
            return;
        }
        *error = next;
    }
    emit_state(&local_state());
}

#[cfg(not(feature = "flutter"))]
pub fn publish_state(_: &str, _: &str) {}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::rendezvous_proto::RegisterPeer;

    #[test]
    fn udp_reply_must_match_the_resolved_server_ip_and_port() {
        let server = TargetAddr::Ip("192.0.2.1:21116".parse().unwrap());
        let mapped = TargetAddr::Ip("[::ffff:192.0.2.1]:21116".parse().unwrap());
        let other_ip = TargetAddr::Ip("192.0.2.2:21116".parse().unwrap());
        let other_port = TargetAddr::Ip("192.0.2.1:21117".parse().unwrap());
        assert!(is_udp_server_reply(&server, &server));
        assert!(is_udp_server_reply(&server, &mapped));
        assert!(!is_udp_server_reply(&server, &other_ip));
        assert!(!is_udp_server_reply(&server, &other_port));
    }

    #[test]
    fn udp_reply_ignores_ipv6_flowinfo_and_scope_id() {
        use std::net::{Ipv6Addr, SocketAddr, SocketAddrV6};

        let ip: Ipv6Addr = "fe80::1".parse().unwrap();
        let expected = TargetAddr::Ip(SocketAddr::V6(SocketAddrV6::new(ip, 21116, 0, 0)));
        let reply = TargetAddr::Ip(SocketAddr::V6(SocketAddrV6::new(ip, 21116, 0x1234, 7)));
        let other_port = TargetAddr::Ip(SocketAddr::V6(SocketAddrV6::new(ip, 21117, 0x1234, 7)));
        let other_ip = TargetAddr::Ip(SocketAddr::V6(SocketAddrV6::new(
            "fe80::2".parse().unwrap(),
            21116,
            0x1234,
            7,
        )));
        assert!(is_udp_server_reply(&expected, &reply));
        assert!(!is_udp_server_reply(&expected, &other_port));
        assert!(!is_udp_server_reply(&expected, &other_ip));
    }

    #[test]
    fn account_token_is_sealed_to_the_pinned_hbbs_identity() {
        sodiumoxide::init().unwrap();
        let (pk, sk) = sign::gen_keypair();
        let (wrong_pk, _) = sign::gen_keypair();
        let (box_pk, box_sk) = box_::gen_keypair();
        let cookie = [12; auth::TAGBYTES];
        let challenge = sign::sign(&[DOMAIN, box_pk.as_ref(), &cookie].concat(), &sk);
        let mut msg = RendezvousMessage::new();
        msg.set_register_peer(RegisterPeer {
            id: "device".into(),
            ..Default::default()
        });
        assert!(seal_request(&msg, &challenge, &wrong_pk, "token").is_err());
        let wrapped = seal_request(&msg, &challenge, &pk, "token").unwrap();
        let proof = &wrapped.register_peer().account_proof;
        assert!(!proof.windows(5).any(|part| part == b"token"));
        let plaintext = sealedbox::open(proof, &box_pk, &box_sk).unwrap();
        assert!(wrapped.register_peer().same_account_registration.is_empty());
        msg.mut_register_peer().same_account_registration =
            crate::md_same_account::registration_binding("token");
        msg.mut_register_peer().same_account_https_supported = true;
        let expected = [
            &cookie[..],
            &[0, 5],
            b"token",
            &msg.write_to_bytes().unwrap(),
        ]
        .concat();
        assert_eq!(plaintext, expected);
    }

    #[test]
    fn only_the_designated_hbbs_and_issuer_are_eligible() {
        assert!(matches_endpoint("id.example.org", "ID.example.org:21116"));
        assert!(matches_endpoint("[2001:db8::1]", "[2001:db8:0::1]:21116"));
        assert!(!matches_endpoint("id.example.org", "id.example.org:21117"));
        assert!(issuer_matches(
            "https://api.example.org:443/path/",
            "https://api.example.org/path"
        ));
        assert!(!issuer_matches(
            "http://api.example.org/path",
            "https://api.example.org/path"
        ));
        assert!(!issuer_matches(
            "https://api.example.org/path?x",
            "https://api.example.org/path"
        ));
    }
}
