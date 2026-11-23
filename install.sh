#!/usr/bin/env bash
#
# ocs installer
#   ./install.sh            per-user install  (~/.local/share/ocs + ~/.bashrc)
#   sudo ./install.sh -s    system-wide       (/usr/local/share/ocs + /etc/profile.d + /etc/ocs)
#   ./install.sh -u [-s]    uninstall
#
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MODE=user
ACTION=install

while (($#)); do
    case $1 in
        -s | --system) MODE=system ;;
        -u | --uninstall) ACTION=uninstall ;;
        -h | --help) sed -n '2,6p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

if [[ $MODE == system ]]; then
    [[ $(id -u) -eq 0 ]] || { echo "system install must be run as root" >&2; exit 1; }
    LIB_DIR=/usr/local/share/ocs
    CONF=/etc/ocs/clusters.conf
    HOOK=/etc/profile.d/ocs.sh
    BIN=/usr/local/bin/ocs
else
    LIB_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/ocs"
    CONF="${XDG_CONFIG_HOME:-$HOME/.config}/ocs/clusters.conf"
    HOOK="$HOME/.bashrc"
    BIN="$HOME/.local/bin/ocs"
fi
SOURCE_LINE="[ -n \"\${BASH_VERSION:-}\" ] && [ -n \"\${PS1:-}\" ] && [ -r $LIB_DIR/ocs.sh ] && . $LIB_DIR/ocs.sh"

if [[ $ACTION == uninstall ]]; then
    rm -rf -- "$LIB_DIR" "$BIN"
    if [[ $MODE == system ]]; then
        rm -f -- "$HOOK"
    elif [[ -f $HOOK ]]; then
        tmp=$(mktemp)
        grep -vF "$LIB_DIR/ocs.sh" "$HOOK" >"$tmp" || true
        cat "$tmp" >"$HOOK" && rm -f "$tmp"
    fi
    echo "ocs removed (config kept: $CONF)"
    exit 0
fi

install -d -m 0755 "$LIB_DIR" "$(dirname "$BIN")"
install -m 0755 "$SRC_DIR/ocs.sh" "$LIB_DIR/ocs.sh"
ln -sfn "$LIB_DIR/ocs.sh" "$BIN"

if [[ ! -e $CONF ]]; then
    install -d -m 0755 "$(dirname "$CONF")"
    install -m 0644 "$SRC_DIR/clusters.conf.example" "$CONF"
    echo "created $CONF"
fi

if [[ $MODE == system ]]; then
    printf '# ocs - OpenShift Cluster Switcher\n%s\n' "$SOURCE_LINE" >"$HOOK"
    chmod 0644 "$HOOK"
elif ! grep -qF "$LIB_DIR/ocs.sh" "$HOOK" 2>/dev/null; then
    printf '\n# ocs - OpenShift Cluster Switcher\n%s\n' "$SOURCE_LINE" >>"$HOOK"
fi

cat <<EOF
ocs installed ($MODE)
  library : $LIB_DIR/ocs.sh
  config  : $CONF
  hook    : $HOOK

Open a new shell (or: source $LIB_DIR/ocs.sh), then: ocs edit && ocs
Tip: install fzf for a fuzzy picker with live API preview.
EOF
