#!/usr/bin/env bash
# Security checks for the Pi installer and updater (2026-12-07 security audit:
# F12.15, F14.4, F14.9). Plain bash, no dependencies, TAP output.
#
# Known-open findings are reported as TAP "# TODO": they run and report, but do
# not fail the run. When a fix lands the check passes; drop its TODO then.
#
# The updater checks run update.sh for real against a throwaway folder: curl,
# systemctl, chown and id are replaced by stubs on PATH, and the install folder
# constant is pointed at a temp folder. No network, no root, nothing installed.
#
# Run: bash tests/security.sh

set -u
cd "$(dirname "$0")/.."

n=0
failed=0
ok()     { n=$((n + 1)); echo "ok $n - $1${2:+ # TODO $2}"; }
not_ok() { n=$((n + 1)); echo "not ok $n - $1${2:+ # TODO $2}"; [ -z "${2:-}" ] && failed=$((failed + 1)); return 0; }
# check <description> <todo-reason or ""> <command...>
check() {
    local desc="$1" todo="$2"; shift 2
    if "$@" >/dev/null 2>&1; then ok "$desc" "$todo"; else not_ok "$desc" "$todo"; fi
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# --- updater harness ------------------------------------------------------------
# run_updater <script file> <scenario> <uid>
#   scenario: nosums (release has no SHA256SUMS) | badsum (SHA256SUMS does not match)
# Leaves $T/systemctl.log, $T/opt/junctionrelay.AppImage and $T/rc for inspection.
run_updater() {
    local script="$1" scenario="$2" uid="$3"
    T="$WORK/run-$RANDOM$RANDOM"
    mkdir -p "$T/bin" "$T/opt"
    echo "ORIGINAL" > "$T/opt/junctionrelay.AppImage"
    : > "$T/systemctl.log"
    sed "s#^INSTALL_DIR=\"/opt/junctionrelay-xsd\"#INSTALL_DIR=\"$T/opt\"#" "$script" > "$T/update.sh"

    cat > "$T/bin/id" <<EOF
#!/bin/bash
if [ "\$1" = "-u" ] && [ \$# -eq 1 ]; then echo $uid; else exec /usr/bin/id "\$@"; fi
EOF
    cat > "$T/bin/systemctl" <<EOF
#!/bin/bash
echo "\$*" >> "$T/systemctl.log"
EOF
    printf '#!/bin/bash\nexit 0\n' > "$T/bin/chown"
    cat > "$T/bin/curl" <<EOF
#!/bin/bash
out=""; url=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) out="\$2"; shift 2 ;;
        http://*|https://*) url="\$1"; shift ;;
        *) shift ;;
    esac
done
asset="https://github.com/example/releases/download/v9.9.9/junctionrelay-arm64.AppImage"
sums="https://github.com/example/releases/download/v9.9.9/SHA256SUMS"
case "\$url" in
    *api.github.com*)
        if [ "$scenario" = "nosums" ]; then
            printf '{\n  "tag_name": "v9.9.9",\n  "assets": [\n    { "browser_download_url": "%s" }\n  ]\n}\n' "\$asset"
        else
            printf '{\n  "tag_name": "v9.9.9",\n  "assets": [\n    { "browser_download_url": "%s" },\n    { "browser_download_url": "%s" }\n  ]\n}\n' "\$asset" "\$sums"
        fi ;;
    *.AppImage) echo "TAMPERED" > "\$out" ;;
    *SHA256SUMS) printf '%064d  junctionrelay-arm64.AppImage\n' 0 > "\$out" ;;
    *) exit 22 ;;
esac
EOF
    chmod +x "$T/bin/"*
    ( cd "$T" && PATH="$T/bin:$PATH" SUDO_USER=root bash "$T/update.sh" > "$T/out" 2>&1 ); echo $? > "$T/rc"
}

untouched() { ! grep -q 'stop' "$T/systemctl.log" && [ "$(cat "$T/opt/junctionrelay.AppImage")" = "ORIGINAL" ]; }

updater_refuses() {
    run_updater "$1" "$2" 0
    untouched && [ "$(cat "$T/rc")" != "0" ]
}

# The updater the installer writes into the install folder (a heredoc today).
EMBEDDED="$WORK/embedded-update.sh"
awk "/<<'EOFUPDATE'/{f=1; next} /^EOFUPDATE\$/{f=0} f" install.sh > "$EMBEDDED"

# --- Controls -------------------------------------------------------------------

refuses_non_root() {
    run_updater "$1" badsum 1000
    untouched && [ "$(cat "$T/rc")" != "0" ] && grep -q 'must be run as root' "$T/out"
}

check "control: update.sh refuses to run without root and touches nothing" "" \
    refuses_non_root update.sh

check "control: install.sh and update.sh read release metadata from the fixed repo over https" "" \
    bash -c 'for f in install.sh update.sh; do grep -q "^REPO=\"catapultcase/JunctionRelay_XSD_Pi\"" "$f" && grep -Eq "https://api\.github\.com/repos/\\\$REPO/releases/latest" "$f" || exit 1; done'

check "control: no script fetches or runs anything over plain http (except the local health check)" "" \
    bash -c '! grep -nE "http://" install.sh update.sh start-with-browser.sh | grep -v "http://localhost:8086"'

# --- Known-open: download integrity (F14.4, F12.15 part 2) -----------------------

check "F14.4: update.sh installs nothing when the release has no SHA256SUMS" \
    "KNOWN-OPEN F14.4: the published update.sh installs the downloaded AppImage with no checksum" \
    updater_refuses update.sh nosums

check "F14.4: update.sh installs nothing when the AppImage does not match SHA256SUMS" \
    "KNOWN-OPEN F14.4: the published update.sh installs the downloaded AppImage with no checksum" \
    updater_refuses update.sh badsum

if [ -s "$EMBEDDED" ]; then
    check "F14.4: the updater install.sh writes refuses an unverified download" \
        "KNOWN-OPEN F14.4: the updater embedded in install.sh has no checksum either (and differs from update.sh)" \
        updater_refuses "$EMBEDDED" badsum
else
    ok "F14.4: the updater install.sh writes refuses an unverified download # SKIP install.sh no longer embeds an updater"
fi

check "F14.4: install.sh verifies the AppImage SHA-256 before installing it" \
    "KNOWN-OPEN F14.4: install.sh downloads and installs the AppImage with no checksum" \
    grep -q 'sha256sum' install.sh

check "F14.4: every download fails on HTTP errors (curl -f) and refuses non-https redirects" \
    "KNOWN-OPEN F14.4: curl -s / curl -L with no -f and no --proto-redir =https" \
    bash -c '! grep -nE "^[^#]*\bcurl\b" install.sh update.sh | grep -v "localhost:8086" | grep -v "^[^:]*:[0-9]*:[[:space:]]*echo" | grep -vE -- "-f|CURL_OPTS"'

# --- Known-open: privilege and sandbox (F12.15 parts 1, 3, 4; F14.9) --------------

check "F12.15: the updater run by root is not writable by the service user" \
    "KNOWN-OPEN F12.15: install.sh chowns /opt/junctionrelay-xsd/update.sh to the service user, and the XSD runs it via sudo" \
    bash -c '! grep -Eq "chown .*update\.sh|chown -R .*INSTALL_DIR" install.sh'

check "F12.15 / F14.9: the AppImage is not started with the Chromium sandbox off" \
    "KNOWN-OPEN F12.15: install.sh and start-with-browser.sh start the AppImage with --no-sandbox" \
    bash -c '! grep -n -- "--no-sandbox" install.sh start-with-browser.sh'

check "F12.15: the documented install command is pinned to a release, not a branch" \
    "KNOWN-OPEN F12.15: README pipes install.sh from the main branch into sudo bash" \
    bash -c '! grep -Eq "raw\.githubusercontent\.com/[^ ]*/main/install\.sh" README.md'

echo "1..$n"
[ "$failed" -eq 0 ]
