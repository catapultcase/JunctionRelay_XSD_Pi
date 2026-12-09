#!/bin/bash
# JunctionRelay XSD - Update Script
# Electron AppImage - everything bundled!

set -e

REPO="catapultcase/JunctionRelay_XSD_Pi"
INSTALL_DIR="/opt/junctionrelay-xsd"
SERVICE_NAME="junctionrelay"
APPIMAGE_NAME="junctionrelay.AppImage"
# Release public key (P-256, SPKI DER, base64) so an unsigned or tampered release is
# refused before anything is installed. The private key stays on the release machine.
RELEASE_PUBLIC_KEY_B64="MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAENslV/+t9AfHCph8wmCToaVvfdIkSYUdI2L0s8FKoSjL11kQ0yV4s7fLUsEqnh6scjaLhKsxV5KgId83FeP3RQw=="
# HTTPS only, including redirects (GitHub release assets redirect to a CDN)
CURL_OPTS=(-fsSL --proto '=https' --proto-redir '=https' --tlsv1.2)

echo "============================================================================"
echo "  JunctionRelay XSD Updater"
echo "============================================================================"
echo ""

if [ "$(id -u)" != "0" ]; then
    echo "ERROR: This script must be run as root (use sudo)"
    exit 1
fi

if [ ! -d "$INSTALL_DIR" ]; then
    echo "ERROR: JunctionRelay is not installed at $INSTALL_DIR"
    echo "Please run the installer first:"
    echo "  curl -fsSL https://raw.githubusercontent.com/catapultcase/JunctionRelay_XSD_Pi/v0.9.5f/install.sh | sudo bash"
    exit 1
fi

echo "[1/4] Checking for updates..."
LATEST_RELEASE=$(curl "${CURL_OPTS[@]}" "https://api.github.com/repos/$REPO/releases/latest") || {
    echo "  ERROR: Failed to query GitHub for the latest release"
    exit 1
}
LATEST_VERSION=$(echo "$LATEST_RELEASE" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')
DOWNLOAD_URL=$(echo "$LATEST_RELEASE" | grep '"browser_download_url":' | grep '.AppImage"' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
SUMS_URL=$(echo "$LATEST_RELEASE" | grep '"browser_download_url":' | grep '/SHA256SUMS"' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
SIG_URL=$(echo "$LATEST_RELEASE" | grep '"browser_download_url":' | grep '/SHA256SUMS\.sig"' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
UPDATE_SH_URL=$(echo "$LATEST_RELEASE" | grep '"browser_download_url":' | grep '/update\.sh"' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
START_SH_URL=$(echo "$LATEST_RELEASE" | grep '"browser_download_url":' | grep '/start-with-browser\.sh"' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')

if [ -z "$LATEST_VERSION" ]; then
    echo "  ERROR: the latest release has no tag; refusing to update an untagged release"
    exit 1
fi

if [ -z "$DOWNLOAD_URL" ]; then
    echo "  ERROR: Failed to get download URL from GitHub"
    echo "  Make sure a release exists with an AppImage asset"
    exit 1
fi

if [ -z "$SUMS_URL" ] || [ -z "$SIG_URL" ] || [ -z "$UPDATE_SH_URL" ] || [ -z "$START_SH_URL" ]; then
    echo "  ERROR: Release $LATEST_VERSION is missing its SHA256SUMS, signature, update.sh or start-with-browser.sh assets"
    echo "  Refusing to update a release that cannot be verified"
    exit 1
fi

echo "  Latest version: $LATEST_VERSION"
echo ""

echo "[2/4] Downloading and verifying..."
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT
curl "${CURL_OPTS[@]}" -o "$TEMP_DIR/$APPIMAGE_NAME" "$DOWNLOAD_URL"
curl "${CURL_OPTS[@]}" -o "$TEMP_DIR/SHA256SUMS" "$SUMS_URL"
curl "${CURL_OPTS[@]}" -o "$TEMP_DIR/SHA256SUMS.sig" "$SIG_URL"
curl "${CURL_OPTS[@]}" -o "$TEMP_DIR/update.sh" "$UPDATE_SH_URL"
curl "${CURL_OPTS[@]}" -o "$TEMP_DIR/start-with-browser.sh" "$START_SH_URL"

# Verify SHA256SUMS signature with the public key embedded in this script, before
# stopping the service or touching the install folder
if [ -z "$RELEASE_PUBLIC_KEY_B64" ]; then
    echo "  ERROR: no release public key is embedded in this script"
    echo "  Refusing to install a download that cannot be verified"
    exit 1
fi
printf '%s' "$RELEASE_PUBLIC_KEY_B64" | base64 -d > "$TEMP_DIR/release-pub.der"
openssl pkey -pubin -inform DER -in "$TEMP_DIR/release-pub.der" -out "$TEMP_DIR/release-pub.pem"
base64 -d "$TEMP_DIR/SHA256SUMS.sig" > "$TEMP_DIR/sig.der"
openssl dgst -sha256 -verify "$TEMP_DIR/release-pub.pem" -signature "$TEMP_DIR/sig.der" "$TEMP_DIR/SHA256SUMS" >/dev/null || {
    echo "  ERROR: SHA256SUMS signature does not verify against the embedded release public key"
    echo "  Aborting - nothing was installed"
    exit 1
}
echo "  ✓ SHA256SUMS signature verified"

# Verify the AppImage against the signed SHA256SUMS before touching the install folder
ASSET_NAME="${DOWNLOAD_URL##*/}"
EXPECTED_SHA256=$(awk -v f="$ASSET_NAME" '$2 == f || $2 == "*" f { print tolower($1); exit }' "$TEMP_DIR/SHA256SUMS")
if ! [[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "  ERROR: No SHA-256 checksum for $ASSET_NAME in the release SHA256SUMS"
    echo "  Aborting - nothing was installed"
    exit 1
fi
ACTUAL_SHA256=$(sha256sum "$TEMP_DIR/$APPIMAGE_NAME" | cut -d' ' -f1)
if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    echo "  ERROR: SHA-256 mismatch for $ASSET_NAME"
    echo "    expected: $EXPECTED_SHA256"
    echo "    actual:   $ACTUAL_SHA256"
    echo "  Aborting - nothing was installed"
    exit 1
fi
echo "  ✓ SHA-256 verified ($ACTUAL_SHA256)"

# Verify the new update.sh (the copy that replaces this one) against the same signed sums
UPDATE_EXPECTED=$(awk -v f="update.sh" '$2 == f || $2 == "*" f { print tolower($1); exit }' "$TEMP_DIR/SHA256SUMS")
if ! [[ "$UPDATE_EXPECTED" =~ ^[0-9a-f]{64}$ ]]; then
    echo "  ERROR: No SHA-256 checksum for update.sh in the release SHA256SUMS"
    echo "  Aborting - nothing was installed"
    exit 1
fi
UPDATE_ACTUAL=$(sha256sum "$TEMP_DIR/update.sh" | cut -d' ' -f1)
if [ "$UPDATE_ACTUAL" != "$UPDATE_EXPECTED" ]; then
    echo "  ERROR: SHA-256 mismatch for update.sh"
    echo "    expected: $UPDATE_EXPECTED"
    echo "    actual:   $UPDATE_ACTUAL"
    echo "  Aborting - nothing was installed"
    exit 1
fi

# Verify the new start-with-browser.sh (the copy that replaces the installed one) against
# the same signed sums
START_EXPECTED=$(awk -v f="start-with-browser.sh" '$2 == f || $2 == "*" f { print tolower($1); exit }' "$TEMP_DIR/SHA256SUMS")
if ! [[ "$START_EXPECTED" =~ ^[0-9a-f]{64}$ ]]; then
    echo "  ERROR: No SHA-256 checksum for start-with-browser.sh in the release SHA256SUMS"
    echo "  Aborting - nothing was installed"
    exit 1
fi
START_ACTUAL=$(sha256sum "$TEMP_DIR/start-with-browser.sh" | cut -d' ' -f1)
if [ "$START_ACTUAL" != "$START_EXPECTED" ]; then
    echo "  ERROR: SHA-256 mismatch for start-with-browser.sh"
    echo "    expected: $START_EXPECTED"
    echo "    actual:   $START_ACTUAL"
    echo "  Aborting - nothing was installed"
    exit 1
fi

# Replace this updater (verified) before anything else is touched. Write a temp file and
# rename it over the target: a copy onto the running script would truncate the same inode
# and bash would read the new file from its old offset.
install -m 0755 "$TEMP_DIR/update.sh" "$INSTALL_DIR/.update.sh.new"
mv -f "$INSTALL_DIR/.update.sh.new" "$INSTALL_DIR/update.sh"
echo "  ✓ Update script replaced (verified)"

echo "[3/4] Stopping service..."
systemctl stop ${SERVICE_NAME}.service
echo "  ✓ Service stopped"
echo ""

echo "[4/4] Installing update..."

# Backup current AppImage
if [ -f "$INSTALL_DIR/$APPIMAGE_NAME" ]; then
    BACKUP_NAME="${APPIMAGE_NAME}.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$INSTALL_DIR/$APPIMAGE_NAME" "$INSTALL_DIR/$BACKUP_NAME"
    echo "  Backup saved to: $INSTALL_DIR/$BACKUP_NAME"
fi

# Install new AppImage
cp "$TEMP_DIR/$APPIMAGE_NAME" "$INSTALL_DIR/"
chmod 0755 "$INSTALL_DIR/$APPIMAGE_NAME"

# Install the verified start script with a temp file and rename, so a copy onto the
# running script cannot truncate it.
install -m 0755 "$TEMP_DIR/start-with-browser.sh" "$INSTALL_DIR/.start-with-browser.sh.new"
mv -f "$INSTALL_DIR/.start-with-browser.sh.new" "$INSTALL_DIR/start-with-browser.sh"
echo "  ✓ Start script replaced (verified)"

# Root-owned scripts and AppImage: only root may rewrite what runs as root next
chown root:root "$INSTALL_DIR/start-with-browser.sh" "$INSTALL_DIR/update.sh" "$INSTALL_DIR/$APPIMAGE_NAME"

# Start service
systemctl start ${SERVICE_NAME}.service
echo "  ✓ Service started"

echo ""
echo "============================================================================"
echo "  Update Complete!"
echo "============================================================================"
echo ""
echo "Version: $LATEST_VERSION"
echo ""
echo "Service status:"
systemctl status ${SERVICE_NAME}.service --no-pager | head -n 10
echo ""
