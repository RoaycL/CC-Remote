use hbb_common::{
    bytes::Bytes,
    config::Config,
    sodiumoxide::crypto::{auth, hash::sha256, sign},
    tokio::time::timeout,
    Stream,
};
use std::{
    collections::{hash_map::Entry, HashMap},
    sync::{Mutex, OnceLock},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

pub(crate) mod https {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/same_account_grant.rs"));
}

const DOMAIN: &[u8] = b"cc-remote/hbbs/same-account/v1\0";
const OPTION: &str = "mydesk-allow-same-account";
const TTL_SECS: u64 = 60;
const NONCE_LEN: usize = 32;
const MAX_ATTESTATIONS: usize = 1024;
pub(crate) const FALLBACK: &str = "mydesk-same-account-fallback";

static REGISTRATION_KEY: OnceLock<auth::Key> = OnceLock::new();
static ATTESTATIONS: OnceLock<Mutex<Attestations>> = OnceLock::new();

pub(crate) fn registration_binding(token: &str) -> Bytes {
    if token.is_empty() {
        return Bytes::new();
    }
    let key = REGISTRATION_KEY.get_or_init(auth::gen_key);
    Bytes::copy_from_slice(&auth::authenticate(token.as_bytes(), key).0)
}

fn current_registration() -> Option<auth::Key> {
    auth::Key::from_slice(&registration_binding(&crate::md_account_gate::token()))
}

fn unix_now() -> Option<u64> {
    Some(SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs())
}

fn enabled(option: &str) -> bool {
    matches!(option, "" | "Y")
}

pub(crate) fn supported(stream: &Stream) -> bool {
    stream.is_secured() && enabled(&Config::get_option(OPTION))
}

pub(crate) fn remember(host: &str, signed: &[u8]) {
    if signed.is_empty() || !crate::md_account_gate::configured(host) {
        return;
    }
    let (Some(public_key), Some(now), Some(registration)) = (
        crate::md_account_gate::public_key(),
        unix_now(),
        current_registration(),
    ) else {
        return;
    };
    ATTESTATIONS
        .get_or_init(Default::default)
        .lock()
        .unwrap()
        .remember(signed, &public_key, &Config::get_id(), &registration, now);
}

pub(crate) fn consume(stream: &Stream, nonce: &[u8]) -> Option<[u8; 32]> {
    if !valid_nonce(nonce) || !stream.is_secured() {
        return None;
    }
    let token = crate::md_account_gate::token();
    let registration = auth::Key::from_slice(&registration_binding(&token))?;
    ATTESTATIONS
        .get()?
        .lock()
        .unwrap()
        .consume(
            nonce,
            &Config::get_id(),
            &registration,
            &Config::get_option(OPTION),
            unix_now()?,
        )
        .then(|| sha256::hash(token.as_bytes()).0)
}

pub(crate) async fn secure_hbbs(stream: &mut Stream, key: &str) -> bool {
    // Use the pinned hbbs key over both TCP and WebSocket, including when TLS
    // terminates at a reverse proxy before the connection reaches hbbs.
    matches!(
        timeout(
            Duration::from_secs(2),
            crate::common::key_exchange(stream, key, false)
        )
        .await,
        Ok(Ok(true))
    )
}

pub(crate) fn valid_nonce(nonce: &[u8]) -> bool {
    nonce.len() == NONCE_LEN
}

pub(crate) fn received_grant(host: &str, stream: &Stream, nonce: Bytes) -> Bytes {
    if valid_nonce(&nonce) && stream.is_secured() && crate::md_account_gate::configured(host) {
        nonce
    } else {
        Bytes::new()
    }
}

#[derive(Default)]
struct Attestations(HashMap<sha256::Digest, Attestation>);

struct Attestation {
    expiry: u64,
    target: String,
    registration: auth::Key,
    used: bool,
}

impl Attestations {
    fn remember(
        &mut self,
        signed: &[u8],
        public_key: &sign::PublicKey,
        target: &str,
        registration: &auth::Key,
        now: u64,
    ) -> bool {
        let prefix = [DOMAIN, target.as_bytes()].concat();
        if signed.len()
            != sign::SIGNATUREBYTES + prefix.len() + sha256::DIGESTBYTES + 8 + auth::TAGBYTES
        {
            return false;
        }
        let Ok(payload) = sign::verify(signed, public_key) else {
            return false;
        };
        let Some(body) = payload.strip_prefix(prefix.as_slice()) else {
            return false;
        };
        let (digest, tail) = body.split_at(sha256::DIGESTBYTES);
        let (expiry, tag) = tail.split_at(8);
        let (Some(digest), Ok(expiry), Some(tag)) = (
            sha256::Digest::from_slice(digest),
            expiry.try_into(),
            auth::Tag::from_slice(tag),
        ) else {
            return false;
        };
        let expiry = u64::from_be_bytes(expiry);
        if !fresh(expiry, now)
            || !auth::verify(
                &tag,
                &payload[..payload.len() - auth::TAGBYTES],
                registration,
            )
        {
            return false;
        }
        self.0.retain(|_, entry| entry.expiry > now);
        if self.0.len() >= MAX_ATTESTATIONS {
            return false;
        }
        if let Entry::Vacant(entry) = self.0.entry(digest) {
            entry.insert(Attestation {
                expiry,
                target: target.to_owned(),
                registration: registration.clone(),
                used: false,
            });
        }
        true
    }

    fn consume(
        &mut self,
        nonce: &[u8],
        target: &str,
        registration: &auth::Key,
        option: &str,
        now: u64,
    ) -> bool {
        if !enabled(option) || !valid_nonce(nonce) {
            return false;
        }
        let Some(entry) = self.0.get_mut(&sha256::hash(nonce)) else {
            return false;
        };
        if entry.used
            || !fresh(entry.expiry, now)
            || entry.target != target
            || &entry.registration != registration
        {
            return false;
        }
        entry.used = true;
        true
    }
}

fn fresh(expiry: u64, now: u64) -> bool {
    expiry > now && expiry - now <= TTL_SECS
}

#[cfg(test)]
mod tests {
    use super::*;

    const NONCE: [u8; NONCE_LEN] = [7; NONCE_LEN];
    const TARGET: &str = "123456";

    fn signed(key: &sign::SecretKey, registration: &auth::Key) -> Vec<u8> {
        let mut payload = [
            DOMAIN,
            TARGET.as_bytes(),
            &sha256::hash(&NONCE).0,
            &160u64.to_be_bytes(),
        ]
        .concat();
        payload.extend_from_slice(&auth::authenticate(&payload, registration).0);
        sign::sign(&payload, key)
    }

    #[test]
    fn rejects_invalid_signature_target_expiry_and_registration() {
        hbb_common::sodiumoxide::init().unwrap();
        let (public, key) = sign::gen_keypair();
        let (foreign, _) = sign::gen_keypair();
        let registration = auth::gen_key();
        let signed = signed(&key, &registration);
        let mut cache = Attestations::default();
        assert!(!cache.remember(&signed, &foreign, TARGET, &registration, 100));
        assert!(!cache.remember(&signed, &public, "1234567", &registration, 100));
        assert!(!cache.remember(&signed, &public, TARGET, &registration, 160));
        assert!(!cache.remember(&signed, &public, TARGET, &registration, 99));
        assert!(!cache.remember(&signed, &public, TARGET, &auth::gen_key(), 100));
        assert!(cache.remember(&signed, &public, TARGET, &registration, 100));
        assert!(!cache.consume(&NONCE, TARGET, &auth::gen_key(), "Y", 101));
        assert!(!cache.consume(&NONCE, TARGET, &registration, "Y", 160));
    }

    #[test]
    fn matching_nonce_works_once_when_enabled_even_if_attestation_is_resent() {
        hbb_common::sodiumoxide::init().unwrap();
        let (public, key) = sign::gen_keypair();
        let registration = auth::gen_key();
        let signed = signed(&key, &registration);
        let mut cache = Attestations::default();
        assert!(cache.remember(&signed, &public, TARGET, &registration, 101));
        assert!(!cache.consume(&[8; NONCE_LEN], TARGET, &registration, "Y", 102));
        assert!(!cache.consume(&NONCE, TARGET, &registration, "N", 102));
        assert!(cache.consume(&NONCE, TARGET, &registration, "", 102));
        assert!(cache.remember(&signed, &public, TARGET, &registration, 103));
        assert!(!cache.consume(&NONCE, TARGET, &registration, "Y", 103));
    }
}
