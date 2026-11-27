#!/usr/bin/env bash
#
# ocs installer / updater (safe to re-run after every `git pull`)
#   ./install.sh            per-user install  (~/.local/share/ocs + ~/.bashrc)
#   sudo ./install.sh -s    system-wide       (/usr/local/share/ocs + /etc/profile.d + /etc/ocs)
#   ./install.sh -u [-s]    uninstall
#
# Everything is (re)installed and repaired except cluster configs: /etc/ocs/clusters.conf
# and ~/.config/ocs/clusters.conf are only created when missing.
#
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MODE=user
ACTION=install
MARK='# ocs - OpenShift Cluster Switcher'

while (($#)); do
    case $1 in
        -s | --system) MODE=system ;;
        -u | --uninstall) ACTION=uninstall ;;
        -h | --help) sed -n '2,10p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

if [[ -t 1 ]]; then G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' D=$'\e[2m' B=$'\e[1m' Z=$'\e[0m'; else G='' Y='' R='' D='' B='' Z=''; fi
ok()   { printf '%s✓%s %s\n' "$G" "$Z" "$*"; }
fix()  { printf '%s↻%s %s\n' "$Y" "$Z" "$*"; }
warn() { printf '%s!%s %s\n' "$Y" "$Z" "$*" >&2; }
die()  { printf '%s✗%s %s\n' "$R" "$Z" "$*" >&2; exit 1; }

if [[ $MODE == system ]]; then
    [[ $(id -u) -eq 0 ]] || die "system install must be run as root (sudo $0 -s)"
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
LIB="$LIB_DIR/ocs.sh"
SOURCE_LINE="[ -n \"\${BASH_VERSION:-}\" ] && [ -n \"\${PS1:-}\" ] && [ -r $LIB ] && . $LIB"

# Drop every ocs line (marker comment + source lines of any install path) from an rc file.
strip_hook() { # file
    local f=$1 tmp
    [[ -f $f ]] || return 0
    grep -qE "ocs/ocs\.sh|^$MARK\$" "$f" || return 0
    tmp=$(mktemp)
    grep -vE "ocs/ocs\.sh|^$MARK\$" "$f" >"$tmp" || true
    cat "$tmp" >"$f"
    rm -f "$tmp"
}

# Replace a path with a symlink (whatever it currently is: stale copy, dangling link, ...).
force_link() { # target link
    [[ -L $2 && $(readlink "$2") == "$1" ]] && return 1
    rm -rf -- "$2"
    ln -s -- "$1" "$2"
}

# Bash used for interactive shells must be >= 4.
# shellcheck disable=SC2016
check_bash() {
    local b v
    for b in /bin/bash /usr/bin/bash; do
        [[ -x $b ]] || continue
        v=$("$b" -c 'echo ${BASH_VERSINFO[0]}')
        if ((v < 4)); then
            die "$b is bash $v; ocs needs bash >= 4 (dnf/yum/apt install bash)"
        fi
        ok "bash $("$b" -c 'echo $BASH_VERSION') ($b)"
        return 0
    done
    die "bash not found"
}

# ------------------------------------------------------------- uninstall ---
if [[ $ACTION == uninstall ]]; then
    rm -rf -- "$LIB_DIR"
    [[ -L $BIN || -f $BIN ]] && rm -f -- "$BIN"
    if [[ $MODE == system ]]; then rm -f -- "$HOOK"; else strip_hook "$HOOK"; fi
    ok "ocs removed (config kept: $CONF)"
    exit 0
fi

# --------------------------------------------------------------- install ---
check_bash
bash -n "$SRC_DIR/ocs.sh" || die "syntax error in $SRC_DIR/ocs.sh"
new_ver=$(sed -n 's/^OCS_VERSION="\(.*\)"/\1/p' "$SRC_DIR/ocs.sh")
old_ver=''
[[ -r $LIB ]] && old_ver=$(sed -n 's/^OCS_VERSION="\(.*\)"/\1/p' "$LIB")

# library: atomic replace, so running shells see the new mtime and auto-reload
install -d -m 0755 "$LIB_DIR" "$(dirname "$BIN")"
[[ -L $LIB ]] && rm -f -- "$LIB"
install -m 0755 "$SRC_DIR/ocs.sh" "$LIB.new"
mv -f -- "$LIB.new" "$LIB"
if [[ -n $old_ver && $old_ver != "$new_ver" ]]; then ok "library $LIB (v$old_ver → v$new_ver)"; else ok "library $LIB (v$new_ver)"; fi

if force_link "$LIB" "$BIN"; then fix "command $BIN → $LIB"; else ok "command $BIN"; fi

if [[ ! -e $CONF ]]; then
    install -d -m 0755 "$(dirname "$CONF")"
    install -m 0644 "$SRC_DIR/clusters.conf.example" "$CONF"
    fix "created $CONF (edit it: ocs edit$([[ $MODE == system ]] && echo ' -s'))"
else
    ok "config $CONF (kept)"
fi

# shell hook: exactly one, pointing at this install
if [[ $MODE == system ]]; then
    printf '%s\n%s\n' "$MARK" "$SOURCE_LINE" >"$HOOK"
    chmod 0644 "$HOOK"
    ok "hook $HOOK"
else
    strip_hook "$HOOK"
    printf '\n%s\n%s\n' "$MARK" "$SOURCE_LINE" >>"$HOOK"
    ok "hook $HOOK"
fi

# --------------------------------------------------------------- repairs ---
# Homes to repair: all users for a system install, only the caller otherwise.
homes=()
if [[ $MODE == system ]]; then
    while IFS=: read -r _ _ uid _ _ home _; do
        if ((uid == 0 || uid >= 1000)) && [[ -d $home && $home != / ]]; then homes+=("$home"); fi
    done </etc/passwd
else
    homes=("$HOME")
fi

for h in "${homes[@]}"; do
    owner=$(stat -c %U "$h" 2>/dev/null || stat -f %Su "$h")
    if [[ $MODE == system ]]; then
        # per-user copies would shadow the system library (~/.bashrc is read after profile.d)
        ul="$h/.local/share/ocs/ocs.sh"
        if [[ -e $ul || -L $ul ]] && ! [[ -L $ul && $(readlink "$ul") == "$LIB" ]]; then
            force_link "$LIB" "$ul" && chown -h "$owner" "$ul" && fix "$ul → $LIB (stale per-user copy)" || true
        fi
        ub="$h/.local/bin/ocs"
        if [[ -e $ub || -L $ub ]] && ! [[ -L $ub && $(readlink "$ub") == "$LIB" ]]; then
            force_link "$LIB" "$ub" && chown -h "$owner" "$ub" && fix "$ub → $LIB" || true
        fi
    fi
    # credential store of early versions (persistent per-person tokens); logins are per session now
    old="$h/.local/state/ocs/kubeconfigs"
    if [[ -d $old ]]; then
        rm -rf -- "$old"
        fix "removed obsolete token store $old"
    fi
done

hash -r 2>/dev/null || true
installed=$("$BIN" version 2>/dev/null | head -1 || true)
[[ $installed == "ocs $new_ver"* ]] || warn "'$BIN version' returned: ${installed:-nothing}"

cat <<EOF

${B}ocs v$new_ver installed ($MODE)${Z}
  Shells that already run ocs >= 0.1.0 update themselves on the next ${B}ocs${Z} command.
  Shells still running an older version need one reload:
      ${B}source $LIB${Z}      ${D}(or open a new shell / exec bash -l)${Z}
EOF
command -v fzf >/dev/null 2>&1 || printf '  %sTip: install fzf for a fuzzy picker with live preview.%s\n' "$D" "$Z"
