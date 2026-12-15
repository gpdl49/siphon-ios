#!/usr/bin/env bash
# Release helper for CI (adapted from homestacks' homepage-ios release driver).
#
#   scripts/release.sh archive <verify-unsigned|verify-signed|upload> <archive-path> <build-number>
#   scripts/release.sh verify-ipa <path/to/Siphon.app>
#
# The archive is built without signing; `xcodebuild -exportArchive` signs it
# with cloud-managed distribution signing. Export takes the capabilities to
# request from the archived binaries, so for signed modes the app and the
# extension are ad-hoc signed with their resolved entitlements first.
#
# Environment: SIPHON_OIDC_CLIENT_ID (signed modes), IOS_DEVELOPMENT_TEAM
# (signed modes), SIPHON_BUNDLE_PREFIX (default xyz.vidur).
set -euo pipefail

cd "$(dirname "$0")/.."

PROJECT=Siphon.xcodeproj
SCHEME=Siphon
PREFIX=${SIPHON_BUNDLE_PREFIX:-xyz.vidur}
APP_ID="$PREFIX.siphon"
SHARE_ID="$PREFIX.siphon.share"
APP_GROUP="group.$PREFIX.siphon"
URL_SCHEME=xyz.vidur.siphon
SERVER_URL=https://siphon.vidur.xyz

die() {
    echo "error: $*" >&2
    exit 1
}

expect_plist_value() {
    local plist=$1 key=$2 expected=$3 actual
    actual=$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null) ||
        die "Missing $key in $plist."
    [[ "$actual" == "$expected" ]] ||
        die "Unexpected $key in $plist: got '$actual', expected '$expected'."
}

write_entitlements() {
    local path=$1 team=$2
    cat > "$path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.application-groups</key>
	<array><string>$APP_GROUP</string></array>
	<key>keychain-access-groups</key>
	<array><string>$team.$PREFIX.siphon.shared</string></array>
</dict>
</plist>
EOF
}

archive() {
    local mode=$1 archive_path=$2 build_number=$3 client_id
    [[ "$build_number" =~ ^[0-9]+$ ]] || die "Expected a numeric build number."
    local -a settings=("CURRENT_PROJECT_VERSION=$build_number" "SIPHON_BUNDLE_PREFIX=$PREFIX" CODE_SIGNING_ALLOWED=NO)
    case "$mode" in
        verify-unsigned)
            client_id=fixture-client
            ;;
        verify-signed|upload)
            client_id=${SIPHON_OIDC_CLIENT_ID:?Set SIPHON_OIDC_CLIENT_ID for signed releases}
            settings+=("DEVELOPMENT_TEAM=${IOS_DEVELOPMENT_TEAM:?Set IOS_DEVELOPMENT_TEAM for signed releases}")
            ;;
        *) die "Unknown release mode: $mode." ;;
    esac
    settings+=("SIPHON_OIDC_CLIENT_ID=$client_id")

    xcodebuild archive -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
        -destination 'generic/platform=iOS' -archivePath "$archive_path" \
        "${settings[@]}" -quiet

    local app="$archive_path/Products/Applications/Siphon.app"
    local appex="$app/PlugIns/SiphonShare.appex"
    [[ -d "$appex" ]] || die "The Share Extension is not embedded in the app."
    local info
    for info in "$app/Info.plist" "$appex/Info.plist"; do
        expect_plist_value "$info" CFBundleVersion "$build_number"
        expect_plist_value "$info" SiphonOIDCClientID "$client_id"
        expect_plist_value "$info" SiphonDefaultServerURL "$SERVER_URL"
        expect_plist_value "$info" SiphonOIDCIssuer https://z.vidur.xyz
        expect_plist_value "$info" SiphonAppGroup "$APP_GROUP"
    done
    expect_plist_value "$app/Info.plist" CFBundleIdentifier "$APP_ID"
    expect_plist_value "$appex/Info.plist" CFBundleIdentifier "$SHARE_ID"
    expect_plist_value "$app/Info.plist" 'CFBundleURLTypes:0:CFBundleURLSchemes:0' "$URL_SCHEME"
    expect_plist_value "$appex/Info.plist" 'NSExtension:NSExtensionPointIdentifier' com.apple.share-services

    if [[ "$mode" != verify-unsigned ]]; then
        local entitlements="$temp_directory/archive-entitlements.plist"
        write_entitlements "$entitlements" "$IOS_DEVELOPMENT_TEAM"
        # Inside-out: the extension first, then the app that contains it.
        codesign --force --sign - --entitlements "$entitlements" "$appex"
        codesign --force --sign - --entitlements "$entitlements" "$app"
    fi
}

verify_ipa() {
    local app=$1 bundle entitlements
    for bundle in "$app" "$app/PlugIns/SiphonShare.appex"; do
        entitlements="$temp_directory/${bundle##*/}.entitlements.plist"
        codesign -d --entitlements - --xml "$bundle" > "$entitlements"
        expect_plist_value "$entitlements" 'com.apple.security.application-groups:0' "$APP_GROUP"
        expect_plist_value "$entitlements" 'keychain-access-groups:0' "${IOS_DEVELOPMENT_TEAM:?Set IOS_DEVELOPMENT_TEAM}.$PREFIX.siphon.shared"
    done
}

temp_directory=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/siphon-release.XXXXXX")
trap 'rm -rf "$temp_directory"' EXIT
case "${1:-}" in
    archive)
        [[ $# == 4 ]] || die "Usage: $0 archive <mode> <archive-path> <build-number>"
        archive "$2" "$3" "$4"
        ;;
    verify-ipa)
        [[ $# == 2 ]] || die "Usage: $0 verify-ipa <app-path>"
        verify_ipa "$2"
        ;;
    *) die "Expected archive or verify-ipa." ;;
esac
