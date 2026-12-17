//! Encrypting, signing and making keys.

use pgp::composed::{ArmorOptions, EncryptionCaps, KeyType, MessageBuilder, SecretKeyParamsBuilder, SubkeyParamsBuilder};
use pgp::crypto::{ecc_curve::ECCCurve, sym::SymmetricKeyAlgorithm};
use pgp::types::{EncryptionKey, EskType, Fingerprint, PublicParams, SigningKey};
use rand::thread_rng;

use super::*;

pub struct Encrypted {
    /// As text, ready for mail.
    pub data: Vec<u8>,
    pub is_signed: bool,
}

/// The part of someone's key that a message to them is encrypted to.
enum Target<'a> {
    Primary(&'a PublicKey),
    Subkey(&'a PublicSubkey),
}

impl Target<'_> {
    fn fingerprint(&self) -> Fingerprint {
        match self { Target::Primary(key) => key.fingerprint(), Target::Subkey(key) => key.fingerprint() }
    }

    /// Only rPGP knows for sure which keys it can encrypt to, so try.
    fn works(&self) -> bool {
        let params = match self { Target::Primary(key) => key.public_params(), Target::Subkey(key) => key.public_params() };
        match params {
            // Shorter than 2048 bits, which is too weak. Nearly all of the length is the modulus.
            PublicParams::RSA(_) if params.write_len() < 2048 / 8 => return false,
            PublicParams::RSA(_) | PublicParams::ECDH(_) | PublicParams::X25519(_) | PublicParams::X448(_) => {}
            _ => return false,
        }
        let sample = [0; 32];
        match self {
            Target::Primary(key) => key.encrypt(thread_rng(), &sample, EskType::V3_4).is_ok(),
            Target::Subkey(key) => key.encrypt(thread_rng(), &sample, EskType::V3_4).is_ok(),
        }
    }
}

/// The newest part of the key that may and can be encrypted to right now.
fn target<'a>(key: &'a SignedPublicKey, identity: &Identity) -> Option<Target<'a>> {
    let now = now();
    let mut subkeys: Vec<_> = key.public_subkeys.iter().enumerate()
        .filter(|(index, _)| allows(key, identity, Some(*index), Purpose::Encrypt, now)).map(|(_, sub)| &sub.key).collect();
    subkeys.sort_by_key(|key| std::cmp::Reverse(key.created_at().as_secs()));
    let primary = Some(Target::Primary(&key.primary_key)).filter(|_| allows(key, identity, None, Purpose::Encrypt, now));
    subkeys.into_iter().map(Target::Subkey).chain(primary).find(Target::works)
}

/// Whether a message can be encrypted to this key right now.
pub fn can_encrypt(certificate: &[u8]) -> bool {
    read_certificates(&[certificate]).first().is_some_and(|key| target(key, &Identity::of(key)).is_some())
}

/// Encrypts `data` to every recipient, or to nobody: without a usable key for each, it fails.
///
/// `hidden` recipients can open the message too, but it doesn't name their keys. Signs with
/// `signer` if that key may sign.
pub fn encrypt(
    data: &[u8], recipients: &[&[u8]], hidden: &[&[u8]], signer: Option<(&[u8], &str)>,
) -> Result<Encrypted, Failure> {
    let (named, unnamed) = (read_certificates(recipients), read_certificates(hidden));
    if recipients.is_empty() || named.len() != recipients.len() || unnamed.len() != hidden.len() {
        return Err(Failure::NoKey);
    }
    let mut targets: Vec<(Target, bool)> = Vec::new();
    let mut everyone_reads_aes256 = true;
    for (key, is_hidden) in named.iter().map(|key| (key, false)).chain(unnamed.iter().map(|key| (key, true))) {
        let identity = Identity::of(key);
        let target = target(key, &identity).ok_or(Failure::NoKey)?;
        // Every program reads AES-128, so that's the fallback for keys that list what they support.
        let ciphers = identity.newest.map_or(&[][..], |about_key| about_key.preferred_symmetric_algs());
        everyone_reads_aes256 &= ciphers.is_empty() || ciphers.contains(&SymmetricKeyAlgorithm::AES256);
        // Someone who is both named and hidden is already named.
        if !targets.iter().any(|(other, _)| other.fingerprint() == target.fingerprint()) {
            targets.push((target, is_hidden));
        }
    }

    let secret = signer.and_then(|(key, _)| SignedSecretKey::from_bytes(key).ok());
    let signing_key = secret.as_ref().and_then(signing_key);
    let cipher = if everyone_reads_aes256 { SymmetricKeyAlgorithm::AES256 } else { SymmetricKeyAlgorithm::AES128 };
    let mut builder = MessageBuilder::from_bytes("", data.to_vec()).seipd_v1(thread_rng(), cipher);
    for (target, is_hidden) in &targets {
        let added = match (target, is_hidden) {
            (Target::Primary(key), false) => builder.encrypt_to_key(thread_rng(), key),
            (Target::Primary(key), true) => builder.encrypt_to_key_anonymous(thread_rng(), key),
            (Target::Subkey(key), false) => builder.encrypt_to_key(thread_rng(), key),
            (Target::Subkey(key), true) => builder.encrypt_to_key_anonymous(thread_rng(), key),
        };
        added.map_err(|_| Failure::Internal)?;
    }
    if let Some(key) = signing_key {
        let password = Password::from(signer.map_or("", |(_, password)| password));
        builder.sign(key, password, HashAlgorithm::Sha512);
    }
    let data = builder.to_armored_string(thread_rng(), ArmorOptions::default()).map_err(|_| Failure::Internal)?;
    Ok(Encrypted { data: data.into_bytes(), is_signed: signing_key.is_some() })
}

/// The newest part of the user's key that may sign right now and is on this device.
fn signing_key(secret: &SignedSecretKey) -> Option<&dyn SigningKey> {
    let (public, now) = (secret.to_public_key(), now());
    let identity = Identity::of(&public);
    let allowed = |subkey: Option<usize>| allows(&public, &identity, subkey, Purpose::Sign, now);
    let mut best: Option<(u32, &dyn SigningKey)> = None;
    for sub in &secret.secret_subkeys {
        let Some(index) = public.public_subkeys.iter().position(|other| other.key.fingerprint() == sub.key.fingerprint()) else { continue };
        let made = sub.key.created_at().as_secs();
        if allowed(Some(index)) && best.is_none_or(|(other, _)| made > other) {
            best = Some((made, &sub.key));
        }
    }
    best.map(|(_, key)| key).or_else(|| allowed(None).then_some(&secret.primary_key as &dyn SigningKey))
}

/// Makes a new key for the user. Every OpenPGP program of the last ten years can use this kind.
pub fn generate(user_id: &str) -> Result<Key, Failure> {
    let make = || {
        let encryption = SubkeyParamsBuilder::default()
            .key_type(KeyType::ECDH(ECCCurve::Curve25519Legacy)).can_encrypt(EncryptionCaps::All).build().ok()?;
        SecretKeyParamsBuilder::default()
            .key_type(KeyType::Ed25519Legacy).can_certify(true).can_sign(true).primary_user_id(user_id.into())
            .preferred_symmetric_algorithms([SymmetricKeyAlgorithm::AES256, SymmetricKeyAlgorithm::AES128].into_iter().collect())
            .preferred_hash_algorithms([HashAlgorithm::Sha512, HashAlgorithm::Sha256].into_iter().collect())
            .subkeys(vec![encryption]).build().ok()?.generate(thread_rng()).ok()?.to_bytes().ok()
    };
    read_keys(&make().ok_or(Failure::Internal)?, "")?.pop().ok_or(Failure::Internal)
}

/// The public half as text, to give to other people.
pub fn export_public(key: &[u8]) -> Result<Vec<u8>, Failure> {
    let key = read_certificates(&[key]).pop().ok_or(Failure::Damaged)?;
    key.to_armored_bytes(ArmorOptions::default()).map_err(|_| Failure::Internal)
}

/// The whole key as text, locked with a new password.
pub fn export_secret(key: &[u8], password: &str, new_password: &str) -> Result<Vec<u8>, Failure> {
    if new_password.is_empty() {
        return Err(Failure::WrongPassword);
    }
    let mut key = SignedSecretKey::from_bytes(key).map_err(|_| Failure::Damaged)?;
    let (old, new) = (Password::from(password), Password::from(new_password));
    // A part that isn't on this device, such as a main key kept elsewhere, has nothing to lock.
    let mut locked = 0;
    if key.primary_key.remove_password(&old).is_ok() {
        key.primary_key.set_password(thread_rng(), &new).map_err(|_| Failure::Internal)?;
        locked += 1;
    }
    for sub in &mut key.secret_subkeys {
        if sub.key.remove_password(&old).is_ok() {
            sub.key.set_password(thread_rng(), &new).map_err(|_| Failure::Internal)?;
            locked += 1;
        }
    }
    if locked == 0 { return Err(Failure::WrongPassword) }
    key.to_armored_bytes(ArmorOptions::default()).map_err(|_| Failure::Internal)
}

/// Only what's needed to write to `address`, small enough to send along in a header.
pub fn minimal(key: &[u8], address: &str) -> Result<Vec<u8>, Failure> {
    let mut key = read_certificates(&[key]).pop().ok_or(Failure::Damaged)?;
    let identity = Identity::of(&key);
    let chosen = match target(&key, &identity).ok_or(Failure::NoKey)? {
        Target::Subkey(sub) => Some(sub.fingerprint()),
        Target::Primary(_) => None,
    };
    let address = address.to_lowercase();
    let names_address = |id: &[u8]| String::from_utf8_lossy(id).to_lowercase().contains(&address);
    let primary = key.primary_key.clone();
    key.details.users.retain(|user| names_address(user.id.id()));
    key.details.users.truncate(1);
    for user in &mut key.details.users {
        keep_newest(&mut user.signatures, |signature| signature.verify_certification(&primary, Tag::UserId, &user.id).is_ok());
    }
    keep_newest(&mut key.details.direct_signatures, |signature| signature.verify_key(&primary).is_ok());
    key.details.user_attributes.clear();
    key.public_subkeys.retain(|sub| Some(sub.key.fingerprint()) == chosen);
    for sub in &mut key.public_subkeys {
        let part = sub.key.clone();
        keep_newest(&mut sub.signatures, |signature| signature.verify_subkey_binding(&primary, &part).is_ok());
    }
    let data = key.to_bytes().map_err(|_| Failure::Internal)?;
    if can_encrypt(&data) { Ok(data) } else { Err(Failure::NoKey) }
}

fn keep_newest(signatures: &mut Vec<Signature>, is_own: impl Fn(&Signature) -> bool) {
    signatures.retain(is_own);
    signatures.sort_by_key(|signature| std::cmp::Reverse(created(signature)));
    signatures.truncate(1);
}
