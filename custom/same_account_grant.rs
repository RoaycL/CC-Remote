use base::message_proto::{Hash, LoginRequest};
use hbb_common::{
    bytes::Bytes,
    config::{Config, LocalConfig},
    sodiumoxide::crypto::{auth, hash::sha256, sign},
    tokio::{self, sync::watch, time::timeout},
    Stream,
};
use serde::Deserialize;
use std::{
    collections::HashMap,
    future::Future,
    sync::{Mutex, OnceLock},
    time::Duration,
};

use crate::md_lan::{RendezvousIdentity, StartResult};

const DOMAIN: &[u8] = b"cc-remote/sync/same-account-grant/v1\0";
const VERSION: u8 = 1;
const ID_LIMIT: usize = 64;
const TTL: u64 = 60;
const CLOCK_SKEW: u64 = 5;
const FETCH_TIMEOUT: Duration = Duration::from_millis(1500);
const MAX_SIGNED: usize = sign::SIGNATUREBYTES
    + DOMAIN.len()
    + 1
    + 32
    + 2 * (1 + ID_LIMIT)
    + 32
    + 32
    + 16
    + auth::TAGBYTES;
const MAX_USED_NONCES: usize = 1024;

type Key = [u8; sign::PUBLICKEYBYTES];
type Nonce = [u8; 32];

static USED_NONCES: OnceLock<Mutex<HashMap<Nonce, u64>>> = OnceLock::new();

struct VerifiedGrant {
    key: Key,
    nonce: Nonce,
    expires: u64,
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= ID_LIMIT
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

// `slice::split_at_checked` needs Rust 1.80; Windows/Linux CI builds with 1.75.
fn split_checked(bytes: &[u8], mid: usize) -> Option<(&[u8], &[u8])> {
    (mid <= bytes.len()).then(|| bytes.split_at(mid))
}

fn take<const N: usize>(bytes: &mut &[u8]) -> Option<[u8; N]> {
    let (field, rest) = split_checked(*bytes, N)?;
    *bytes = rest;
    field.try_into().ok()
}

fn take_id<'a>(bytes: &mut &'a [u8]) -> Option<&'a str> {
    let [len] = take(bytes)?;
    let (field, rest) = split_checked(*bytes, len.into())?;
    *bytes = rest;
    let id = std::str::from_utf8(field).ok()?;
    valid_id(id).then_some(id)
}

fn verify(
    signed: &[u8],
    root: &sign::PublicKey,
    controller: &str,
    target: &str,
    now: u64,
    registration: Option<&auth::Key>,
) -> Option<VerifiedGrant> {
    if signed.len() > MAX_SIGNED {
        return None;
    }
    let payload = sign::verify(signed, root).ok()?;
    let (body, tag) = split_checked(&payload, payload.len().checked_sub(auth::TAGBYTES)?)?;
    let mut fields = body.strip_prefix(DOMAIN)?;
    if take(&mut fields)? != [VERSION] {
        return None;
    }
    let _account: [u8; 32] = take(&mut fields)?;
    if take_id(&mut fields)? != controller || take_id(&mut fields)? != target {
        return None;
    }
    let key = take(&mut fields)?;
    let nonce = take(&mut fields)?;
    let issued = u64::from_be_bytes(take(&mut fields)?);
    let expires = u64::from_be_bytes(take(&mut fields)?);
    if !fields.is_empty()
        || !(1..=TTL).contains(&expires.checked_sub(issued)?)
        || issued > now.saturating_add(CLOCK_SKEW)
        || now > expires.saturating_add(CLOCK_SKEW)
    {
        return None;
    }
    // The signer matched the account fingerprint at registration. This MAC binds it to
    // the target's current login token and to this registration process.
    if let Some(registration) = registration {
        if !auth::verify(&auth::Tag::from_slice(tag)?, body, registration) {
            return None;
        }
    }
    Some(VerifiedGrant {
        key,
        nonce,
        expires,
    })
}

fn use_nonce(used: &mut HashMap<Nonce, u64>, grant: VerifiedGrant, now: u64) -> bool {
    used.retain(|_, expires| *expires >= now);
    if used.len() >= MAX_USED_NONCES || used.contains_key(&grant.nonce) {
        return false;
    }
    used.insert(grant.nonce, grant.expires.saturating_add(CLOCK_SKEW));
    true
}

pub(crate) fn consume(stream: &Stream, signed: &[u8], controller: &str) -> Option<[u8; 32]> {
    if signed.is_empty() || !super::supported(stream) {
        return None;
    }
    let token = crate::md_account_gate::token();
    let registration = auth::Key::from_slice(&super::registration_binding(&token))?;
    let now = super::unix_now()?;
    let grant = verify(
        signed,
        &crate::md_account_gate::public_key()?,
        controller,
        &Config::get_id(),
        now,
        Some(&registration),
    )?;
    if Config::get_key_pair().1.as_slice() != grant.key {
        return None;
    }
    use_nonce(
        &mut USED_NONCES.get_or_init(Default::default).lock().unwrap(),
        grant,
        now,
    )
    .then(|| sha256::hash(token.as_bytes()).0)
}

#[derive(Default)]
pub(crate) struct Grants {
    legacy: Bytes,
    https: Option<(Bytes, u64)>,
}

impl Grants {
    pub(crate) fn legacy(legacy: Bytes) -> Self {
        Self {
            legacy,
            ..Default::default()
        }
    }

    pub(crate) fn prepare(&mut self, peer: &Stream, hash: &Hash) -> bool {
        if !hash.same_account_supported || !peer.is_secured() {
            self.legacy.clear();
        }
        if !hash.same_account_https_supported
            || !peer.is_secured()
            || self
                .https
                .as_ref()
                .is_some_and(|(_, expires)| super::unix_now().map_or(true, |now| now >= *expires))
        {
            self.https = None;
        }
        super::valid_nonce(&self.legacy) || self.https.is_some()
    }

    pub(crate) fn present(&mut self, peer: &Stream, hash: &Hash, login: &mut LoginRequest) {
        let grant = std::mem::take(self);
        if !peer.is_secured() {
            return;
        }
        if let (true, Some((signed, _))) = (hash.same_account_https_supported, grant.https) {
            login.same_account_https_grant = signed;
        }
        if hash.same_account_supported && super::valid_nonce(&grant.legacy) {
            login.same_account_grant = grant.legacy;
        }
    }
}

#[derive(Deserialize)]
struct Device {
    id: String,
    user_name: String,
}

#[derive(Deserialize)]
struct Devices {
    data: Vec<Device>,
    total: usize,
}

async fn in_device_list(
    client: &reqwest::Client,
    api: &str,
    token: &str,
    name: &str,
    target: &str,
) -> reqwest::Result<bool> {
    let mut seen = 0;
    for page in 1..=100 {
        let devices: Devices = client
            .get(format!("{api}/api/peers"))
            .bearer_auth(token)
            .query(&[
                ("page", page.to_string().as_str()),
                ("pageSize", "100"),
                ("status", "1"),
                ("accessible", ""),
            ])
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        if devices
            .data
            .iter()
            .any(|device| device.id == target && device.user_name == name)
        {
            return Ok(true);
        }
        seen += devices.data.len();
        if devices.data.is_empty() || seen >= devices.total {
            break;
        }
    }
    Ok(false)
}

async fn fetch(
    api: &str,
    token: &str,
    name: &str,
    controller: &str,
    target: &str,
) -> Option<(Bytes, VerifiedGrant)> {
    let root = crate::md_account_gate::public_key()?;
    let client = reqwest::Client::builder()
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .ok()?;
    if !in_device_list(&client, api, token, name, target)
        .await
        .ok()?
    {
        return None;
    }
    let mut response = client
        .post(format!("{api}/api/mydesk/same-account-grant"))
        .bearer_auth(token)
        .json(&serde_json::json!({ "controller_id": controller, "target_id": target }))
        .send()
        .await
        .ok()?
        .error_for_status()
        .ok()?;
    let mut signed = Vec::new();
    while let Some(chunk) = response.chunk().await.ok()? {
        if signed.len() + chunk.len() > MAX_SIGNED {
            return None;
        }
        signed.extend_from_slice(&chunk);
    }
    let grant = verify(&signed, &root, controller, target, super::unix_now()?, None)?;
    (crate::md_account_gate::token() == token).then(|| (signed.into(), grant))
}

pub(crate) async fn dial(
    target: &str,
    other_server: &str,
    identity: &watch::Sender<RendezvousIdentity>,
    connection: impl Future<Output = StartResult>,
) -> StartResult {
    if !other_server.is_empty()
        || !valid_id(target)
        || !crate::md_account_gate::configured(&Config::get_rendezvous_server())
    {
        return connection.await;
    }
    let token = crate::md_account_gate::token();
    let api = option_env!("MYDESK_API_SERVER")
        .unwrap_or_default()
        .trim_end_matches('/');
    let controller = Config::get_id();
    let user = LocalConfig::get_option_from_file("user_info");
    let user = serde_json::from_str::<serde_json::Value>(&user).ok();
    let name = user
        .as_ref()
        .and_then(|u| u.get("name"))
        .and_then(|n| n.as_str());
    let Some(name) =
        name.filter(|name| !name.is_empty() && !token.is_empty() && valid_id(&controller))
    else {
        return connection.await;
    };
    identity.send_modify(|status| status.https_pending = true);
    let lookup = async {
        let grant =
            match timeout(FETCH_TIMEOUT, fetch(api, &token, name, &controller, target)).await {
                Ok(Some(grant)) => Some(grant),
                Ok(None) => {
                    hbb_common::log::trace!("No usable HTTPS same-account grant for this session");
                    None
                }
                Err(_) => {
                    hbb_common::log::trace!("HTTPS same-account grant lookup timed out");
                    None
                }
            };
        identity.send_modify(|status| {
            status.https_pending = false;
            status.https_key = grant.as_ref().map(|(_, grant)| grant.key);
        });
        grant
    };
    let (result, grant) = tokio::join!(connection, lookup);
    let mut result = result?;
    let (stream, _, key, _, _, grants) = &mut result.0;
    if let Some((signed, grant)) = grant {
        if stream.is_secured() && key.as_deref() == Some(grant.key.as_slice()) {
            grants.https = Some((signed, grant.expires));
        }
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    const CONTROLLER: &str = "123456";
    const TARGET: &str = "target-7";
    const ENCODED: &str = concat!(
        "mSeY/WzImTXBkxtHztkv0ZcSJwNJzC0Nkhb35j0/3qoQfpgP/Wn2g5p3jhmkThGa2w7v2V+/",
        "7iEqDvfCGxC2CWNjLXJlbW90ZS9zeW5jL3NhbWUtYWNjb3VudC1ncmFudC92MQABoaGhoaGhoa",
        "GhoaGhoaGhoaGhoaGhoaGhoaGhoaGhoaEGMTIzNDU2CHRhcmdldC03AwMDAwMDAwMDAwMDAwMD",
        "AwMDAwMDAwMDAwMDAwMDAwMJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQAAAAAA",
        "AABkAAAAAAAAAKCpC3//zuuLr+bzMQvK4E93dZ6jWbE2YqrnA2WyKmda1g==",
    );

    fn vector() -> (Vec<u8>, sign::PublicKey) {
        hbb_common::sodiumoxide::init().unwrap();
        let (key, _) = sign::keypair_from_seed(&sign::Seed(std::array::from_fn(|i| i as u8)));
        (crate::decode64(ENCODED).unwrap(), key)
    }

    #[test]
    fn verifies_the_sync_encoding_and_rejects_wrong_identity_or_account() {
        let (mut signed, key) = vector();
        let binding = auth::Key([7; 32]);
        let grant = verify(&signed, &key, CONTROLLER, TARGET, 100, Some(&binding)).unwrap();
        assert_eq!(grant.key, [3; 32]);
        assert_eq!(grant.nonce, [9; 32]);
        assert_eq!(grant.expires, 160);
        assert!(verify(
            &signed,
            &key,
            CONTROLLER,
            "different-target",
            100,
            Some(&binding)
        )
        .is_none());
        assert!(verify(&signed, &key, "different-id", TARGET, 100, Some(&binding)).is_none());
        assert!(verify(
            &signed,
            &key,
            CONTROLLER,
            TARGET,
            100,
            Some(&auth::Key([8; 32]))
        )
        .is_none());
        signed[0] ^= 1;
        assert!(verify(&signed, &key, CONTROLLER, TARGET, 100, Some(&binding)).is_none());
    }

    #[test]
    fn accepts_clock_skew_and_consumes_the_grant_once() {
        let (signed, key) = vector();
        let binding = auth::Key([7; 32]);
        let verify_at = |now| verify(&signed, &key, CONTROLLER, TARGET, now, Some(&binding));
        assert!(verify_at(94).is_none());
        assert!(verify_at(166).is_none());
        let mut used = HashMap::new();
        assert!(use_nonce(&mut used, verify_at(95).unwrap(), 95));
        assert!(!use_nonce(&mut used, verify_at(165).unwrap(), 165));
    }
}
