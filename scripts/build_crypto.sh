#!/bin/bash
# Builds Crypto/ (Rust) into Crypto/build/BunkerliCrypto.xcframework, which Package.swift uses.
# Usage: scripts/build_crypto.sh [--all]
# By default only for this kind of Mac. --all adds Intel Macs, iPhones and the iOS simulator.
set -euo pipefail
cd "$(dirname "$0")/../Crypto"

export MACOSX_DEPLOYMENT_TARGET=26.0 IPHONEOS_DEPLOYMENT_TARGET=26.0
build() { cargo build --release --locked --lib --target "$1" >&2 && echo "target/$1/release/libbunkerli_crypto.a"; }

libraries=()
if [[ "${1:-}" == "--all" ]]; then
    arm=$(build aarch64-apple-darwin); intel=$(build x86_64-apple-darwin)
    mkdir -p target/universal
    lipo -create "$arm" "$intel" -output target/universal/libbunkerli_crypto.a
    libraries+=(-library target/universal/libbunkerli_crypto.a -headers include)
    for target in aarch64-apple-ios aarch64-apple-ios-sim; do
        library=$(build "$target")
        libraries+=(-library "$library" -headers include)
    done
else
    library=$(build "$(rustc -vV | sed -n 's/^host: //p')")
    libraries+=(-library "$library" -headers include)
fi

# Xcode refuses to replace an existing one.
rm -rf build/BunkerliCrypto.xcframework
xcodebuild -create-xcframework "${libraries[@]}" -output build/BunkerliCrypto.xcframework
