#!/bin/sh
# Uses the iOS app in two simulators of its own, an iPhone and an iPad, on the local test server. Start that first, with sample mail:
# scripts/test_server.py start && scripts/test_server.py seed
# BUNKERLI_RENDER is a folder for pictures.
set -e
cd "$(dirname "$0")/.."
export BUNKERLI_APP_ID="${BUNKERLI_APP_ID:?Set this to an app ID of your own first, such as com.example.mail}"
[ -d Crypto/build/BunkerliCrypto.xcframework ] || scripts/build_crypto.sh --all
xcodegen --quiet
field() { plutil -extract "$1" raw -o - .test-server.json; }
phone=$(xcrun simctl create "Bunkerli Mail tests" "iPhone 17")
tablet=$(xcrun simctl create "Bunkerli Mail tests" "iPad Air 11-inch (M4)")
trap 'xcrun simctl shutdown "$phone" "$tablet" 2>/dev/null || true; xcrun simctl delete "$phone" "$tablet"' EXIT
# Only the test gets what starts with TEST_RUNNER_.
export TEST_RUNNER_BUNKERLI_URL="$(field url)" TEST_RUNNER_BUNKERLI_USER="$(field user)" TEST_RUNNER_BUNKERLI_PASSWORD="$(field password)"
export TEST_RUNNER_BUNKERLI_USER_2="$(field user2)" TEST_RUNNER_BUNKERLI_PASSWORD_2="$(field password2)"
[ -z "$BUNKERLI_RENDER" ] || export TEST_RUNNER_BUNKERLI_RENDER="$BUNKERLI_RENDER"
run() { xcodebuild test -project BunkerliMail.xcodeproj -scheme BunkerliMail-iOS -destination "id=$phone" -destination "id=$tablet" -derivedDataPath .build/ios -collect-test-diagnostics never "$@"; }
if [ $# -gt 0 ]; then run "$@"; exit; fi
# Each test starts with the first screen, so the simulators are emptied in between.
selecting=TouchUITests/TouchUITests/testSelectingAndMore
run "-skip-testing:$selecting"
xcrun simctl shutdown "$phone" 2>/dev/null || true
xcrun simctl shutdown "$tablet" 2>/dev/null || true
xcrun simctl erase "$phone" "$tablet"
run "-only-testing:$selecting"
