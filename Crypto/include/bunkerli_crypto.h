// The C interface of the Rust library in Crypto/. Only Sources/MailCrypto should use it.
#ifndef BUNKERLI_CRYPTO_H
#define BUNKERLI_CRYPTO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#pragma clang assume_nonnull begin

/// Borrowed memory. The library never keeps or changes it.
typedef struct {
    const uint8_t *_Nullable bytes;
    size_t count;
} BCSlice;

/// For OpenPGP, a secret key and its password. For S/MIME, a certificate and its private key.
typedef struct {
    BCSlice key;
    BCSlice secret;
} BCIdentity;

/// A result. Free it with `bc_free`. Everything read from it is gone after that.
typedef struct BCOutput BCOutput;

// Each item has the key as data 0, its fingerprint as text 0, and then its user IDs.
// The flag says whether the key is secret.
BCOutput *bc_pgp_read_keys(BCSlice file, BCSlice password);
// Data 0 is the plaintext, text 0 the signer's fingerprint, followed by their user IDs.
BCOutput *bc_pgp_decrypt(BCSlice message, const BCIdentity *_Nullable identities, size_t identity_count,
                         const BCSlice *_Nullable certificates, size_t certificate_count);
BCOutput *bc_pgp_verify(BCSlice data, BCSlice signature,
                        const BCSlice *_Nullable certificates, size_t certificate_count);

// The flag says whether a message can be encrypted to this key right now.
BCOutput *bc_pgp_can_encrypt(BCSlice certificate);
// Data 0 is the encrypted message as text. The flag says whether it was signed, which needs a key
// that may sign. The message doesn't say whose keys the hidden ones are. Fails unless every
// recipient's key can be used.
BCOutput *bc_pgp_encrypt(BCSlice data, const BCSlice *recipients, size_t recipient_count,
                         const BCSlice *_Nullable hidden, size_t hidden_count, const BCIdentity *_Nullable signer);
// Data 0 is the new secret key, without a password.
BCOutput *bc_pgp_generate(BCSlice user_id);
// Data 0 is the key as text.
BCOutput *bc_pgp_export_public(BCSlice key);
BCOutput *bc_pgp_export_secret(BCIdentity key, BCSlice new_password);
// Data 0 is only what's needed to write to this address.
BCOutput *bc_pgp_minimal(BCSlice key, BCSlice address);

// Data 0 is the certificate, data 1 the private key, followed by the authorities' certificates.
BCOutput *bc_smime_read_identity(BCSlice file, BCSlice password);
// Data 0 is the plaintext. The flag says whether changes to the message would have been noticed.
BCOutput *bc_smime_decrypt(BCSlice message, const BCIdentity *_Nullable identities, size_t identity_count);
// Data 0 is what was signed, data 1 the signer's certificate, followed by any others.
BCOutput *bc_smime_verify(BCSlice message, const BCSlice *_Nullable detached);
// Data 0 is the certificate.
BCOutput *bc_smime_read_certificate(BCSlice file);
BCOutput *bc_smime_can_encrypt(BCSlice certificate);
// Data 0 is the encrypted message.
BCOutput *bc_smime_encrypt(BCSlice data, const BCSlice *certificates, size_t certificate_count);
// Data 0 is the signature, without what it signs.
BCOutput *bc_smime_sign(BCSlice data, BCIdentity identity, const BCSlice *_Nullable authorities, size_t authority_count);

/// 0 is success. The other values are `Failure` in lib.rs.
int32_t bc_status(const BCOutput *output);
/// The values are `Verdict` in lib.rs.
int32_t bc_verdict(const BCOutput *output);
bool bc_flag(const BCOutput *output);
size_t bc_data_count(const BCOutput *output);
BCSlice bc_data(const BCOutput *output, size_t index);
size_t bc_text_count(const BCOutput *output);
BCSlice bc_text(const BCOutput *output, size_t index);
size_t bc_item_count(const BCOutput *output);
/// Belongs to `output`, so don't free it.
const BCOutput *_Nullable bc_item(const BCOutput *output, size_t index);
void bc_free(BCOutput *output);

#pragma clang assume_nonnull end
#endif
