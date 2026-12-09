// MyDesk: end-to-end encrypted vault for an account's secrets (`md_vault`).
//
// The sync server stores only what this file produces and can read none of it.
//
// Keys
// - Vault key: 256 random bits, made once per account. Every item is sealed
//   with it (XChaCha20-Poly1305, a random 192-bit nonce per seal).
// - Passphrase key: Argon2id(passphrase, 128-bit salt), parameters stored with
//   the salt. It seals the vault key, so a passphrase change rewraps one key
//   and touches no item. The passphrase is the user's own, never the login
//   password, which the account server sees.
// - Device approval: a new device posts an X25519 key and an ML-KEM-768
//   encapsulation key; an unlocked device answers with an ephemeral X25519
//   key, an ML-KEM ciphertext and the vault key sealed under a key derived
//   from both shared secrets (hybrid: an attacker must break both). Both
//   screens show a code computed from the new device's public keys; the user
//   compares them, so a server that swaps keys is caught.
//
// Symmetric 256-bit keys are not weakened in a useful way by quantum
// computers (Grover halves the bits; 128 remain); the hybrid exchange covers
// the one public-key step. Every seal binds its context (account, purpose,
// item name) as associated data, so a ciphertext cannot be moved to another
// item, account or purpose by the server.

use hbb_common::{
    anyhow::{anyhow, bail},
    base64::{engine::general_purpose::STANDARD as B64, Engine as _},
    sodiumoxide::crypto::{
        aead::xchacha20poly1305_ietf as aead, generichash, pwhash::argon2id13 as argon,
        scalarmult::curve25519 as x25519,
    },
    ResultType,
};
use ml_kem::{
    kem::{Decapsulate, Encapsulate},
    EncodedSizeUser, KemCore, MlKem768,
};
use serde::{Deserialize, Serialize};

const VERSION: &str = "v1";
/// Argon2id defaults: 3 passes over 64 MiB (above OWASP's 2 x 19 MiB), about
/// a third of a second on a current laptop.
const OPS: u32 = 3;
const MEM: u32 = 64 << 20;
const MIN_OPS: u32 = 2;
const MIN_MEM: u32 = 19 << 20;
const MAX_MEM: u32 = 1 << 30;
pub const MIN_PASSPHRASE_CHARS: usize = 8;

/// The vault key; zeroed on drop by sodiumoxide.
pub struct VaultKey(aead::Key);

impl VaultKey {
    pub fn generate() -> Self {
        Self(aead::gen_key())
    }

    pub fn from_bytes(bytes: &[u8]) -> ResultType<Self> {
        Ok(Self(aead::Key::from_slice(bytes).ok_or_else(|| anyhow!("bad vault key"))?))
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.0 .0
    }

    /// A public fingerprint of the key (keyed BLAKE2b, 128 bits): lets a device
    /// see that the vault was reset under it without revealing the key.
    pub fn id(&self) -> String {
        let digest = generichash::hash(self.as_bytes(), Some(16), Some(b"ccvault-v1-key-id"))
            .expect("BLAKE2b with valid sizes");
        B64.encode(digest.as_ref())
    }
}

fn seal(key: &aead::Key, context: &[u8], plain: &[u8]) -> String {
    let nonce = aead::gen_nonce();
    let mut out = nonce.0.to_vec();
    out.extend(aead::seal(plain, Some(context), &nonce, key));
    format!("{VERSION}.{}", B64.encode(out))
}

fn open(key: &aead::Key, context: &[u8], sealed: &str) -> ResultType<Vec<u8>> {
    let body = sealed
        .strip_prefix(VERSION)
        .and_then(|rest| rest.strip_prefix('.'))
        .ok_or_else(|| anyhow!("unknown vault format"))?;
    let raw = B64.decode(body)?;
    if raw.len() < aead::NONCEBYTES + aead::TAGBYTES {
        bail!("truncated vault data");
    }
    let (nonce, cipher) = raw.split_at(aead::NONCEBYTES);
    let nonce = aead::Nonce::from_slice(nonce).ok_or_else(|| anyhow!("bad nonce"))?;
    aead::open(cipher, Some(context), &nonce, key).map_err(|_| anyhow!("vault data does not open"))
}

fn context(purpose: &str, account: &str, name: &str) -> Vec<u8> {
    // Lengths first, so no two (account, name) pairs share a context.
    format!("ccvault/{VERSION}/{purpose}/{}:{account}/{}:{name}", account.len(), name.len())
        .into_bytes()
}

// ---- Passphrase ----

/// What the server keeps to let a passphrase recover the vault key.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Header {
    pub kdf: String,
    pub ops: u32,
    pub mem: u32,
    pub salt: String,
    pub wrapped_key: String,
    pub key_id: String,
}

fn passphrase_key(passphrase: &str, salt: &argon::Salt, ops: u32, mem: u32) -> ResultType<aead::Key> {
    let mut key = aead::Key([0; aead::KEYBYTES]);
    argon::derive_key(
        &mut key.0,
        passphrase.as_bytes(),
        salt,
        argon::OpsLimit(ops as usize),
        argon::MemLimit(mem as usize),
    )
    .map_err(|_| anyhow!("Argon2id failed"))?;
    Ok(key)
}

pub fn check_passphrase(passphrase: &str) -> ResultType<()> {
    if passphrase.chars().count() < MIN_PASSPHRASE_CHARS {
        bail!("passphrase too short");
    }
    Ok(())
}

/// A header sealing `key` under `passphrase`. Slow on purpose (Argon2id).
pub fn wrap(account: &str, key: &VaultKey, passphrase: &str) -> ResultType<Header> {
    check_passphrase(passphrase)?;
    let salt = argon::gen_salt();
    let kek = passphrase_key(passphrase, &salt, OPS, MEM)?;
    Ok(Header {
        kdf: "argon2id13".into(),
        ops: OPS,
        mem: MEM,
        salt: B64.encode(salt.0),
        wrapped_key: seal(&kek, &context("wrap", account, ""), key.as_bytes()),
        key_id: key.id(),
    })
}

/// The vault key from `header`, or an error for a wrong passphrase. Refuses
/// parameters weaker than the minimum, so a server cannot make a guess cheap.
pub fn unwrap(account: &str, header: &Header, passphrase: &str) -> ResultType<VaultKey> {
    if header.kdf != "argon2id13"
        || header.ops < MIN_OPS
        || header.mem < MIN_MEM
        || header.mem > MAX_MEM
        || header.ops > 16
    {
        bail!("unsupported vault parameters");
    }
    let salt = argon::Salt::from_slice(&B64.decode(&header.salt)?)
        .ok_or_else(|| anyhow!("bad salt"))?;
    let kek = passphrase_key(passphrase, &salt, header.ops, header.mem)?;
    let key = VaultKey::from_bytes(&open(&kek, &context("wrap", account, ""), &header.wrapped_key)?)?;
    if key.id() != header.key_id {
        bail!("vault key does not match its header");
    }
    Ok(key)
}

// ---- Items ----

pub fn seal_item(account: &str, key: &VaultKey, name: &str, plain: &[u8]) -> String {
    seal(&key.0, &context("item", account, name), plain)
}

pub fn open_item(account: &str, key: &VaultKey, name: &str, sealed: &str) -> ResultType<Vec<u8>> {
    open(&key.0, &context("item", account, name), sealed)
}

// ---- Device approval (X25519 + ML-KEM-768) ----

type DecapsulationKey = <MlKem768 as KemCore>::DecapsulationKey;
type EncapsulationKey = <MlKem768 as KemCore>::EncapsulationKey;

/// Kept by the device asking to join until the answer arrives.
pub struct Joiner {
    x_secret: x25519::Scalar,
    kem_secret: DecapsulationKey,
    pub request: JoinRequest,
}

/// Posted through the server by the device asking to join.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct JoinRequest {
    pub x25519: String,
    pub mlkem768: String,
}

/// Posted back by an unlocked device.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct JoinAnswer {
    pub x25519: String,
    pub mlkem768_ct: String,
    pub wrapped_key: String,
}

impl Joiner {
    pub fn new() -> Self {
        let mut secret = [0u8; x25519::SCALARBYTES];
        hbb_common::sodiumoxide::randombytes::randombytes_into(&mut secret);
        let x_secret = x25519::Scalar(secret);
        let x_public = x25519::scalarmult_base(&x_secret);
        let (kem_secret, kem_public) = MlKem768::generate(&mut hbb_common::rand::rngs::OsRng);
        let request = JoinRequest {
            x25519: B64.encode(x_public.0),
            mlkem768: B64.encode(kem_public.as_bytes()),
        };
        Self { x_secret, kem_secret, request }
    }

    /// The vault key from an answer to this request.
    pub fn finish(&self, account: &str, answer: &JoinAnswer) -> ResultType<VaultKey> {
        let their = x25519::GroupElement::from_slice(&B64.decode(&answer.x25519)?)
            .ok_or_else(|| anyhow!("bad X25519 key"))?;
        let x_shared = x25519::scalarmult(&self.x_secret, &their)
            .map_err(|_| anyhow!("X25519 failed"))?;
        let ct_bytes = B64.decode(&answer.mlkem768_ct)?;
        let ct = ml_kem::Ciphertext::<MlKem768>::try_from(ct_bytes.as_slice())
            .map_err(|_| anyhow!("bad ML-KEM ciphertext"))?;
        let kem_shared = self
            .kem_secret
            .decapsulate(&ct)
            .map_err(|_| anyhow!("ML-KEM failed"))?;
        let key = approval_key(account, &self.request, answer, &x_shared.0, kem_shared.as_slice())?;
        VaultKey::from_bytes(&open(&key, &context("approve", account, ""), &answer.wrapped_key)?)
    }
}

/// The code both screens show for `request`: six digits from a hash of its
/// public keys, for the user to compare before approving.
pub fn approval_code(account: &str, request: &JoinRequest) -> ResultType<String> {
    let mut state = generichash::State::new(Some(32), Some(b"ccvault-v1-approval-code"))
        .map_err(|_| anyhow!("hash"))?;
    for part in [account.as_bytes(), request.x25519.as_bytes(), request.mlkem768.as_bytes()] {
        state.update(&(part.len() as u64).to_be_bytes()).map_err(|_| anyhow!("hash"))?;
        state.update(part).map_err(|_| anyhow!("hash"))?;
    }
    let digest = state.finalize().map_err(|_| anyhow!("hash"))?;
    let n = u32::from_be_bytes(digest.as_ref()[..4].try_into()?) % 1_000_000;
    Ok(format!("{n:06}"))
}

/// An unlocked device's answer to `request`, which the user has approved.
pub fn approve(account: &str, key: &VaultKey, request: &JoinRequest) -> ResultType<JoinAnswer> {
    let their_x = x25519::GroupElement::from_slice(&B64.decode(&request.x25519)?)
        .ok_or_else(|| anyhow!("bad X25519 key"))?;
    let ek_bytes = B64.decode(&request.mlkem768)?;
    let ek_encoded = ml_kem::Encoded::<EncapsulationKey>::try_from(ek_bytes.as_slice())
        .map_err(|_| anyhow!("bad ML-KEM key"))?;
    let ek = EncapsulationKey::from_bytes(&ek_encoded);
    let mut secret = [0u8; x25519::SCALARBYTES];
    hbb_common::sodiumoxide::randombytes::randombytes_into(&mut secret);
    let mine = x25519::Scalar(secret);
    let x_shared = x25519::scalarmult(&mine, &their_x).map_err(|_| anyhow!("X25519 failed"))?;
    let (ct, kem_shared) = ek
        .encapsulate(&mut hbb_common::rand::rngs::OsRng)
        .map_err(|_| anyhow!("ML-KEM failed"))?;
    let mut answer = JoinAnswer {
        x25519: B64.encode(x25519::scalarmult_base(&mine).0),
        mlkem768_ct: B64.encode(ct.as_slice()),
        wrapped_key: String::new(),
    };
    let wrap_key = approval_key(account, request, &answer, &x_shared.0, kem_shared.as_slice())?;
    answer.wrapped_key = seal(&wrap_key, &context("approve", account, ""), key.as_bytes());
    Ok(answer)
}

/// Both shared secrets and the whole exchange, through keyed BLAKE2b.
fn approval_key(
    account: &str,
    request: &JoinRequest,
    answer: &JoinAnswer,
    x_shared: &[u8],
    kem_shared: &[u8],
) -> ResultType<aead::Key> {
    let mut state = generichash::State::new(Some(aead::KEYBYTES), Some(b"ccvault-v1-approval-key"))
        .map_err(|_| anyhow!("hash"))?;
    for part in [
        x_shared,
        kem_shared,
        account.as_bytes(),
        request.x25519.as_bytes(),
        request.mlkem768.as_bytes(),
        answer.x25519.as_bytes(),
        answer.mlkem768_ct.as_bytes(),
    ] {
        state.update(&(part.len() as u64).to_be_bytes()).map_err(|_| anyhow!("hash"))?;
        state.update(part).map_err(|_| anyhow!("hash"))?;
    }
    let digest = state.finalize().map_err(|_| anyhow!("hash"))?;
    aead::Key::from_slice(digest.as_ref()).ok_or_else(|| anyhow!("hash length"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn passphrase_round_trip_and_wrong_passphrase() {
        let key = VaultKey::generate();
        let header = wrap("alice", &key, "correct horse").unwrap();
        assert_eq!(unwrap("alice", &header, "correct horse").unwrap().as_bytes(), key.as_bytes());
        assert_eq!(header.key_id, key.id());
        assert_ne!(key.id(), VaultKey::generate().id());
        assert!(unwrap("alice", &header, "wrong horse!").is_err());
        // Bound to the account.
        assert!(unwrap("bob", &header, "correct horse").is_err());
        assert!(wrap("alice", &key, "short").is_err());
    }

    #[test]
    fn weak_parameters_from_the_server_are_refused() {
        let key = VaultKey::generate();
        let mut header = wrap("alice", &key, "correct horse").unwrap();
        header.ops = 1;
        assert!(unwrap("alice", &header, "correct horse").is_err());
        header.ops = OPS;
        header.mem = 1 << 20;
        assert!(unwrap("alice", &header, "correct horse").is_err());
    }

    #[test]
    fn items_are_bound_to_name_and_account() {
        let key = VaultKey::generate();
        let sealed = seal_item("alice", &key, "tailscale", b"tskey-secret");
        assert_eq!(open_item("alice", &key, "tailscale", &sealed).unwrap(), b"tskey-secret");
        assert!(open_item("alice", &key, "relay", &sealed).is_err());
        assert!(open_item("bob", &key, "tailscale", &sealed).is_err());
        assert!(open_item("alice", &VaultKey::generate(), "tailscale", &sealed).is_err());
        // Two seals of the same data differ (fresh nonce).
        assert_ne!(sealed, seal_item("alice", &key, "tailscale", b"tskey-secret"));
        let mut tampered = sealed.clone();
        tampered.pop();
        tampered.push(if sealed.ends_with('A') { 'B' } else { 'A' });
        assert!(open_item("alice", &key, "tailscale", &tampered).is_err());
    }

    #[test]
    fn device_approval_hands_over_the_key() {
        let key = VaultKey::generate();
        let joiner = Joiner::new();
        let code = approval_code("alice", &joiner.request).unwrap();
        assert_eq!(code.len(), 6);
        let answer = approve("alice", &key, &joiner.request).unwrap();
        assert_eq!(joiner.finish("alice", &answer).unwrap().as_bytes(), key.as_bytes());
        // Another account, or a tampered answer, does not open.
        assert!(joiner.finish("bob", &answer).is_err());
        let mut swapped = answer.clone();
        swapped.x25519 = Joiner::new().request.x25519;
        assert!(joiner.finish("alice", &swapped).is_err());
    }

    #[test]
    fn a_server_swapping_the_request_changes_the_code() {
        let real = Joiner::new();
        let fake = Joiner::new();
        assert_ne!(
            approval_code("alice", &real.request).unwrap(),
            approval_code("alice", &fake.request).unwrap()
        );
        // The answer for the server's keys does not open for the real device.
        let answer = approve("alice", &VaultKey::generate(), &fake.request).unwrap();
        assert!(real.finish("alice", &answer).is_err());
    }
}

pub mod client {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/vault_client.rs"));
}

#[cfg(test)]
mod wire {
    /// Manual: prints a header, join request and answer for the server's
    /// shape checks (cc-remote-server/sync/vault.py).
    #[test]
    #[ignore]
    fn print_wire_samples() {
        let key = super::VaultKey::generate();
        let joiner = super::Joiner::new();
        let answer = super::approve("alice", &key, &joiner.request).unwrap();
        println!("WIRE {}", serde_json::json!({
            "header": super::wrap("alice", &key, "correct horse").unwrap(),
            "request": joiner.request,
            "answer": answer,
            "item": super::seal_item("alice", &key, "tailscale", b"x"),
        }));
    }
}
