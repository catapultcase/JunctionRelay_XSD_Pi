#!/bin/bash
# JunctionRelay XSD - One-Command Installer for Raspberry Pi
# Electron AppImage - everything bundled!

set -e

REPO="catapultcase/JunctionRelay_XSD_Pi"
INSTALL_DIR="/opt/junctionrelay-xsd"
SYSTEMD_UNIT_DIR="/etc/systemd/system"
SERVICE_NAME="junctionrelay"
APPIMAGE_NAME="junctionrelay.AppImage"
# Release public key (P-256, SPKI DER, base64) so an unsigned or tampered release is
# refused before anything is installed. The private key stays on the release machine.
RELEASE_PUBLIC_KEY_B64="MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAENslV/+t9AfHCph8wmCToaVvfdIkSYUdI2L0s8FKoSjL11kQ0yV4s7fLUsEqnh6scjaLhKsxV5KgId83FeP3RQw=="
# HTTPS only, including redirects (GitHub release assets redirect to a CDN)
CURL_OPTS=(-fsSL --proto '=https' --proto-redir '=https' --tlsv1.2)

echo "============================================================================"
echo "  JunctionRelay XSD Installer"
echo "============================================================================"
echo ""

if [ "$(id -u)" != "0" ]; then
    echo "ERROR: This script must be run as root (use sudo)"
    exit 1
fi

if [ -n "$SUDO_USER" ]; then
    ACTUAL_USER="$SUDO_USER"
else
    ACTUAL_USER=$(awk -F: '$3 >= 1000 && $3 < 65534 {print $1; exit}' /etc/passwd)
fi
ACTUAL_HOME=$(getent passwd "$ACTUAL_USER" | cut -d: -f6)
if [ -z "$ACTUAL_HOME" ]; then
    echo "ERROR: Could not look up home directory for user: $ACTUAL_USER"
    exit 1
fi

# Get user's UID for XDG_RUNTIME_DIR
ACTUAL_UID=$(id -u "$ACTUAL_USER")

echo "[1/6] Detected user: $ACTUAL_USER (UID: $ACTUAL_UID, Home: $ACTUAL_HOME)"
echo ""

echo "[2/6] Downloading latest release..."
LATEST_RELEASE=$(curl "${CURL_OPTS[@]}" "https://api.github.com/repos/$REPO/releases/latest") || {
    echo "  ERROR: Failed to query GitHub for the latest release"
    exit 1
}
VERSION=$(echo "$LATEST_RELEASE" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')
DOWNLOAD_URL=$(echo "$LATEST_RELEASE" | grep '"browser_download_url":' | grep '.AppImage"' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
SUMS_URL=$(echo "$LATEST_RELEASE" | grep '"browser_download_url":' | grep '/SHA256SUMS"' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
SIG_URL=$(echo "$LATEST_RELEASE" | grep '"browser_download_url":' | grep '/SHA256SUMS\.sig"' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')

if [ -z "$VERSION" ]; then
    echo "  ERROR: The latest release has no tag; refusing to install an untagged release"
    exit 1
fi

if [ -z "$DOWNLOAD_URL" ]; then
    echo "  ERROR: Failed to get download URL from GitHub"
    echo "  Make sure a release exists with an AppImage asset"
    exit 1
fi

if [ -z "$SUMS_URL" ] || [ -z "$SIG_URL" ]; then
    echo "  ERROR: Release $VERSION is missing its SHA256SUMS or signature"
    echo "  Refusing to install a download that cannot be verified"
    exit 1
fi

echo "  Version: $VERSION"
echo "  Downloading from: $DOWNLOAD_URL"

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT
curl "${CURL_OPTS[@]}" -o "$TEMP_DIR/$APPIMAGE_NAME" "$DOWNLOAD_URL"
curl "${CURL_OPTS[@]}" -o "$TEMP_DIR/SHA256SUMS" "$SUMS_URL"
curl "${CURL_OPTS[@]}" -o "$TEMP_DIR/SHA256SUMS.sig" "$SIG_URL"
echo "  ✓ Download complete ($(du -h "$TEMP_DIR/$APPIMAGE_NAME" | cut -f1))"

# Verify the signature of SHA256SUMS with the public key embedded in this script, and
# the AppImage's hash against that file, before stopping the service or touching the install folder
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
echo ""

echo "[3/6] Installing..."

# Stop existing service if running
if systemctl is-active --quiet ${SERVICE_NAME}.service 2>/dev/null; then
    echo "  Stopping existing service..."
    systemctl stop ${SERVICE_NAME}.service
fi

# Backup existing installation
if [ -d "$INSTALL_DIR" ]; then
    echo "  Existing installation found, backing up..."
    BACKUP_DIR="${INSTALL_DIR}.backup.$(date +%Y%m%d_%H%M%S)"
    mv "$INSTALL_DIR" "$BACKUP_DIR"
    echo "  Backup saved to: $BACKUP_DIR"
fi

# Create install directory and copy AppImage (root-owned, mode 0755)
mkdir -p "$INSTALL_DIR"
install -m 0755 "$TEMP_DIR/$APPIMAGE_NAME" "$INSTALL_DIR/$APPIMAGE_NAME"
echo "  ✓ AppImage installed to $INSTALL_DIR"
echo ""

echo "[4/6] Creating startup script..."
cat > "$INSTALL_DIR/start-with-browser.sh" <<'EOFSTARTUP'
#!/bin/bash
# JunctionRelay XSD - Start with Firefox Browser
# This script starts the AppImage backend and opens Firefox to the WebUI

INSTALL_DIR="/opt/junctionrelay-xsd"
WEBUI_URL="http://localhost:8086/"
APPIMAGE_NAME="junctionrelay.AppImage"

# Cleanup function
cleanup() {
    if [ -n "$FIREFOX_PID" ]; then
        kill $FIREFOX_PID 2>/dev/null
    fi
}

trap cleanup EXIT SIGTERM SIGINT

# Start AppImage backend
cd "$INSTALL_DIR"
"./$APPIMAGE_NAME" &
APPIMAGE_PID=$!

# Wait for backend to be ready (max 30 seconds)
for i in {1..60}; do
    if curl -s http://localhost:8086/api/health > /dev/null 2>&1; then
        break
    fi
    sleep 0.5
done

# Open Firefox in kiosk mode if DISPLAY is available
if [ -n "$DISPLAY" ]; then
    if command -v firefox &> /dev/null; then
        firefox --kiosk "$WEBUI_URL" &
        FIREFOX_PID=$!
    fi
fi

# Wait for AppImage process
wait $APPIMAGE_PID
exit $?
EOFSTARTUP
chmod 0755 "$INSTALL_DIR/start-with-browser.sh"
echo "  ✓ Startup script created"
echo ""

echo "[5/6] Setting up systemd service..."
cat > "$SYSTEMD_UNIT_DIR/${SERVICE_NAME}.service" <<EOFSERVICE
[Unit]
Description=JunctionRelay XSD
After=network-online.target graphical.target
Wants=network-online.target

[Service]
Type=simple
User=${ACTUAL_USER}
Environment=DISPLAY=:0
Environment=XAUTHORITY=${ACTUAL_HOME}/.Xauthority
Environment=WAYLAND_DISPLAY=wayland-0
Environment=XDG_RUNTIME_DIR=/run/user/${ACTUAL_UID}
Environment=MOZ_ENABLE_WAYLAND=1
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${ACTUAL_UID}/bus
WorkingDirectory=${INSTALL_DIR}
ExecStart=/bin/bash ${INSTALL_DIR}/start-with-browser.sh
Restart=on-failure
RestartSec=10
StandardOutput=journal
StandardError=journal
KillMode=mixed
KillSignal=SIGTERM
TimeoutStopSec=30

[Install]
WantedBy=graphical.target
EOFSERVICE

systemctl daemon-reload
systemctl enable ${SERVICE_NAME}.service
echo "  ✓ Service configured"
echo ""

echo "[6/6] Creating update script..."
cat > "$INSTALL_DIR/update.sh" <<'EOFUPDATE'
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
EOFUPDATE
chmod 0755 "$INSTALL_DIR/update.sh"
echo "  ✓ Update script created"
echo ""

# Start service
echo "Starting service..."
systemctl start ${SERVICE_NAME}.service
sleep 3

echo ""
echo "============================================================================"
echo "  Installation Complete!"
echo "============================================================================"
echo ""
echo "Version: $VERSION"
echo "Install directory: $INSTALL_DIR"
echo "Service: $SERVICE_NAME"
echo ""
echo "Service status:"
systemctl status ${SERVICE_NAME}.service --no-pager | head -n 10
echo ""
echo "Firefox will auto-open to WebUI on next graphical session"
echo "Or access manually at: http://localhost:8086/"
echo ""
echo "Management commands:"
echo "  sudo systemctl status $SERVICE_NAME      # Check status"
echo "  sudo systemctl restart $SERVICE_NAME     # Restart service"
echo "  sudo systemctl stop $SERVICE_NAME        # Stop service"
echo "  sudo journalctl -u $SERVICE_NAME -f      # View logs"
echo "  sudo $INSTALL_DIR/update.sh              # Update to latest"
echo ""
