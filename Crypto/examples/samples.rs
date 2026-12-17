//! Writes sample keys and OpenPGP mail to a folder. Run by scripts/make_samples.sh.

use pgp::composed::{
    ArmorOptions, DetachedSignature, EncryptionCaps, KeyType, MessageBuilder, SecretKeyParamsBuilder, SignedSecretKey,
    SubkeyParamsBuilder,
};
use pgp::crypto::{ecc_curve::ECCCurve, hash::HashAlgorithm, sym::SymmetricKeyAlgorithm};
use pgp::types::{CompressionAlgorithm, Password};
use rand::thread_rng;

fn key(name: &str) -> SignedSecretKey {
    let encryption = SubkeyParamsBuilder::default()
        .key_type(KeyType::ECDH(ECCCurve::Curve25519Legacy)).can_encrypt(EncryptionCaps::All).build().unwrap();
    SecretKeyParamsBuilder::default()
        .key_type(KeyType::Ed25519Legacy).can_certify(true).can_sign(true).primary_user_id(name.into())
        .subkeys(vec![encryption]).build().unwrap().generate(thread_rng()).unwrap()
}

fn encrypt(text: &str, to: &SignedSecretKey, from: Option<&SignedSecretKey>) -> String {
    let mut builder = MessageBuilder::from_bytes("", text.as_bytes().to_vec()).seipd_v1(thread_rng(), SymmetricKeyAlgorithm::AES256);
    builder.encrypt_to_key(thread_rng(), &to.secret_subkeys[0].signed_public_key()).unwrap();
    builder.compression(CompressionAlgorithm::ZLIB);
    if let Some(from) = from {
        builder.sign(&from.primary_key, Password::empty(), HashAlgorithm::Sha512);
    }
    builder.to_armored_string(thread_rng(), ArmorOptions::default()).unwrap()
}

fn mail(subject: &str, rest: &str) -> String {
    format!("From: Noor Haddad <noor@example.org>\nTo: me@example.com\nSubject: {subject}\nDate: Mon, 14 Dec 2026 09:30:00 +0000\nMIME-Version: 1.0\n{rest}")
}

fn encrypted_mail(subject: &str, armored: &str) -> String {
    mail(subject, &format!(
        "Content-Type: multipart/encrypted; protocol=\"application/pgp-encrypted\"; boundary=\"outer\"\n\n\
         --outer\nContent-Type: application/pgp-encrypted\n\nVersion: 1\n\n\
         --outer\nContent-Type: application/octet-stream; name=\"encrypted.asc\"\n\n{armored}\n--outer--\n"))
}

fn main() {
    let folder = std::path::PathBuf::from(std::env::args().nth(1).expect("a folder"));
    // Mail uses CRLF line endings, and signatures depend on them.
    let write = |name: &str, text: &str| std::fs::write(folder.join(name), text.replace("\r\n", "\n").replace('\n', "\r\n")).unwrap();
    let (me, noor) = (key("Me <me@example.com>"), key("Noor Haddad <noor@example.org>"));
    write("me.sec.asc", &me.to_armored_string(ArmorOptions::default()).unwrap());
    write("me.pub.asc", &me.to_public_key().to_armored_string(ArmorOptions::default()).unwrap());
    write("noor.pub.asc", &noor.to_public_key().to_armored_string(ArmorOptions::default()).unwrap());

    let inner = "Content-Type: multipart/mixed; boundary=\"inner\"; protected-headers=\"v1\"\n\
        Subject: =?utf-8?Q?Keys_for_the_harbour_h=C3=BCt?=\n\n\
        --inner\nContent-Type: multipart/alternative; boundary=\"alt\"\n\n\
        --alt\nContent-Type: text/plain; charset=utf-8\n\nThe key is under the third stone.\n\n\
        --alt\nContent-Type: text/html; charset=utf-8\nContent-Transfer-Encoding: quoted-printable\n\n\
        <p>The key is under the <b>third</b> stone, next to the caf=C3=A9.</p><img src=3D\"https://example.org/hut.png\">\n\n--alt--\n\n\
        --inner\nContent-Type: text/plain; name=\"tides.txt\"\nContent-Disposition: attachment; filename=\"tides.txt\"\n\
        Content-Transfer-Encoding: base64\n\nSGlnaCB3YXRlciBhdCBub29uCg==\n\n--inner--\n";
    write("pgp-encrypted-signed.eml", &encrypted_mail("...", &encrypt(&inner.replace('\n', "\r\n"), &me, Some(&noor))));
    write("pgp-encrypted.eml", &encrypted_mail("...", &encrypt("Content-Type: text/plain\r\n\r\nNobody signed this.\r\n", &me, None)));
    write("pgp-inline.eml", &mail("Old style", &format!("Content-Type: text/plain\n\n{}", encrypt("Sent the old way.\r\n", &me, Some(&noor)))));
    let other = key("Somebody Else <else@example.com>");
    write("pgp-other-key.eml", &encrypted_mail("...", &encrypt("Content-Type: text/plain\r\n\r\nNot for you.\r\n", &other, None)));

    let signed = "Content-Type: text/plain; charset=utf-8\r\n\r\nThe ferry leaves at 7:40, not at 8.\r\n";
    let signature = DetachedSignature::sign_binary_data(
        thread_rng(), &noor.primary_key, &Password::empty(), HashAlgorithm::Sha512, signed.as_bytes()).unwrap();
    write("pgp-signed.eml", &mail("Ferry times", &format!(
        "Content-Type: multipart/signed; micalg=pgp-sha512; protocol=\"application/pgp-signature\"; boundary=\"signed\"\n\n\
         --signed\n{signed}\n--signed\nContent-Type: application/pgp-signature; name=\"signature.asc\"\n\n{}\n--signed--\n",
        signature.to_armored_string(ArmorOptions::default()).unwrap())));
}
