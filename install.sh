#!/usr/bin/env bash
#
# ocs installer / updater (safe to re-run after every `git pull`)
#   ./install.sh            per-user install  (~/.local/share/ocs + ~/.bashrc)
#   sudo ./install.sh -s    system-wide       (/usr/local/share/ocs + /etc/profile.d + /etc/ocs)
#   ./install.sh -u [-s]    uninstall
#
# Everything is (re)installed and repaired except configs: /etc/ocs/clusters.conf, /etc/ocs/backup.env
# and ~/.config/ocs/clusters.conf are only created when missing. Cluster folders are never touched,
# except for group/permission repairs of the root.
#
# System install also prepares the cluster folder root (OCS_ROOT, default /opt/openshift) shared by
# group OCS_GROUP (default ocp-admins) as a git repo, and the daily etcd backup timer.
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
ROOT_DIR=${OCS_ROOT:-/opt/openshift}
GROUP=${OCS_GROUP:-ocp-admins}
UNIT_DIR=/etc/systemd/system

if [[ $ACTION == uninstall ]]; then
    rm -rf -- "$LIB_DIR"
    [[ -L $BIN || -f $BIN ]] && rm -f -- "$BIN"
    if [[ $MODE == system ]]; then
        rm -f -- "$HOOK"
        if [[ -f $UNIT_DIR/ocs-etcd-backup.timer ]]; then
            systemctl disable --now ocs-etcd-backup.timer >/dev/null 2>&1 || true
            rm -f -- "$UNIT_DIR"/ocs-etcd-backup.{service,timer}
            systemctl daemon-reload >/dev/null 2>&1 || true
        fi
        ok "cluster folders kept: $ROOT_DIR"
    else
        strip_hook "$HOOK"
    fi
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

# ------------------------------------------------- cluster folders (system) ---
has_group() { if command -v getent >/dev/null 2>&1; then getent group "$1" >/dev/null; else grep -q "^$1:" /etc/group; fi; }
group_members() { { getent group "$1" 2>/dev/null || grep "^$1:" /etc/group; } | head -1 | cut -d: -f4; }

if [[ $MODE == system ]]; then
    if ! has_group "$GROUP"; then
        if command -v groupadd >/dev/null 2>&1; then groupadd "$GROUP"; else addgroup "$GROUP" >/dev/null; fi
        fix "created group $GROUP (add admins: usermod -aG $GROUP <user>)"
    else
        ok "group $GROUP: $(group_members "$GROUP")"
    fi
    install -d -o root -g "$GROUP" -m 2770 "$ROOT_DIR"
    chgrp "$GROUP" "$ROOT_DIR" && chmod 2770 "$ROOT_DIR"
    OCS_ROOT=$ROOT_DIR OCS_GROUP=$GROUP "$LIB" root-init || warn "root-init failed"
    for p in "$ROOT_DIR/.git" "$ROOT_DIR/.gitignore" "$ROOT_DIR/tools"; do
        if [[ -e $p ]]; then chgrp -R "$GROUP" "$p" && chmod -R g+rwX,o-rwx "$p"; fi
    done
    [[ -d $ROOT_DIR/.git ]] && find "$ROOT_DIR/.git" "$ROOT_DIR/tools" -type d -exec chmod g+s {} + 2>/dev/null
    if command -v git >/dev/null 2>&1; then
        # folders are written by several people: git must not refuse the repo ("dubious ownership")
        if ! git config --system --get-all safe.directory 2>/dev/null | grep -qxF "$ROOT_DIR"; then
            git config --system --add safe.directory "$ROOT_DIR"
        fi
        ok "cluster folders $ROOT_DIR (git repo, group $GROUP)"
    else
        warn "git not installed: $ROOT_DIR is not versioned (dnf install git, then re-run)"
    fi

    # daily etcd backup timer
    if [[ ! -e /etc/ocs/backup.env ]]; then
        install -d -m 0755 /etc/ocs
        cat >/etc/ocs/backup.env <<'ENVEOF'
# ocs etcd backup timer settings (ocs-etcd-backup.service)
# Backups go to $OCS_BACKUP_ROOT/<cluster>/etcd/<timestamp>; empty = /opt/openshift/<cluster>/backup/etcd
OCS_BACKUP_ROOT=
OCS_BACKUP_KEEP=30
ENVEOF
        fix "created /etc/ocs/backup.env"
    else
        ok "config /etc/ocs/backup.env (kept)"
    fi
    bro=$(sed -n 's/^OCS_BACKUP_ROOT=//p' /etc/ocs/backup.env | tr -d "\"'")
    if [[ -n $bro ]]; then
        if [[ -d $bro ]] && t=$(mktemp -p "$bro" .ocs-write-test.XXXX 2>/dev/null); then
            rm -f "$t"
            ok "backup root $bro writable"
        else
            warn "backup root $bro missing or not writable by root (NFS root_squash?): the timer runs as root"
        fi
    fi
    if [[ -d $UNIT_DIR ]]; then
        cat >"$UNIT_DIR/ocs-etcd-backup.service" <<UNITEOF
[Unit]
Description=ocs: etcd backup of all OpenShift clusters in $ROOT_DIR
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=HOME=/root OCS_ROOT=$ROOT_DIR OCS_GROUP=$GROUP NO_COLOR=1
EnvironmentFile=-/etc/ocs/backup.env
ExecStart=$BIN backup etcd --all
Nice=10
UNITEOF
        cat >"$UNIT_DIR/ocs-etcd-backup.timer" <<'UNITEOF'
[Unit]
Description=Daily ocs etcd backup

[Timer]
OnCalendar=daily
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
UNITEOF
        if [[ -d /run/systemd/system ]]; then
            if systemctl daemon-reload && systemctl enable --now ocs-etcd-backup.timer >/dev/null 2>&1; then
                ok "timer ocs-etcd-backup.timer enabled (systemctl list-timers ocs-etcd-backup.timer)"
            else
                warn "could not enable ocs-etcd-backup.timer"
            fi
        else
            warn "systemd not running: units written to $UNIT_DIR, timer not enabled"
        fi
    else
        warn "no systemd ($UNIT_DIR missing): daily etcd backup timer not installed; use cron: ocs backup etcd --all"
    fi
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
