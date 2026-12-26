#!/bin/sh
# Installer for the Peel GNOME extension (Debian / Ubuntu).
#   sudo sh installer.sh                    full install
#   sudo sh installer.sh --update-bridges   only refresh Tor's built-in bridge lines
set -eu
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
umask 022

HERE="$(cd "$(dirname "$0")" && pwd)"
FILES="$HERE/files"
UUID="peel@local"
EXT="/usr/share/gnome-shell/extensions/$UUID"
SHARE="/usr/local/share/peel"

TOR_REPO_URL="https://deb.torproject.org/torproject.org/"
TOR_APT_KEY_FPR="A3C4F0F979CAA22CDBA8F512EE8CBC9E886DDD89"
KEYRING=/etc/apt/keyrings/peel-tor.gpg
PKG_KEYRING=/usr/share/keyrings/deb.torproject.org-keyring.gpg
SOURCES=/etc/apt/sources.list.d/peel-tor.sources

# Tor Browser Developers key: signs the Expert Bundle that carries pt_config.json
TB_KEY_FPR="EF6E286DDA85EA2A4BA7DE684E2C6E8793298290"
TB_VERSION="${TB_VERSION:-}"
TB_MIN_VERSION="${TB_MIN_VERSION:-16.0.3}"
TB_BASES="https://dist.torproject.org/torbrowser https://www.torproject.org/dist/torbrowser"
TB_TMO=10

die() { echo "ERROR: $*" >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ---- download + signature check for the Tor Expert Bundle ----
# tb_version_ok V: true if version V is not older than TB_MIN_VERSION
tb_version_ok() {
    [ "$TB_MIN_VERSION" = "0" ] && return 0
    [ -n "$TB_MIN_VERSION" ] || return 0
    [ "$(printf '%s\n%s\n' "$TB_MIN_VERSION" "$1" | sort -V | head -n 1)" = "$TB_MIN_VERSION" ]
}

# Picks the newest STABLE version whose Expert Bundle exists. Sets TB_VERSION.
find_tb_version() {
    if [ -n "$TB_VERSION" ]; then
        echo "    using pinned TB_VERSION=$TB_VERSION"
        return 0
    fi
    for base in $TB_BASES; do
        echo "    looking for the newest stable version at $base"
        _lst="$(curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout "$TB_TMO" -m "$TB_TMO" "$base/" 2>/dev/null)" \
            || { echo "    no answer from $base, skipping it"; continue; }
        vers="$(printf '%s\n' "$_lst" \
            | grep -oE 'href="[0-9]+\.[0-9]+(\.[0-9]+)?/"' \
            | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' \
            | sort -uV -r | head -8)" || vers=""
        for v in $vers; do
            if ! tb_version_ok "$v"; then
                echo "    skipping $v: older than TB_MIN_VERSION=$TB_MIN_VERSION (stale site?)"
                continue
            fi
            if curl --proto '=https' --proto-redir '=https' -fsI --connect-timeout "$TB_TMO" -m "$TB_TMO" "$base/$v/tor-expert-bundle-linux-x86_64-$v.tar.gz" >/dev/null 2>&1; then
                TB_VERSION="$v"
                echo "    newest usable stable version: $v"
                return 0
            fi
        done
    done
    echo "ERROR: could not find a Tor Browser version >= $TB_MIN_VERSION (set TB_VERSION=x.y.z to pin one, or lower TB_MIN_VERSION)"
    return 1
}

# Downloads one file of the chosen Tor Browser release ($1 = file name, $2 = output file),
# trying each official site in turn.
fetch_tb() {
    # small files (signatures) must finish within TB_TMO seconds; big ones only must not stall
    case "$1" in
        *.asc) _lim="-m $TB_TMO" ;;
        *)     _lim="" ;;
    esac
    for _base in $TB_BASES; do
        echo "    downloading $_base/$TB_VERSION/$1"
        # $_lim is deliberately unquoted (it is either empty or "-m 10")
        curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout "$TB_TMO" \
            --speed-time "$TB_TMO" --speed-limit 1000 $_lim -o "$2" "$_base/$TB_VERSION/$1" && return 0
        echo "    failed ($_base), trying the next site"
        rm -f "$2"
    done
    echo "ERROR: download failed: $1 (set TB_VERSION=x.y.z to pin a version that exists)"
    return 1
}

# tb_verify FILE SIG: FILE is accepted only if SIG is a GOOD detached GPG signature of it made by
# a key whose PRIMARY fingerprint is TB_KEY_FPR. Where the key was fetched from does not matter:
# only that fingerprint is trusted, so a swapped key from the network is rejected. A throw-away
# keyring is used (the system keyring is untouched) and its gpg-agent / dirmngr are stopped
# afterwards, so no daemon is left running to keep /target busy at the end of the install.
tb_have_key() {
    gpg --batch --with-colons --fingerprint "$TB_KEY_FPR" 2>/dev/null \
        | grep -q "^fpr:::::::::$TB_KEY_FPR:"
}

# Downloads the signing key from keys.openpgp.org, then torproject.org (WKD). Whatever the
# source, only a key with the pinned fingerprint TB_KEY_FPR is accepted.
tb_get_key() {
    for _u in \
        "https://keys.openpgp.org/vks/v1/by-fingerprint/$TB_KEY_FPR" \
        "https://torproject.org/.well-known/openpgpkey/hu/kounek7zrdx745qydx6p59t9mqjpuhdf?l=torbrowser"
    do
        # GNUPGHOME is tb_verify's throw-away directory, so the download is removed with it
        curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout "$TB_TMO" -m "$TB_TMO" \
            -o "$GNUPGHOME/key.asc" "$_u" 2>/dev/null || continue
        gpg --batch --quiet --import "$GNUPGHOME/key.asc" >/dev/null 2>&1 || true
        tb_have_key && return 0
    done
    return 1
}

# runs inside tb_verify's own GNUPGHOME
tb_check() {
    tb_get_key || { echo "ERROR: could not get the Tor Browser signing key $TB_KEY_FPR"; return 1; }
    _st="$(gpg --batch --status-fd 1 --verify "$2" "$1" 2>/dev/null)" \
        || { echo "ERROR: signature verification failed for $(basename "$1")"; return 1; }
    printf '%s\n' "$_st" | grep -q '^\[GNUPG:\] GOODSIG ' \
        || { echo "ERROR: BAD or missing signature for $(basename "$1")"; return 1; }
    _prim="$(printf '%s\n' "$_st" | awk '$2 == "VALIDSIG" {print $NF}')"
    [ "$_prim" = "$TB_KEY_FPR" ] \
        || { echo "ERROR: $(basename "$1") is signed by '$_prim', not by the pinned key $TB_KEY_FPR"; return 1; }
    echo "    signature OK: $(basename "$1") (key $TB_KEY_FPR)"
}

tb_verify() {
    command -v gpg >/dev/null 2>&1 || { echo "ERROR: gpg is not installed "; return 1; }
    _gh="$(mktemp -d)" || return 1
    chmod 700 "$_gh"
    _vrc=0
    ( export GNUPGHOME="$_gh"; tb_check "$1" "$2" ) || _vrc=1
    GNUPGHOME="$_gh" gpgconf --kill all >/dev/null 2>&1 || true
    rm -rf "$_gh"
    return "$_vrc"
}


# Tor's built-in Snowflake lines. Runs in a subshell so a failure is not fatal.
update_bridges() (
    find_tb_version || exit 1
    f="tor-expert-bundle-linux-x86_64-$TB_VERSION.tar.gz"
    fetch_tb "$f" "$WORK/eb.tar.gz" || exit 1
    fetch_tb "$f.asc" "$WORK/eb.tar.gz.asc" || exit 1
    tb_verify "$WORK/eb.tar.gz" "$WORK/eb.tar.gz.asc" || exit 1
    mkdir -p "$WORK/eb"
    tar -xzf "$WORK/eb.tar.gz" -C "$WORK/eb" || exit 1
    cfg="$(find "$WORK/eb" -type f -name pt_config.json -print -quit)"
    [ -n "$cfg" ] || exit 1
    install -D -m 0644 "$cfg" "$SHARE/pt_config.json"
)

add_tor_repo() {
    echo "[+] Adding the Tor Project apt repository"
    . /etc/os-release
    [ -n "${VERSION_CODENAME:-}" ] || die "no VERSION_CODENAME in /etc/os-release"
    curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 10 --speed-time 10 --speed-limit 1000 \
        -o "$WORK/key.asc" "${TOR_REPO_URL%/}/$TOR_APT_KEY_FPR.asc" \
        || die "could not download the apt signing key (is deb.torproject.org blocked?)"
    mkdir -m 700 "$WORK/gnupg"
    GNUPGHOME="$WORK/gnupg" gpg --batch --yes --dearmor -o "$WORK/key.gpg" "$WORK/key.asc" \
        || die "the apt key could not be read"
    key_info="$(GNUPGHOME="$WORK/gnupg" gpg --batch --show-keys --with-colons --with-fingerprint "$WORK/key.gpg")" \
        || die "could not inspect the downloaded apt keyring"
    primary_fprs="$(printf '%s\n' "$key_info" | awk -F: '$1 == "pub" { p = 1; next } $1 == "fpr" && p { print $10; p = 0 }')"
    [ "$primary_fprs" = "$TOR_APT_KEY_FPR" ] || die "the downloaded keyring must contain exactly the pinned key $TOR_APT_KEY_FPR"
    GNUPGHOME="$WORK/gnupg" gpgconf --kill all >/dev/null 2>&1 || true
    install -d -m 0755 /etc/apt/keyrings
    install -m 0644 "$WORK/key.gpg" "$KEYRING"
    write_sources "$KEYRING"
}

write_sources() {
    sed -e "s|@URL@|$TOR_REPO_URL|" -e "s|@CODENAME@|$VERSION_CODENAME|" -e "s|@KEYRING@|$1|" \
        "$FILES/tor.sources" > "$SOURCES"
    chmod 644 "$SOURCES"
}

enable_extension() {
    user="${SUDO_USER:-}"
    if [ -n "$user" ] && [ "$user" != root ]; then
        id -nG "$user" | tr ' ' '\n' | grep -qx sudo \
            || echo "WARNING: $user is not in the 'sudo' group, the menu actions will not work"
        bus="/run/user/$(id -u "$user")/bus"
        if [ -S "$bus" ]; then
            runuser -u "$user" -- env DBUS_SESSION_BUS_ADDRESS="unix:path=$bus" python3 - "$UUID" <<'EOF' && return 0
import ast, subprocess, sys
key = ["org.gnome.shell", "enabled-extensions"]
out = subprocess.check_output(["gsettings", "get"] + key, text=True).strip()
cur = ast.literal_eval(out.replace("@as ", ""))
if sys.argv[1] not in cur:
    subprocess.check_call(["gsettings", "set"] + key + [str(cur + [sys.argv[1]])])
EOF
        fi
    fi
    echo "NOTE: after logging in again run:  gnome-extensions enable $UUID"
}

rollback_install() {
    echo 'ERROR: installation failed; restoring previous Tor and Peel files' >&2
    rollback_failed=no
    for path in $MANAGED_PATHS; do
        if ! rm -f -- "$path"; then
            rollback_failed=yes
        elif [ -e "$BACKUP$path" ] || [ -L "$BACKUP$path" ]; then
            cp -a -- "$BACKUP$path" "$path" || rollback_failed=yes
        fi
    done
    if [ "$service_attempted" = yes ]; then
        if [ "$was_running" = yes ]; then
            systemctl restart tor@default.service || rollback_failed=yes
        else
            systemctl stop tor@default.service || rollback_failed=yes
        fi
    fi
    if [ "$rollback_failed" = yes ]; then
        echo "ERROR: rollback incomplete; recovery directory preserved at $WORK" >&2
    else
        rm -rf -- "$WORK"
    fi
}

begin_transaction() {
    MANAGED_PATHS=$1
    BACKUP="$WORK/previous"
    for path in $MANAGED_PATHS; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            mkdir -p "$BACKUP$(dirname "$path")"
            cp -a -- "$path" "$BACKUP$path"
        fi
    done
    was_running=no
    if systemctl is-active --quiet tor@default.service; then was_running=yes; fi
    service_attempted=no
    trap 'rc=$?; trap - EXIT; if [ "$rc" -ne 0 ]; then rollback_install; else rm -rf -- "$WORK"; fi; exit "$rc"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

[ "$(id -u)" = 0 ] || die "run with sudo"

case "${1:-}" in
    --update-bridges)
        [ -x /usr/local/sbin/peel-ctl ] || die "install Peel first"
        begin_transaction "$SHARE/pt_config.json /etc/tor/torrc.d/10-bridge.conf /etc/tor/torrc.d/20-exit.conf /var/lib/peel/state.json"
        update_bridges || die "bridge list not updated"
        /usr/local/sbin/peel-ctl init
        # a running Tor only picks up the new lines after a restart (a stopped one stays stopped)
        if [ "$was_running" = yes ]; then
            service_attempted=yes
            systemctl restart tor@default.service || die "Tor did not restart; see journalctl -u tor@default.service"
        fi
        exit 0 ;;
    "") ;;
    *) die "unknown option: $1" ;;
esac

command -v apt-get >/dev/null 2>&1 || die "this installer needs apt (Debian / Ubuntu)"

echo "[+] Prerequisites"
apt-get update || echo "WARNING: apt-get update reported errors"
apt-get install -y --no-install-recommends ca-certificates curl gnupg python3 sudo \
    gir1.2-nm-1.0 zenity

add_tor_repo

echo "[+] Installing tor and lyrebird"
apt-get update
apt-cache policy lyrebird | grep -q "${TOR_REPO_URL%/}" \
    || die "the Tor repository offers no lyrebird for '$VERSION_CODENAME'"
apt-get install -y tor tor-geoipdb lyrebird deb.torproject.org-keyring
# from now on the key is kept current by the Tor Project's keyring package
if [ -s "$PKG_KEYRING" ]; then
    write_sources "$PKG_KEYRING"
    rm -f "$KEYRING"
fi

# let an AppArmor-confined tor execute lyrebird
if [ -d /etc/apparmor.d ]; then
    mkdir -p /etc/apparmor.d/local
    touch /etc/apparmor.d/local/system_tor
    grep -qs '^/usr/bin/lyrebird ' /etc/apparmor.d/local/system_tor \
        || echo '/usr/bin/lyrebird Pix,' >> /etc/apparmor.d/local/system_tor
    grep -qs '^/run/tor/peel-control.sock ' /etc/apparmor.d/local/system_tor \
        || echo '/run/tor/peel-control.sock rw,' >> /etc/apparmor.d/local/system_tor
    if [ -f /etc/apparmor.d/system_tor ] && command -v apparmor_parser >/dev/null 2>&1; then
        apparmor_parser -r /etc/apparmor.d/system_tor || echo "WARNING: AppArmor profile not reloaded"
    fi
fi

echo "[+] Helper, data files, torrc"
visudo -cqf "$FILES/sudoers" || die "invalid or unverified Peel sudoers policy"
begin_transaction "/etc/tor/torrc /etc/tor/torrc.d/10-bridge.conf /etc/tor/torrc.d/20-exit.conf /var/lib/peel/state.json /usr/local/sbin/peel-ctl /usr/local/bin/peel-new-route /etc/sudoers.d/peel $SHARE/snowflake-amp.txt $SHARE/exit-countries.txt $SHARE/pt_config.json"
install -d -m 0755 "$SHARE" /var/lib/peel /etc/tor/torrc.d
install -m 0644 "$FILES/snowflake-amp.txt" "$FILES/exit-countries.txt" "$SHARE/"
install -m 0700 "$FILES/peel-ctl.py" /usr/local/sbin/peel-ctl
install -m 0755 "$FILES/peel-new-route" /usr/local/bin/peel-new-route
if [ -f /etc/tor/torrc ]; then
    if [ ! -f /etc/tor/torrc.before-peel ]; then
        cp -p /etc/tor/torrc /etc/tor/torrc.before-peel
    elif ! cmp -s /etc/tor/torrc "$FILES/torrc"; then
        saved="/etc/tor/torrc.peel-saved.$(date +%Y%m%d-%H%M%S)"
        cp -p /etc/tor/torrc "$saved"
        echo "    your current torrc was saved as $saved"
    fi
fi
install -m 0644 "$FILES/torrc" /etc/tor/torrc

echo "[+] Tor's built-in bridge lines (Expert Bundle)"
update_bridges || echo "WARNING: not downloaded; only Direct and Snowflake (AMP cache) are offered. Retry: sudo sh installer.sh --update-bridges"

/usr/local/sbin/peel-ctl init
service_attempted=yes
if [ -f /run/peel/mode ] && grep -qx direct /run/peel/mode; then
    systemctl stop tor@default.service || die "could not keep Tor off until reboot"
else
    systemctl restart tor@default.service || die "Tor failed to start; see journalctl -u tor@default.service"
fi
install -m 0440 "$FILES/sudoers" /etc/sudoers.d/peel
systemctl enable tor.service
# Core Tor configuration is committed; extension installation is separate.
trap 'rm -rf -- "$WORK"' EXIT

echo "[+] GNOME extension"
install -d -m 0755 "$EXT/icons"
install -m 0644 "$HERE/extension/extension.js" "$HERE/extension/metadata.json" "$EXT/"
install -m 0644 "$HERE/extension/icons/tor-onion-symbolic.svg" "$EXT/icons/"
enable_extension

echo
echo "Done. Log out and back in to load the button."
