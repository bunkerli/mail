//! The C interface. See include/bunkerli_crypto.h.

use std::panic::{AssertUnwindSafe, catch_unwind};

use crate::{Failure, Opened, Verdict, pgp, smime};

#[derive(Clone, Copy)]
#[repr(C)]
pub struct Slice {
    bytes: *const u8,
    count: usize,
}

#[repr(C)]
pub struct Identity {
    /// The OpenPGP key or the S/MIME certificate.
    key: Slice,
    /// The OpenPGP key's password or the S/MIME private key.
    secret: Slice,
}

#[derive(Default)]
pub struct Output {
    status: i32,
    flag: bool,
    verdict: Verdict,
    data: Vec<Vec<u8>>,
    texts: Vec<String>,
    items: Vec<Output>,
}

impl Slice {
    /// # Safety
    /// The caller promises that `bytes` points to `count` bytes that stay unchanged during the call.
    unsafe fn get<'a>(self) -> &'a [u8] {
        if self.count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(self.bytes, self.count) } }
    }
}

unsafe fn list<'a, T>(first: *const T, count: usize) -> &'a [T] {
    if count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(first, count) } }
}

/// Runs `work` so that a panic becomes an error and never reaches the caller.
fn run(work: impl FnOnce() -> Result<Output, Failure>) -> *mut Output {
    // By default a panic prints its message, which could quote the mail being read.
    static QUIET: std::sync::Once = std::sync::Once::new();
    QUIET.call_once(|| std::panic::set_hook(Box::new(|_| {})));
    let result = catch_unwind(AssertUnwindSafe(work)).unwrap_or(Err(Failure::Internal));
    Box::into_raw(Box::new(result.unwrap_or_else(|failure| Output { status: failure as i32, ..Default::default() })))
}

impl From<Opened> for Output {
    fn from(opened: Opened) -> Self {
        let data = std::iter::once(opened.data).chain(opened.certificates).collect();
        Output { flag: opened.is_tamper_proof, verdict: opened.verdict, data, texts: opened.signer, ..Default::default() }
    }
}

fn text(bytes: &[u8]) -> &str {
    str::from_utf8(bytes).unwrap_or_default()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_read_keys(file: Slice, password: Slice) -> *mut Output {
    run(|| {
        let keys = unsafe { pgp::read_keys(file.get(), text(password.get()))? };
        let items = keys.into_iter().map(|key| Output {
            flag: key.is_secret,
            data: vec![key.data],
            texts: std::iter::once(key.fingerprint).chain(key.user_ids).collect(),
            ..Default::default()
        });
        Ok(Output { items: items.collect(), ..Default::default() })
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_decrypt(
    message: Slice, identities: *const Identity, identity_count: usize, certificates: *const Slice, certificate_count: usize,
) -> *mut Output {
    run(|| unsafe {
        let secrets: Vec<_> =
            list(identities, identity_count).iter().map(|id| (id.key.get(), text(id.secret.get()))).collect();
        let certificates: Vec<_> = list(certificates, certificate_count).iter().map(|slice| slice.get()).collect();
        Ok(pgp::decrypt(message.get(), &secrets, &certificates)?.into())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_verify(
    data: Slice, signature: Slice, certificates: *const Slice, certificate_count: usize,
) -> *mut Output {
    run(|| unsafe {
        let certificates: Vec<_> = list(certificates, certificate_count).iter().map(|slice| slice.get()).collect();
        Ok(pgp::verify(data.get(), signature.get(), &certificates)?.into())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_smime_read_identity(file: Slice, password: Slice) -> *mut Output {
    run(|| {
        let identity = unsafe { smime::read_identity(file.get(), text(password.get()))? };
        let data = [identity.certificate, identity.private_key].into_iter().chain(identity.authorities).collect();
        Ok(Output { data, ..Default::default() })
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_smime_decrypt(message: Slice, identities: *const Identity, identity_count: usize) -> *mut Output {
    run(|| unsafe {
        let identities: Vec<_> =
            list(identities, identity_count).iter().map(|id| (id.key.get(), id.secret.get())).collect();
        Ok(smime::decrypt(message.get(), &identities)?.into())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_smime_verify(message: Slice, detached: *const Slice) -> *mut Output {
    run(|| unsafe { Ok(smime::verify(message.get(), detached.as_ref().map(|slice| slice.get()))?.into()) })
}

unsafe fn slices<'a>(first: *const Slice, count: usize) -> Vec<&'a [u8]> {
    unsafe { list(first, count).iter().map(|slice| slice.get()).collect() }
}

fn one(data: Vec<u8>) -> Output {
    Output { data: vec![data], ..Default::default() }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_can_encrypt(certificate: Slice) -> *mut Output {
    run(|| Ok(Output { flag: pgp::can_encrypt(unsafe { certificate.get() }), ..Default::default() }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_encrypt(
    data: Slice, recipients: *const Slice, recipient_count: usize, hidden: *const Slice, hidden_count: usize,
    signer: *const Identity,
) -> *mut Output {
    run(|| unsafe {
        let signer = signer.as_ref().map(|id| (id.key.get(), text(id.secret.get())));
        let (recipients, hidden) = (slices(recipients, recipient_count), slices(hidden, hidden_count));
        let encrypted = pgp::encrypt(data.get(), &recipients, &hidden, signer)?;
        Ok(Output { flag: encrypted.is_signed, ..one(encrypted.data) })
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_generate(user_id: Slice) -> *mut Output {
    run(|| Ok(one(pgp::generate(text(unsafe { user_id.get() }))?.data)))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_export_public(key: Slice) -> *mut Output {
    run(|| Ok(one(pgp::export_public(unsafe { key.get() })?)))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_export_secret(key: Identity, new_password: Slice) -> *mut Output {
    run(|| unsafe { Ok(one(pgp::export_secret(key.key.get(), text(key.secret.get()), text(new_password.get()))?)) })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_pgp_minimal(key: Slice, address: Slice) -> *mut Output {
    run(|| unsafe { Ok(one(pgp::minimal(key.get(), text(address.get()))?)) })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_smime_read_certificate(file: Slice) -> *mut Output {
    run(|| Ok(one(smime::read_certificate(unsafe { file.get() })?)))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_smime_can_encrypt(certificate: Slice) -> *mut Output {
    run(|| Ok(Output { flag: smime::can_encrypt(unsafe { certificate.get() }), ..Default::default() }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_smime_encrypt(data: Slice, certificates: *const Slice, certificate_count: usize) -> *mut Output {
    run(|| unsafe { Ok(one(smime::encrypt(data.get(), &slices(certificates, certificate_count))?)) })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_smime_sign(
    data: Slice, identity: Identity, authorities: *const Slice, authority_count: usize,
) -> *mut Output {
    run(|| unsafe {
        Ok(one(smime::sign(data.get(), identity.key.get(), identity.secret.get(), &slices(authorities, authority_count))?))
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_status(output: *const Output) -> i32 { unsafe { (*output).status } }

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_flag(output: *const Output) -> bool { unsafe { (*output).flag } }

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_verdict(output: *const Output) -> i32 { unsafe { (*output).verdict as i32 } }

fn slice(bytes: Option<&[u8]>) -> Slice {
    bytes.map_or(Slice { bytes: std::ptr::null(), count: 0 }, |bytes| Slice { bytes: bytes.as_ptr(), count: bytes.len() })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_data_count(output: *const Output) -> usize { unsafe { (&(*output).data).len() } }

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_data(output: *const Output, index: usize) -> Slice {
    unsafe { slice((&(*output).data).get(index).map(Vec::as_slice)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_text_count(output: *const Output) -> usize { unsafe { (&(*output).texts).len() } }

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_text(output: *const Output, index: usize) -> Slice {
    unsafe { slice((&(*output).texts).get(index).map(String::as_bytes)) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_item_count(output: *const Output) -> usize { unsafe { (&(*output).items).len() } }

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_item(output: *const Output, index: usize) -> *const Output {
    unsafe { (&(*output).items).get(index).map_or(std::ptr::null(), std::ptr::from_ref) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bc_free(output: *mut Output) {
    if !output.is_null() {
        drop(unsafe { Box::from_raw(output) });
    }
}
