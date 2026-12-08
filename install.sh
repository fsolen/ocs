#!/usr/bin/env bash
#
# ocs installer / updater (safe to re-run after every `git pull`)
#   ./install.sh            per-user install  (~/.local/share/ocs + ~/.bashrc)
#   sudo ./install.sh -s    system-wide       (/usr/local/share/ocs + /etc/profile.d + /etc/ocs)
#   ./install.sh -u [-s]    uninstall
#
# Everything is (re)installed and repaired except configs: /etc/ocs/clusters.conf, /etc/ocs/backup.env
# and ~/.config/ocs/clusters.conf are only created when missing. A clusters.conf in an older column
# order is rewritten in the current one (only when needed, copy kept as clusters.conf.bak-<timestamp>). Cluster folders are never touched,
# except for group/permission repairs of the root.
#
# System install also prepares the cluster folder root (OCS_ROOT, default /opt/openshift) shared by
# group OCS_GROUP (default ocp-admins) as a git repo. etcd backups: ocs backup etcd set-timer -s <site>.
#
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MODE=user
ACTION=install
MARK='# ocs - OpenShift Cluster Supertool'
# marker of older versions, still removed from rc files
OLD_MARK='# ocs - OpenShift Cluster Switcher'

while (($#)); do
    case $1 in
        -s | --system) MODE=system ;;
        -u | --uninstall) ACTION=uninstall ;;
        -h | --help) sed -n '2,10p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

if [[ -t 1 ]]; then G=$'\e[32m' Y=$'\e[94m' R=$'\e[31m' D=$'\e[2m' B=$'\e[1m' Z=$'\e[0m'; else G='' Y='' R='' D='' B='' Z=''; fi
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
    grep -qE "ocs/ocs\.sh|^$MARK\$|^$OLD_MARK\$" "$f" || return 0
    tmp=$(mktemp)
    grep -vE "ocs/ocs\.sh|^$MARK\$|^$OLD_MARK\$" "$f" >"$tmp" || true
    cat "$tmp" >"$f"
    rm -f "$tmp"
}

# Replace a path with a symlink (whatever it currently is: stale copy, dangling link, ...).
force_link() { # target link
    [[ -L $2 && $(readlink "$2") == "$1" ]] && return 1
    rm -rf -- "$2"
    ln -s -- "$1" "$2"
}

# Rewrite a clusters.conf in the current column order when it still uses an older one (idempotent).
convert_conf() { # file
    [[ -f $1 ]] || return 0
    OCS_HISTORY=0 bash -c '. "$1" && _ocs_config_convert "$2"' ocs-install "$LIB" "$1" ||
        warn "could not convert $1 (old column order is still read)"
}

# Path of a command; also /usr/local/bin, which sudo's secure_path (RHEL) leaves out -> REPLY
find_bin() { # name
    REPLY=$(command -v "$1" 2>/dev/null) && return 0
    [[ -x /usr/local/bin/$1 ]] && { REPLY=/usr/local/bin/$1; return 0; }
    REPLY=''
    return 1
}

# OpenShift / Kubernetes clients: ocs prefers oc and falls back to kubectl where it can.
check_clients() {
    local oc='' kc='' v cl=()
    find_bin oc && oc=$REPLY
    find_bin kubectl && kc=$REPLY
    # per-cluster clients from `ocs tools` (put first in PATH after `ocs <cluster>`)
    for v in "$ROOT_DIR"/tools/*/oc; do [[ -x $v ]] && cl+=("$(basename "$(dirname "$v")")"); done
    if [[ -n $oc ]]; then
        # a broken / foreign binary must not stop the installer (set -e, pipefail)
        v=$({ "$oc" version --client 2>/dev/null || true; } | sed -n 's/^Client Version: *//p' | head -1)
        ok "oc ${v:-?} ($(readlink -f "$oc" 2>/dev/null || echo "$oc"))"
    fi
    if [[ -n $kc ]]; then
        # a broken / foreign binary must not stop the installer (set -e, pipefail)
        v=$({ "$kc" version --client 2>/dev/null || true; } | sed -n 's/^Client Version: *//p' | head -1)
        ok "kubectl ${v:-?} ($(readlink -f "$kc" 2>/dev/null || echo "$kc"))"
    fi
    ((${#cl[@]})) && ok "per-cluster clients in $ROOT_DIR/tools: ${cl[*]}"
    if [[ -z $oc && -z $kc ]]; then
        if ((${#cl[@]})); then
            warn "no oc / kubectl in PATH: only clusters linked to $ROOT_DIR/tools (ocs tools <x.y.z> --use <cluster>) work after switching; etcd backups and ocs status need oc in PATH"
        else
            warn "neither oc nor kubectl found: no cluster access (install the OpenShift client, or: ocs tools <x.y.z> --use <cluster>)"
        fi
    elif [[ -z $oc ]]; then
        warn "oc not found, kubectl is used for nodes / namespaces / apply; ocs login / logout, kubeadmin login of etcd backups, user + version in ocs status and ocs tools --baremetal need oc"
    fi
}

# Tools ocs relies on: one summary, never fatal (an update must not be blocked by a missing tool).
check_tools() {
    local t miss=() lines=()
    for t in awk sed grep find xargs stat mktemp tar base64 cut sort; do
        command -v "$t" >/dev/null 2>&1 || miss+=("$t")
    done
    ((${#miss[@]})) && warn "missing basic tools: ${miss[*]} (ocs will not work correctly; dnf install coreutils findutils gawk sed grep tar)"
    feat() { find_bin "$1" || lines+=("$(printf '%-10s %s' "$1" "$2")"); }
    feat curl "ocs status, OAuth address discovery, ocs tools downloads"
    feat ssh "ocs ssh, etcd backups, ocs sync"
    feat flock "etcd backups run without the per-cluster lock"
    feat logger "no syslog copies of the audit / history logs"
    if [[ $MODE == system ]]; then
        feat rsync "ocs sync between bastions (dnf install rsync)"
        feat git "$ROOT_DIR is not versioned (dnf install git, then re-run)"
        feat getfacl "ocs sync does not detect ACL-only changes (dnf install acl)"
        feat sha256sum "ocs sync cannot compare contents of same-size changes"
    fi
    feat fzf "fuzzy picker with live preview (the built-in menu is used instead)"
    unset -f feat
    if ((${#lines[@]})); then
        warn "optional tools missing (what does not work without them):"
        printf '    %s\n' "${lines[@]}" >&2
    else
        ok "tools: all present"
    fi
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
        [[ -L /usr/bin/ocs && $(readlink /usr/bin/ocs) == "$LIB" ]] && rm -f -- /usr/bin/ocs
        for t in ocs-etcd-backup ocs-sync; do
            [[ -f $UNIT_DIR/$t.timer ]] || continue
            systemctl disable --now "$t.timer" >/dev/null 2>&1 || true
            rm -f -- "$UNIT_DIR/$t.service" "$UNIT_DIR/$t.timer"
            systemctl daemon-reload >/dev/null 2>&1 || true
        done
        ok "cluster folders kept: $ROOT_DIR"
    else
        strip_hook "$HOOK"
    fi
    ok "ocs removed (config kept: $CONF)"
    exit 0
fi

# --------------------------------------------------------------- install ---
check_bash
check_tools
check_clients
bash -n "$SRC_DIR/ocs.sh" || die "syntax error in $SRC_DIR/ocs.sh"
new_ver=$(sed -n 's/^OCS_VERSION="\(.*\)"/\1/p' "$SRC_DIR/ocs.sh")
old_ver='' old_auto=0
[[ -r $LIB ]] && old_ver=$(sed -n 's/^OCS_VERSION="\(.*\)"/\1/p' "$LIB")
# the installed library reloads itself in running shells when it has the mtime check (ocs() → _ocs_reload)
[[ -r $LIB ]] && grep -q '_OCS_SELF_MTIME' "$LIB" && old_auto=1

# library: atomic replace, so running shells see the new mtime and auto-reload
install -d -m 0755 "$LIB_DIR" "$(dirname "$BIN")"
[[ -L $LIB ]] && rm -f -- "$LIB"
install -m 0755 "$SRC_DIR/ocs.sh" "$LIB.new"
mv -f -- "$LIB.new" "$LIB"
if [[ -n $old_ver && $old_ver != "$new_ver" ]]; then ok "library $LIB (v$old_ver → v$new_ver)"; else ok "library $LIB (v$new_ver)"; fi

if force_link "$LIB" "$BIN"; then fix "command $BIN → $LIB"; else ok "command $BIN"; fi
# `sudo ocs ...`: sudo's secure_path (RHEL: /sbin:/bin:/usr/sbin:/usr/bin) does not include /usr/local/bin
SUDO_BIN=/usr/bin/ocs
if [[ $MODE == system ]]; then
    if [[ -e $SUDO_BIN && ! -L $SUDO_BIN ]]; then
        warn "$SUDO_BIN exists and is not an ocs link: left alone ('sudo ocs' may not find ocs)"
    elif force_link "$LIB" "$SUDO_BIN"; then
        fix "command $SUDO_BIN → $LIB (for sudo)"
    else
        ok "command $SUDO_BIN (for sudo)"
    fi
fi

if [[ ! -e $CONF ]]; then
    install -d -m 0755 "$(dirname "$CONF")"
    install -m 0644 "$SRC_DIR/clusters.conf.example" "$CONF"
    fix "created $CONF (edit it: ocs edit$([[ $MODE == system ]] && echo ' -s'))"
else
    convert_conf "$CONF"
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
# "ok" line for an installed timer, a warning when systemd does not run it
timer_state() { # unit message
    local st
    if [[ -d /run/systemd/system ]]; then
        st=$(systemctl is-active "$1.timer" 2>/dev/null || true)
        [[ $st == active ]] || { warn "$2: timer ${st:-unknown} (systemctl enable --now $1.timer)"; return 0; }
    fi
    ok "$2"
}

group_members() { { getent group "$1" 2>/dev/null || grep "^$1:" /etc/group; } | head -1 | cut -d: -f4; }

if [[ $MODE == system ]]; then
    # group, root folder, git repo + hooks, safe.directory (shared with `ocs root-setup`);
    # the person running the installer (sudo user, else the login user) joins the group
    me=${SUDO_USER:-$(logname 2>/dev/null || true)}
    [[ $me == root ]] && me=''
    in_group() { id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qxF "$GROUP"; }
    was_member=0
    [[ -n $me ]] && in_group "$me" && was_member=1
    OCS_ROOT=$ROOT_DIR OCS_GROUP=$GROUP "$LIB" root-setup "$me" || die "could not prepare $ROOT_DIR"
    ok "group $GROUP: $(group_members "$GROUP")"
    if [[ -n $me ]] && ! in_group "$me"; then
        warn "$me could not be added to $GROUP"
    elif [[ -n $me ]] && ((!was_member)); then
        # only right after joining: shells opened before do not have the group yet
        JOIN_HINT="  $me: activate the group in open shells with ${B}newgrp $GROUP${Z} (or ocs join), or log in again"
    fi

    # daily etcd backup timer
    if [[ ! -e /etc/ocs/backup.env ]]; then
        install -d -m 0755 /etc/ocs
        cat >/etc/ocs/backup.env <<'ENVEOF'
# ocs etcd backup settings of this bastion (not synced)
# Backups go to $OCS_BACKUP_ROOT/<cluster>/etcd/<timestamp>; empty = /opt/openshift/<cluster>/backup/etcd
OCS_BACKUP_ROOT=
OCS_BACKUP_KEEP=30
# attempts per cluster and day for scheduled backups
OCS_BACKUP_RETRIES=3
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
    # timers of ocs <= 0.6.1 had no OnActiveSec: never fired after being enabled on a running host
    for t in ocs-etcd-backup ocs-sync; do
        f=$UNIT_DIR/$t.timer
        if [[ ! -f $f ]] || grep -q '^OnActiveSec=' "$f"; then continue; fi
        sed -i '/^\[Timer\]/a OnActiveSec=1min' "$f"
        if [[ -d /run/systemd/system ]]; then
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl is-enabled "$t.timer" >/dev/null 2>&1 && { systemctl restart "$t.timer" >/dev/null 2>&1 || true; }
        fi
        fix "$t.timer repaired (first run 1 min after start)"
    done
    # etcd backups are scheduled per site and bastion: ocs backup etcd set-timer -s <site>
    # (the timer of older versions backed up every cluster from every bastion: removed)
    if [[ -f $UNIT_DIR/ocs-etcd-backup.service ]] && grep -q 'backup etcd --all' "$UNIT_DIR/ocs-etcd-backup.service"; then
        systemctl disable --now ocs-etcd-backup.timer >/dev/null 2>&1 || true
        rm -f -- "$UNIT_DIR/ocs-etcd-backup.service" "$UNIT_DIR/ocs-etcd-backup.timer"
        systemctl daemon-reload >/dev/null 2>&1 || true
        fix "removed the old all-cluster etcd backup timer: schedule per site with  ocs backup etcd set-timer -s <site>"
    elif [[ -f $UNIT_DIR/ocs-etcd-backup.service ]]; then
        timer_state ocs-etcd-backup "etcd backup timer: site $(sed -n 's/^ExecStart=.* -s \([^ ]*\).*/\1/p' "$UNIT_DIR/ocs-etcd-backup.service")"
    else
        ok "etcd backup timer not set on this bastion (ocs backup etcd set-timer -s <site>)"
    fi
    if [[ -f $UNIT_DIR/ocs-sync.timer ]]; then
        peer=$(sed -n 's/^OCS_SYNC_PEER=//p' /etc/ocs/sync.env 2>/dev/null | tr -d "\"'")
        iv=$(sed -n 's/^OCS_SYNC_INTERVAL=//p' /etc/ocs/sync.env 2>/dev/null | tr -d "\"'")
        timer_state ocs-sync "sync timer: peer ${peer:-?}, every ${iv:-?} min"
    else
        ok "sync not set up on this bastion (ocs sync setup <peer>)"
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
    # personal cluster definitions in an older column order (system install: every user)
    [[ $MODE == system ]] && convert_conf "$h/.config/ocs/clusters.conf"
    # credential store of early versions (persistent per-person tokens); logins are per session now
    old="$h/.local/state/ocs/kubeconfigs"
    if [[ -d $old ]]; then
        rm -rf -- "$old"
        fix "removed obsolete token store $old"
    fi
done

if [[ $MODE == user && ! -d $ROOT_DIR ]]; then
    warn "cluster folders ($ROOT_DIR) need root once: sudo ./install.sh -s  (or: ocs root-setup $USER)"
fi

hash -r 2>/dev/null || true
installed=$("$BIN" version 2>/dev/null | head -1 || true)
[[ $installed == "ocs $new_ver"* ]] || warn "'$BIN version' returned: ${installed:-nothing}"

printf '\n%s\n' "${B}ocs v$new_ver installed ($MODE)${Z}"
if [[ -z $old_ver ]]; then
    printf '  Start using it in a new shell, or in this one: %s\n' "${B}source $LIB${Z}"
elif ((old_auto)); then
    # the library file was replaced (new mtime): running shells reload it even when the version is the same
    printf '  Running shells load it by themselves on their next %s command.\n' "${B}ocs${Z}"
else
    printf '  Running shells still use v%s (no self-update in that version): reload them once with\n' "${old_ver:-?}"
    printf '      %s      %s\n' "${B}source $LIB${Z}" "${D}(or open a new shell / exec bash -l)${Z}"
fi
if [[ -n ${JOIN_HINT:-} ]]; then printf '%s\n' "$JOIN_HINT"; fi
