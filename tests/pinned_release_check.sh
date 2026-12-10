#!/usr/bin/env bash
set -u

failed=0
fixture=""
readme="README.md"
tmp=""

fail() { echo "FAIL: $1"; failed=1; }

cleanup() {
    if [ -n "$tmp" ]; then rm -rf "$tmp"; fi
}
trap cleanup EXIT

while [ $# -gt 0 ]; do
    case "$1" in
        --fixture)
            if [ $# -lt 2 ]; then fail "--fixture requires a directory"; exit 2; fi
            fixture="$2"
            shift 2
            ;;
        --readme)
            if [ $# -lt 2 ]; then fail "--readme requires a path"; exit 2; fi
            readme="$2"
            shift 2
            ;;
        *)
            fail "unknown argument: $1"
            exit 2
            ;;
    esac
done

if [ ! -f "$readme" ]; then
    fail "README not found: $readme"
    exit 1
fi

tag=$(grep -Eo 'raw\.githubusercontent\.com/[^/[:space:]]+/JunctionRelay_XSD_Pi/[^/[:space:]]+/install\.sh' "$readme" \
    | head -n 1 \
    | sed -E 's#^.*/JunctionRelay_XSD_Pi/([^/]+)/install\.sh$#\1#')

if [ -z "$tag" ]; then
    fail "README has no JunctionRelay_XSD_Pi/<tag>/install.sh install command"
    exit 1
fi

case "$tag" in
    v*) ;;
    *) fail "pinned tag '$tag' does not start with 'v'"; exit 1 ;;
esac

if [ -n "$fixture" ]; then
    work="$fixture"
else
    tmp=$(mktemp -d) || { fail "could not create a temporary directory"; exit 1; }
    work="$tmp"
    if ! curl -fsSL "https://raw.githubusercontent.com/catapultcase/JunctionRelay_XSD_Pi/$tag/install.sh" -o "$work/install.sh"; then
        fail "could not download install.sh for $tag"
    fi
    if ! curl -fsSL "https://api.github.com/repos/catapultcase/JunctionRelay_XSD_Pi/releases/tags/$tag" -o "$work/release.json"; then
        fail "could not download release JSON for $tag"
    fi
    if [ "$failed" -ne 0 ]; then exit 1; fi
fi

install_file="$work/install.sh"
release_file="$work/release.json"

if [ ! -f "$install_file" ]; then
    fail "install.sh is missing from $work"
else
    if ! grep -Fq 'SHA256SUMS.sig' "$install_file"; then
        fail "install.sh does not contain SHA256SUMS.sig"
    fi
    if ! grep -Fq 'openssl dgst -sha256 -verify' "$install_file"; then
        fail "install.sh does not contain 'openssl dgst -sha256 -verify'"
    fi

    key_line=$(grep -E '^RELEASE_PUBLIC_KEY_B64=' "$install_file" | head -n 1)
    key=""
    if [ -n "$key_line" ]; then
        key=${key_line#RELEASE_PUBLIC_KEY_B64=}
        case "$key" in
            \"*) key=${key#\"}; key=${key%%\"*} ;;
            \'*) key=${key#\'}; key=${key%%\'*} ;;
            *) key=${key%%[[:space:]]*} ;;
        esac
    fi
    if [ -z "$key" ]; then
        fail "install.sh has an empty RELEASE_PUBLIC_KEY_B64"
    fi
fi

if [ ! -f "$release_file" ]; then
    fail "release.json is missing from $work"
else
    release_tag=$(grep -Eo '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' "$release_file" \
        | head -n 1 \
        | sed -E 's/^"tag_name"[[:space:]]*:[[:space:]]*"([^"]*)"$/\1/')
    if [ "$release_tag" != "$tag" ]; then
        fail "release tag_name '$release_tag' does not match pinned tag '$tag'"
    fi

    asset_names=$(grep -Eo '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*"' "$release_file" \
        | sed -E 's/^"browser_download_url"[[:space:]]*:[[:space:]]*"([^"]*)"$/\1/' \
        | sed -E 's#^.*/##')

    if ! printf '%s\n' "$asset_names" | grep -Eq '\.AppImage$'; then
        fail "release assets have no .AppImage download"
    fi

    for asset in SHA256SUMS SHA256SUMS.sig update.sh start-with-browser.sh; do
        if ! printf '%s\n' "$asset_names" | grep -Fxq "$asset"; then
            fail "release assets are missing $asset"
        fi
    done
fi

exit "$failed"