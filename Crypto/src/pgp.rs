use std::io::Read;
use std::time::SystemTime;

use pgp::composed::{
    DecryptionOptions, Deserializable, DetachedSignature, Message, PublicOrSecret, SignedPublicKey, SignedSecretKey,
    TheRing,
};
use pgp::crypto::hash::HashAlgorithm;
use pgp::errors::Error;
use pgp::packet::{KeyFlags, PublicKey, PublicSubkey, RevocationCode, Signature, SignatureType};
use pgp::ser::Serialize;
use pgp::types::{KeyDetails, Password, Tag, Timestamp, VerifyingKey};

use crate::{Failure, MAX_PLAINTEXT, Opened, Verdict};

mod writing;
pub use writing::{Encrypted, can_encrypt, encrypt, export_public, export_secret, generate, minimal};

/// One key from a file the user chose.
#[derive(Debug)]
pub struct Key {
    pub data: Vec<u8>,
    pub is_secret: bool,
    pub fingerprint: String,
    /// Only names the key's owner has confirmed with a signature.
    pub user_ids: Vec<String>,
}

/// Reads all keys in a file. Secret keys must open with `password`, or without one.
pub fn read_keys(file: &[u8], password: &str) -> Result<Vec<Key>, Failure> {
    const START: &[u8] = b"-----BEGIN PGP ";
    // A text file may hold several blocks, one after the other.
    let starts: Vec<usize> = file.windows(START.len()).enumerate().filter(|(_, part)| *part == START).map(|(at, _)| at).collect();
    let blocks: Vec<&[u8]> = if starts.is_empty() {
        vec![file]
    } else {
        let ends = starts.iter().skip(1).copied().chain([file.len()]);
        starts.iter().zip(ends).map(|(start, end)| &file[*start..end]).collect()
    };
    let keys = blocks.into_iter().filter_map(|block| Some(PublicOrSecret::from_reader_many_buf(block).ok()?.0)).flatten();
    let mut result = Vec::new();
    for key in keys.take(200) {
        let Ok(key) = key else { continue };
        let (public, data) = match &key {
            PublicOrSecret::Public(key) => (key.clone(), key.to_bytes()),
            PublicOrSecret::Secret(key) => {
                if !unlocks(key, password) {
                    return Err(Failure::WrongPassword);
                }
                (key.to_public_key(), key.to_bytes())
            }
        };
        let identity = Identity::of(&public);
        if identity.newest.is_none() {
            continue; // Nothing shows that this key belongs to anyone.
        }
        result.push(Key {
            data: data.map_err(|_| Failure::Damaged)?,
            is_secret: matches!(key, PublicOrSecret::Secret(_)),
            fingerprint: public.fingerprint().to_string().to_uppercase(),
            user_ids: identity.user_ids,
        });
    }
    if result.is_empty() { Err(Failure::Damaged) } else { Ok(result) }
}

/// Whether the password opens the parts that can be opened. The main key may be kept elsewhere.
fn unlocks(key: &SignedSecretKey, password: &str) -> bool {
    [Password::from(password), Password::empty()].iter().any(|password| {
        key.primary_key.unlock(password, |_, _| Ok(())).is_ok_and(|inner| inner.is_ok())
            || key.secret_subkeys.iter().any(|sub| sub.key.unlock(password, |_, _| Ok(())).is_ok_and(|inner| inner.is_ok()))
    })
}

pub fn decrypt(message: &[u8], secrets: &[(&[u8], &str)], certificates: &[&[u8]]) -> Result<Opened, Failure> {
    let (message, _) = Message::from_reader(message).map_err(|_| Failure::Damaged)?;
    if !message.is_encrypted() {
        return Err(Failure::Damaged);
    }
    let keys: Vec<SignedSecretKey> =
        secrets.iter().filter_map(|(data, _)| SignedSecretKey::from_bytes(*data).ok()).collect();
    let mut passwords: Vec<Password> = secrets.iter().map(|(_, password)| Password::from(*password)).collect();
    passwords.push(Password::empty());
    let ring = TheRing {
        secret_keys: keys.iter().collect(),
        key_passwords: passwords.iter().collect(),
        // GnuPG's own format is authenticated. The old one without any protection stays refused.
        decrypt_options: DecryptionOptions::new().enable_gnupg_aead(),
        ..Default::default()
    };
    let (mut message, _) = message.decrypt_the_ring(ring, true).map_err(|error| match error {
        Error::MissingKey { .. } => Failure::NoKey,
        _ => Failure::Damaged,
    })?;
    for _ in 0..4 {
        if !message.is_compressed() {
            break;
        }
        message = message.decompress().map_err(|_| Failure::Damaged)?;
    }
    if message.is_encrypted() || message.is_compressed() {
        return Err(Failure::Damaged);
    }

    let data = read_all(&mut message)?;
    let (verdict, signer) = verdict_on_message(&message, &read_certificates(certificates));
    Ok(Opened { data, is_tamper_proof: true, verdict, signer, ..Default::default() })
}

/// Checks a signature that was sent separately from what it signs.
pub fn verify(data: &[u8], signature: &[u8], certificates: &[&[u8]]) -> Result<Opened, Failure> {
    let (signatures, _) = DetachedSignature::from_reader_many_buf(signature).map_err(|_| Failure::Damaged)?;
    let certificates = read_certificates(certificates);
    let mut best = (Verdict::UnknownKey, Vec::new());
    for signature in signatures.take(20).flatten() {
        let found = judge(&signature.signature, &certificates, |key| match key {
            Candidate::Primary(key) => signature.signature.verify(key, data).is_ok(),
            Candidate::Subkey(key) => signature.signature.verify(key, data).is_ok(),
        });
        best = better(best, found);
    }
    Ok(Opened { verdict: best.0, signer: best.1, ..Default::default() })
}

fn read_all(message: &mut Message<'_>) -> Result<Vec<u8>, Failure> {
    let mut data = Vec::new();
    message.by_ref().take(MAX_PLAINTEXT as u64 + 1).read_to_end(&mut data).map_err(|_| Failure::Damaged)?;
    if data.len() > MAX_PLAINTEXT { Err(Failure::TooLarge) } else { Ok(data) }
}

fn read_certificates(certificates: &[&[u8]]) -> Vec<SignedPublicKey> {
    certificates
        .iter()
        .filter_map(|data| match PublicOrSecret::from_reader_many_buf(*data).ok()?.0.next()?.ok()? {
            PublicOrSecret::Public(key) => Some(key),
            PublicOrSecret::Secret(key) => Some(key.to_public_key()),
        })
        .collect()
}

fn verdict_on_message(message: &Message<'_>, certificates: &[SignedPublicKey]) -> (Verdict, Vec<String>) {
    let Message::Signed { reader, .. } = message else { return Default::default() };
    let mut best = (Verdict::UnknownKey, Vec::new());
    for index in 0..reader.num_signatures().unwrap_or(0).min(20) {
        let Ok(Some(signature)) = reader.signature(index) else { continue };
        let found = judge(signature, certificates, |key| match key {
            Candidate::Primary(key) => message.verify_nested_explicit(index, key).is_ok(),
            Candidate::Subkey(key) => message.verify_nested_explicit(index, key).is_ok(),
        });
        best = better(best, found);
    }
    best
}

type Judgement = (Verdict, Vec<String>);

fn better(a: Judgement, b: Judgement) -> Judgement {
    if b.0 > a.0 { b } else { a }
}

// MARK: Policy. rPGP checks the mathematics and leaves these rules to its caller.

enum Candidate<'a> {
    Primary(&'a PublicKey),
    Subkey(&'a PublicSubkey),
}

fn judge(signature: &Signature, certificates: &[SignedPublicKey], verifies: impl Fn(&Candidate) -> bool) -> Judgement {
    let is_issuer = |key: &dyn VerifyingKey| {
        let fingerprints = signature.issuer_fingerprint();
        if !fingerprints.is_empty() {
            return fingerprints.iter().any(|issuer| **issuer == key.fingerprint());
        }
        signature.issuer_key_id().iter().any(|issuer| **issuer == key.legacy_key_id())
    };
    let mut best = (Verdict::UnknownKey, Vec::new());
    for certificate in certificates {
        let primary = std::iter::once((Candidate::Primary(&certificate.primary_key), None))
            .filter(|_| is_issuer(&certificate.primary_key));
        let subkeys = certificate.public_subkeys.iter().enumerate().filter(|(_, sub)| is_issuer(&sub.key));
        for (candidate, index) in primary.chain(subkeys.map(|(index, sub)| (Candidate::Subkey(&sub.key), Some(index)))) {
            let identity = Identity::of(certificate);
            let verdict = if !verifies(&candidate) {
                Verdict::Mismatch
            } else if is_acceptable(signature, certificate, &identity, index) {
                Verdict::Valid
            } else {
                Verdict::Unacceptable
            };
            let mut signer = vec![certificate.fingerprint().to_string().to_uppercase()];
            signer.extend(identity.user_ids);
            best = better(best, (verdict, signer));
        }
    }
    best
}

fn now() -> u32 {
    Timestamp::try_from(SystemTime::now()).map_or(u32::MAX, Timestamp::as_secs)
}

fn is_strong(signature: &Signature) -> bool {
    !matches!(
        signature.hash_alg(),
        None | Some(HashAlgorithm::None | HashAlgorithm::Md5 | HashAlgorithm::Sha1 | HashAlgorithm::Ripemd160)
    )
}

fn created(signature: &Signature) -> u32 {
    signature.created().map_or(0, Timestamp::as_secs)
}

fn expires(start: u32, duration: Option<pgp::types::ExpirationDuration>) -> u32 {
    match duration.and_then(|duration| duration.as_secs()) {
        Some(seconds) if seconds > 0 => start.saturating_add(seconds),
        _ => u32::MAX,
    }
}

/// What the owner has said about their key. Statements by other people are ignored.
struct Identity<'a> {
    /// The newest statement about the whole key, which sets its expiry and purpose.
    newest: Option<&'a Signature>,
    user_ids: Vec<String>,
}

impl<'a> Identity<'a> {
    fn of(key: &'a SignedPublicKey) -> Self {
        let primary = &key.primary_key;
        let mut newest: Option<&Signature> = None;
        let mut consider = |signature: &'a Signature| {
            if newest.is_none_or(|old| created(signature) > created(old)) {
                newest = Some(signature);
            }
        };
        for signature in &key.details.direct_signatures {
            if signature.typ() == Some(SignatureType::Key) && signature.verify_key(primary).is_ok() {
                consider(signature);
            }
        }
        let mut user_ids = Vec::new();
        for user in key.details.users.iter().take(50) {
            let own = user.signatures.iter().take(200).filter(|signature| {
                signature.verify_certification(primary, Tag::UserId, &user.id).is_ok()
            });
            let Some(latest) = own.max_by_key(|signature| created(signature)) else { continue };
            if latest.typ() == Some(SignatureType::CertRevocation) {
                continue;
            }
            consider(latest);
            user_ids.push(String::from_utf8_lossy(user.id.id()).chars().take(300).collect());
        }
        Identity { newest, user_ids }
    }
}

/// Whether the key was allowed to make this signature when it was made.
fn is_acceptable(signature: &Signature, key: &SignedPublicKey, identity: &Identity, subkey: Option<usize>) -> bool {
    let (made, now) = (created(signature), now());
    is_strong(signature)
        && made != 0
        && made <= now.saturating_add(86_400)
        && expires(made, signature.signature_expiration_time()) >= now
        && allows(key, identity, subkey, Purpose::Sign, made)
}

#[derive(Clone, Copy, PartialEq)]
enum Purpose {
    Sign,
    Encrypt,
}

/// Whether the key's owner allowed this part of it to be used for `purpose` at the given time.
fn allows(key: &SignedPublicKey, identity: &Identity, subkey: Option<usize>, purpose: Purpose, at: u32) -> bool {
    let primary = &key.primary_key;
    let Some(about_key) = identity.newest else { return false };
    let start = primary.created_at().as_secs();
    if at < start || at > expires(start, about_key.key_expiration_time()) {
        return false;
    }
    if key.details.revocation_signatures.iter().any(|revocation| revocation.verify_key(primary).is_ok() && applies(revocation, at)) {
        return false;
    }
    let suits = |flags: &KeyFlags| match purpose {
        Purpose::Sign => flags.sign(),
        Purpose::Encrypt => flags.encrypt_comms() || flags.encrypt_storage(),
    };

    let Some(index) = subkey else {
        // Keys from before key purposes existed don't state any.
        let flags = about_key.key_flags();
        return suits(&flags) || !(flags.sign() || flags.certify() || flags.encrypt_comms() || flags.encrypt_storage());
    };
    let subkey = &key.public_subkeys[index];
    let statements: Vec<&Signature> =
        subkey.signatures.iter().filter(|s| s.verify_subkey_binding(primary, &subkey.key).is_ok()).collect();
    if statements.iter().any(|s| s.typ() == Some(SignatureType::SubkeyRevocation) && applies(s, at)) {
        return false;
    }
    let bindings = statements.iter().filter(|s| s.typ() == Some(SignatureType::SubkeyBinding));
    let Some(binding) = bindings.max_by_key(|s| created(s)) else { return false };
    // A signing subkey has to agree that it belongs here, or anyone could claim someone else's signatures.
    let agrees = purpose == Purpose::Encrypt
        || binding.embedded_signature().is_some_and(|s| s.verify_primary_key_binding(&subkey.key, primary).is_ok());
    let start = subkey.key.created_at().as_secs();
    suits(&binding.key_flags()) && agrees && at >= start && at <= expires(start, binding.key_expiration_time())
}

/// A key that was only retired still vouches for what it signed before that. One that may have been
/// stolen doesn't, because the thief could have chosen any date.
fn applies(revocation: &Signature, made: u32) -> bool {
    match revocation.revocation_reason_code() {
        Some(RevocationCode::KeySuperseded | RevocationCode::KeyRetired) => made >= created(revocation),
        _ => true,
    }
}
