#!/usr/bin/env bash
# Security checks for the Pi installer and updater (2026-12-07 security audit:
# F12.15, F14.4, F14.14). Plain bash, no dependencies, TAP output.
#
# The updater and installer checks run the scripts for real against a throwaway
# folder: curl, systemctl, chown and id (and getent for the installer) are replaced
# by stubs on PATH, and the install folders are pointed at temp folders. No network,
# no root, nothing installed. A per-run ephemeral P-256 keypair replaces the embedded
# public key (and the new updater copies are served by the curl stub), so the
# signature check runs for real.
#
# After a release, bash tests/pinned_release_check.sh confirms the pinned tag is signed.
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

# --- ephemeral test keys and served payloads --------------------------------------
# The scripts refuse an unsigned release; these stubs swap in an ephemeral P-256 pair
# (its public half is substituted into a copy of the script; its private half signs
# the served SHA256SUMS). A second pair covers the wrong-key signature.
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$WORK/test-key.pem" 2>/dev/null
TEST_PUB_B64=$(openssl pkey -in "$WORK/test-key.pem" -pubout -outform DER 2>/dev/null | base64 -w0)
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$WORK/other-key.pem" 2>/dev/null

printf 'TAMPERED\n' > "$WORK/served-appimage"
# A realistic released updater: large enough that a truncating self-copy (writing onto the
# running file) leaves the still-running bash reading past the new end and corrupting it.
{
    printf '#!/bin/bash\n# released update.sh from the release\n'
    i=0
    while [ "$i" -lt 200 ]; do
        printf '# padding line %03d so the running updater is not shorter than its read offset\n' "$i"
        i=$((i + 1))
    done
    printf 'echo "released updater reached the end"\n'
} > "$WORK/served-update.sh"
{
    printf '#!/bin/bash\n# released start-with-browser.sh from the release\n'
    printf 'echo "released start script reached the end"\n'
} > "$WORK/served-start.sh"
APPIMAGE_HASH=$(sha256sum "$WORK/served-appimage" | cut -d' ' -f1)
UPDATE_HASH=$(sha256sum "$WORK/served-update.sh" | cut -d' ' -f1)
START_HASH=$(sha256sum "$WORK/served-start.sh" | cut -d' ' -f1)

release_json() {
    local scenario="$1"
    local base="https://github.com/example/releases/download/v9.9.9"
    local assets=()
    assets+=("{ \"browser_download_url\": \"$base/junctionrelay-arm64.AppImage\" }")
    case "$scenario" in
        nosums)
            ;;
        nosig)
            assets+=("{ \"browser_download_url\": \"$base/SHA256SUMS\" }")
            assets+=("{ \"browser_download_url\": \"$base/update.sh\" }")
            ;;
        nostart)
            assets+=("{ \"browser_download_url\": \"$base/SHA256SUMS\" }")
            assets+=("{ \"browser_download_url\": \"$base/SHA256SUMS.sig\" }")
            assets+=("{ \"browser_download_url\": \"$base/update.sh\" }")
            ;;
        badsum|badsig|good|badstart)
            assets+=("{ \"browser_download_url\": \"$base/SHA256SUMS\" }")
            assets+=("{ \"browser_download_url\": \"$base/SHA256SUMS.sig\" }")
            assets+=("{ \"browser_download_url\": \"$base/update.sh\" }")
            assets+=("{ \"browser_download_url\": \"$base/start-with-browser.sh\" }")
            ;;
    esac
    local joined="" a
    for a in "${assets[@]}"; do
        if [ -z "$joined" ]; then joined="$a"; else joined="$joined,"$'\n'"    $a"; fi
    done
    printf '{\n  "tag_name": "v9.9.9",\n  "assets": [\n    %s\n  ]\n}\n' "$joined"
}

write_served_sums() {
    local scenario="$1"
    case "$scenario" in
        nosums) return 1 ;;
        badsum)
            printf '%064d  %s\n' 0 "junctionrelay-arm64.AppImage"
            printf '%s  %s\n' "$UPDATE_HASH" "update.sh"
            printf '%s  %s\n' "$START_HASH" "start-with-browser.sh"
            ;;
        badstart)
            printf '%s  %s\n' "$APPIMAGE_HASH" "junctionrelay-arm64.AppImage"
            printf '%s  %s\n' "$UPDATE_HASH" "update.sh"
            printf '%064d  %s\n' 0 "start-with-browser.sh"
            ;;
        *)
            printf '%s  %s\n' "$APPIMAGE_HASH" "junctionrelay-arm64.AppImage"
            printf '%s  %s\n' "$UPDATE_HASH" "update.sh"
            printf '%s  %s\n' "$START_HASH" "start-with-browser.sh"
            ;;
    esac
}

# --- shared stub scaffolding -------------------------------------------------------
# write_stubs <T> <scenario> <uid>
# Creates $T/bin/{id,systemctl,chown,curl} and $T/systemctl.log, $T/chown.log.
# The curl stub serves the release metadata and the served payloads, so the scripts'
# real curl call shapes (and the INSTALL_DIR/RELEASE_PUBLIC_KEY_B64 substitutions)
# run unmodified.
write_stubs() {
    local T="$1" scenario="$2" uid="$3"
    mkdir -p "$T/bin"
    : > "$T/systemctl.log"
    : > "$T/chown.log"

    printf '#!/bin/bash\nif [ "$1" != "-u" ]; then exec /usr/bin/id "$@"; fi\nif [ $# -eq 1 ]; then echo %d; else echo 1000; fi\n' "$uid" > "$T/bin/id"
    cat > "$T/bin/systemctl" <<EOF
#!/bin/bash
if [ "\$1" = "is-active" ]; then exit 1; fi
echo "\$*" >> "$T/systemctl.log"
EOF
    cat > "$T/bin/chown" <<EOF
#!/bin/bash
echo "chown \$*" >> "$T/chown.log"
EOF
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
case "\$url" in
    *api.github.com*) cat "$T/served-release.json" ;;
    *SHA256SUMS.sig*) cat "$T/served-sig" > "\$out" ;;
    *SHA256SUMS*) cat "$T/served-sums" > "\$out" ;;
    *update.sh*) cat "$WORK/served-update.sh" > "\$out" ;;
    *start-with-browser.sh*) cat "$WORK/served-start.sh" > "\$out" ;;
    *.AppImage) cat "$WORK/served-appimage" > "\$out" ;;
    *) exit 22 ;;
esac
EOF
    chmod +x "$T/bin/"*
    release_json "$scenario" > "$T/served-release.json"

    if [ "$scenario" != "nosums" ]; then
        write_served_sums "$scenario" > "$T/served-sums"
    fi
    case "$scenario" in
        badsum|badsig|good|nostart|badstart)
            if [ "$scenario" = "badsig" ]; then
                openssl dgst -sha256 -sign "$WORK/other-key.pem" -out "$T/served-sig.der" "$T/served-sums"
            else
                openssl dgst -sha256 -sign "$WORK/test-key.pem" -out "$T/served-sig.der" "$T/served-sums"
            fi
            base64 -w0 "$T/served-sig.der" > "$T/served-sig"
            ;;
    esac
}

sed_script() {
    local script="$1" T="$2"
    sed -e "s#^INSTALL_DIR=.*#INSTALL_DIR=\"$T/opt\"#" \
        -e "s#^SYSTEMD_UNIT_DIR=.*#SYSTEMD_UNIT_DIR=\"$T/systemd\"#" \
        -e "s#^RELEASE_PUBLIC_KEY_B64=.*#RELEASE_PUBLIC_KEY_B64=\"$TEST_PUB_B64\"#" \
        "$script"
}

# --- updater harness -----------------------------------------------------------------
# run_updater <script file> <scenario> <uid>
# The script runs from $INSTALL_DIR/update.sh (its real location), so a self-replace that
# writes onto the running file is exercised for real. Leaves $T/systemctl.log,
# $T/chown.log, $T/opt/junctionrelay.AppImage and $T/rc.
run_updater() {
    local script="$1" scenario="$2" uid="$3"
    T="$WORK/run-$RANDOM$RANDOM"
    mkdir -p "$T/opt"
    echo "ORIGINAL" > "$T/opt/junctionrelay.AppImage"
    printf '#!/bin/bash\n# user-installed start script\nexec ./junctionrelay.AppImage --no-sandbox\n' > "$T/opt/start-with-browser.sh"
    chmod 0644 "$T/opt/start-with-browser.sh"

    write_stubs "$T" "$scenario" "$uid"

    sed_script "$script" "$T" > "$T/opt/update.sh"
    chmod 0755 "$T/opt/update.sh"
    ( cd "$T" && PATH="$T/bin:$PATH" SUDO_USER=root bash "$T/opt/update.sh" > "$T/out" 2>&1 )
    echo $? > "$T/rc"
}

untouched() {
    ! grep -q 'stop' "$T/systemctl.log" &&
    [ "$(cat "$T/opt/junctionrelay.AppImage")" = "ORIGINAL" ] &&
    grep -q -- '--no-sandbox' "$T/opt/start-with-browser.sh" &&
    ! cmp -s "$T/opt/start-with-browser.sh" "$WORK/served-start.sh"
}

updater_refuses() {
    run_updater "$1" "$2" 0
    untouched && [ "$(cat "$T/rc")" != "0" ]
}

updater_replaces_itself() {
    run_updater update.sh good 0
    [ "$(cat "$T/rc")" = "0" ] &&
    [ "$(cat "$T/opt/junctionrelay.AppImage")" = "TAMPERED" ] &&
    [ "$(stat -c %a "$T/opt/junctionrelay.AppImage")" = "755" ] &&
    cmp -s "$T/opt/update.sh" "$WORK/served-update.sh" &&
    [ "$(stat -c %a "$T/opt/update.sh")" = "755" ] &&
    grep -q 'stop' "$T/systemctl.log" &&
    grep -q "chown root:root .*update.sh" "$T/chown.log"
}

updater_replaces_start_script() {
    run_updater update.sh good 0
    [ "$(cat "$T/rc")" = "0" ] &&
    cmp -s "$T/opt/start-with-browser.sh" "$WORK/served-start.sh" &&
    [ "$(stat -c %a "$T/opt/start-with-browser.sh")" = "755" ] &&
    grep -q "chown root:root $T/opt/start-with-browser.sh $T/opt/update.sh $T/opt/junctionrelay.AppImage" "$T/chown.log"
}

# --- installer harness ----------------------------------------------------------------
# run_installer <scenario> — the installer writes into $T/opt and $T/systemd.
run_installer() {
    local scenario="$1"
    T="$WORK/inst-$RANDOM$RANDOM"
    mkdir -p "$T/bin" "$T/systemd"

    cat > "$T/bin/getent" <<'GETENT'
#!/bin/bash
if [ "$1" = "passwd" ]; then
    printf 'kiosk:x:1000:1000::/home/kiosk:/bin/bash\n'
    exit 0
fi
exec /usr/bin/getent "$@"
GETENT
    chmod +x "$T/bin/getent"

    write_stubs "$T" "$scenario" 0
    sed_script install.sh "$T" > "$T/install.sh"
    ( cd "$T" && PATH="$T/bin:$PATH" SUDO_USER=kiosk bash "$T/install.sh" > "$T/out" 2>&1 )
    echo $? > "$T/rc"
}

installer_makes_root_owned() {
    run_installer good
    [ "$(cat "$T/rc")" = "0" ] &&
    [ "$(stat -c %a "$T/opt/junctionrelay.AppImage")" = "755" ] &&
    [ "$(stat -c %a "$T/opt/start-with-browser.sh")" = "755" ] &&
    [ "$(stat -c %a "$T/opt/update.sh")" = "755" ] &&
    [ "$(cat "$T/opt/junctionrelay.AppImage")" = "TAMPERED" ] &&
    [ -z "$(cat "$T/chown.log")" ] &&
    grep -q 'User=kiosk' "$T/systemd/junctionrelay.service"
}

installer_refuses_unsigned() {
    run_installer nosig
    [ "$(cat "$T/rc")" != "0" ] &&
    [ ! -e "$T/opt/junctionrelay.AppImage" ] &&
    [ ! -e "$T/systemd/junctionrelay.service" ] &&
    [ ! -e "$T/opt/update.sh" ]
}

# The updater the installer writes into the install folder (the updater install.sh writes into the install folder).
EMBEDDED="$WORK/embedded-update.sh"
awk "/<<'EOFUPDATE'/{f=1; next} /^EOFUPDATE\$/{f=0} f" install.sh > "$EMBEDDED"

# --- Controls ------------------------------------------------------------------------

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

# --- F14.4: download integrity -------------------------------------------------------

check "F14.4: update.sh installs nothing when the release has no SHA256SUMS" \
    "" \
    updater_refuses update.sh nosums

check "F14.4: update.sh installs nothing when the AppImage does not match SHA256SUMS" \
    "" \
    updater_refuses update.sh badsum

check "F14.4: update.sh refuses a release with no start-with-browser.sh" \
    "" \
    updater_refuses update.sh nostart

check "F14.4: update.sh refuses a start-with-browser.sh that does not match SHA256SUMS" \
    "" \
    updater_refuses update.sh badstart

if [ -s "$EMBEDDED" ]; then
    check "F14.4: the updater install.sh writes refuses an unverified download" \
        "" \
        updater_refuses "$EMBEDDED" badsum
else
    ok "F14.4: the updater install.sh writes refuses an unverified download # SKIP install.sh no longer embeds an updater"
fi

check "F14.4: install.sh verifies the AppImage SHA-256 before installing it" \
    "" \
    grep -q 'sha256sum' install.sh

check "F14.4: every download fails on HTTP errors (curl -f) and refuses non-https redirects" \
    "" \
    bash -c '! grep -nE "^[^#]*\bcurl\b" install.sh update.sh | grep -v "localhost:8086" | grep -v "^[^:]*:[0-9]*:[[:space:]]*echo" | grep -vE -- "-f|CURL_OPTS"'

# --- F12.15: privilege and sandbox ---------------------------------------------------

check "F12.15: the updater run by root is not writable by the service user" \
    "" \
    bash -c '! grep -Eq "chown -R .*INSTALL_DIR" install.sh && ! grep -E "chown .*update\.sh" install.sh | grep -v "chown root:root" | grep -q .'

check "F12.15 / F14.9: the AppImage is not started with the Chromium sandbox off" \
    "" \
    bash -c '! grep -n -- "--no-sandbox" install.sh start-with-browser.sh'

check "F12.15: the documented install command is pinned to a tagged release, not a branch" \
    "" \
    bash -c '! grep -Eq "raw\.githubusercontent\.com/[^ ]*/main/install\.sh" README.md && grep -qE "/v[0-9]" README.md'

# --- F12.15: the pinned tag is a signed release (finding 376) -----------------------

PINNED_README="$WORK/pinned-README.md"
cat > "$PINNED_README" <<'EOF'
# Pinned release fixture
curl -fsSL https://raw.githubusercontent.com/catapultcase/JunctionRelay_XSD_Pi/v9.9.9/install.sh | sudo bash
EOF

PINNED_GOOD="$WORK/pinned-good"
mkdir -p "$PINNED_GOOD"
cp install.sh "$PINNED_GOOD/install.sh"
release_json good > "$PINNED_GOOD/release.json"

PINNED_LEGACY="$WORK/pinned-legacy"
mkdir -p "$PINNED_LEGACY"
grep -v -E 'SHA256SUMS\.sig|openssl dgst -sha256 -verify' install.sh > "$PINNED_LEGACY/install.sh"
release_json nosums > "$PINNED_LEGACY/release.json"

PINNED_MISSING_SIG="$WORK/pinned-missing-sig"
mkdir -p "$PINNED_MISSING_SIG"
cp install.sh "$PINNED_MISSING_SIG/install.sh"
release_json good | grep -v 'SHA256SUMS\.sig' > "$PINNED_MISSING_SIG/release.json"

PINNED_NO_TAG_README="$WORK/pinned-no-tag-README.md"
sed 's#JunctionRelay_XSD_Pi/v9\.9\.9/install\.sh#JunctionRelay_XSD_Pi/main/install.sh#' \
    "$PINNED_README" > "$PINNED_NO_TAG_README"

pinned_release_refused() {
    local fixture="$1" readme="$2" expected="$3" out rc
    [ -f tests/pinned_release_check.sh ] || return 1
    out="$WORK/pinned-release-check-$RANDOM.out"
    bash tests/pinned_release_check.sh --fixture "$fixture" --readme "$readme" > "$out" 2>&1
    rc=$?
    [ "$rc" -ne 0 ] && grep -q "$expected" "$out"
}

check "finding 376: a pinned tag with a verifying installer and all five signed-release assets passes" \
    "" \
    bash tests/pinned_release_check.sh --fixture "$PINNED_GOOD" --readme "$PINNED_README"

check "finding 376: a pinned tag whose installer does not verify SHA256SUMS.sig is refused" \
    "" \
    pinned_release_refused "$PINNED_LEGACY" "$PINNED_README" 'SHA256SUMS.sig'

check "finding 376: a pinned release without SHA256SUMS.sig is refused" \
    "" \
    pinned_release_refused "$PINNED_MISSING_SIG" "$PINNED_README" 'SHA256SUMS.sig'

check "finding 376: a README with no tagged install command is refused" \
    "" \
    pinned_release_refused "$PINNED_GOOD" "$PINNED_NO_TAG_README" "does not start with 'v'"

# --- F12.15: unsigned releases refused (signature verification) ----------------------

check "F12.15: update.sh refuses a release with no signature" \
    "" \
    updater_refuses update.sh nosig

check "F12.15: update.sh refuses a signature made by a different key" \
    "" \
    updater_refuses update.sh badsig

check "F12.15: install.sh refuses a release with no signature" \
    "" \
    installer_refuses_unsigned

# The scripts must ship the real release public key; an empty key makes every correctly
# signed release refuse to install (the harness above substitutes its own key, so this
# reads the committed files as shipped).
embedded_release_key_is_valid() {
    local f key
    for f in install.sh update.sh "$EMBEDDED"; do
        key=$(grep -E '^RELEASE_PUBLIC_KEY_B64=' "$f" | sed -E 's/^RELEASE_PUBLIC_KEY_B64="([^"]*)".*/\1/')
        [ -n "$key" ] || return 1
        printf '%s' "$key" | base64 -d 2>/dev/null \
            | openssl pkey -pubin -inform DER -noout -text 2>/dev/null \
            | grep -q 'prime256v1\|P-256' || return 1
    done
}

check "F12.15: install.sh, update.sh and the embedded updater embed a valid P-256 release public key" \
    "" \
    embedded_release_key_is_valid

# --- F14.4: one updater, identical copies -------------------------------------------

check "F14.4: the updater embedded in install.sh is byte-identical to update.sh" \
    "" \
    bash -c '[ -s "$1" ] && cmp -s "$1" update.sh' _ "$EMBEDDED"

check "F14.4: the startup script embedded in install.sh is byte-identical to start-with-browser.sh" \
    "" \
    bash -c 'f="$(mktemp)"; awk "/<<'\''EOFSTARTUP'\''/{f=1; next} /^EOFSTARTUP\$/{f=0} f" install.sh > "$f" && cmp -s "$f" start-with-browser.sh'

# --- F14.14: root-owned scripts, home via the system user database --------------------

check "F14.14: the service user home is looked up via the system user database, not eval" \
    "" \
    bash -c '! grep -n "eval" install.sh update.sh && grep -q "getent passwd" install.sh'

check "F14.14: the installer makes update.sh, start-with-browser.sh and the AppImage root-owned with no user write bit" \
    "" \
    installer_makes_root_owned

# --- F14.4: the updater replaces itself ----------------------------------------------

check "F14.4: the updater replaces itself (verified) before anything else" \
    "" \
    updater_replaces_itself

check "F14.14: update.sh replaces start-with-browser.sh (verified, root-owned 0755)" \
    "" \
    updater_replaces_start_script

echo "1..$n"
[ "$failed" -eq 0 ]
