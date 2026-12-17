#!/bin/sh
# Builds Bunkerli Mail and puts it in the Applications folder, or updates it there. Accounts, keys and mail stay,
# and the version before goes to the Trash.
# BUNKERLI_APP_ID has to be an ID of your own, and the same one every time. macOS takes each update for a
# new program, and asks before letting it use the sign-in from the Keychain.
set -e
cd "$(dirname "$0")/.."
export BUNKERLI_APP_ID="${BUNKERLI_APP_ID:?Set this to an app ID of your own first, such as com.example.mail}"
app="/Applications/Bunkerli Mail.app"
built=".build/install/Build/Products/Release/Bunkerli Mail.app"

check_not_running() {
    if pgrep -f "^$app/Contents/MacOS/" >/dev/null; then
        echo "Quit Bunkerli Mail first, then run this again." >&2
        exit 1
    fi
}

check_not_running
for before in "$app"; do
    [ -e "$before" ] || continue
    case "$(plutil -extract CFBundleIdentifier raw -o - "$before/Contents/Info.plist")" in
        "$BUNKERLI_APP_ID") ;;
        *) echo "$before is another program, so it was left alone." >&2; exit 1 ;;
    esac
done

[ -d Crypto/build/BunkerliCrypto.xcframework ] || scripts/build_crypto.sh
xcodegen --quiet
xcodebuild -project BunkerliMail.xcodeproj -scheme BunkerliMail -configuration Release -derivedDataPath .build/install \
    -quiet build
codesign --verify --deep --strict "$built"

check_not_running
for before in "$app"; do
    if [ -e "$before" ]; then mv "$before" "$HOME/.Trash/$(basename "$before" .app) $(date +%Y-%m-%d\ %H.%M.%S).app"; fi
done
# Moved, not copied, because macOS could open a second copy by mistake, such as from a notification.
mv "$built" "$app"
echo "Installed $app"
