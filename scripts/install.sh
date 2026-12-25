#!/bin/bash
# Builds LogiMap, signs it with your Apple Development certificate, and installs it.
# If there is no working certificate, walks you through getting one (a free Apple account is enough).
#
#   install.sh            check, build and install in /Applications
#   install.sh --check    only check this Mac's tools and certificate
#   install.sh --ad-hoc   install without a certificate (macOS then forgets permissions on every rebuild)
set -euo pipefail
scripts=$(cd "$(dirname "$0")" && pwd)

bold() { printf '\n\033[1m%s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
fail() { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; exit 1; }
interactive() { [ -t 0 ]; }
# ask "Question?" succeeds on yes, which is also what Return means.
ask() {
    interactive || return 1
    local reply
    read -r -p "  $1 [Y/n] " reply || return 1
    case "$reply" in [nN]*) return 1 ;; esac
}

check_tools() {
    bold "Checking this Mac"
    local version
    version=$(sw_vers -productVersion)
    [ "${version%%.*}" -ge 14 ] || fail "LogiMap needs macOS 14 or later. This Mac has $version."
    ok "macOS $version"
    if ! xcode-select -p >/dev/null 2>&1; then
        warn "Apple's developer tools aren't installed."
        if ask "Open Apple's installer for them?"; then xcode-select --install || true; fi
        fail "Run this script again once the developer tools are installed."
    fi
    swift --version >/dev/null 2>&1 || fail "Swift doesn't run. Open Xcode once to finish its setup, then run this script again."
    ok "Developer tools"
}

# Prints: valid | expired | revoked | untrusted <SHA-1> | invalid | none
certificate_state() {
    if security find-identity -v -p codesigning | grep -q '"Apple Development'; then echo valid; return; fi
    local found
    found=$(security find-identity -p codesigning | grep '"Apple Development' || true)
    case "$found" in
        "") echo none ;;
        *NOT_TRUSTED*) echo "untrusted $(printf '%s\n' "$found" | awk '/NOT_TRUSTED/ {print $2; exit}')" ;;
        *EXPIRED*) echo expired ;;
        *REVOKED*) echo revoked ;;
        *) echo invalid ;;
    esac
}

# Certificates are issued by one of Apple's intermediates (G3, G6…), which has to be in the keychain too.
install_intermediate() {
    local leaf generation folder
    leaf=$(security find-certificate -a -c "Apple Development" -Z -p |
        awk -v hash="$1" '/^SHA-1 hash:/ {match_ = ($3 == hash)} match_ && /BEGIN CERT/ {on = 1} on {print} on && /END CERT/ {exit}')
    generation=$(printf '%s\n' "$leaf" | openssl x509 -noout -issuer 2>/dev/null | grep -oE 'OU ?= ?G[0-9]+' | grep -oE 'G[0-9]+' || true)
    [ -n "$generation" ] || { warn "Couldn't tell which Apple certificate is missing."; return 1; }

    local url="https://www.apple.com/certificateauthority/AppleWWDRCA$generation.cer"
    warn "Your certificate is there, but Apple's $generation intermediate certificate that vouches for it seems to be missing."
    echo "    It's a public certificate from Apple: $url"
    ask "Download it and add it to your login keychain?" || return 1

    folder=$(mktemp -d)
    if curl -fsSL -m 30 -o "$folder/apple.cer" "$url" &&
        openssl x509 -inform der -in "$folder/apple.cer" -out "$folder/apple.pem" 2>/dev/null &&
        security find-certificate -a -c "Apple Root CA" -p /System/Library/Keychains/SystemRootCertificates.keychain > "$folder/root.pem" &&
        openssl verify -CAfile "$folder/root.pem" "$folder/apple.pem" >/dev/null 2>&1; then
        ok "Downloaded, and confirmed it was issued by Apple"
        security add-certificates "$folder/apple.pem" || warn "The keychain didn't accept it (it may already be there)."
        rm -rf "$folder"
    else
        rm -rf "$folder"
        warn "Couldn't download it, or it wasn't genuinely from Apple. Nothing was added."
        return 1
    fi
}

explain_certificate() {
    local xcode
    xcode=$(mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'" 2>/dev/null | head -1 || true)
    [ -n "$xcode" ] || { [ -d /Applications/Xcode.app ] && xcode=/Applications/Xcode.app; } || true
    cat <<'TEXT'

  A certificate lets macOS recognize LogiMap after each rebuild, so permissions you give it stick.
  A free Apple account is enough; you don't need the paid developer program.

TEXT
    if [ -z "$xcode" ]; then
        echo "    1. Install Xcode from the App Store (free, but a large download) and open it once."
    else
        echo "    1. Open Xcode."
    fi
    cat <<'TEXT'
    2. In the menu bar, choose Xcode > Settings, then Accounts (Apple Accounts in newer versions).
    3. If your Apple account isn't listed, click + and sign in.
    4. Select your account, then your team. With a free account it's called "Personal Team".
    5. Click Manage Certificates.
    6. Click + at the bottom left and choose Apple Development.
    7. When the new certificate appears in the list, click Done.

TEXT
    if [ -z "$xcode" ]; then
        if ask "Open Xcode's page in the App Store?"; then open "macappstore://apps.apple.com/app/id497799835" || true; fi
    elif ask "Open Xcode now?"; then
        open "$xcode" || true
    fi
}

# Returns once there is a valid certificate, or the user chose to go without (ad_hoc=1).
check_certificate() {
    bold "Checking your developer certificate"
    local state tried_intermediate="" explained=""
    while true; do
        state=$(certificate_state)
        case "$state" in
            valid) ok "Apple Development certificate"; return ;;
            untrusted*)
                if [ -z "$tried_intermediate" ]; then
                    tried_intermediate=1
                    if install_intermediate "${state#untrusted }"; then continue; fi
                fi
                warn "macOS doesn't trust your certificate. Creating a new one usually fixes it." ;;
            expired) warn "Your certificate has expired, so you need a new one." ;;
            revoked) warn "Your certificate was revoked, so you need a new one." ;;
            invalid) warn "macOS can't use your certificate, so you need a new one." ;;
            none)
                if security find-certificate -c "Apple Development" >/dev/null 2>&1; then
                    warn "There's a certificate here, but not its private key. It was probably made on another Mac, so make one on this Mac."
                else
                    warn "You don't have an Apple Development certificate yet."
                fi ;;
        esac
        [ -n "$explained" ] || explain_certificate
        explained=1
        interactive || fail "No usable certificate. Follow the steps above and run this again, or use --ad-hoc to go without."
        local reply
        read -r -p "  Press Return when it's done, s to go on without a certificate, or q to quit: " reply || reply=q
        case "$reply" in
            [sS]*) ad_hoc=1; warn "Going on without one. macOS will forget LogiMap's permissions after each rebuild."; return ;;
            [qQ]*) echo "  Nothing was installed."; exit 1 ;;
        esac
    done
}

install_app() {
    local folder=/Applications
    [ -w "$folder" ] || { folder=$HOME/Applications; mkdir -p "$folder"; }
    local app=$folder/LogiMap.app

    bold "Building"
    [ -n "$ad_hoc" ] || echo "  If macOS asks to use your key, enter your Mac's password and choose Always Allow."
    built=$(mktemp -d)
    trap 'rm -rf "$built"' EXIT
    if [ -n "$ad_hoc" ]; then export SIGN_IDENTITY=-; fi
    if ! "$scripts/build-app.sh" "$built" > "$built/log" 2>&1; then
        tail -30 "$built/log" >&2
        fail "The build failed, so nothing was installed."
    fi
    ok "Built and signed"

    bold "Installing"
    # Only the copy being replaced, and only once the new one is ready.
    if pkill -f "^$app/Contents/MacOS/LogiMap\$"; then
        for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "^$app/Contents/MacOS/LogiMap\$" >/dev/null || break; sleep 0.3; done
    fi
    rm -rf "$app"
    ditto "$built/LogiMap.app" "$app"
    codesign --verify --strict "$app" || fail "The installed copy didn't pass its signature check."
    ok "Installed in $folder"
    open "$app"
    ok "LogiMap is running. Look for the mouse icon in the menu bar, or open LogiMap again for its settings."
}

ad_hoc="" check_only=""
case "${1:-}" in
    "") ;;
    --check) check_only=1 ;;
    --ad-hoc) ad_hoc=1 ;;
    -h|--help) sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
esac

check_tools
# SIGN_IDENTITY picks a certificate by hand; see build-app.sh.
if [ -z "$ad_hoc" ] && [ -z "${SIGN_IDENTITY:-}" ]; then check_certificate; fi
if [ -z "$check_only" ]; then install_app; else bold "Ready to install"; fi
echo
