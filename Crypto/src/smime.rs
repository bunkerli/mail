use foreign_types::{ForeignType, ForeignTypeRef};
use openssl::asn1::Asn1Time;
use openssl::cms::{CMSOptions, CmsContentInfo};
use openssl::error::ErrorStack;
use openssl::nid::Nid;
use openssl::pkcs12::Pkcs12;
use openssl::pkey::{Id, PKey};
use openssl::provider::Provider;
use openssl::stack::Stack;
use openssl::symm::Cipher;
use openssl::x509::{X509, X509ExtendedKeyUsage, X509KeyUsage, X509Ref};
use openssl_sys as sys;

use crate::{Failure, MAX_PLAINTEXT, Opened, Verdict};

/// A certificate and its private key, without a password. Keep it somewhere safe.
#[derive(Debug)]
pub struct Identity {
    pub certificate: Vec<u8>,
    pub private_key: Vec<u8>,
    /// Certificates of the authorities that vouch for it, as far as the file has them.
    pub authorities: Vec<Vec<u8>>,
}

/// Reads a certificate file (`.p12` or `.pfx`).
pub fn read_identity(file: &[u8], password: &str) -> Result<Identity, Failure> {
    let archive = Pkcs12::from_der(file).map_err(|_| Failure::Damaged)?;
    let parsed = archive.parse2(password).or_else(|_| {
        // Keychain Access still exports with ciphers that are otherwise turned off.
        let _legacy = Provider::try_load(None, "legacy", true)?;
        archive.parse2(password)
    });
    let parsed = parsed.map_err(|_| Failure::WrongPassword)?;
    let (Some(certificate), Some(key)) = (parsed.cert, parsed.pkey) else { return Err(Failure::Damaged) };
    if !certificate.public_key().is_ok_and(|public| public.public_eq(&key)) {
        return Err(Failure::Damaged);
    }
    let read = || Ok::<_, ErrorStack>(Identity {
        certificate: certificate.to_der()?,
        private_key: key.private_key_to_pkcs8()?,
        authorities: parsed.ca.iter().flatten().take(10).map(|authority| authority.to_der()).collect::<Result<_, _>>()?,
    });
    read().map_err(|_| Failure::Damaged)
}

pub fn decrypt(message: &[u8], identities: &[(&[u8], &[u8])]) -> Result<Opened, Failure> {
    let message_info = CmsContentInfo::from_der(message).map_err(|_| Failure::Damaged)?;
    let mut failure = Failure::NoKey;
    for (certificate, key) in identities {
        let (Ok(certificate), Ok(key)) = (X509::from_der(certificate), PKey::private_key_from_pkcs8(key)) else { continue };
        let _ = ErrorStack::get(); // Forget older errors, so only those of this attempt are seen.
        match message_info.decrypt(&key, &certificate) {
            Ok(data) if data.len() > MAX_PLAINTEXT => return Err(Failure::TooLarge),
            Ok(data) => {
                return Ok(Opened { data, is_tamper_proof: is_authenticated(message), ..Default::default() });
            }
            Err(error) => {
                // OpenSSL fails without giving an error when the message isn't for this certificate.
                let errors = error.errors();
                if !errors.is_empty() && !errors.iter().any(|error| error.reason() == Some("no matching recipient")) {
                    failure = Failure::Damaged;
                }
            }
        }
    }
    Err(failure)
}

/// Checks a signature and returns what was signed. `detached` is the signed data if it was sent
/// separately. Doesn't judge the signer's certificate, which is up to the operating system.
pub fn verify(message: &[u8], detached: Option<&[u8]>) -> Result<Opened, Failure> {
    let mut info = CmsContentInfo::from_der(message).map_err(|_| Failure::Damaged)?;
    let mut data = Vec::new();
    let flags = CMSOptions::BINARY | CMSOptions::NO_SIGNER_CERT_VERIFY;
    if info.verify(None, None, detached, Some(&mut data), flags).is_ok() {
        let (certificates, is_strong) = signers(&info);
        let verdict = match (certificates.is_empty(), is_strong) {
            (true, _) => Verdict::UnknownKey,
            (_, false) => Verdict::Unacceptable,
            _ => Verdict::Valid,
        };
        return Ok(Opened { data, is_tamper_proof: false, verdict, certificates, ..Default::default() });
    }
    // Still return the contents, so a message with a broken signature can be read.
    let without_checks = flags | CMSOptions::NO_CONTENT_VERIFY | CMSOptions::NO_ATTR_VERIFY;
    let mut info = CmsContentInfo::from_der(message).map_err(|_| Failure::Damaged)?;
    data.clear();
    info.verify(None, None, detached, Some(&mut data), without_checks).map_err(|_| Failure::Damaged)?;
    Ok(Opened { data, verdict: Verdict::Mismatch, ..Default::default() })
}

/// Reads someone's certificate from a file, as text or not.
pub fn read_certificate(file: &[u8]) -> Result<Vec<u8>, Failure> {
    let certificate = X509::from_der(file).or_else(|_| X509::from_pem(file)).map_err(|_| Failure::Damaged)?;
    certificate.to_der().map_err(|_| Failure::Damaged)
}

/// Whether a message can be encrypted to this certificate right now. Says nothing about whether
/// to trust it.
pub fn can_encrypt(certificate: &[u8]) -> bool {
    let Ok(certificate) = X509::from_der(certificate) else { return false };
    let (Ok(now), Ok(key)) = (Asn1Time::days_from_now(0), certificate.public_key()) else { return false };
    if *certificate.not_before() > now || *certificate.not_after() < now {
        return false;
    }
    let needed = match key.id() {
        Id::RSA if key.bits() >= 2048 => X509KeyUsage::KEY_ENCIPHERMENT,
        Id::EC => X509KeyUsage::KEY_AGREEMENT,
        _ => return false,
    };
    // A certificate that doesn't state its purposes may be used for all of them.
    let mail = X509ExtendedKeyUsage::SMIME | X509ExtendedKeyUsage::ANYEKU;
    certificate.key_usage().is_none_or(|usage| usage.contains(needed))
        && certificate.extended_key_usage().is_none_or(|purposes| purposes.intersects(mail))
        && certificate.to_der().is_ok_and(|certificate| encrypt(b"test", &[&certificate]).is_ok())
}

/// Encrypts `data` to every certificate. Anyone can see whose they are.
///
/// Uses the older kind of encryption, which doesn't notice changes, because common mail programs
/// can't read the newer one. So sign the contents whenever possible.
pub fn encrypt(data: &[u8], certificates: &[&[u8]]) -> Result<Vec<u8>, Failure> {
    if certificates.is_empty() {
        return Err(Failure::NoKey);
    }
    let run = || {
        let certificates = stack(certificates)?;
        CmsContentInfo::encrypt(&certificates, data, Cipher::aes_256_cbc(), CMSOptions::BINARY)?.to_der()
    };
    run().map_err(|_: ErrorStack| Failure::NoKey)
}

/// Signs `data` and returns the signature alone, along with the certificates to check it.
pub fn sign(data: &[u8], certificate: &[u8], key: &[u8], authorities: &[&[u8]]) -> Result<Vec<u8>, Failure> {
    let run = || {
        let (certificate, key) = (X509::from_der(certificate)?, PKey::private_key_from_pkcs8(key)?);
        let (authorities, flags) = (stack(authorities)?, CMSOptions::BINARY | CMSOptions::DETACHED);
        CmsContentInfo::sign(Some(&certificate), Some(&key), Some(&authorities), Some(data), flags)?.to_der()
    };
    run().map_err(|_: ErrorStack| Failure::NoKey)
}

fn stack(certificates: &[&[u8]]) -> Result<Stack<X509>, ErrorStack> {
    let mut stack = Stack::new()?;
    for certificate in certificates {
        stack.push(X509::from_der(certificate)?)?;
    }
    Ok(stack)
}

unsafe extern "C" {
    // From openssl/cms.h. The `openssl` crate doesn't have these.
    fn CMS_get0_signers(cms: *mut sys::CMS_ContentInfo) -> *mut sys::OPENSSL_STACK;
    fn CMS_get1_certs(cms: *mut sys::CMS_ContentInfo) -> *mut sys::stack_st_X509;
    fn CMS_get0_SignerInfos(cms: *mut sys::CMS_ContentInfo) -> *mut sys::OPENSSL_STACK;
    fn CMS_SignerInfo_get0_algs(
        info: *mut std::ffi::c_void, key: *mut *mut sys::EVP_PKEY, signer: *mut *mut sys::X509,
        digest: *mut *mut sys::X509_ALGOR, signature: *mut *mut sys::X509_ALGOR,
    );
}

/// The signer's certificate followed by the others in the message, and whether every signature
/// uses a strong hash. Only call this after the signatures were checked.
fn signers(info: &CmsContentInfo) -> (Vec<Vec<u8>>, bool) {
    let mut certificates = Vec::new();
    let mut is_strong = true;
    // SAFETY: the pointers come from OpenSSL and are used only while `info` is alive. "get0" results
    // belong to `info`, except for the list from `CMS_get0_signers`, which is ours to free. "get1"
    // results are ours completely, and `Stack` frees them.
    unsafe {
        let signers = CMS_get0_signers(info.as_ptr());
        if !signers.is_null() {
            // Several signers would need several names shown, so only one is supported.
            if sys::OPENSSL_sk_num(signers) == 1 {
                let signer = X509Ref::from_ptr(sys::OPENSSL_sk_value(signers, 0).cast());
                certificates.extend(signer.to_der());
            }
            sys::OPENSSL_sk_free(signers);
        }
        let infos = CMS_get0_SignerInfos(info.as_ptr());
        for index in 0..if infos.is_null() { 0 } else { sys::OPENSSL_sk_num(infos) } {
            let mut digest = std::ptr::null_mut();
            let none = std::ptr::null_mut;
            CMS_SignerInfo_get0_algs(sys::OPENSSL_sk_value(infos, index), none(), std::ptr::null_mut(), &mut digest, std::ptr::null_mut());
            let mut name = std::ptr::null();
            sys::X509_ALGOR_get0(&mut name, std::ptr::null_mut(), std::ptr::null_mut(), digest);
            is_strong &= !matches!(Nid::from_raw(sys::OBJ_obj2nid(name)), Nid::MD5 | Nid::SHA1 | Nid::UNDEF);
        }
        let others = CMS_get1_certs(info.as_ptr());
        if !others.is_null() && !certificates.is_empty() {
            let others = openssl::stack::Stack::<X509>::from_ptr(others);
            certificates.extend(others.iter().take(10).filter_map(|certificate| certificate.to_der().ok()));
        }
    }
    (certificates, is_strong)
}

/// Whether the message says it's "authenticated-enveloped" data, the only kind of S/MIME encryption
/// that notices changes. OpenSSL has read the message already, so this only has to find its type,
/// which comes first: a sequence header and then an object identifier.
fn is_authenticated(message: &[u8]) -> bool {
    const TYPE: [u8; 13] = [0x06, 0x0b, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x10, 0x01, 0x17];
    let Some(&length) = message.get(1) else { return false };
    let header = if length > 0x80 { 2 + usize::from(length & 0x7f) } else { 2 };
    message.get(header..).is_some_and(|rest| rest.starts_with(&TYPE))
}
