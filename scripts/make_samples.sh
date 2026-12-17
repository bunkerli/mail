#!/bin/bash
# Makes the encrypted and signed sample mail in Tests/Samples, with new made-up keys.
# The results are checked in, so this is only needed to change them. Needs the openssl program.
# Afterwards run scripts/test_server.py encrypt, because Stalwart's samples use the same keys.
set -euo pipefail
cd "$(dirname "$0")/.."
samples=$PWD/Tests/Samples
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$samples"
(cd Crypto && cargo run --quiet --release --locked --example samples -- "$samples")

# S/MIME: an authority of our own, and certificates from it for the sender and for "me".
cd "$work"
dates=(-not_before 20261201000000Z -not_after 20281201000000Z)
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem "${dates[@]}" -subj "/CN=Harbour Mail Authority" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
certificate() {
    openssl req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "/CN=$2" 2>/dev/null
    printf 'subjectAltName=email:%s\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=emailProtection\nbasicConstraints=critical,CA:FALSE\n' "$3" > "$1.ext"
    openssl x509 -req -in "$1.csr" -CA ca.pem -CAkey ca.key -CAcreateserial "${dates[@]}" -out "$1.pem" -extfile "$1.ext" 2>/dev/null
}
certificate me "Me" me@example.com
certificate lena "Lena Fischer" lena@example.com
openssl x509 -in me.pem -out "$samples/me.pem"
openssl x509 -in ca.pem -outform der -out "$samples/authority.der"
openssl pkcs12 -export -inkey me.key -in me.pem -out "$samples/me.p12" -passout pass:sample
openssl pkcs12 -export -inkey me.key -in me.pem -out "$samples/me-no-password.p12" -passout pass:

printf 'Content-Type: text/plain; charset=utf-8\r\n\r\nThe contract is ready to sign.\r\n' > plain
headers=(-from "Lena Fischer <lena@example.com>" -to me@example.com)
mail() { { printf 'Date: Mon, 14 Dec 2026 09:30:00 +0000\r\n'; cat; } | perl -pe 's/\r?\n/\r\n/' > "$samples/$1"; }
openssl cms -sign -binary -in plain -signer lena.pem -inkey lena.key "${headers[@]}" -subject "Contract" | mail smime-signed.eml
openssl cms -sign -binary -nodetach -in plain -signer lena.pem -inkey lena.key "${headers[@]}" -subject "Contract in one piece" | mail smime-signed-opaque.eml
openssl cms -sign -binary -in plain -signer lena.pem -inkey lena.key > signed
openssl cms -encrypt -binary -aes-256-cbc -in signed "${headers[@]}" -subject "Contract, encrypted" me.pem | mail smime-encrypted-signed.eml
openssl cms -encrypt -binary -aes-256-gcm -in plain "${headers[@]}" -subject "Contract, encrypted the new way" me.pem | mail smime-authenticated.eml
