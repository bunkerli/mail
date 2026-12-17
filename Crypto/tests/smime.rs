use bunkerli_crypto::smime::{self as ours, decrypt, read_identity, verify};
use bunkerli_crypto::{Failure, Verdict};
use openssl::asn1::Asn1Time;
use openssl::bn::BigNum;
use openssl::cms::{CMSOptions, CmsContentInfo};
use openssl::ec::{EcGroup, EcKey};
use openssl::hash::MessageDigest;
use openssl::nid::Nid;
use openssl::pkcs12::Pkcs12;
use openssl::pkey::{PKey, Private};
use openssl::provider::Provider;
use openssl::rsa::Rsa;
use openssl::stack::Stack;
use openssl::symm::Cipher;
use openssl::x509::extension::{ExtendedKeyUsage, KeyUsage, SubjectAlternativeName};
use openssl::x509::{X509, X509Builder, X509Extension, X509NameBuilder};

const TEXT: &[u8] = b"Content-Type: text/plain\r\n\r\nMeet at noon.\r\n";

fn identity(email: &str) -> (X509, PKey<Private>) {
    let key = PKey::from_rsa(Rsa::generate(2048).unwrap()).unwrap();
    (certificate(email, &key, 0, 30, None, None), key)
}

fn certificate(email: &str, key: &PKey<Private>, start: i64, days: u32, usage: Option<X509Extension>, purpose: Option<X509Extension>) -> X509 {
    let mut name = X509NameBuilder::new().unwrap();
    name.append_entry_by_text("CN", email).unwrap();
    let name = name.build();
    let mut builder = X509Builder::new().unwrap();
    builder.set_version(2).unwrap();
    builder.set_serial_number(&BigNum::from_u32(rand::random()).unwrap().to_asn1_integer().unwrap()).unwrap();
    builder.set_subject_name(&name).unwrap();
    builder.set_issuer_name(&name).unwrap();
    builder.set_pubkey(key).unwrap();
    let start = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64 + start * 86_400;
    builder.set_not_before(&Asn1Time::from_unix(start).unwrap()).unwrap();
    builder.set_not_after(&Asn1Time::from_unix(start + i64::from(days) * 86_400).unwrap()).unwrap();
    let names = SubjectAlternativeName::new().email(email).build(&builder.x509v3_context(None, None)).unwrap();
    builder.append_extension(names).unwrap();
    for extension in [usage, purpose].into_iter().flatten() { builder.append_extension(extension).unwrap(); }
    builder.sign(key, MessageDigest::sha256()).unwrap();
    builder.build()
}

fn encrypt(to: &X509) -> Vec<u8> {
    let mut certificates = Stack::new().unwrap();
    certificates.push(to.clone()).unwrap();
    CmsContentInfo::encrypt(&certificates, TEXT, Cipher::aes_256_cbc(), CMSOptions::BINARY).unwrap().to_der().unwrap()
}

#[test]
fn opens_only_with_the_right_key() {
    let ((ada, ada_key), (eve, eve_key)) = (identity("ada@example.com"), identity("eve@example.com"));
    let der = |certificate: &X509, key: &PKey<Private>| (certificate.to_der().unwrap(), key.private_key_to_pkcs8().unwrap());
    let (a, e) = (der(&ada, &ada_key), der(&eve, &eve_key));
    let message = encrypt(&ada);
    let opened = decrypt(&message, &[(&e.0, &e.1), (&a.0, &a.1)]).unwrap();
    assert_eq!(opened.data, TEXT);
    assert!(!opened.is_tamper_proof, "this kind of S/MIME can't notice changes, and has to say so");
    assert_eq!(decrypt(&message, &[(&e.0, &e.1)]).unwrap_err(), Failure::NoKey);
    assert_eq!(decrypt(&message, &[]).unwrap_err(), Failure::NoKey);
    assert_eq!(decrypt(b"not a message", &[(&a.0, &a.1)]).unwrap_err(), Failure::Damaged);
}

#[test]
fn checks_signatures_and_returns_the_certificate() {
    let (ada, key) = identity("ada@example.com");
    let certificate = ada.to_der().unwrap();
    let sign = |flags| CmsContentInfo::sign(Some(&ada), Some(&key), None, Some(TEXT), CMSOptions::BINARY | flags).unwrap();
    let separate = sign(CMSOptions::DETACHED).to_der().unwrap();
    let opened = verify(&separate, Some(TEXT)).unwrap();
    assert_eq!((opened.verdict, &opened.certificates[0]), (Verdict::Valid, &certificate));
    let changed = verify(&separate, Some(b"Something else")).unwrap();
    assert_eq!(changed.verdict, Verdict::Mismatch);
    assert!(changed.certificates.is_empty(), "nobody is named for a broken signature");

    let together = sign(CMSOptions::empty()).to_der().unwrap();
    let opened = verify(&together, None).unwrap();
    assert_eq!((opened.verdict, opened.data.as_slice()), (Verdict::Valid, TEXT));
    let position = together.windows(4).position(|bytes| bytes == b"noon").unwrap();
    let mut changed = together.clone();
    changed[position] = b'm';
    let opened = verify(&changed, None).unwrap();
    assert_eq!(opened.verdict, Verdict::Mismatch);
    assert!(String::from_utf8(opened.data).unwrap().contains("moon"));
}

#[test]
fn reads_new_and_old_certificate_files() {
    let (ada, key) = identity("ada@example.com");
    let new = Pkcs12::builder().cert(&ada).pkey(&key).build2("secret").unwrap().to_der().unwrap();
    let old = {
        let _legacy = Provider::try_load(None, "legacy", true).unwrap();
        // What Keychain Access writes.
        Pkcs12::builder().cert(&ada).pkey(&key)
            .cert_algorithm(Nid::PBE_WITHSHA1AND40BITRC2_CBC).key_algorithm(Nid::PBE_WITHSHA1AND3_KEY_TRIPLEDES_CBC)
            .mac_md(MessageDigest::sha1()).build2("secret").unwrap().to_der().unwrap()
    };
    for file in [new, old] {
        let identity = read_identity(&file, "secret").unwrap();
        assert_eq!(identity.certificate, ada.to_der().unwrap());
        assert_eq!(decrypt(&encrypt(&ada), &[(&identity.certificate, &identity.private_key)]).unwrap().data, TEXT);
        assert_eq!(read_identity(&file, "wrong").unwrap_err(), Failure::WrongPassword);
    }
    assert_eq!(read_identity(b"nonsense", "").unwrap_err(), Failure::Damaged);
}

#[test]
fn damage_never_panics() {
    let (ada, key) = identity("ada@example.com");
    let (certificate, private) = (ada.to_der().unwrap(), key.private_key_to_pkcs8().unwrap());
    let message = encrypt(&ada);
    for position in 0..message.len() {
        let mut changed = message.clone();
        changed[position] ^= 0x55;
        let _ = decrypt(&changed, &[(&certificate, &private)]);
        let _ = verify(&changed, None);
        let _ = read_identity(&changed, "");
    }
}

#[test]
fn what_we_encrypt_and_sign_opens_for_every_recipient() {
    let ((ada, ada_key), (bob, bob_key), (eve, eve_key)) = (identity("ada@example.com"), identity("bob@example.com"), identity("eve@example.com"));
    let der = |certificate: &X509, key: &PKey<Private>| (certificate.to_der().unwrap(), key.private_key_to_pkcs8().unwrap());
    let (a, b, e) = (der(&ada, &ada_key), der(&bob, &bob_key), der(&eve, &eve_key));
    let message = ours::encrypt(TEXT, &[&a.0, &b.0]).unwrap();
    for (certificate, key) in [&a, &b] {
        assert_eq!(decrypt(&message, &[(certificate, key)]).unwrap().data, TEXT);
    }
    assert_eq!(decrypt(&message, &[(&e.0, &e.1)]).unwrap_err(), Failure::NoKey);
    assert!(ours::encrypt(TEXT, &[]).is_err() && ours::encrypt(TEXT, &[&a.0, b"nonsense"]).is_err());

    let signature = ours::sign(TEXT, &a.0, &a.1, &[&e.0]).unwrap();
    let opened = verify(&signature, Some(TEXT)).unwrap();
    assert_eq!((opened.verdict, &opened.certificates[0]), (Verdict::Valid, &a.0));
    assert!(opened.certificates.contains(&e.0), "the authorities come along");
    assert_eq!(verify(&signature, Some(b"Something else")).unwrap().verdict, Verdict::Mismatch);
    assert!(ours::sign(TEXT, &a.0, &b.1, &[]).is_err(), "the key has to belong to the certificate");
}

#[test]
fn only_encrypts_to_certificates_that_may_be_used_now() {
    let rsa = PKey::from_rsa(Rsa::generate(2048).unwrap()).unwrap();
    let curve = EcGroup::from_curve_name(Nid::X9_62_PRIME256V1).unwrap();
    let ec = PKey::from_ec_key(EcKey::generate(&curve).unwrap()).unwrap();
    let can = |key: &PKey<Private>, start, days, usage: Option<&KeyUsage>, purpose: Option<&ExtendedKeyUsage>| {
        let made = certificate("ada@example.com", key, start, days, usage.map(|u| u.build().unwrap()), purpose.map(|p| p.build().unwrap()));
        ours::can_encrypt(&made.to_der().unwrap())
    };
    let (mut encipher, mut agree, mut sign) = (KeyUsage::new(), KeyUsage::new(), KeyUsage::new());
    let (encipher, agree, sign) = (encipher.key_encipherment(), agree.key_agreement(), sign.digital_signature());
    let (mut mail, mut web) = (ExtendedKeyUsage::new(), ExtendedKeyUsage::new());
    let (mail, web) = (mail.email_protection(), web.server_auth());
    assert!(can(&rsa, 0, 30, None, None));
    assert!(can(&rsa, 0, 30, Some(encipher), Some(mail)));
    assert!(can(&ec, 0, 30, Some(agree), Some(mail)));
    assert!(!can(&ec, 0, 30, Some(sign), Some(mail)), "only signs");
    assert!(!can(&rsa, 0, 30, Some(sign), Some(mail)), "only signs");
    assert!(!can(&rsa, 0, 30, Some(encipher), Some(web)), "for a website");
    assert!(!can(&rsa, -60, 30, None, None), "expired");
    assert!(!can(&rsa, 10, 30, None, None), "not valid yet");
    let short = PKey::from_rsa(Rsa::generate(1024).unwrap()).unwrap();
    assert!(!can(&short, 0, 30, None, None), "too short");
    assert!(!ours::can_encrypt(b"nonsense"));
}

#[test]
fn reads_certificates_of_other_people() {
    let (ada, key) = identity("ada@example.com");
    let der = ada.to_der().unwrap();
    assert_eq!(ours::read_certificate(&der).unwrap(), der);
    assert_eq!(ours::read_certificate(&ada.to_pem().unwrap()).unwrap(), der);
    assert!(ours::read_certificate(b"nonsense").is_err());
    let (authority, _) = identity("authority@example.com");
    let mut authorities = Stack::new().unwrap();
    authorities.push(authority.clone()).unwrap();
    let file = Pkcs12::builder().cert(&ada).pkey(&key).ca(authorities).build2("secret").unwrap().to_der().unwrap();
    assert_eq!(read_identity(&file, "secret").unwrap().authorities, [authority.to_der().unwrap()]);
}
