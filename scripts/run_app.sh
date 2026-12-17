#!/bin/sh
# Builds the development version, "Bunkerli Mail Dev", and opens it on the local test server. Start
# that first: scripts/test_server.py start. Its data is separate from the installed app's.
set -e
cd "$(dirname "$0")/.."
export BUNKERLI_APP_ID="${BUNKERLI_APP_ID:?Set this to an app ID of your own first, such as com.example.mail}"
[ -d Crypto/build/BunkerliCrypto.xcframework ] || scripts/build_crypto.sh
xcodegen --quiet
xcodebuild -project BunkerliMail.xcodeproj -scheme BunkerliMail -configuration Debug -derivedDataPath .build/app -quiet build
field() { plutil -extract "$1" raw -o - .test-server.json; }
# Made-up keys that open the sample mail. They stay in memory.
keys=$(for file in me.sec.asc noor.pub.asc me-no-password.p12; do base64 -i "Tests/Samples/$file" | tr -d '\n'; printf ,; done)
open -n ".build/app/Build/Products/Debug/Bunkerli Mail Dev.app" \
    --env BUNKERLI_DEV_URL="$(field url)" --env BUNKERLI_DEV_USER="$(field user)" --env BUNKERLI_DEV_PASSWORD="$(field password)" \
    --env BUNKERLI_DEV_USER_2="$(field user2)" --env BUNKERLI_DEV_PASSWORD_2="$(field password2)" \
    --env BUNKERLI_DEV_CACHE_KEY="$(field cacheKey)" --env BUNKERLI_DEV_KEYS="$keys"
