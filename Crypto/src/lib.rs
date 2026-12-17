//! Opens and makes encrypted and signed mail for Bunkerli Mail. Knows nothing about MIME, accounts or the UI.
//!
//! All input comes from strangers. Nothing is returned unless it was decrypted completely and
//! passed whatever integrity check its format has.

mod ffi;
pub mod pgp;
pub mod smime;

/// Larger results are refused, so a small compressed message can't fill the memory.
pub const MAX_PLAINTEXT: usize = 128 << 20;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum Failure {
    /// None of the given keys can open it, or they can't be used to make it.
    NoKey = 1,
    WrongPassword = 2,
    /// Not readable, or changed since it was encrypted.
    Damaged = 3,
    TooLarge = 4,
    Internal = 5,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord)]
#[repr(i32)]
pub enum Verdict {
    #[default]
    NotSigned = 0,
    /// Signed with a key we don't have, or in a way we can't read.
    UnknownKey = 1,
    /// The contents aren't what was signed.
    Mismatch = 2,
    /// Correct, but the key was expired, revoked or not meant for signing, or the method is too weak.
    Unacceptable = 3,
    Valid = 4,
}

#[derive(Debug, Default)]
pub struct Opened {
    pub data: Vec<u8>,
    /// Changing the encrypted message would have been noticed.
    pub is_tamper_proof: bool,
    pub verdict: Verdict,
    /// For OpenPGP, the signer's fingerprint and then their user IDs.
    pub signer: Vec<String>,
    /// For S/MIME, the signer's certificate and then any others sent along.
    pub certificates: Vec<Vec<u8>>,
}
