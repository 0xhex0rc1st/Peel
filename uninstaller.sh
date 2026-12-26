#!/bin/sh
# Remove Peel without purging Tor or changing its boot enablement.
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die 'run with sudo'
case "${1:-}" in
    ''|--keep-torrc) [ "$#" -le 1 ] || die 'usage: sudo sh uninstaller.sh [--keep-torrc]' ;;
    *) die 'usage: sudo sh uninstaller.sh [--keep-torrc]' ;;
esac
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
TORRC=/etc/tor/torrc
BACKUP=/etc/tor/torrc.before-peel
UNIT=tor@default.service
[ -f "$HERE/files/torrc" ] || die 'keep this script alongside files/torrc'

# Refuse to overwrite custom edits or to guess a replacement configuration.
restore_torrc=no
if [ "${1:-}" = --keep-torrc ]; then
    if cmp -s -- "$TORRC" "$HERE/files/torrc"; then
        die 'restore a non-Peel torrc before using --keep-torrc'
    fi
elif [ -e /usr/local/sbin/peel-ctl ] || [ -e /etc/sudoers.d/peel ] || cmp -s -- "$TORRC" "$HERE/files/torrc"; then
    cmp -s -- "$TORRC" "$HERE/files/torrc" \
        || die "current $TORRC differs from Peel's copy; use --keep-torrc after reconciling it"
    [ -f "$BACKUP" ] && [ ! -L "$BACKUP" ] \
        || die "no regular pre-Peel backup at $BACKUP; refusing to replace $TORRC"
    restore_torrc=yes
fi

SNIPPETS='/etc/tor/torrc.d/10-bridge.conf /etc/tor/torrc.d/20-exit.conf'
if [ "$restore_torrc" = yes ] || [ "${1:-}" = --keep-torrc ] ||
   [ -e /etc/tor/torrc.d/10-bridge.conf ] || [ -e /etc/tor/torrc.d/20-exit.conf ]; then
    work=$(mktemp -d /etc/tor/.peel-uninstall.XXXXXXXX)
    was_active=no
    if systemctl is-active --quiet "$UNIT"; then was_active=yes; fi
    restart_attempted=no
    rollback() {
        rc=$?
        trap - EXIT
        if [ "$rc" -ne 0 ]; then
            failed=no
            for file in $SNIPPETS "$TORRC"; do
                saved="$work/${file##*/}"
                if [ -e "$saved" ] || [ -L "$saved" ]; then
                    mv -f -- "$saved" "$file" || failed=yes
                fi
            done
            if [ "$restart_attempted" = yes ]; then
                systemctl restart "$UNIT" || failed=yes
            fi
            if [ "$failed" = yes ]; then
                echo "ERROR: rollback incomplete; recovery directory kept at $work" >&2
                exit "$rc"
            fi
        fi
        rm -rf -- "$work"
        exit "$rc"
    }
    trap rollback EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for file in $SNIPPETS; do
        if [ -e "$file" ] || [ -L "$file" ]; then
            mv -- "$file" "$work/${file##*/}"
        fi
    done
    if [ "$restore_torrc" = yes ]; then
        cp -p -- "$BACKUP" "$work/restored"
        cp -p -- "$TORRC" "$work/current-copy"
        mv -- "$work/current-copy" "$work/torrc"
        mv -f -- "$work/restored" "$TORRC"
    fi
    runuser -u debian-tor -- tor --verify-config -f "$TORRC" \
        || die 'Tor configuration failed verification after staging removal; uninstall cancelled'
    if [ "$was_active" = yes ]; then
        restart_attempted=yes
        systemctl restart "$UNIT" || die 'Tor did not restart; uninstall cancelled'
    fi
    trap 'rm -rf -- "$work"' EXIT
fi

rm -f -- /etc/sudoers.d/peel \
    /usr/local/sbin/peel-ctl /usr/local/bin/peel-new-route \
    /var/lib/peel/state.json /run/peel/mode \
    /usr/local/share/peel/snowflake-amp.txt /usr/local/share/peel/exit-countries.txt \
    /usr/local/share/peel/pt_config.json
rm -rf -- /usr/share/gnome-shell/extensions/peel@local
for dir in /var/lib/peel /usr/local/share/peel; do
    rmdir -- "$dir" 2>/dev/null || true
done
printf '%s\n' 'Peel removed. Log out and back in to unload the GNOME extension.' \
    'Tor packages, boot settings, the APT repository, AppArmor settings, and the pre-Peel backup were kept.'
