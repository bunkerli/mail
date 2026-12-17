//! `tests/samples` holds messages made by several versions of GnuPG and by PGP 10. They come from
//! the openpgp-interop project (see LICENSE there) and from rPGP's own tests.

use std::num::NonZero;
use std::path::PathBuf;

use bunkerli_crypto::pgp::{self as ours, decrypt, read_keys, verify};
use bunkerli_crypto::{Failure, Verdict};
use pgp::composed::{
    DetachedSignature, EncryptionCaps, KeyType, MessageBuilder, SecretKeyParamsBuilder, SignedSecretKey,
    SubkeyParamsBuilder,
};
use pgp::crypto::{hash::HashAlgorithm, sym::SymmetricKeyAlgorithm};
use pgp::packet::{KeyFlags, RevocationCode, SignatureConfig, SignatureType, Subpacket, SubpacketData};
use pgp::ser::Serialize;
use pgp::types::{CompressionAlgorithm, ExpirationDuration, KeyDetails, Password, Timestamp};
use rand::{Rng, SeedableRng, rngs::StdRng, thread_rng};

fn sample(name: &str) -> Vec<u8> {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/samples").join(name);
    std::fs::read(&path).unwrap_or_else(|_| panic!("{path:?}"))
}

/// Reads one string out of the samples' simple JSON.
fn field(json: &str, name: &str) -> Option<String> {
    let rest = json.split_once(&format!("\"{name}\""))?.1.split_once(':')?.1.trim_start().strip_prefix('"')?;
    let mut value = String::new();
    let mut characters = rest.chars();
    loop {
        match characters.next()? {
            '"' => return Some(value),
            '\\' => value.push(match characters.next()? { 'n' => '\n', 'r' => '\r', 't' => '\t', other => other }),
            other => value.push(other),
        }
    }
}

#[test]
fn opens_messages_from_gnupg_and_pgp() {
    let mut opened = 0;
    let folder = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/samples/messages");
    for entry in std::fs::read_dir(folder).unwrap() {
        let name = entry.unwrap().file_name().into_string().unwrap();
        let Some(stem) = name.strip_suffix(".json") else { continue };
        // Elgamal keys were abandoned long ago, and rPGP can't read them.
        if stem == "gnupg-v1-002" { continue }
        let json = String::from_utf8(sample(&format!("messages/{name}"))).unwrap();
        let password = field(&json, "passphrase").unwrap_or_default();
        let secret = sample(&format!("messages/{}", field(&json, "decryptKey").unwrap()));
        let keys = read_keys(&secret, &password).unwrap_or_else(|error| panic!("{stem}: key: {error:?}"));
        assert!(keys.iter().all(|key| key.is_secret && !key.user_ids.is_empty()), "{stem}");
        let secrets: Vec<_> = keys.iter().map(|key| (key.data.as_slice(), password.as_str())).collect();
        let certificates: Vec<Vec<u8>> = field(&json, "verifyKey")
            .map(|name| read_keys(&sample(&format!("messages/{name}")), "").unwrap().into_iter().map(|key| key.data).collect())
            .unwrap_or_default();
        let certificates: Vec<&[u8]> = certificates.iter().map(Vec::as_slice).collect();

        let result = decrypt(&sample(&format!("messages/{stem}.asc")), &secrets, &certificates);
        let result = result.unwrap_or_else(|error| panic!("{stem}: {error:?}"));
        assert_eq!(String::from_utf8_lossy(&result.data).replace("\r\n", "\n"), field(&json, "textcontent").unwrap(), "{stem}");
        assert!(result.is_tamper_proof);
        println!("{stem}: {:?} {:?}", result.verdict, result.signer);
        assert_ne!(result.verdict, Verdict::Mismatch, "{stem}");
        if !certificates.is_empty() { assert!(result.verdict >= Verdict::Unacceptable, "{stem}") }
        opened += 1;
    }
    assert!(opened >= 25, "only {opened}");
}

#[test]
fn opens_the_format_only_gnupg_uses() {
    let bob = read_keys(&sample("ocb/bob.sec.asc"), "").unwrap();
    for name in ["msg_to_bob.asc", "msg_to_bob_multi_chunk.asc"] {
        let opened = decrypt(&sample(&format!("ocb/{name}")), &[(&bob[0].data, "")], &[]).unwrap();
        assert!(!opened.data.is_empty() && opened.is_tamper_proof);
    }
}

// MARK: Keys made for these tests

const YEAR: u32 = 365 * 86_400;
const TEXT: &[u8] = b"Content-Type: text/plain\r\n\r\nMeet at noon.\r\n";

fn ago(seconds: u32) -> Timestamp { Timestamp::from_secs(Timestamp::now().as_secs() - seconds) }
fn none() -> Password { Password::empty() }

fn key(name: &str, password: Option<&str>) -> SignedSecretKey {
    key_signing_with(KeyType::Ed25519Legacy, name, password)
}

fn key_signing_with(signing: KeyType, name: &str, password: Option<&str>) -> SignedSecretKey {
    let password = password.map(String::from);
    let subkeys = vec![
        SubkeyParamsBuilder::default().key_type(KeyType::ECDH(pgp::crypto::ecc_curve::ECCCurve::Curve25519Legacy))
            .can_encrypt(EncryptionCaps::All).created_at(ago(3 * YEAR)).passphrase(password.clone()).build().unwrap(),
        SubkeyParamsBuilder::default().key_type(signing)
            .can_sign(true).created_at(ago(3 * YEAR)).passphrase(password.clone()).build().unwrap(),
    ];
    SecretKeyParamsBuilder::default()
        .key_type(KeyType::Ed25519Legacy).can_certify(true).can_sign(false).created_at(ago(3 * YEAR))
        .primary_user_id(name.into()).passphrase(password).subkeys(subkeys).build().unwrap()
        .generate(thread_rng()).unwrap()
}

fn public(key: &SignedSecretKey) -> Vec<u8> { key.to_public_key().to_bytes().unwrap() }

fn signature(key: &SignedSecretKey, made: Timestamp, hash: HashAlgorithm) -> Vec<u8> {
    let signer = &key.secret_subkeys[1].key;
    let mut config = SignatureConfig::from_key(thread_rng(), signer, SignatureType::Binary).unwrap();
    config.hash_alg = hash;
    config.hashed_subpackets = vec![
        Subpacket::critical(SubpacketData::SignatureCreationTime(made)).unwrap(),
        Subpacket::regular(SubpacketData::IssuerFingerprint(signer.fingerprint())).unwrap(),
    ];
    DetachedSignature::new(config.sign(signer, &none(), TEXT).unwrap()).to_bytes().unwrap()
}

/// A statement by the key about itself.
fn statement(key: &SignedSecretKey, typ: SignatureType, made: Timestamp, more: Vec<SubpacketData>) -> pgp::packet::Signature {
    let mut config = SignatureConfig::from_key(thread_rng(), &key.primary_key, typ).unwrap();
    config.hashed_subpackets = [SubpacketData::SignatureCreationTime(made)].into_iter().chain(more)
        .map(|data| Subpacket::regular(data).unwrap()).collect();
    config.sign_key(&key.primary_key, &none(), &key.primary_key.public_key()).unwrap()
}

fn verdict(key: &SignedSecretKey, signature: &[u8]) -> Verdict {
    verify(TEXT, signature, &[&public(key)]).unwrap().verdict
}

fn encrypt(to: &SignedSecretKey, from: Option<&SignedSecretKey>, data: &[u8]) -> Vec<u8> {
    let mut builder = MessageBuilder::from_bytes("", data.to_vec()).seipd_v1(thread_rng(), SymmetricKeyAlgorithm::AES256);
    builder.encrypt_to_key(thread_rng(), &to.secret_subkeys[0].to_public_for_test()).unwrap();
    builder.compression(CompressionAlgorithm::ZLIB);
    if let Some(from) = from { builder.sign(&from.secret_subkeys[1].key, none(), HashAlgorithm::Sha256); }
    builder.to_vec(thread_rng()).unwrap()
}

trait PublicPart { fn to_public_for_test(&self) -> pgp::composed::SignedPublicSubKey; }
impl PublicPart for pgp::composed::SignedSecretSubKey {
    fn to_public_for_test(&self) -> pgp::composed::SignedPublicSubKey { self.signed_public_key() }
}

#[test]
fn opens_and_names_the_signer() {
    let (ada, bob) = (key("Ada <ada@example.com>", None), key("Bob <bob@example.com>", Some("secret")));
    let message = encrypt(&bob, Some(&ada), TEXT);
    let data = bob.to_bytes().unwrap();
    let opened = decrypt(&message, &[(&data, "secret")], &[&public(&bob), &public(&ada)]).unwrap();
    assert_eq!(opened.data, TEXT);
    assert_eq!(opened.verdict, Verdict::Valid);
    assert_eq!(opened.signer, [ada.fingerprint().to_string().to_uppercase(), "Ada <ada@example.com>".into()]);

    assert_eq!(decrypt(&message, &[(&data, "secret")], &[]).unwrap().verdict, Verdict::UnknownKey);
    assert_eq!(decrypt(&encrypt(&bob, None, TEXT), &[(&data, "secret")], &[]).unwrap().verdict, Verdict::NotSigned);
    assert_eq!(decrypt(&message, &[(&ada.to_bytes().unwrap(), "")], &[]).unwrap_err(), Failure::NoKey);
    assert_eq!(decrypt(&message, &[], &[]).unwrap_err(), Failure::NoKey);
    assert_eq!(read_keys(&data, "wrong").unwrap_err(), Failure::WrongPassword);
    assert!(read_keys(&data, "secret").unwrap()[0].is_secret);

    let text = |key: &SignedSecretKey| key.to_public_key().to_armored_string(Default::default()).unwrap();
    let file = format!("Keys of Ada and Bob:\n{}\n{}", text(&ada), text(&bob));
    let names: Vec<_> = read_keys(file.as_bytes(), "").unwrap().into_iter().map(|key| key.user_ids[0].clone()).collect();
    assert_eq!(names, ["Ada <ada@example.com>", "Bob <bob@example.com>"]);
}

#[test]
fn never_returns_a_changed_message() {
    let (ada, bob) = (key("Ada <ada@example.com>", None), key("Bob <bob@example.com>", None));
    let message = encrypt(&bob, Some(&ada), &TEXT.repeat(20));
    let (data, public) = (bob.to_bytes().unwrap(), public(&ada));
    for position in 0..message.len() {
        let mut changed = message.clone();
        changed[position] ^= 0x01;
        if let Ok(opened) = decrypt(&changed, &[(&data, "")], &[&public]) {
            // A change to the note about which key to use doesn't affect the contents.
            assert_eq!(opened.data, TEXT.repeat(20), "byte {position}");
            assert_eq!(opened.verdict, Verdict::Valid, "byte {position}");
        }
    }
    for length in 0..message.len() {
        assert!(decrypt(&message[..length], &[(&data, "")], &[]).is_err(), "cut to {length}");
    }
}

#[test]
fn refuses_the_old_format_without_protection() {
    // The same message as a packet of the old type, which can be changed without anyone noticing.
    let bob = key("Bob <bob@example.com>", None);
    let message = encrypt(&bob, None, TEXT);
    let start = 2 + usize::from(message[1]);
    assert_eq!(message[start], 0xc0 | 18);
    let mut old = message.clone();
    old[start] = 0xc0 | 9;
    assert_eq!(decrypt(&old, &[(&bob.to_bytes().unwrap(), "")], &[]).unwrap_err(), Failure::Damaged);
}

#[test]
fn checks_separate_signatures() {
    let (ada, eve) = (key("Ada <ada@example.com>", None), key("Eve <eve@example.com>", None));
    let good = signature(&ada, ago(60), HashAlgorithm::Sha256);
    assert_eq!(verdict(&ada, &good), Verdict::Valid);
    assert_eq!(verdict(&eve, &good), Verdict::UnknownKey);
    assert_eq!(verify(b"Something else", &good, &[&public(&ada)]).unwrap().verdict, Verdict::Mismatch);
    let rsa = key_signing_with(KeyType::Rsa(2048), "Ada <ada@example.com>", None);
    assert_eq!(verdict(&rsa, &signature(&rsa, ago(60), HashAlgorithm::Sha256)), Verdict::Valid);
    assert_eq!(verdict(&rsa, &signature(&rsa, ago(60), HashAlgorithm::Sha1)), Verdict::Unacceptable, "weak hash");
    let future = Timestamp::from_secs(Timestamp::now().as_secs() + 30 * 86_400);
    assert_eq!(verdict(&ada, &signature(&ada, future, HashAlgorithm::Sha256)), Verdict::Unacceptable, "from the future");
    assert_eq!(verdict(&ada, &signature(&ada, ago(4 * YEAR), HashAlgorithm::Sha256)), Verdict::Unacceptable, "older than the key");
}

#[test]
fn respects_expired_and_revoked_keys() {
    let (before, after) = (ago(2 * YEAR), ago(60));
    let mut sign_and_certify = KeyFlags::default();
    sign_and_certify.set_certify(true);

    let mut expired = key("Ada <ada@example.com>", None);
    let (old, new) = (signature(&expired, before, HashAlgorithm::Sha256), signature(&expired, after, HashAlgorithm::Sha256));
    assert_eq!((verdict(&expired, &old), verdict(&expired, &new)), (Verdict::Valid, Verdict::Valid));
    let lifetime = ExpirationDuration::from_secs(NonZero::new(2 * YEAR).unwrap());
    let now = Timestamp::now();
    expired.details.direct_signatures.push(statement(
        &expired, SignatureType::Key, now, vec![SubpacketData::KeyExpirationTime(lifetime), SubpacketData::KeyFlags(sign_and_certify)]));
    assert_eq!(verdict(&expired, &old), Verdict::Valid, "made before the key expired");
    assert_eq!(verdict(&expired, &new), Verdict::Unacceptable, "made after the key expired");

    for (reason, expected_old) in [(RevocationCode::KeyRetired, Verdict::Valid), (RevocationCode::KeyCompromised, Verdict::Unacceptable)] {
        let mut revoked = key("Ada <ada@example.com>", None);
        let (old, new) = (signature(&revoked, before, HashAlgorithm::Sha256), signature(&revoked, after, HashAlgorithm::Sha256));
        revoked.details.revocation_signatures.push(statement(
            &revoked, SignatureType::KeyRevocation, ago(YEAR), vec![SubpacketData::RevocationReason(reason, Default::default())]));
        assert_eq!(verdict(&revoked, &old), expected_old, "{reason:?}");
        assert_eq!(verdict(&revoked, &new), Verdict::Unacceptable, "{reason:?}");
    }
}

#[test]
fn impostors_cannot_borrow_a_key_or_a_name() {
    let (ada, mut eve) = (key("Ada <ada@example.com>", None), key("Eve <eve@example.com>", None));
    let signature = signature(&ada, ago(60), HashAlgorithm::Sha256);
    // Eve adds Ada's signing key to her own certificate, to pass off Ada's message as hers.
    let stolen = ada.secret_subkeys[1].signed_public_key().key;
    let mut config = SignatureConfig::from_key(thread_rng(), &eve.primary_key, SignatureType::SubkeyBinding).unwrap();
    let mut flags = KeyFlags::default();
    flags.set_sign(true);
    config.hashed_subpackets = vec![
        Subpacket::regular(SubpacketData::SignatureCreationTime(ago(YEAR))).unwrap(),
        Subpacket::regular(SubpacketData::KeyFlags(flags)).unwrap(),
    ];
    let binding = config.sign_subkey_binding(&eve.primary_key, &eve.primary_key.public_key(), &none(), &stolen).unwrap();
    eve.public_subkeys.push(pgp::composed::SignedPublicSubKey::new(stolen, vec![binding]));
    assert_eq!(verdict(&eve, &signature), Verdict::Unacceptable);

    // A name that the key's owner never confirmed isn't shown.
    let mut eve = key("Eve <eve@example.com>", None);
    eve.details.users.push(ada.details.users[0].clone());
    let keys = read_keys(&public(&eve), "").unwrap();
    assert_eq!(keys[0].user_ids, ["Eve <eve@example.com>"]);
}

#[test]
fn refuses_enormous_contents() {
    let bob = key("Bob <bob@example.com>", None);
    let message = encrypt(&bob, None, &vec![0; bunkerli_crypto::MAX_PLAINTEXT + 1]);
    assert!(message.len() < 1 << 20, "a small message that unpacks to a huge one");
    assert_eq!(decrypt(&message, &[(&bob.to_bytes().unwrap(), "")], &[]).unwrap_err(), Failure::TooLarge);
}

#[test]
fn random_damage_never_panics() {
    let mut random = StdRng::seed_from_u64(7);
    let bob = key("Bob <bob@example.com>", None);
    let (data, message) = (bob.to_bytes().unwrap(), encrypt(&bob, Some(&bob), TEXT));
    let separate = signature(&bob, ago(60), HashAlgorithm::Sha256);
    for _ in 0..3000 {
        let mut damage = |bytes: &[u8]| {
            let mut bytes = bytes.to_vec();
            for _ in 0..random.gen_range(1..6) {
                let position = random.gen_range(0..bytes.len());
                bytes[position] = random.r#gen();
            }
            bytes
        };
        let _ = decrypt(&damage(&message), &[(&data, "")], &[&damage(&data)]);
        let _ = verify(TEXT, &damage(&separate), &[&data]);
        let _ = read_keys(&damage(&data), "");
    }
}

// MARK: Writing

fn names(opened: &bunkerli_crypto::Opened) -> &str { opened.signer.get(1).map_or("", String::as_str) }

#[test]
fn what_we_encrypt_opens_for_every_recipient_and_nobody_else() {
    let ada = ours::generate("Ada <ada@example.com>").unwrap();
    assert!(ada.is_secret && ada.user_ids == ["Ada <ada@example.com>"]);
    let (bob, cat, eve) = (key("Bob <bob@example.com>", Some("secret")), key("Cat <cat@example.com>", None), key("Eve <eve@example.com>", None));
    let secret = |key: &SignedSecretKey| key.to_bytes().unwrap();
    let message = ours::encrypt(TEXT, &[&public(&bob), &ada.data], &[&public(&cat)], Some((&ada.data, ""))).unwrap();
    assert!(message.is_signed && message.data.starts_with(b"-----BEGIN PGP MESSAGE-----"));
    for (key, password) in [(&ada.data, ""), (&secret(&bob), "secret"), (&secret(&cat), "")] {
        let opened = decrypt(&message.data, &[(key, password)], &[&ada.data]).unwrap();
        assert_eq!((opened.data.as_slice(), opened.verdict, names(&opened)), (TEXT, Verdict::Valid, "Ada <ada@example.com>"));
    }
    assert!(decrypt(&message.data, &[(&secret(&eve), "")], &[]).is_err());
    assert!(!String::from_utf8_lossy(&message.data).contains("noon"));

    // The signature is made by the subkey meant for it, and the key's password opens it.
    let message = ours::encrypt(TEXT, &[&ada.data], &[], Some((&secret(&bob), "secret"))).unwrap();
    assert_eq!(decrypt(&message.data, &[(&ada.data, "")], &[&public(&bob)]).unwrap().verdict, Verdict::Valid);
    assert_eq!(ours::encrypt(TEXT, &[&ada.data], &[], Some((&secret(&bob), "wrong"))).err(), Some(Failure::Internal));
}

#[test]
fn hidden_recipients_are_not_named() {
    let (bob, cat) = (key("Bob <bob@example.com>", None), key("Cat <cat@example.com>", None));
    let named = |hidden: &[&[u8]]| {
        let message = ours::encrypt(TEXT, &[&public(&bob)], hidden, None).unwrap();
        assert!(!message.is_signed);
        let (message, _) = pgp::composed::Message::from_reader(message.data.as_slice()).unwrap();
        let pgp::composed::Message::Encrypted { esk, .. } = message else { panic!() };
        esk.iter().map(|esk| match esk {
            pgp::composed::Esk::PublicKeyEncryptedSessionKey(key) => key.id().unwrap().to_string(),
            _ => panic!(),
        }).collect::<Vec<_>>()
    };
    let id = |key: &SignedSecretKey| key.secret_subkeys[0].key.legacy_key_id().to_string();
    assert_eq!(named(&[&public(&cat)]), [id(&bob), "0000000000000000".into()]);
    assert_eq!(named(&[&public(&bob)]), [id(&bob)], "already named, so nothing is added");
}

#[test]
fn only_encrypts_to_keys_that_may_be_used_now() {
    let good = key("Bob <bob@example.com>", None);
    assert!(ours::can_encrypt(&public(&good)));
    let refused = |key: &SignedSecretKey, why: &str| {
        assert!(!ours::can_encrypt(&public(key)), "{why}");
        // One unusable key is enough to stop. Leaving that person out would be a surprise.
        assert_eq!(ours::encrypt(TEXT, &[&public(&good), &public(key)], &[], None).err(), Some(Failure::NoKey), "{why}");
        assert_eq!(ours::encrypt(TEXT, &[&public(&good)], &[&public(key)], None).err(), Some(Failure::NoKey), "{why}");
    };
    let mut expired = key("Ada <ada@example.com>", None);
    let lifetime = ExpirationDuration::from_secs(NonZero::new(2 * YEAR).unwrap());
    expired.details.direct_signatures.push(statement(&expired, SignatureType::Key, Timestamp::now(), vec![SubpacketData::KeyExpirationTime(lifetime)]));
    refused(&expired, "expired");
    let mut revoked = key("Ada <ada@example.com>", None);
    revoked.details.revocation_signatures.push(statement(
        &revoked, SignatureType::KeyRevocation, ago(60), vec![SubpacketData::RevocationReason(RevocationCode::KeyRetired, Default::default())]));
    refused(&revoked, "revoked");
    let mut signs_only = key("Ada <ada@example.com>", None);
    signs_only.secret_subkeys.remove(0);
    refused(&signs_only, "only signs");
    let mut borrowed = key("Ada <ada@example.com>", None);
    borrowed.secret_subkeys[0] = key("Eve <eve@example.com>", None).secret_subkeys[0].clone();
    refused(&borrowed, "somebody else's subkey");
    assert!(ours::encrypt(TEXT, &[], &[], None).is_err());
    assert!(ours::encrypt(TEXT, &[b"not a key"], &[], None).is_err());

    // Old keys have a single part for everything.
    let old = SecretKeyParamsBuilder::default().key_type(KeyType::Rsa(2048)).can_certify(true).can_sign(true).can_encrypt(EncryptionCaps::All)
        .primary_user_id("Ada <ada@example.com>".into()).build().unwrap().generate(thread_rng()).unwrap();
    let message = ours::encrypt(TEXT, &[&public(&old)], &[], Some((&old.to_bytes().unwrap(), ""))).unwrap();
    assert_eq!(decrypt(&message.data, &[(&old.to_bytes().unwrap(), "")], &[&public(&old)]).unwrap().verdict, Verdict::Valid);
}

#[test]
fn encrypts_to_keys_from_gnupg_and_pgp() {
    let folder = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/samples/messages");
    let (mut used, mut unusable) = (0, Vec::new());
    for entry in std::fs::read_dir(folder).unwrap() {
        let name = entry.unwrap().file_name().into_string().unwrap();
        let Some(stem) = name.strip_suffix(".json") else { continue };
        let json = String::from_utf8(sample(&format!("messages/{name}"))).unwrap();
        let password = field(&json, "passphrase").unwrap_or_default();
        let Ok(keys) = read_keys(&sample(&format!("messages/{}", field(&json, "decryptKey").unwrap())), &password) else { continue };
        for key in keys {
            if !ours::can_encrypt(&key.data) { unusable.push(stem.to_owned()); continue }
            let message = ours::encrypt(TEXT, &[&key.data], &[], Some((&key.data, &password))).unwrap();
            let opened = decrypt(&message.data, &[(&key.data, &password)], &[&key.data]).unwrap();
            assert_eq!(opened.data, TEXT, "{stem}");
            assert_eq!(opened.verdict == Verdict::Valid, message.is_signed, "{stem}");
            used += 1;
        }
    }
    unusable.sort();
    assert_eq!(unusable, ["gnupg-v1-001", "gnupg-v1-003"], "their keys have only 1024 bits");
    assert!(used >= 25, "only {used}");
}

#[test]
fn exports_keys_to_use_elsewhere() {
    let ada = ours::generate("Ada <ada@example.com>").unwrap();
    let public = ours::export_public(&ada.data).unwrap();
    assert!(public.starts_with(b"-----BEGIN PGP PUBLIC KEY BLOCK-----"));
    let read = read_keys(&public, "").unwrap();
    assert!(!read[0].is_secret && read[0].fingerprint == ada.fingerprint);

    let secret = ours::export_secret(&ada.data, "", "a new password").unwrap();
    assert!(secret.starts_with(b"-----BEGIN PGP PRIVATE KEY BLOCK-----"));
    assert_eq!(read_keys(&secret, "").unwrap_err(), Failure::WrongPassword);
    let read = read_keys(&secret, "a new password").unwrap();
    let message = ours::encrypt(TEXT, &[&public], &[], Some((&read[0].data, "a new password"))).unwrap();
    assert_eq!(decrypt(&message.data, &[(&read[0].data, "a new password")], &[&public]).unwrap().verdict, Verdict::Valid);
    // Changing the password of a key that has one already.
    let again = ours::export_secret(&read[0].data, "a new password", "another").unwrap();
    assert!(read_keys(&again, "another").is_ok());
    assert_eq!(ours::export_secret(&read[0].data, "wrong", "another").unwrap_err(), Failure::WrongPassword);
    assert_eq!(ours::export_secret(&ada.data, "", "").unwrap_err(), Failure::WrongPassword, "never without a password");
}

#[test]
fn the_small_key_has_only_what_is_needed() {
    let mut bob = key("Bob <bob@example.com>", None);
    for number in 0..20 {
        let user = pgp::packet::UserId::from_str(Default::default(), format!("Bob <bob{number}@example.org>")).unwrap();
        let signed = user.sign(thread_rng(), &bob.primary_key, &bob.primary_key.public_key(), &none()).unwrap();
        bob.details.users.push(signed);
    }
    let small = ours::minimal(&bob.to_bytes().unwrap(), "BOB@example.com").unwrap();
    assert!(small.len() < 700, "{}", small.len());
    let read = read_keys(&small, "").unwrap();
    assert!(!read[0].is_secret && read[0].user_ids == ["Bob <bob@example.com>"]);
    let message = ours::encrypt(TEXT, &[&small], &[], None).unwrap();
    assert_eq!(decrypt(&message.data, &[(&bob.to_bytes().unwrap(), "")], &[]).unwrap().data, TEXT);
    assert!(ours::minimal(&public(&bob), "someone@example.com").is_err(), "the key isn't for that address");
}
