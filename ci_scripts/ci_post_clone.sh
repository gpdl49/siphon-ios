#!/bin/bash
set -euo pipefail

cd "${CI_PRIMARY_REPOSITORY_PATH:?}"
: "${SIPHON_OIDC_CLIENT_ID:?Configure the public Zitadel client ID in Xcode Cloud}"
# Only allow literal values in the generated xcconfig.
[[ "$SIPHON_OIDC_CLIENT_ID" =~ ^[a-zA-Z0-9._@-]+$ && "${CI_BUILD_NUMBER:?}" =~ ^[0-9]+$ ]] || {
    echo "Invalid client ID or build number" >&2
    exit 1
}

if ! command -v mise >/dev/null; then
    HOMEBREW_NO_AUTO_UPDATE=1 brew install mise
fi
mise trust mise.toml
mise install xcodegen
mise exec -- xcodegen generate

# Config.xcconfig includes this at target level for both app and extension.
cat > Local.xcconfig <<SETTINGS
SIPHON_OIDC_CLIENT_ID = $SIPHON_OIDC_CLIENT_ID
CURRENT_PROJECT_VERSION = $CI_BUILD_NUMBER
SETTINGS
