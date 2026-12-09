use hbb_common::{
    anyhow::{anyhow, bail, Context, Error},
    config::{Config, CONNECT_TIMEOUT, RELAY_PORT},
    protobuf::Message,
    rendezvous_proto::{
        AccountGateResponse, ConnType, RelayGrant, RelayOffer, RelayResponse, RendezvousMessage,
        RequestRelay,
    },
    socket_client::connect_tcp_local,
    sodiumoxide::crypto::{sealedbox, sign},
    tokio, AddrMangle, ResultType, Stream,
};
use std::{
    collections::VecDeque,
    net::{IpAddr, SocketAddr},
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

const GRANT_DOMAIN: &[u8] = b"mydesk-hbbs-relay-grant-v1";
const GRANT_LIFETIME: u64 = 30;
const CLOCK_SKEW: u64 = 60;
// Keep accepted UUIDs for the whole skew-adjusted validity window.
const REPLAY_WINDOW: Duration = Duration::from_secs(GRANT_LIFETIME + 2 * CLOCK_SKEW);
const PENDING_WINDOW: Duration = Duration::from_secs(60);
const MAX_PENDING: usize = 64;
const RATE_WINDOW: Duration = Duration::from_secs(40);
const DIAL_TIMEOUT: u64 = 3_000;
const MAX_GRANT_BYTES: usize = 2_048;
static ADMISSIONS: Mutex<Admissions> = Mutex::new(Admissions {
    pending: VecDeque::new(),
    accepted: VecDeque::new(),
});

pub fn offer() -> Option<RelayOffer> {
    use base::config::keys::{OPTION_MD_RELAY_KEY, OPTION_RELAY_SERVER};

    let mut options = Config::get_options();
    let address = endpoint(&options.remove(OPTION_RELAY_SERVER)?).ok()?;
    let key = options.remove(OPTION_MD_RELAY_KEY).unwrap_or_default();
    valid_key(&key).then_some(RelayOffer {
        address,
        key,
        ..Default::default()
    })
}

fn valid_key(key: &str) -> bool {
    key.len() <= 128
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"+/=_-".contains(&b))
}

fn now_unix() -> ResultType<u64> {
    Ok(SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs())
}

fn public_unicast(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => !matches!(
            ip.octets(),
            [0 | 10 | 127 | 224..=255, ..]
                | [100, 64..=127, ..]
                | [169, 254, ..]
                | [172, 16..=31, ..]
                | [192, 168, ..]
                | [192, 0, 0 | 2, _]
                | [192, 88, 99, _]
                | [198, 18 | 19, ..]
                | [198, 51, 100, _]
                | [203, 0, 113, _]
        ),
        IpAddr::V6(ip) => {
            matches!(ip.segments(), [0x2000..=0x3fff, ..])
                && !matches!(
                    ip.segments(),
                    [0x2001, 0..=0x01ff | 0x0db8, ..]
                        | [0x2002, ..]
                        | [0x3ffe, ..]
                        | [0x3fff, 0..=0x0fff, ..]
                )
        }
    }
}

fn endpoint(address: &str) -> ResultType<String> {
    if address.is_empty() || address.len() > 261 {
        bail!("Invalid relay hand-off address");
    }
    let address = if address.starts_with('[') && address.ends_with(']') {
        format!("{address}:{RELAY_PORT}")
    } else {
        crate::check_port(address, RELAY_PORT)
    };
    let (host, port) = address.rsplit_once(':').context("Invalid relay port")?;
    let port = port.parse::<u16>().context("Invalid relay port")?;
    if port < 1024 {
        bail!("Relay hand-off requires a port of at least 1024");
    }
    if address.parse::<SocketAddr>().is_err()
        && (host.is_empty()
            || host.len() > 253
            || !host.trim_end_matches('.').split('.').all(|part| {
                !part.is_empty()
                    && part.len() <= 63
                    && part
                        .as_bytes()
                        .iter()
                        .all(|b| b.is_ascii_alphanumeric() || *b == b'-')
                    && !part.starts_with('-')
                    && !part.ends_with('-')
            }))
    {
        bail!("Invalid relay hand-off address");
    }
    Ok(address.to_ascii_lowercase())
}

fn checked_addresses(
    addresses: impl IntoIterator<Item = SocketAddr>,
) -> ResultType<Vec<SocketAddr>> {
    let addresses: Vec<_> = addresses.into_iter().collect();
    if addresses.is_empty()
        || addresses.iter().any(|addr| {
            addr.port() < 1024
                || !public_unicast(addr.ip())
                || matches!(addr, SocketAddr::V6(v6) if v6.scope_id() != 0)
        })
    {
        bail!("Relay hand-off requires exclusively public unicast addresses");
    }
    Ok(addresses)
}

async fn dial(address: &str) -> ResultType<Stream> {
    tokio::time::timeout(Duration::from_millis(DIAL_TIMEOUT), async {
        let addresses = checked_addresses(tokio::net::lookup_host(address).await?)?;
        for addr in addresses {
            if let Ok(stream) = connect_tcp_local(addr, None, DIAL_TIMEOUT).await {
                return Ok(stream);
            }
        }
        bail!("Could not connect to the relay hand-off endpoint")
    })
    .await?
}

fn open_grant(
    ciphertext: &[u8],
    hbbs: &sign::PublicKey,
    device: (&sign::PublicKey, &sign::SecretKey),
    id: &str,
    now: u64,
) -> ResultType<RequestRelay> {
    if ciphertext.len() > MAX_GRANT_BYTES {
        bail!("Oversized relay hand-off");
    }
    let pk = sign::to_curve25519_pk(device.0).map_err(|_| anyhow!("Invalid device key"))?;
    let sk = sign::to_curve25519_sk(device.1).map_err(|_| anyhow!("Invalid device key"))?;
    let signed = sealedbox::open(ciphertext, &pk, &sk)
        .map_err(|_| anyhow!("Invalid relay hand-off ciphertext"))?;
    let data =
        sign::verify(&signed, hbbs).map_err(|_| anyhow!("Invalid relay hand-off signature"))?;
    let grant = RelayGrant::parse_from_bytes(
        data.strip_prefix(GRANT_DOMAIN)
            .context("Invalid relay hand-off domain")?,
    )
    .map_err(|_| anyhow!("Malformed relay hand-off"))?;
    let request = grant
        .request
        .into_option()
        .context("Missing relay hand-off request")?;
    if request.id != id || !request.secure || request.socket_addr.is_empty() {
        bail!("Relay hand-off is invalid or addressed to a different device");
    }
    if grant.expires_at == 0
        || grant.expires_at.saturating_add(CLOCK_SKEW) <= now
        || grant.expires_at.saturating_sub(now) > GRANT_LIFETIME + CLOCK_SKEW
    {
        bail!("Relay hand-off is outside the expiry window");
    }
    let offer = request
        .relay_offer
        .as_ref()
        .context("Missing relay hand-off offer")?;
    if !valid_key(&offer.key) {
        bail!("Invalid relay hand-off credential");
    }
    endpoint(&offer.address)?;
    crate::common::check_relay_uuid(&request.uuid)?;
    Ok(request)
}

#[derive(Default)]
struct Admissions {
    pending: VecDeque<(Uuid, Instant)>,
    accepted: VecDeque<(Instant, IpAddr, Uuid)>,
}

impl Admissions {
    fn prune_accepted(&mut self, now: Instant) {
        while self
            .accepted
            .front()
            .is_some_and(|(at, _, _)| now.saturating_duration_since(*at) >= REPLAY_WINDOW)
        {
            self.accepted.pop_front();
        }
    }

    fn remember(&mut self, uuid: Uuid, now: Instant) -> bool {
        self.pending
            .retain(|(_, at)| now.saturating_duration_since(*at) < PENDING_WINDOW);
        self.prune_accepted(now);
        if self.accepted.iter().any(|(_, _, seen)| *seen == uuid) {
            return false;
        }
        if self.pending.iter().any(|(seen, _)| *seen == uuid) {
            return true;
        }
        if self.pending.len() >= MAX_PENDING {
            return false;
        }
        self.pending.push_back((uuid, now));
        true
    }

    fn admit(&mut self, ip: IpAddr, uuid: Uuid, now: Instant) -> bool {
        let Some(pending) = self.pending.iter().position(|(seen, at)| {
            *seen == uuid && now.saturating_duration_since(*at) < PENDING_WINDOW
        }) else {
            return false;
        };
        self.prune_accepted(now);
        let recent = self
            .accepted
            .iter()
            .rev()
            .take_while(|(at, _, _)| now.saturating_duration_since(*at) < RATE_WINDOW);
        if self.accepted.iter().any(|(_, _, seen)| *seen == uuid)
            || recent.clone().count() >= 12
            || recent.filter(|(_, source, _)| *source == ip).count() >= 3
        {
            return false;
        }
        self.pending.remove(pending);
        self.accepted.push_back((now, ip, uuid));
        true
    }
}

pub fn remember_pending(host: &str, uuid: &str) -> bool {
    if !crate::md_account_gate::configured(host) || uuid.len() != 36 {
        return false;
    }
    Uuid::parse_str(uuid).is_ok_and(|uuid| {
        let mut admissions = ADMISSIONS.lock().unwrap();
        admissions.remember(uuid, Instant::now())
    })
}

async fn join(
    address: &str,
    id: String,
    uuid: String,
    key: String,
    conn_type: ConnType,
) -> ResultType<Stream> {
    let mut stream = dial(address).await?;
    let mut message = RendezvousMessage::new();
    message.set_request_relay(RequestRelay {
        licence_key: key,
        id,
        uuid,
        conn_type: conn_type.into(),
        ..Default::default()
    });
    hbb_common::timeout(DIAL_TIMEOUT, stream.send(&message)).await??;
    Ok(stream)
}

pub async fn accept(
    host: &str,
    envelope: RequestRelay,
    server: crate::ServerPtr,
) -> ResultType<()> {
    use base::config::keys::{OPTION_MD_RELAY_KEY, OPTION_RELAY_SERVER};

    if !crate::md_account_gate::configured(host) || !crate::md_account_gate::logged_in() {
        bail!("Relay hand-off requires a signed-in device on the built-in ID server");
    }
    let hbbs = crate::md_account_gate::public_key().context("Missing MyDesk ID server identity")?;
    let (sk, pk) = Config::get_key_pair();
    let pk = sign::PublicKey::from_slice(&pk).context("Missing device identity")?;
    let sk = sign::SecretKey::from_slice(&sk).context("Missing device identity")?;
    let mut request = open_grant(
        &envelope.relay_grant,
        &hbbs,
        (&pk, &sk),
        &Config::get_id(),
        now_unix()?,
    )?;
    let peer = hbb_common::try_into_v4(AddrMangle::decode(&request.socket_addr));
    let uuid = Uuid::parse_str(&request.uuid)?;
    if !ADMISSIONS
        .lock()
        .unwrap()
        .admit(peer.ip(), uuid, Instant::now())
    {
        return Ok(());
    }

    let offer = request
        .relay_offer
        .take()
        .context("Missing relay hand-off offer")?;
    let offered_address = endpoint(&offer.address)?;
    let mut options = Config::get_options();
    let local_key = options.remove(OPTION_MD_RELAY_KEY).unwrap_or_default();
    let local_address = options
        .remove(OPTION_RELAY_SERVER)
        .and_then(|address| endpoint(&address).ok());
    let advertised_address = endpoint(&request.relay_server).ok();
    let local_choice = local_address.filter(|addr| {
        Some(addr) == advertised_address.as_ref()
            && local_key.is_empty()
            && addr != &offered_address
    });
    // Report only the address actually joined, so the two legs cannot select different relays.
    let local_stream = match local_choice {
        Some(address) => {
            let result = join(
                &address,
                String::new(),
                request.uuid.clone(),
                local_key,
                ConnType::DEFAULT_CONN,
            )
            .await;
            match result {
                Ok(stream) => Some((address, stream)),
                Err(err) => {
                    hbb_common::throttled_log!(
                        RATE_WINDOW,
                        trace,
                        "Local relay unavailable for hand-off: {}",
                        err
                    );
                    None
                }
            }
        }
        None => None,
    };
    let joined = match local_stream {
        Some(value) => Ok(value),
        None => join(
            &offered_address,
            String::new(),
            request.uuid.clone(),
            offer.key,
            ConnType::DEFAULT_CONN,
        )
        .await
        .map(|stream| (offered_address, stream)),
    };
    let mut response = RelayResponse {
        socket_addr: request.socket_addr,
        uuid: request.uuid,
        version: crate::VERSION.to_owned(),
        relay_handoff: true,
        ..Default::default()
    };
    match &joined {
        Ok((address, _)) => response.relay_server = address.to_owned(),
        Err(_) => {
            response.refuse_reason = crate::md_relay::RelayFailure::Unreachable.code().to_owned()
        }
    }
    if joined.is_ok() {
        crate::md_same_account::remember(host, &envelope.same_account_attestation);
    }
    response.set_id(Config::get_id());
    send_response(host, response).await?;
    if let Ok((_, stream)) = joined {
        crate::server::create_tcp_connection_for_handoff(server, stream, peer, Default::default())
            .await?;
    }
    Ok(())
}

pub async fn send_response(host: &str, response: RelayResponse) -> ResultType<()> {
    let mut socket = hbb_common::socket_client::connect_tcp(host, CONNECT_TIMEOUT).await?;
    let mut message = RendezvousMessage::new();
    message.set_relay_response(response);
    socket.send(&message).await
}

#[derive(Debug)]
struct HandoffUnavailable;

impl std::fmt::Display for HandoffUnavailable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("MyDesk relay hand-off challenge is unavailable")
    }
}

impl std::error::Error for HandoffUnavailable {}

fn handoff_unavailable() -> Error {
    Error::new(HandoffUnavailable).context(crate::md_relay::RelayFailure::Unreachable)
}

fn handoff_challenge<'a>(
    response: &'a AccountGateResponse,
    host: &str,
) -> ResultType<&'a [u8]> {
    crate::md_account_gate::check_response(response, host)?;
    if response.relay_handoff_challenge.is_empty() {
        return Err(handoff_unavailable());
    }
    Ok(&response.relay_handoff_challenge)
}

pub fn can_fallback(err: &Error, relay_server: &str) -> bool {
    !relay_server.trim().is_empty() && err.chain().any(|cause| cause.is::<HandoffUnavailable>())
}

pub async fn request(
    host: &str,
    peer: &str,
    uuid: Uuid,
    advertised: String,
    offer: RelayOffer,
    conn_type: ConnType,
    relay_attempt: &AtomicBool,
    same_account_grant: &mut hbb_common::bytes::Bytes,
) -> ResultType<Stream> {
    // Only the signed hand-off challenge authorizes a proof containing relay credentials.
    let address = endpoint(&offer.address)
        .map_err(|err| err.context(crate::md_relay::RelayFailure::Unreachable))?;
    if !valid_key(&offer.key) {
        return Err(crate::md_relay::RelayFailure::Unreachable.into());
    }
    same_account_grant.clear();
    let mut socket = hbb_common::socket_client::connect_tcp(host, CONNECT_TIMEOUT).await?;
    let pinned = crate::md_account_gate::rendezvous_key(host, String::new());
    if !crate::md_same_account::secure_hbbs(&mut socket, &pinned).await {
        socket = hbb_common::socket_client::connect_tcp(host, CONNECT_TIMEOUT).await?;
    }
    let mut msg = RendezvousMessage::new();
    let uuid = uuid.to_string();
    msg.set_request_relay(RequestRelay {
        id: peer.to_owned(),
        uuid: uuid.clone(),
        secure: true,
        relay_server: advertised,
        ..Default::default()
    });
    crate::md_account_gate::prepare(&mut msg, host, &[])?;
    socket.send(&msg).await?;
    let challenge = crate::get_next_nonkeyexchange_msg(&mut socket, Some(CONNECT_TIMEOUT))
        .await
        .context("MyDesk relay hand-off challenge timed out")?;
    let response = challenge.account_gate_response();
    let offer_challenge = handoff_challenge(response, host)?;
    let advertised = endpoint(&msg.request_relay().relay_server).ok();
    msg.mut_request_relay().relay_offer = Some(offer.clone()).into();
    let proof = crate::md_account_gate::prepare_handoff(&msg, offer_challenge, host)?;
    if relay_attempt.swap(true, Ordering::Relaxed) {
        bail!("This connection already negotiated a relay hand-off");
    }
    socket.send(&proof).await?;
    let reply = crate::get_next_nonkeyexchange_msg(&mut socket, Some(CONNECT_TIMEOUT))
        .await
        .context(crate::md_relay::RelayFailure::Unreachable)?;
    crate::md_account_gate::check_response(reply.account_gate_response(), host)?;
    let reply = reply.relay_response();
    if !reply.relay_handoff || reply.uuid != uuid || !reply.refuse_reason.is_empty() {
        return Err(crate::md_relay::RelayFailure::Unreachable.into());
    }
    let selected = endpoint(&reply.relay_server)?;
    if selected != address && Some(&selected) != advertised.as_ref() {
        bail!("Unexpected relay selected by the remote device");
    }
    let key = if selected == address {
        offer.key
    } else {
        String::new()
    };
    *same_account_grant = crate::md_same_account::received_grant(
        host, &socket, reply.same_account_grant.clone(),
    );
    join(&selected, peer.to_owned(), uuid, key, conn_type)
        .await
        .map_err(|err| err.context(crate::md_relay::RelayFailure::Unreachable))
}

pub fn require_encryption(stream: &Stream, required: bool) -> ResultType<()> {
    if required && !stream.is_secured() {
        bail!("Relay hand-off did not establish end-to-end encryption");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_every_address_and_rejects_mixed_or_reserved_answers() {
        for ip in [
            "0.0.0.0",
            "10.0.0.1",
            "100.64.0.1",
            "127.0.0.1",
            "169.254.169.254",
            "172.31.0.1",
            "192.0.2.1",
            "192.168.0.1",
            "198.18.0.1",
            "224.1.1.1",
            "240.1.1.1",
            "::",
            "::1",
            "::ffff:127.0.0.1",
            "fe80::1",
            "fc00::1",
            "ff02::1",
            "2001:db8::1",
            "2002:7f00:1::1",
            "64:ff9b::a00:1",
        ] {
            assert!(!public_unicast(ip.parse().unwrap()), "{ip}");
        }
        for ip in [
            "8.8.8.8",
            "100.128.0.1",
            "2606:4700::1111",
            "2001:4860::8888",
        ] {
            assert!(public_unicast(ip.parse().unwrap()), "{ip}");
        }
        assert!(endpoint("relay.example.invalid:1023").is_err());
        assert_eq!(
            endpoint("relay.example.invalid").unwrap(),
            "relay.example.invalid:21117"
        );
        assert_eq!(
            endpoint("[2606:4700::1111]").unwrap(),
            "[2606:4700::1111]:21117"
        );
        assert!(checked_addresses(
            ["8.8.8.8:21117", "[fd00::1]:21117"].map(|a| a.parse().unwrap())
        )
        .is_err());
    }

    #[tokio::test]
    async fn rejects_local_dns_name_after_resolution() {
        let answers = tokio::net::lookup_host("localhost:21117").await.unwrap();
        assert!(checked_addresses(answers).is_err());
    }

    #[test]
    fn grant_binds_hbbs_device_expiry_and_session() {
        use hbb_common::sodiumoxide;
        sodiumoxide::init().unwrap();
        let (hbbs, hbbs_sk) = sign::gen_keypair();
        let (foreign, foreign_sk) = sign::gen_keypair();
        let (device, device_sk) = sign::gen_keypair();
        let uuid = Uuid::new_v4();
        let ip = "8.8.8.8:21117".parse().unwrap();
        let request = RequestRelay {
            id: "target".into(),
            uuid: uuid.to_string(),
            socket_addr: AddrMangle::encode(ip).into(),
            secure: true,
            relay_offer: Some(RelayOffer {
                address: "relay.example.invalid".into(),
                ..Default::default()
            })
            .into(),
            ..Default::default()
        };
        let grant = RelayGrant {
            request: Some(request).into(),
            expires_at: 200,
            ..Default::default()
        };
        let signed = sign::sign(
            &[GRANT_DOMAIN, &grant.write_to_bytes().unwrap()].concat(),
            &hbbs_sk,
        );
        let pk = sign::to_curve25519_pk(&device).unwrap();
        let sealed = sealedbox::seal(&signed, &pk);
        let open = |id, now| open_grant(&sealed, &hbbs, (&device, &device_sk), id, now);
        assert_eq!(open("target", 175).unwrap().uuid, uuid.to_string());
        assert!(open("other", 175).is_err());
        assert!(open("target", 110).is_ok());
        assert!(open("target", 109).is_err());
        assert!(open("target", 259).is_ok());
        assert!(open("target", 260).is_err());
        assert!(open_grant(&sealed, &foreign, (&device, &device_sk), "target", 175).is_err());
        assert!(open_grant(&sealed, &hbbs, (&foreign, &foreign_sk), "target", 175).is_err());
    }

    #[test]
    fn admits_only_a_recent_matching_punch_once() {
        let mut admissions = Admissions::default();
        let ip = "8.8.8.8".parse().unwrap();
        let uuid = Uuid::new_v4();
        let other = Uuid::new_v4();
        let now = Instant::now();
        assert!(!admissions.admit(ip, uuid, now));
        assert!(admissions.remember(uuid, now));
        assert!(!admissions.admit(ip, other, now));
        assert!(admissions.admit(ip, uuid, now));
        assert!(!admissions.admit(ip, uuid, now));

        let later = now + REPLAY_WINDOW - Duration::from_secs(1);
        assert!(!admissions.remember(uuid, later));
        assert!(!admissions.admit(ip, uuid, later));
        assert!(admissions.remember(other, later));
        assert!(admissions.remember(other, later + PENDING_WINDOW / 2));
        assert!(!admissions.admit(ip, other, later + PENDING_WINDOW));
    }

    #[test]
    fn accepted_uuid_is_not_re_remembered_or_requeued() {
        let mut admissions = Admissions::default();
        let ip = "8.8.8.8".parse().unwrap();
        let uuid = Uuid::new_v4();
        let now = Instant::now();
        assert!(admissions.remember(uuid, now));
        assert!(admissions.admit(ip, uuid, now));

        let within_replay = now + REPLAY_WINDOW - Duration::from_secs(1);
        assert!(!admissions.remember(uuid, within_replay));
        assert!(!admissions.admit(ip, uuid, within_replay));
        for _ in 0..MAX_PENDING {
            assert!(admissions.remember(Uuid::new_v4(), within_replay));
        }
    }

    #[test]
    fn empty_handoff_challenge_reports_unreachable_and_allows_regular_relay_fallback() {
        let empty = AccountGateResponse {
            challenge: vec![1, 2, 3].into(),
            ..Default::default()
        };
        let err = handoff_challenge(&empty, "id.example.org").unwrap_err();
        assert_eq!(
            err.downcast_ref::<crate::md_relay::RelayFailure>(),
            Some(&crate::md_relay::RelayFailure::Unreachable),
        );
        assert!(can_fallback(&err, "relay.example.invalid:21117"));
        assert!(!can_fallback(&err, ""));
        assert!(!can_fallback(&err, "   "));

        let plain: Error = crate::md_relay::RelayFailure::Unreachable.into();
        assert!(!can_fallback(&plain, "relay.example.invalid:21117"));

        let present = AccountGateResponse {
            relay_handoff_challenge: vec![7, 8, 9].into(),
            ..Default::default()
        };
        assert_eq!(
            handoff_challenge(&present, "id.example.org").unwrap(),
            &[7, 8, 9],
        );
    }

    #[test]
    fn replay_retention_preserves_the_short_rate_window() {
        let mut admissions = Admissions::default();
        let ip = "8.8.8.8".parse().unwrap();
        let now = Instant::now();
        for _ in 0..3 {
            let uuid = Uuid::new_v4();
            assert!(admissions.remember(uuid, now));
            assert!(admissions.admit(ip, uuid, now));
        }
        let next = Uuid::new_v4();
        assert!(admissions.remember(next, now));
        assert!(!admissions.admit(ip, next, now));
        assert!(admissions.admit(ip, next, now + RATE_WINDOW));
    }
}
