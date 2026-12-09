#!/usr/bin/env bash
# shellcheck disable=SC2030,SC2031,SC2012,SC2029,SC2015,SC2001,SC2016
#
# ocs - OpenShift Cluster Supertool
#
# Source this file from ~/.bashrc (or /etc/profile.d) to get the `ocs` command.
# Every shell gets its own KUBECONFIG, so terminals / people sharing the same
# Linux user (e.g. `kni`) never step on each other.
#
# It can also be executed directly (`ocs.sh <cluster>`): in that mode a
# switch spawns a subshell bound to the cluster (exit to return).
#

if [ -z "${BASH_VERSION:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "ocs: bash >= 4 is required" >&2
    # shellcheck disable=SC2317
    return 1 2>/dev/null || exit 1
fi

OCS_VERSION="0.6.5"
_OCS_WARNED=${_OCS_WARNED:-}
_OCS_SELF=$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
_ocs_mtime() { stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1" 2>/dev/null; }
_OCS_SELF_MTIME=$(_ocs_mtime "$_OCS_SELF")

: "${OCS_SYSTEM_CONFIG:=/etc/ocs/clusters.conf}"
: "${OCS_USER_CONFIG:=${XDG_CONFIG_HOME:-$HOME/.config}/ocs/clusters.conf}"
: "${OCS_STATE_DIR:=${XDG_STATE_HOME:-$HOME/.local/state}/ocs}"
: "${OCS_RUNTIME_DIR:=${XDG_RUNTIME_DIR:-$HOME/.cache}/ocs}"
: "${OCS_ISOLATE:=1}"        # per-shell copy of the kubeconfig (namespace changes stay local)
: "${OCS_GUARD:=1}"          # no cluster selected => KUBECONFIG=/dev/null (never fall back to ~/.kube/config)
: "${OCS_CONFIRM_PROD:=1}"   # ask before switching to / running on prod clusters
: "${OCS_VERIFY:=1}"         # run `oc whoami` after switching
: "${OCS_PROMPT:=1}"         # add a cluster:namespace badge to PS1
: "${OCS_AUTO_RESTORE:=0}"   # restore the last used cluster in new shells
: "${OCS_AUDIT:=1}"          # log switches/logins to audit.log and syslog
: "${OCS_FZF:=auto}"         # auto | 1 | 0
: "${OCS_TIMEOUT:=3}"        # seconds for API / whoami checks
: "${OCS_PICK_STATUS:=1}"    # picker shows API readiness, logged-in user and version (parallel probe)
: "${OCS_PICK_TIMEOUT:=2}"   # seconds for the picker probe
: "${OCS_LOGIN_ARGS:=}"      # extra args for `oc login`
: "${OCS_LOGIN_INSECURE:=1}" # oc login --insecure-skip-tls-verify (no certificate question, straight to password)
: "${OCS_LOGIN_USER:=}"      # default answer for the `ocs login` username prompt
: "${OCS_LOGOUT_ON_EXIT:=1}" # revoke this session's login tokens on the server when the session ends
: "${OCS_PROMPT_USER:=1}"    # show the authenticated user in the prompt badge
: "${OCS_HISTORY:=1}"        # log ocs commands, and all commands while a cluster is selected
: "${OCS_HISTORY_SYSLOG:=1}" # also send history lines to syslog (logger -t ocs-history)
: "${OCS_HISTORY_MAX_MB:=20}" # history.log is rotated to history.log.1 above this size
: "${OCS_ROOT:=/opt/openshift}"   # cluster folders: <root>/<cluster>/{install,auth,ssh,manifests,...}
: "${OCS_GROUP:=ocp-admins}"      # group sharing the cluster folders
: "${OCS_PATH_TOOLS:=1}"          # put <cluster>/bin (oc/openshift-install of its version) first in PATH
: "${OCS_MIRROR:=https://mirror.openshift.com/pub/openshift-v4/clients/ocp}"
: "${OCS_RELEASE_IMAGE:=quay.io/openshift-release-dev/ocp-release}"
: "${OCS_BACKUP_ROOT:=}"          # etcd backups: <root>/<cluster>/etcd/<ts> (empty: <cluster folder>/backup)
: "${OCS_BACKUP_KEEP:=30}"        # etcd backups kept per cluster
: "${OCS_BACKUP_RETRIES:=3}"      # scheduled backup: attempts per cluster and day
: "${OCS_BACKUP_STATE:=/var/lib/ocs/backup}"  # retry counters of scheduled backups
: "${OCS_SYNC_DIR:=/var/lib/ocs/sync}"  # sync key, baselines, conflicts/, trash/, log (root only)
: "${OCS_SYNC_SSH:=ssh}"          # ssh client used by ocs sync
: "${OCS_SYNC_RSYNC_OPTS:=-aHAX}" # archive + hard links + ACLs + xattrs (delta transfer is rsync's default)
: "${OCS_SYNC_SETTLE:=15}"        # files written in the last N seconds wait for the next run
: "${OCS_SYNC_MAX_SKEW:=5}"       # max clock difference between the bastions (seconds)
: "${OCS_SYNC_MAX_DELETE:=25}"    # refuse a run deleting more than N % of the files (--force)
: "${OCS_SYNC_KEEP_DAYS:=14}"     # conflicts/ and trash/ retention

# ---------------------------------------------------------------- helpers ---

_ocs_colors() {
    if [[ -t 2 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
        _oc_0=$'\e[0m' _oc_b=$'\e[1m' _oc_d=$'\e[2m' _oc_r=$'\e[31m' _oc_g=$'\e[32m'
        _oc_y=$'\e[94m' _oc_c=$'\e[36m' _oc_m=$'\e[35m'   # _oc_y: highlight (bright blue, no yellow)
    else
        _oc_0='' _oc_b='' _oc_d='' _oc_r='' _oc_g='' _oc_y='' _oc_c='' _oc_m=''
    fi
}

_ocs_err()  { printf '%s✗%s %s\n' "$_oc_r" "$_oc_0" "$*" >&2; }
_ocs_warn() { printf '%s!%s %s\n' "$_oc_y" "$_oc_0" "$*" >&2; }
_ocs_info() { printf '%s›%s %s\n' "$_oc_c" "$_oc_0" "$*" >&2; }
_ocs_ok()   { printf '%s✓%s %s\n' "$_oc_g" "$_oc_0" "$*" >&2; }

_ocs_trim() {
    REPLY=$1
    REPLY=${REPLY#"${REPLY%%[![:space:]]*}"}
    REPLY=${REPLY%"${REPLY##*[![:space:]]}"}
}

_ocs_ask() { # prompt -> REPLY (reads the terminal if there is one, else stdin)
    local a=''
    if { : </dev/tty; } 2>/dev/null; then
        read -r -p "$1" a </dev/tty
    else
        read -r -p "$1" a
    fi
    REPLY=$a
}

_ocs_mkdir() { [[ -d $1 ]] || (umask 077 && mkdir -p -- "$1"); }

_ocs_kctl() {
    if command -v oc >/dev/null 2>&1; then oc "$@"; else kubectl "$@"; fi
}

_ocs_has_kctl() { command -v oc >/dev/null 2>&1 || command -v kubectl >/dev/null 2>&1; }

_ocs_sid() { REPLY="$OCS_RUNTIME_DIR/${BASHPID:-$$}"; }

# Real person behind the shell (matters when several people share `kni`).
_ocs_owner() {
    local u=${OCS_OWNER:-${SUDO_USER:-}}
    [[ -n $u ]] || u=$(logname 2>/dev/null) || u=''
    [[ -n $u ]] || u=${USER:-$(id -un)}
    _OCS_OWNER=${u//[^A-Za-z0-9._-]/_}
}

_ocs_is_prod() {
    case ${1,,} in prod* | prd* | live) return 0 ;; esac
    return 1
}

_ocs_env_style() {
    case ${1,,} in
        prod* | prd* | live) REPLY=$'\e[1;97;41m' ;;
        stag* | stg* | preprod* | uat*)   REPLY=$'\e[1;97;48;5;30m' ;;
        test* | tst* | qa*)               REPLY=$'\e[1;30;42m' ;;
        dev*)                             REPLY=$'\e[1;30;46m' ;;
        lab* | poc* | sandbox* | hub*)    REPLY=$'\e[1;97;44m' ;;
        *)                                REPLY=$'\e[1;97;45m' ;;
    esac
}

_ocs_badge() { # env [width]
    local e
    printf -v e '%-*s' "${2:-0}" "${1^^}"
    if [[ -n $_oc_0 ]]; then
        _ocs_env_style "$1"
        REPLY="$REPLY $e $_oc_0"
    else
        REPLY="[$e]"
    fi
}

# ----------------------------------------------------------------- config ---
#
# name | site | env | api | kubeconfig | description | backup   (see _ocs_template)

# clusters.conf columns:  name | site | env | api | kubeconfig | description | backup
# Older layouts are still read (their oauth column is dropped; the OAuth URL is discovered):
#   name | env | api | kubeconfig | description [| oauth]                       (<= 0.3)
#   name | env | api | kubeconfig | description | site | backup | oauth           (0.4)
#   name | site | env | api | oauth | kubeconfig | description | backup          (8 columns)
# -> _F[0..6] in the current order, _F_OLD=1 for an old line
_ocs_conf_fields() { # line
    local -a c
    local x i seps=${1//[^|]/}
    IFS='|' read -r -a c <<<"$1"
    for i in 0 1 2 3 4 5 6 7; do _ocs_trim "${c[i]:-}"; c[i]=$REPLY; done
    x=${c[2]}
    _F_OLD=1
    if [[ $x == *://* || $x == api.* || $x =~ :[0-9]+$ ]]; then
        if [[ -z ${c[6]} && -z ${c[7]} && ( ${c[5]} == *://* || ${c[5]} == *.* ) ]]; then
            _F=("${c[0]}" '' "${c[1]}" "${c[2]}" "${c[3]}" "${c[4]}" '')
        else
            _F=("${c[0]}" "${c[5]}" "${c[1]}" "${c[2]}" "${c[3]}" "${c[4]}" "${c[6]}")
        fi
    elif ((${#seps} >= 7)); then
        _F=("${c[0]}" "${c[1]}" "${c[2]}" "${c[3]}" "${c[5]}" "${c[6]}" "${c[7]}")
    else
        _F_OLD=0
        _F=("${c[@]:0:7}")
    fi
}

# Rewrite a clusters.conf in the current column order (comments kept, aligned, owner/mode kept,
# backup copy <file>.bak-<timestamp>). Called by install.sh; does nothing when already current.
_ocs_config_convert() { # file
    local f=$1 line tmp n=0 i cw=(4 4 3 3 10 11 6)
    local -a rows=() kinds=()
    [[ -r $f ]] || { _ocs_err "cannot read $f"; return 1; }
    [[ -w $f ]] || { _ocs_err "$f is not writable"; return 1; }
    while IFS= read -r line || [[ -n $line ]]; do
        _ocs_trim "$line"
        if [[ -z $REPLY || $REPLY == \#* ]]; then
            rows+=("$line") kinds+=(c)
            continue
        fi
        _ocs_conf_fields "$REPLY"
        ((_F_OLD)) && ((n++))
        rows+=("$(printf '%s\x1f' "${_F[@]}")") kinds+=(r)
        for i in 0 1 2 3 4 5 6; do ((${#_F[i]} > cw[i])) && cw[i]=${#_F[i]}; done
    done <"$f"
    ((n)) || { _ocs_ok "config $f: current column order"; return 0; }
    tmp=$(mktemp "$f.XXXX") || return 1
    for i in "${!rows[@]}"; do
        if [[ ${kinds[i]} == c ]]; then
            # the old column legend line is replaced by the new one
            if [[ ${rows[i]} =~ ^#[[:space:]]*name[[:space:]]*\| ]]; then
                printf '# %-*s | %-*s | %-*s | %-*s | %-*s | %-*s | %s\n' $((cw[0] - 2)) name "${cw[1]}" site "${cw[2]}" env \
                    "${cw[3]}" api "${cw[4]}" kubeconfig "${cw[5]}" description backup
            else
                printf '%s\n' "${rows[i]}"
            fi
            continue
        fi
        IFS=$'\x1f' read -r -a _F <<<"${rows[i]}"
        printf '%-*s | %-*s | %-*s | %-*s | %-*s | %-*s | %s\n' "${cw[0]}" "${_F[0]}" "${cw[1]}" "${_F[1]:-}" \
            "${cw[2]}" "${_F[2]:-}" "${cw[3]}" "${_F[3]:-}" "${cw[4]}" "${_F[4]:-}" "${cw[5]}" "${_F[5]:-}" "${_F[6]:-}"
    done | sed 's/[[:space:]]*$//' >"$tmp"
    cp -p -- "$f" "$f.bak-$(printf '%(%Y%m%d-%H%M%S)T' -1)" || { rm -f -- "$tmp"; return 1; }
    chmod --reference="$f" "$tmp" 2>/dev/null
    chown --reference="$f" "$tmp" 2>/dev/null
    mv -f -- "$tmp" "$f" || return 1
    _ocs_ok "config $f: $n line(s) converted to: name | site | env | api | kubeconfig | description | backup (copy: ${f##*/}.bak-*)"
}

_ocs_load() {
    local quiet=${1:-} f line name env api kc desc site bt i idx dir
    _OCS_N=() _OCS_E=() _OCS_A=() _OCS_K=() _OCS_D=() _OCS_R=() _OCS_S=() _OCS_B=()
    for f in "$OCS_SYSTEM_CONFIG" "$OCS_USER_CONFIG"; do
        [[ -r $f ]] || continue
        while IFS= read -r line || [[ -n $line ]]; do
            _ocs_trim "$line"; line=$REPLY
            [[ -z $line || $line == \#* ]] && continue
            _ocs_conf_fields "$line"
            name=${_F[0]} site=${_F[1]} env=${_F[2]} api=${_F[3]} kc=${_F[4]} desc=${_F[5]} bt=${_F[6]}
            if ((_F_OLD)) && [[ -z $quiet && $_OCS_WARNED != *"|old:$f|"* ]]; then
                _ocs_warn "${f}: old column order (still read); re-run install.sh to convert it"
                _OCS_WARNED+="|old:$f|"
            fi
            _ocs_trim "$name"; name=$REPLY
            _ocs_trim "$env";  env=${REPLY:-other}
            _ocs_trim "$api";  api=${REPLY%/}
            _ocs_trim "$kc";   kc=$REPLY
            _ocs_trim "$desc"; desc=$REPLY
            _ocs_trim "$site"; site=$REPLY
            _ocs_trim "$bt"; bt=$REPLY
            if [[ -n $bt && ! $bt =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
                if [[ -z $quiet && $_OCS_WARNED != *"|bt:$name:$bt|"* ]]; then
                    _ocs_warn "${f}: $name: backup time '$bt' is not HH:MM (24h), no scheduled backup"
                    _OCS_WARNED+="|bt:$name:$bt|"
                fi
                bt=''
            fi
            if [[ ! $name =~ ^[A-Za-z0-9._-]+$ || -z $api ]]; then
                if [[ -z $quiet && $_OCS_WARNED != *"|$f:$line|"* ]]; then
                    _ocs_warn "${f}: invalid line skipped: $line"
                    _OCS_WARNED+="|$f:$line|"
                fi
                continue
            fi
            [[ $api == *://* ]] || api="https://$api"
            dir=''
            [[ -d $OCS_ROOT/$name ]] && dir=$OCS_ROOT/$name
            # shellcheck disable=SC2088
            case $kc in
                login) kc='' ;;
                '~' | '~/'*) kc=$HOME${kc#\~} ;;
                # empty column: the cluster folder's installer kubeconfig, else login mode
                '') [[ -n $dir && -e $dir/auth/kubeconfig ]] && kc=$dir/auth/kubeconfig ;;
            esac
            idx=${#_OCS_N[@]}
            for i in "${!_OCS_N[@]}"; do
                [[ ${_OCS_N[i]} == "$name" ]] && { idx=$i; break; }
            done
            _OCS_N[idx]=$name _OCS_E[idx]=$env _OCS_A[idx]=$api _OCS_K[idx]=$kc _OCS_D[idx]=$desc _OCS_R[idx]=$dir \
                _OCS_S[idx]=$site _OCS_B[idx]=$bt
        done <"$f"
    done
    if ((${#_OCS_N[@]} == 0)) && [[ -z $quiet ]]; then
        _ocs_err "no clusters defined (looked in $OCS_SYSTEM_CONFIG and $OCS_USER_CONFIG). Run: ocs edit"
        return 1
    fi
    return 0
}

# exact name > unique prefix > unique substring. rc: 0 found, 1 none, 2 ambiguous
_ocs_find() {
    local q=${1,,} i hits=()
    for i in "${!_OCS_N[@]}"; do
        [[ ${_OCS_N[i],,} == "$q" ]] && { REPLY=$i; return 0; }
    done
    for i in "${!_OCS_N[@]}"; do [[ ${_OCS_N[i],,} == "$q"* ]] && hits+=("$i"); done
    if ((${#hits[@]} == 0)); then
        for i in "${!_OCS_N[@]}"; do [[ ${_OCS_N[i],,} == *"$q"* ]] && hits+=("$i"); done
    fi
    ((${#hits[@]} == 1)) && { REPLY=${hits[0]}; return 0; }
    ((${#hits[@]} == 0)) && return 1
    return 2
}

# A login session belongs to one terminal: the shell that started it plus its child shells
# (`ocs shell`). A new SSH connection, tmux pane or `su -` gets a fresh session, even for the
# same Linux user, so `ocs login` identities are never shared between sessions.
_ocs_session() {
    local t
    t=$(tty 2>/dev/null) || t=none
    if [[ ! ${OCS_SESSION:-} =~ ^[0-9]+$ || ${OCS_SESSION_TTY:-} != "$t" ]] || ! kill -0 "$OCS_SESSION" 2>/dev/null; then
        export OCS_SESSION=${BASHPID:-$$} OCS_SESSION_TTY=$t
    fi
}

_ocs_creds_kc() { REPLY="$OCS_RUNTIME_DIR/${OCS_SESSION:-${BASHPID:-$$}}/creds/$1.kubeconfig"; }

# Credential source for a cluster: this session's login > static kubeconfig > none.
# -> REPLY path, _OCS_SRC login|static|none
_ocs_src_kc() {
    _ocs_creds_kc "${_OCS_N[$1]}"
    if [[ -r $REPLY ]]; then
        _OCS_SRC=login
    elif [[ -n ${_OCS_K[$1]} ]]; then
        REPLY=${_OCS_K[$1]} _OCS_SRC=static
    else
        _OCS_SRC=none
    fi
}

# exact/prefix/substring match on the cluster name; picker (pre-filtered) when ambiguous
# Keep only the clusters at the given indexes (in that order).
_ocs_keep() { # index...
    local i fn=() fe=() fa=() fk=() fd=() fr=() fs=() fb=()
    for i; do
        fn+=("${_OCS_N[i]}") fe+=("${_OCS_E[i]}") fa+=("${_OCS_A[i]}") fk+=("${_OCS_K[i]}") fd+=("${_OCS_D[i]}")
        fr+=("${_OCS_R[i]}") fs+=("${_OCS_S[i]}") fb+=("${_OCS_B[i]}")
    done
    _OCS_N=("${fn[@]}") _OCS_E=("${fe[@]}") _OCS_A=("${fa[@]}") _OCS_K=("${fk[@]}") _OCS_D=("${fd[@]}")
    _OCS_R=("${fr[@]}") _OCS_S=("${fs[@]}") _OCS_B=("${fb[@]}")
}

# site filter: one site or a comma list, case-insensitive
_ocs_site_match() { # cluster-site filter
    local x
    [[ -n $1 ]] || return 1
    for x in ${2//,/ }; do [[ ${1,,} == "${x,,}" ]] && return 0; done
    return 1
}

# Apply -m regex (name, like grep -iE), -e env (prefix) and -s site filters.
_ocs_filters() { # regex env site
    local re=${1,,} env=${2,,} site=$3 i keep=() what=''
    [[ -n $re || -n $env || -n $site ]] || return 0
    for i in "${!_OCS_N[@]}"; do
        [[ -z $re || ${_OCS_N[i],,} =~ $re ]] || continue
        [[ -z $env || ${_OCS_E[i],,} == "$env"* ]] || continue
        [[ -z $site ]] || _ocs_site_match "${_OCS_S[i]}" "$site" || continue
        keep+=("$i")
    done
    _ocs_keep "${keep[@]}"
    ((${#_OCS_N[@]})) && return 0
    [[ -n $re ]] && what+=" name~$1"
    [[ -n $env ]] && what+=" env=$2"
    [[ -n $site ]] && what+=" site=$3"
    _ocs_err "no cluster matches:$what"
    return 1
}

_ocs_filter() { _ocs_filters "$1" '' ''; }

# Parse leading -m REGEX / -e ENV / -s SITE -> _OCS_M _OCS_FE _OCS_FS, _OCS_SHIFT (args consumed)
_ocs_opts() {
    _OCS_SHIFT=0
    while (($#)); do
        case $1 in
            -m | --match | -e | --env | -s | --site)
                [[ -n ${2:-} ]] || { _ocs_err "$1 needs a value"; return 2; }
                case $1 in -m | --match) _OCS_M=$2 ;; -e | --env) _OCS_FE=$2 ;; *) _OCS_FS=$2 ;; esac
                shift 2; _OCS_SHIFT=$((_OCS_SHIFT + 2)) ;;
            -m?*) _OCS_M=${1#-m}; shift; ((_OCS_SHIFT++)) ;;
            --match=*) _OCS_M=${1#*=}; shift; ((_OCS_SHIFT++)) ;;
            --env=*) _OCS_FE=${1#*=}; shift; ((_OCS_SHIFT++)) ;;
            --site=*) _OCS_FS=${1#*=}; shift; ((_OCS_SHIFT++)) ;;
            *) break ;;
        esac
    done
    return 0
}

_ocs_resolve() {
    local rc
    _ocs_find "$1"; rc=$?
    ((rc == 0)) && return 0
    ((rc == 1)) && { _ocs_err "no cluster named like '$1' (ocs ls)"; return 1; }
    _ocs_pick_cluster "$1"
}

_ocs_widths() {
    local i h
    _OCS_NW=4 _OCS_EW=3 _OCS_HW=4 _OCS_SW=0 _OCS_DW=11 _OCS_BW=0
    for i in "${!_OCS_N[@]}"; do
        ((${#_OCS_S[i]} > _OCS_SW)) && _OCS_SW=${#_OCS_S[i]}
        ((${#_OCS_D[i]} > _OCS_DW)) && _OCS_DW=${#_OCS_D[i]}
        [[ -n ${_OCS_B[i]} ]] && _OCS_BW=6
        h=${_OCS_A[i]#*://}; h=${h%%/*}
        ((${#_OCS_N[i]} > _OCS_NW)) && _OCS_NW=${#_OCS_N[i]}
        ((${#_OCS_E[i]} > _OCS_EW)) && _OCS_EW=${#_OCS_E[i]}
        ((${#h} > _OCS_HW)) && _OCS_HW=${#h}
    done
    # SITE / BACKUP columns only when at least one cluster has one
    ((_OCS_SW)) && ((_OCS_SW < 4)) && _OCS_SW=4
    return 0
}

# pad to a width in characters (printf pads bytes; descriptions may contain UTF-8)
_ocs_pad() { # text width -> REPLY
    local n=$(($2 - ${#1}))
    ((n < 0)) && n=0
    printf -v REPLY '%s%*s' "$1" "$n" ''
}

# columns follow clusters.conf: name | site | env | api [| status cells] | description | backup
_ocs_line() { # index [extra-columns] -> REPLY, plus _L_PRE / _L_NAME / _L_POST for the picker
    local i=$1 extra=${2:-} mark='  ' host site='' desc
    desc=${_OCS_D[i]}
    if [[ ${_OCS_N[i]} == "${OCS_CLUSTER:-}" ]]; then
        if [[ -n $_oc_0 ]]; then mark="${_oc_g}●${_oc_0} "; else mark='* '; fi
    fi
    host=${_OCS_A[i]#*://}; host=${host%%/*}
    _L_PRE=$mark
    printf -v _L_NAME '%s%-*s%s' "$_oc_b" "$_OCS_NW" "${_OCS_N[i]}" "$_oc_0"
    ((_OCS_SW)) && printf -v site '%s%-*s%s  ' "$_oc_c" "$_OCS_SW" "${_OCS_S[i]:--}" "$_oc_0"
    if ((_OCS_BW)); then
        _ocs_pad "$desc" "$_OCS_DW"
        desc="$REPLY  ${_OCS_B[i]:-${_oc_d}-${_oc_0}}"
    fi
    _ocs_badge "${_OCS_E[i]}" "$_OCS_EW"
    printf -v _L_POST ' %s%s  %s%-*s%s  %s%s' "$site" "$REPLY" "$_oc_d" "$_OCS_HW" "$host" "$_oc_0" "${extra:+$extra  }" "$desc"
    REPLY="$_L_PRE $_L_NAME $_L_POST"
}

# ----------------------------------------------------------------- picker ---

_ocs_want_fzf() {
    case ${OCS_FZF,,} in 0 | no | false | off) return 1 ;; esac
    command -v fzf >/dev/null 2>&1
}

# _ocs_pick TITLE QUERY CURRENT_KEY PREVIEW ITEM...
#   ITEM = "key<TAB>prefix<TAB>name<TAB>suffix[<TAB>extra...]"; only <name> is searched.
_ocs_pick() {
    local title=$1 query=$2 cur=$3 preview=$4
    shift 4
    if _ocs_want_fzf; then
        # shellcheck disable=SC2054
        local -a opts=(--ansi --delimiter=$'\t' --with-nth=2,3,4 --nth=2 --tabstop=1 --height=60% --min-height=12
            --layout=reverse --border=rounded --info=inline --prompt="⎈ $title ❯ "
            --query="$query" --header="enter: select · esc: cancel${_OCS_PICK_HDR:+$'\n'$_OCS_PICK_HDR}")
        # shellcheck disable=SC2054
        [[ -n $preview ]] && opts+=(--preview="$preview" --preview-window=down,6,wrap)
        REPLY=$(printf '%s\n' "$@" | fzf "${opts[@]}") || return 1
        REPLY=${REPLY%%$'\t'*}
        return 0
    fi
    _ocs_menu "$title" "$query" "$cur" "$@"
}

# Built-in full-screen picker: arrows / ctrl-n / ctrl-p, type to filter.
_ocs_menu() {
    local title=$1 query=$2 cur=$3
    shift 3
    local -a keys=() disp=() low=() vis=() pos=() terms=()
    local it r pre nm post k rest i j n t p ok rows list out saved
    local pat=$'\e''\[*([0-9;])m' eg=0 sel=0 top=0 first=1 rc=1

    shopt -q extglob && eg=1
    shopt -s extglob
    for it in "$@"; do
        keys+=("${it%%$'\t'*}")
        r=${it#*$'\t'}
        pre=${r%%$'\t'*}; r=${r#*$'\t'}
        nm=${r%%$'\t'*};  r=${r#*$'\t'}
        post=${r%%$'\t'*}
        disp+=("${pre:+$pre }$nm${post:+ $post}")
        nm=${nm//$pat/}
        low+=("${nm,,}")
    done
    ((eg)) || shopt -u extglob

    saved=$(stty -g </dev/tty 2>/dev/null) || { _ocs_err "no terminal available"; return 1; }
    # `read -n` turns ISIG back on, so Ctrl+C arrives as SIGINT: catch it to restore the terminal
    local oldint krc
    oldint=$(trap -p INT)
    _OCS_INTR=0
    trap '_OCS_INTR=1' INT
    stty -echo -icanon -isig min 1 time 0 </dev/tty
    printf '\e[?1049h\e[?25l' >/dev/tty

    while :; do
        vis=() pos=()
        read -r -a terms <<<"${query,,}"
        for i in "${!keys[@]}"; do
            ok=1
            for t in "${terms[@]}"; do [[ ${low[i]} == *"$t"* ]] || { ok=0; break; }; done
            ((ok)) || continue
            # prefix matches first
            p=0
            [[ -n ${terms[0]:-} ]] && { t=${low[i]%%"${terms[0]}"*}; p=${#t}; }
            for ((j = ${#vis[@]}; j > 0 && pos[j - 1] > p; j--)); do
                vis[j]=${vis[j - 1]} pos[j]=${pos[j - 1]}
            done
            vis[j]=$i pos[j]=$p
        done
        n=${#vis[@]}
        if ((first)); then
            first=0
            for j in "${!vis[@]}"; do [[ ${keys[vis[j]]} == "$cur" ]] && sel=$j; done
        fi
        ((sel >= n)) && sel=$((n - 1))
        ((sel < 0)) && sel=0

        read -r rows _ < <(stty size </dev/tty 2>/dev/null)
        [[ $rows =~ ^[0-9]+$ ]] || rows=24
        list=$((rows - 5 - (${#_OCS_PICK_HDR} > 0)))
        ((list < 3)) && list=3
        ((sel < top)) && top=$sel
        ((sel >= top + list)) && top=$((sel - list + 1))

        out=$'\e[H\e[2J'
        out+=" ${_oc_b}${_oc_c}⎈ ${title}${_oc_0}  ${_oc_d}${n}/${#keys[@]}${_oc_0}"$'\n'
        out+=" ${_oc_y}❯${_oc_0} ${query}${_oc_d}▏${_oc_0}"$'\n\n'
        [[ -n ${_OCS_PICK_HDR:-} ]] && out+="   ${_oc_d}${_OCS_PICK_HDR}${_oc_0}"$'\n'
        for ((j = top; j < n && j < top + list; j++)); do
            if ((j == sel)); then
                out+=" ${_oc_c}${_oc_b}▶${_oc_0} ${disp[vis[j]]}"$'\n'
            else
                out+="   ${disp[vis[j]]}"$'\n'
            fi
        done
        ((n == 0)) && out+="   ${_oc_d}no match${_oc_0}"$'\n'
        out+=$'\e['"$rows"';1H'"${_oc_d} ↑↓ move · enter select · type to filter · ctrl-u clear · esc cancel${_oc_0}"
        printf '%s' "$out" >/dev/tty

        # short timeouts: bash restarts `read` after a trapped SIGINT, so poll the flag
        while :; do
            IFS= read -rsn1 -t 0.2 k </dev/tty
            krc=$?
            ((krc == 0 || _OCS_INTR || krc <= 128)) && break
        done
        ((krc == 0 && !_OCS_INTR)) || break
        case $k in
            $'\e')
                rest=''
                IFS= read -rsn2 -t 0.05 rest </dev/tty
                case $rest in
                    '[A' | 'OA') ((sel--)) ;;
                    '[B' | 'OB') ((sel++)) ;;
                    '[H' | 'OH') sel=0 ;;
                    '[F' | 'OF') sel=$((n - 1)) ;;
                    '[5') IFS= read -rsn1 -t 0.05 _ </dev/tty; ((sel -= list)) ;;
                    '[6') IFS= read -rsn1 -t 0.05 _ </dev/tty; ((sel += list)) ;;
                    '') break ;;
                esac
                ;;
            '' | $'\n' | $'\r')
                ((n)) && { REPLY=${keys[vis[sel]]}; rc=0; }
                break
                ;;
            $'\x03' | $'\x07') break ;;
            $'\x7f' | $'\b') query=${query%?}; sel=0 ;;
            $'\x15') query=''; sel=0 ;;
            $'\x0e' | $'\t') ((sel++)) ;;
            $'\x10') ((sel--)) ;;
            *) [[ $k == [[:print:]] ]] && { query+=$k; sel=0; } ;;
        esac
    done

    printf '\e[?25h\e[?1049l' >/dev/tty
    stty "$saved" </dev/tty
    trap - INT
    [[ -n $oldint ]] && eval "$oldint"
    return $rc
}

_ocs_pick_cluster() { # query -> REPLY index
    local i items=() preview='' _OCS_PICK_HDR=''
    _OCS_ST=() _OCS_VER=()
    if [[ $OCS_PICK_STATUS == 1 ]]; then
        [[ -t 2 ]] && printf '%s⎈ checking %s clusters…%s\r' "$_oc_d" "${#_OCS_N[@]}" "$_oc_0" >&2
        _ocs_probe "$OCS_PICK_TIMEOUT"
        local prc=$?
        [[ -t 2 ]] && printf '\e[2K\r' >&2
        ((prc == 130)) && return 130
    fi
    _ocs_widths
    for i in "${!_OCS_N[@]}"; do
        _ocs_src_kc "$i"; local kc="$_OCS_SRC $REPLY"
        [[ $_OCS_SRC == none ]] && kc='none (ocs login)'
        _ocs_line "$i" "${_OCS_ST[i]:-}"
        items+=("$i"$'\t'"$_L_PRE"$'\t'"$_L_NAME"$'\t'"$_L_POST"$'\t'"${_OCS_A[i]}"$'\t'"$kc"$'\t'"${_OCS_VER[i]:--}")
    done
    _ocs_hdr "$((${#_OCS_ST[@]} > 0))"
    _OCS_PICK_HDR=$REPLY
    preview='printf "API         : %s\nCredentials : %s\nVersion     : %s\nreadyz      : " {5} {6} {7}; '
    preview+='curl -sk -m 2 {5}/readyz 2>/dev/null || echo unreachable'
    local cur=''
    [[ -n ${OCS_CLUSTER:-} ]] && _ocs_find "$OCS_CLUSTER" && cur=$REPLY
    _ocs_pick "clusters" "$1" "$cur" "$preview" "${items[@]}"
}

# --------------------------------------------------------------- switching ---

_ocs_use() { # index [noconfirm]
    local i=$1 noconfirm=${2:-} name=${_OCS_N[$1]} env=${_OCS_E[$1]} api=${_OCS_A[$1]}
    local src srct kc sd
    _ocs_src_kc "$i"; src=$REPLY srct=$_OCS_SRC

    if [[ -z $noconfirm && $OCS_CONFIRM_PROD == 1 && $name != "${OCS_CLUSTER:-}" ]] && _ocs_is_prod "$env"; then
        _ocs_badge "$env"
        printf '\n  %s  %s%s%s is a production cluster.\n' "$REPLY" "$_oc_b" "$name" "$_oc_0" >&2
        _ocs_ask "  Continue? [y/N] "
        [[ ${REPLY,,} == y* ]] || { _ocs_info "cancelled"; return 1; }
    fi

    if [[ $srct == none ]]; then
        # login-mode cluster: go straight to the username prompt
        _ocs_login "$name"
        return
    fi
    if [[ ! -r $src ]]; then
        _ocs_warn "kubeconfig not readable for $name: $src"
        _ocs_ask "  Login now? [Y/n] "
        [[ ${REPLY,,} == n* ]] && return 1
        _ocs_login "$name"
        return
    fi

    kc=$src
    if [[ $OCS_ISOLATE == 1 ]]; then
        _ocs_sid; sd=$REPLY
        _ocs_mkdir "$sd" || return 1
        kc="$sd/$name.$srct.kubeconfig"
        if [[ ! -s $kc || $src -nt $kc ]]; then
            (umask 077 && cp -f -- "$src" "$kc") || return 1
        fi
    fi

    [[ -n ${OCS_CLUSTER:-} && $OCS_CLUSTER != "$name" ]] && OCS_PREV=$OCS_CLUSTER
    export KUBECONFIG=$kc OCS_CLUSTER=$name OCS_ENV=$env OCS_API=$api
    _ocs_path_set "${_OCS_R[i]}"
    _OCS_NS_KC=''
    _ocs_mkdir "$OCS_STATE_DIR" && printf '%s\n' "$name" >"$OCS_STATE_DIR/last"
    _ocs_audit switch "$name"
    _ocs_summary "$i"

    if [[ -n ${_OCS_EXEC:-} ]]; then
        _ocs_hist_exec 0
        _ocs_info "subshell bound to $name (type 'exit' to leave)"
        # Always a bash subshell with ocs loaded, even if the login shell is sh or ~/.bashrc lacks ocs.
        local rc
        _ocs_sid; rc="$REPLY/bashrc"
        _ocs_mkdir "$REPLY" && printf '%s\n' \
            '[ -r ~/.bashrc ] && . ~/.bashrc' \
            "[ \"\$(type -t ocs)\" = function ] || . '$_OCS_SELF'" >"$rc"
        exec bash --rcfile "$rc" -i
    fi
    return 0
}

_ocs_summary() {
    local i=$1 host who
    host=${_OCS_A[i]#*://}
    _ocs_badge "${_OCS_E[i]}"
    printf '%s⎈%s  %s %s%s%s  %s%s%s\n' "$_oc_c" "$_oc_0" "$REPLY" "$_oc_b" "${_OCS_N[i]}" "$_oc_0" "$_oc_d" "$host" "$_oc_0" >&2
    _ocs_has_kctl || return 0
    _ocs_ns_refresh
    if [[ $OCS_VERIFY == 1 ]] && command -v oc >/dev/null 2>&1; then
        who=$(oc whoami --request-timeout="${OCS_TIMEOUT}s" 2>/dev/null)
        export OCS_WHO=$who
        if [[ -n $who ]]; then
            printf '   user %s%s%s · ns %s%s%s\n' "$_oc_g" "$who" "$_oc_0" "$_oc_c" "$_OCS_NS" "$_oc_0" >&2
        else
            printf '   ns %s%s%s · ' "$_oc_c" "$_OCS_NS" "$_oc_0" >&2
            printf '%snot authenticated or unreachable%s' "$_oc_y" "$_oc_0" >&2
            [[ -z ${_OCS_K[i]} ]] && printf ' → ocs login %s' "${_OCS_N[i]}" >&2
            printf '\n' >&2
        fi
    else
        export OCS_WHO=''
        printf '   ns %s%s%s\n' "$_oc_c" "$_OCS_NS" "$_oc_0" >&2
    fi
}

_ocs_select() { # [query]
    _ocs_load || return 1
    if [[ -n ${_OCS_M:-}${_OCS_FE:-}${_OCS_FS:-} ]]; then
        _ocs_filters "${_OCS_M:-}" "${_OCS_FE:-}" "${_OCS_FS:-}" || return 1
        if ((${#_OCS_N[@]} == 1)); then
            _ocs_use 0
        else
            _ocs_pick_cluster "" && _ocs_use "$REPLY"
        fi
        return
    fi
    if [[ -n ${1:-} ]]; then
        _ocs_resolve "$1" || return 1
    else
        _ocs_pick_cluster "" || return 1
    fi
    _ocs_use "$REPLY"
}

_ocs_prev() {
    [[ -n ${OCS_PREV:-} ]] || { _ocs_err "no previous cluster in this shell"; return 1; }
    _ocs_load || return 1
    _ocs_find "$OCS_PREV" || { _ocs_err "previous cluster '$OCS_PREV' no longer defined"; return 1; }
    _ocs_use "$REPLY"
}

_ocs_off() {
    [[ -n ${OCS_CLUSTER:-} ]] && OCS_PREV=$OCS_CLUSTER
    unset OCS_CLUSTER OCS_ENV OCS_API OCS_WHO
    _ocs_path_set ''
    if [[ $OCS_GUARD == 1 ]]; then export KUBECONFIG=/dev/null; else unset KUBECONFIG; fi
    _OCS_PS1=''
    _ocs_ok "no cluster selected"
}

# ------------------------------------------------------------------ login ---

# oc login into one cluster; the token goes to this session's credential store -> _OCS_LOGIN_OUT (last message)
_ocs_login_do() { # index user [password]   (no password: oc asks on the terminal)
    local i=$1 user=$2 pw=${3-} name=${_OCS_N[$1]} api=${_OCS_A[$1]} dest tmp rc
    local -a args=(--server="$api" -u "$user")
    [[ $OCS_LOGIN_INSECURE == 1 ]] && args+=(--insecure-skip-tls-verify=true)
    _ocs_creds_kc "$name"; dest=$REPLY
    tmp="${dest%/*}/.$name.$$.tmp"
    _ocs_mkdir "${dest%/*}" || return 1
    rm -f -- "$tmp"
    _OCS_LOGIN_OUT=''
    if [[ -n ${3+x} ]]; then
        # password on stdin (printf is a builtin: never visible in ps)
        # shellcheck disable=SC2086
        _OCS_LOGIN_OUT=$( (umask 077 && printf '%s\n' "$pw" | KUBECONFIG=$tmp oc login "${args[@]}" $OCS_LOGIN_ARGS) 2>&1)
        rc=$?
        _OCS_LOGIN_OUT=$(printf '%s\n' "$_OCS_LOGIN_OUT" | grep -v '^[[:space:]]*$' | grep -iE 'error|fail|unauthor|denied|refused|timeout' | tail -1)
    else
        # shellcheck disable=SC2086
        (
            umask 077
            { : </dev/tty; } 2>/dev/null && exec </dev/tty
            KUBECONFIG=$tmp oc login "${args[@]}" $OCS_LOGIN_ARGS
        )
        rc=$?
    fi
    if ((rc)) || [[ ! -s $tmp ]]; then
        rm -f -- "$tmp"
        return 1
    fi
    mv -f -- "$tmp" "$dest" || return 1
    _OCS_LOGIN_WHO=$(KUBECONFIG=$dest oc whoami --request-timeout="${OCS_TIMEOUT}s" 2>/dev/null)
    _ocs_audit login "$name" "as=${_OCS_LOGIN_WHO:-?}"
    return 0
}

_ocs_oauth_down() { # index  -> 0 when the OAuth endpoint (443) does not answer at all
    _ocs_oauth_url "$1"
    [[ -n $REPLY ]] && command -v curl >/dev/null 2>&1 || return 1
    [[ $(curl -sk -m "$OCS_TIMEOUT" -o /dev/null -w '%{http_code}' "$REPLY/healthz" 2>/dev/null) == 000 ]] || return 1
    # a stale cached address is discovered again next time
    [[ -n $_OCS_OAUTH_CACHE ]] && rm -f -- "$_OCS_OAUTH_CACHE"
    return 0
}

_ocs_login_usage() {
    cat <<'EOF'
usage: ocs login [cluster]                 login to one "login" cluster (default: current / picker)
       ocs login --all | -e env | -s site | -m regex
                                          same username + password for every matching "login" cluster
  -a, --all     all login-mode clusters
  -e env        only this environment (prefix, e.g. prod, stage)
  -s site       only clusters of this site (comma list allowed)
  -m regex      only cluster names matching regex (like grep -iE)
Logins are kept for this terminal session only (ocs logout / ocs logout -a).
EOF
}

_ocs_login() { # [cluster] | [--all] [-e env] [-s site] [-m regex]
    local i name q='' all=0 envf='' pat='' sitef=''
    while (($#)); do
        case $1 in
            -a | --all) all=1 ;;
            -e | --env) envf=${2:-}; [[ -n $envf ]] || { _ocs_err "-e needs an environment"; return 2; }; shift ;;
            -s | --site) sitef=${2:-}; [[ -n $sitef ]] || { _ocs_err "-s needs a site"; return 2; }; shift ;;
            -m | --match) pat=${2:-}; [[ -n $pat ]] || { _ocs_err "-m needs a pattern"; return 2; }; shift ;;
            -h | --help) _ocs_login_usage; return 0 ;;
            -*) _ocs_login_usage >&2; return 2 ;;
            *) [[ -z $q ]] || { _ocs_login_usage >&2; return 2; }; q=$1 ;;
        esac
        shift
    done
    _ocs_load || return 1
    command -v oc >/dev/null 2>&1 || { _ocs_err "oc not found in PATH"; return 1; }
    if ((all)) || [[ -n $envf || -n $pat || -n $sitef ]]; then
        [[ -z $q ]] || { _ocs_err "give either a cluster name or --all / -e / -s / -m"; return 2; }
        _ocs_login_many "$envf" "$pat" "$sitef"
        return
    fi

    if [[ -n $q ]]; then
        _ocs_resolve "$q" || return 1
    elif [[ -n ${OCS_CLUSTER:-} ]] && _ocs_find "$OCS_CLUSTER"; then
        :
    else
        _ocs_pick_cluster "" || return 1
    fi
    i=$REPLY name=${_OCS_N[$REPLY]}
    if [[ -n ${_OCS_K[i]} ]]; then
        _ocs_err "$name uses a static kubeconfig (${_OCS_K[i]}); set its kubeconfig column to 'login' to use ocs login"
        return 1
    fi
    if _ocs_oauth_down "$i"; then
        _ocs_warn "OAuth endpoint $REPLY (443) is not reachable: the login will most likely fail"
        _ocs_ask "  Try anyway? [y/N] "
        [[ ${REPLY,,} == y* ]] || { _ocs_info "cancelled"; return 1; }
    fi
    _ocs_ask "  Username for $name${OCS_LOGIN_USER:+ [$OCS_LOGIN_USER]}: "
    REPLY=${REPLY:-$OCS_LOGIN_USER}
    [[ -n $REPLY ]] || { _ocs_info "cancelled"; return 1; }
    _ocs_info "oc login → ${_OCS_A[i]}  (only for this terminal session)"
    _ocs_login_do "$i" "$REPLY" || { _ocs_err "login failed"; return 1; }
    _ocs_use "$i" noconfirm
}

# one username + password for many login-mode clusters (filters like `ocs each`)
_ocs_login_many() { # env-prefix regex site
    local envf=$1 pat=$2 i u pw ok=0 sel=() fails=() skipped=() reason
    _ocs_filters "$pat" "$envf" "${3:-}" || return 1
    for i in "${!_OCS_N[@]}"; do
        [[ -z ${_OCS_K[i]} ]] || { skipped+=("${_OCS_N[i]}"); continue; }
        sel+=("$i")
    done
    if ((${#sel[@]} == 0)); then
        _ocs_err "no login-mode cluster matches${envf:+ env=$envf}${3:+ site=$3}${pat:+ -m $pat}${skipped:+ (static kubeconfig: ${skipped[*]})}"
        return 1
    fi
    _ocs_widths
    printf '%s⎈ login%s to %s cluster(s):\n' "$_oc_c" "$_oc_0" "${#sel[@]}" >&2
    for i in "${sel[@]}"; do
        _ocs_badge "${_OCS_E[i]}" "$_OCS_EW"
        printf '   %s %s%s%s\n' "$REPLY" "$_oc_b" "${_OCS_N[i]}" "$_oc_0" >&2
    done
    ((${#skipped[@]})) && printf '   %sskipped (static kubeconfig): %s%s\n' "$_oc_d" "${skipped[*]}" "$_oc_0" >&2

    _ocs_ask "  Username${OCS_LOGIN_USER:+ [$OCS_LOGIN_USER]}: "
    u=${REPLY:-$OCS_LOGIN_USER}
    [[ -n $u ]] || { _ocs_info "cancelled"; return 1; }
    if { : </dev/tty; } 2>/dev/null; then
        IFS= read -r -s -p "  Password: " pw </dev/tty; printf '\n' >&2
    else
        IFS= read -r -s pw
    fi
    [[ -n $pw ]] || { _ocs_info "cancelled"; return 1; }

    for i in "${sel[@]}"; do
        _ocs_badge "${_OCS_E[i]}" "$_OCS_EW"
        printf '   %s %s%-*s%s ' "$REPLY" "$_oc_b" "$_OCS_NW" "${_OCS_N[i]}" "$_oc_0" >&2
        if _ocs_oauth_down "$i"; then
            printf '%s✗ OAuth (443) unreachable%s\n' "$_oc_r" "$_oc_0" >&2
            fails+=("${_OCS_N[i]}"); continue
        fi
        if _ocs_login_do "$i" "$u" "$pw"; then
            printf '%s✓ %s%s\n' "$_oc_g" "${_OCS_LOGIN_WHO:-$u}" "$_oc_0" >&2
            ((ok++))
            # the current cluster: switch this shell over to the new login
            [[ ${_OCS_N[i]} == "${OCS_CLUSTER:-}" ]] && OCS_VERIFY=0 _ocs_use "$i" noconfirm >/dev/null 2>&1
        else
            reason=${_OCS_LOGIN_OUT#error: }
            printf '%s✗ %s%s\n' "$_oc_r" "${reason:-login failed}" "$_oc_0" >&2
            fails+=("${_OCS_N[i]}")
        fi
    done
    pw=''
    if ((${#fails[@]})); then
        _ocs_err "logged in to $ok/${#sel[@]}; failed: ${fails[*]}"
        return 1
    fi
    _ocs_ok "logged in to $ok cluster(s) for this session (switch: ocs <name>, undo: ocs logout -a)"
}

_ocs_logout_one() { # index
    local name=${_OCS_N[$1]} f who
    _ocs_creds_kc "$name"; f=$REPLY
    [[ -e $f ]] || { _ocs_warn "not logged in to $name in this session"; return 1; }
    who=$(KUBECONFIG=$f oc whoami --request-timeout="${OCS_TIMEOUT}s" 2>/dev/null)
    KUBECONFIG=$f oc logout --request-timeout="${OCS_TIMEOUT}s" >/dev/null 2>&1 ||
        _ocs_warn "$name: token could not be revoked on the server, removed locally"
    _ocs_sid
    rm -f -- "$f" "$REPLY/$name.login.kubeconfig"
    _ocs_audit logout "$name" "as=${who:-?}"
    _ocs_ok "logged out of $name${who:+ ($who)}"
    if [[ $name == "${OCS_CLUSTER:-}" && ${KUBECONFIG:-} == *".login.kubeconfig" ]]; then
        _ocs_off
    fi
}

_ocs_logout() { # [cluster | -a]
    local i n=0
    _ocs_load || return 1
    command -v oc >/dev/null 2>&1 || { _ocs_err "oc not found in PATH"; return 1; }
    case ${1:-} in
        -a | --all)
            for i in "${!_OCS_N[@]}"; do
                _ocs_creds_kc "${_OCS_N[i]}"
                [[ -e $REPLY ]] && { _ocs_logout_one "$i"; ((n++)); }
            done
            ((n)) || _ocs_info "no logins in this session"
            return 0
            ;;
        '')
            if [[ -n ${OCS_CLUSTER:-} ]] && _ocs_find "$OCS_CLUSTER"; then :; else _ocs_pick_cluster "" || return 1; fi
            ;;
        *) _ocs_resolve "$1" || return 1 ;;
    esac
    _ocs_logout_one "$REPLY"
}

# ------------------------------------------------------------- namespaces ---

_ocs_ns_refresh() {
    if [[ -z ${KUBECONFIG:-} || $KUBECONFIG == /dev/null ]]; then _OCS_NS=''; return; fi
    local mark
    _ocs_sid; mark="$REPLY/.nsmark"
    if [[ $KUBECONFIG != "${_OCS_NS_KC:-}" || ! -e $mark || $KUBECONFIG -nt $mark ]]; then
        _OCS_NS=$(_ocs_kctl config view --minify -o 'jsonpath={..namespace}' 2>/dev/null)
        _OCS_NS=${_OCS_NS:-default}
        _OCS_NS_KC=$KUBECONFIG
        _ocs_mkdir "${mark%/*}" && printf '%s' "$_OCS_NS" >"$mark"
    fi
}

_ocs_ns() { # [namespace]
    local ns=${1:-} p res items=() list=()
    [[ -n ${OCS_CLUSTER:-} ]] || { _ocs_err "no cluster selected"; return 1; }
    _ocs_has_kctl || { _ocs_err "oc/kubectl not found in PATH"; return 1; }
    if [[ -z $ns ]]; then
        _ocs_ns_refresh
        res=namespaces
        command -v oc >/dev/null 2>&1 && res=projects
        mapfile -t list < <(_ocs_kctl get "$res" --request-timeout="${OCS_TIMEOUT}s" \
            -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
        ((${#list[@]})) || { _ocs_err "could not list $res on $OCS_CLUSTER"; return 1; }
        for p in "${list[@]}"; do
            [[ -z $p ]] && continue
            if [[ $p == openshift* || $p == kube-* || $p == default ]]; then
                items+=("$p"$'\t\t'"${_oc_d}${p}${_oc_0}"$'\t')
            else
                items+=("$p"$'\t\t'"${_oc_b}${p}${_oc_0}"$'\t')
            fi
        done
        _ocs_pick "namespace @ $OCS_CLUSTER" "" "$_OCS_NS" "" "${items[@]}" || return 1
        ns=$REPLY
    fi
    _ocs_kctl config set-context --current --namespace="$ns" >/dev/null || return 1
    _OCS_NS_KC=''
    _ocs_ns_refresh
    _ocs_ok "namespace → $ns"
}

# ------------------------------------------------------------ inspection ---

_ocs_list() {
    local i cred
    _ocs_load || return 1
    _ocs_filters "${_OCS_M:-}" "${_OCS_FE:-}" "${_OCS_FS:-}" || return 1
    _ocs_widths
    _ocs_hdr ls
    printf '%s%s%s\n' "$_oc_d" "$REPLY" "$_oc_0"
    for i in "${!_OCS_N[@]}"; do
        _ocs_src_kc "$i"
        # literal padding: printf widths count bytes, not characters, in the C locale
        case $_OCS_SRC in
            login) cred="${_oc_g}✓ session${_oc_0}" ;;
            static) if [[ -r $REPLY ]]; then cred="${_oc_g}✓ static ${_oc_0}"
                    else cred="${_oc_r}✗ no kc  ${_oc_0}"; fi ;;
            *) cred="${_oc_y}↪ login  ${_oc_0}" ;;
        esac
        _ocs_line "$i" "$cred"
        printf '%s\n' "$REPLY"
    done
    printf '%s  config: %s %s%s\n' "$_oc_d" "$OCS_SYSTEM_CONFIG" "$OCS_USER_CONFIG" "$_oc_0"
}

_ocs_current() {
    local i who
    if [[ -z ${OCS_CLUSTER:-} ]]; then _ocs_info "no cluster selected (ocs to pick one)"; return 1; fi
    _ocs_load quiet
    if _ocs_find "$OCS_CLUSTER"; then
        i=$REPLY
        _ocs_summary "$i"
    else
        printf '%s\n' "$OCS_CLUSTER"
    fi
    printf '   %sKUBECONFIG=%s%s\n' "$_oc_d" "$KUBECONFIG" "$_oc_0" >&2
    [[ -n ${i:-} && -n ${_OCS_R[i]} ]] && printf '   %sfolder    =%s%s\n' "$_oc_d" "${_OCS_R[i]}" "$_oc_0" >&2
    [[ -n ${OCS_BIN:-} ]] && printf '   %stools     =%s (%s)%s\n' "$_oc_d" "$OCS_BIN" "$(oc version --client 2>/dev/null | head -1)" "$_oc_0" >&2
    return 0
}

# Parallel health/identity probe of all clusters -> _OCS_ST[i] (formatted status columns)
# OAuth endpoint used by `oc login`, discovered like oc does (issuer of
# <api>/.well-known/oauth-authorization-server) and cached per user in $OCS_STATE_DIR/oauth/<name>;
# falls back to oauth-openshift.apps.<cluster>.<domain> derived from api.<cluster>.<domain>.
# _OCS_OAUTH_CACHE = cache file when the URL came from the cache or discovery.
_ocs_oauth_url() { # index [timeout] -> REPLY ('' if unknown)
    local a=${_OCS_A[$1]} h c=$OCS_STATE_DIR/oauth/${_OCS_N[$1]} line j
    _OCS_OAUTH_CACHE=''
    if [[ -r $c ]] && read -r line <"$c" && [[ ${line%% *} == "$a" && -n ${line#* } ]]; then
        REPLY=${line#* } _OCS_OAUTH_CACHE=$c
        return 0
    fi
    if command -v curl >/dev/null 2>&1; then
        j=$(curl -sk -m "${2:-$OCS_TIMEOUT}" "$a/.well-known/oauth-authorization-server" 2>/dev/null)
        if [[ $j =~ \"issuer\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]]; then
            REPLY=${BASH_REMATCH[1]%/}
            _ocs_mkdir "${c%/*}" && printf '%s %s\n' "$a" "$REPLY" >"$c.$$" && mv -f -- "$c.$$" "$c" && _OCS_OAUTH_CACHE=$c
            return 0
        fi
    fi
    REPLY=''
    h=${a#*://}; h=${h%%[:/]*}
    [[ $h == api.* ]] || return 0
    REPLY="https://oauth-openshift.apps.${h#api.}"
    # plain-http API (demo only): same scheme on port 443
    [[ $a == http://* ]] && REPLY="http://oauth-openshift.apps.${h#api.}:443"
    return 0
}

# status cell: "<symbol> <word>" padded to width (symbols are multi-byte, printf pads bytes)
_ocs_cell() { # http-code width
    local w=$(($2 - 2))
    case $1 in
        200) REPLY="${_oc_g}✓ $(printf '%-*s' "$w" ready)${_oc_0}" ;;
        000) REPLY="${_oc_r}✗ $(printf '%-*s' "$w" down)${_oc_0}" ;;
        '')  REPLY="${_oc_d}$(printf '%-*s' "$2" -)${_oc_0}" ;;
        *)   REPLY="${_oc_y}! $(printf '%-*s' "$w" "$1")${_oc_0}" ;;
    esac
}

# short cluster version for the tables: x.y.z, plus "okd" / "rc" / "ec" / "fc" when it is one
# (4.20.0-okd-scos.17 -> "4.20.0 okd", 4.12.0-0.okd-2023-04-01-051724 -> "4.12.0 okd", 4.16.0-rc.3 -> "4.16.0 rc")
_ocs_ver_short() { # version -> REPLY
    local v=$1 tag=''
    [[ $v =~ ^([0-9]+\.[0-9]+\.[0-9]+) ]] || { REPLY=${v:0:10}; return; }
    case ${v,,} in
        *okd*) tag=okd ;;
        *-rc.* | *-rc) tag=rc ;;
        *-ec.* | *-ec) tag=ec ;;
        *-fc.* | *-fc) tag='fc' ;;
    esac
    REPLY=${BASH_REMATCH[1]}${tag:+ $tag}
}

_ocs_probe() { # timeout
    local t=$1 i tmp code ocode who ver src api_s oauth_s auth_s oldint intr=0 rc
    _OCS_ST=() _OCS_VER=()
    command -v curl >/dev/null 2>&1 || return 1
    tmp=$(mktemp -d) || return 1
    oldint=$(trap -p INT)
    trap 'intr=1' INT
    (
        for i in "${!_OCS_N[@]}"; do
            (
                ocode=''
                (
                    _ocs_oauth_url "$i" "$t"
                    [[ -n $REPLY ]] || exit 0
                    ocode=$(curl -sk -m "$t" -o /dev/null -w '%{http_code}' "$REPLY/healthz" 2>/dev/null)
                    # a stale cached address is discovered again next time
                    [[ ${ocode:-000} == 000 && -n $_OCS_OAUTH_CACHE ]] && rm -f -- "$_OCS_OAUTH_CACHE"
                    printf '%s' "$ocode" >"$tmp/$i.oauth"
                ) &
                code=$(curl -sk -m "$t" -o /dev/null -w '%{http_code}' "${_OCS_A[i]}/readyz" 2>/dev/null)
                code=${code:-000} who='' ver=''
                _ocs_src_kc "$i"
                src=$_OCS_SRC
                if [[ $code != 000 && $src != none && -r $REPLY ]] && command -v oc >/dev/null 2>&1; then
                    export KUBECONFIG=$REPLY
                    who=$(oc whoami --request-timeout="${t}s" 2>/dev/null)
                    [[ -n $who ]] && ver=$(oc get clusterversion version --request-timeout="${t}s" \
                        -o 'jsonpath={.status.desired.version}' 2>/dev/null)
                fi
                wait
                [[ -f $tmp/$i.oauth ]] && { ocode=$(<"$tmp/$i.oauth"); ocode=${ocode:-000}; }
                printf '%s\n%s\n%s\n%s\n%s\n' "$code" "$who" "$ver" "$src" "$ocode" >"$tmp/$i"
            ) &
        done
        wait
    )
    rc=$?
    # with job control Ctrl+C only reaches the subshell's process group: detect it by its status
    ((rc == 130)) && intr=1
    trap - INT
    [[ -n $oldint ]] && eval "$oldint"
    if ((intr)); then
        rm -rf -- "$tmp"
        return 130
    fi
    for i in "${!_OCS_N[@]}"; do
        { read -r code; read -r who; read -r ver; read -r src; read -r ocode; } <"$tmp/$i" 2>/dev/null
        _ocs_cell "$code" 9; api_s=$REPLY
        _ocs_cell "$ocode" 9; oauth_s=$REPLY
        if [[ -n $who ]]; then
            printf -v auth_s '%s%-22.22s%s' "$_oc_g" "$who" "$_oc_0"
        elif [[ $src == none ]]; then
            auth_s="${_oc_y}↪ $(printf '%-20s' 'login needed')${_oc_0}"
        else
            printf -v auth_s '%s%-22s%s' "$_oc_d" "-" "$_oc_0"
        fi
        _OCS_VER[i]=$ver
        _ocs_ver_short "${ver:--}"
        _OCS_ST[i]="$api_s  $oauth_s  $auth_s  ${_oc_m}$(printf '%-10.10s' "$REPLY")${_oc_0}"
    done
    rm -rf -- "$tmp"
}

# column header matching _ocs_line (mark, name, site, badge, host[, cells], description, backup) -> REPLY
_ocs_hdr() { # 0: plain | 1: status columns | ls: credentials
    local cells='' site='' desc=DESCRIPTION
    case ${1:-0} in
        1) printf -v cells '%-9s  %-9s  %-22s  %-10s  ' API:6443 OAUTH:443 USER VERSION ;;
        ls) printf -v cells '%-9s  ' CREDS ;;
    esac
    ((_OCS_SW)) && printf -v site '%-*s  ' "$_OCS_SW" SITE
    ((_OCS_BW)) && printf -v desc '%-*s  BACKUP' "$_OCS_DW" DESCRIPTION
    # coloured badges are " PROD ", plain ones "[PROD]": the label starts one column in
    printf -v REPLY '   %-*s  %s%-*s  %-*s  %s%s' "$_OCS_NW" NAME "$site" $((_OCS_EW + 2)) " ENV" \
        "$_OCS_HW" "API HOST" "$cells" "$desc"
}

_ocs_status() {
    local i
    _ocs_load || return 1
    _ocs_filters "${_OCS_M:-}" "${_OCS_FE:-}" "${_OCS_FS:-}" || return 1
    command -v curl >/dev/null 2>&1 || { _ocs_err "curl not found"; return 1; }
    _ocs_info "checking ${#_OCS_N[@]} clusters (timeout ${OCS_TIMEOUT}s)…"
    _ocs_probe "$OCS_TIMEOUT"
    _ocs_widths
    _ocs_hdr 1
    printf '%s%s%s\n' "$_oc_d" "$REPLY" "$_oc_0"
    for i in "${!_OCS_N[@]}"; do
        _ocs_line "$i" "${_OCS_ST[i]}"
        printf '%s\n' "$REPLY"
    done
}

# --------------------------------------------------------------- running ---

_ocs_run_idx() { # index cmd...
    local i=$1 src tmp rc
    shift
    _ocs_src_kc "$i"; src=$REPLY
    [[ -r $src ]] || { _ocs_err "no credentials for ${_OCS_N[i]}"; return 1; }
    tmp=$(mktemp) || return 1
    cp -f -- "$src" "$tmp" || { rm -f -- "$tmp"; return 1; }
    (
        export KUBECONFIG=$tmp OCS_CLUSTER=${_OCS_N[i]} OCS_ENV=${_OCS_E[i]} OCS_API=${_OCS_A[i]}
        "$@"
    )
    rc=$?
    rm -f -- "$tmp"
    return $rc
}

_ocs_run() { # name [--] cmd...
    (($# >= 2)) || { _ocs_err "usage: ocs run <cluster> [--] <command...>"; return 2; }
    _ocs_load || return 1
    _ocs_find "$1" || { _ocs_err "no unique cluster matches '$1'"; return 1; }
    local i=$REPLY
    shift
    [[ $1 == -- ]] && shift
    _ocs_audit run "${_OCS_N[i]}" "cmd=\"$*\""
    _ocs_run_idx "$i" "$@"
}

_ocs_each() { # [-e env] [-s site] [-m regex] [-y] [--] cmd...
    local envf='' pat='' sitef='' yes=0 i rc fails=() sel=() prods=()
    while (($#)); do
        case $1 in
            -e | --env)   envf=$2; shift 2 ;;
            -s | --site)  sitef=$2; shift 2 ;;
            -m | --match) pat=$2; shift 2 ;;
            -y | --yes)   yes=1; shift ;;
            --) shift; break ;;
            -*) _ocs_err "unknown option $1"; return 2 ;;
            *) break ;;
        esac
    done
    (($#)) || { _ocs_err "usage: ocs each [-e env] [-s site] [-m regex] [-y] [--] <command...>"; return 2; }
    _ocs_load || return 1
    _ocs_filters "$pat" "$envf" "$sitef" || return 1
    for i in "${!_OCS_N[@]}"; do
        _ocs_src_kc "$i"
        [[ -r $REPLY ]] || { _ocs_warn "skip ${_OCS_N[i]}: no credentials"; continue; }
        sel+=("$i")
        _ocs_is_prod "${_OCS_E[i]}" && prods+=("${_OCS_N[i]}")
    done
    ((${#sel[@]})) || { _ocs_err "no clusters selected"; return 1; }
    if ((${#prods[@]} && !yes)) && [[ $OCS_CONFIRM_PROD == 1 ]]; then
        _ocs_warn "will run on ${#sel[@]} clusters, including PROD: ${prods[*]}"
        _ocs_ask "  Continue? [y/N] "
        [[ ${REPLY,,} == y* ]] || { _ocs_info "cancelled"; return 1; }
    fi
    _ocs_widths
    for i in "${sel[@]}"; do
        _ocs_badge "${_OCS_E[i]}" "$_OCS_EW"
        printf '\n%s━━%s %s %s%s%s %s━━━━━━━━━━━━━━━━━━━━%s\n' "$_oc_c" "$_oc_0" "$REPLY" "$_oc_b" "${_OCS_N[i]}" "$_oc_0" "$_oc_c" "$_oc_0"
        _ocs_audit run "${_OCS_N[i]}" "cmd=\"$*\""
        _ocs_run_idx "$i" "$@"; rc=$?
        ((rc)) && fails+=("${_OCS_N[i]}($rc)")
    done
    printf '\n' >&2
    if ((${#fails[@]})); then _ocs_err "failed on: ${fails[*]}"; return 1; fi
    _ocs_ok "done on ${#sel[@]} clusters"
}

_ocs_shell() { # [query]  -> isolated subshell bound to a cluster
    (
        _OCS_EXEC=1
        _ocs_select "${1:-}"
    )
}

# --------------------------------------------------------- cluster folders ---
#
# <OCS_ROOT>/<cluster>/
#   install/    install-config.yaml (placeholders for secrets), agent-config.yaml, openshift/, method, version  [git]
#   secrets/    pull-secret.json, values.env ({{KEY}} values for install/*)                                    [no git]
#   workdir/    openshift-install --dir (state, ignition, logs)                                                [no git]
#   auth/       kubeconfig, kubeadmin-password                                                                 [no git]
#   ssh/        id_ed25519 (core@nodes), known_hosts                                                           [no git]
#   manifests/  day-2 manifests for `ocs apply` (mcp/ mc/ operators/ network/)                                [git]
#   bin ->      ../tools/<version> (oc, openshift-install of the cluster version)                             [no git]
#   backup/     etcd/<timestamp>/ (unless OCS_BACKUP_ROOT is set)                                              [no git]

_OCS_SUBDIRS=(install install/openshift secrets workdir auth ssh manifests manifests/mcp manifests/mc
    manifests/operators manifests/network backup)

# cluster from the argument, the current shell or the picker -> REPLY index
_ocs_target() { # [query]
    if [[ -n ${1:-} ]]; then _ocs_resolve "$1"; return; fi
    if [[ -n ${OCS_CLUSTER:-} ]] && _ocs_find "$OCS_CLUSTER"; then return 0; fi
    _ocs_pick_cluster ""
}

# same, but the cluster must have a folder -> REPLY index ('' if not in clusters.conf), _T_DIR folder
_ocs_target_dir() { # [query]
    local i
    # a folder that is not (yet) in clusters.conf, e.g. right after `ocs init`
    if [[ -n ${1:-} && $1 != */* && -d $OCS_ROOT/$1 ]]; then
        _T_DIR=$OCS_ROOT/$1 REPLY=''
        for i in "${!_OCS_N[@]}"; do [[ ${_OCS_N[i]} == "$1" ]] && REPLY=$i; done
        return 0
    fi
    _ocs_target "${1:-}" || return 1
    _T_DIR=${_OCS_R[$REPLY]}
    [[ -n $_T_DIR ]] && return 0
    if [[ -d $OCS_ROOT && ! -x $OCS_ROOT ]]; then
        _ocs_err "no access to $OCS_ROOT: ask an admin to add you to group $OCS_GROUP (usermod -aG $OCS_GROUP $USER)"
        return 1
    fi
    _ocs_err "${_OCS_N[$REPLY]} has no folder ($OCS_ROOT/${_OCS_N[$REPLY]}); create one: ocs init / ocs migrate"
    return 1
}

_ocs_path_set() { # cluster-folder | ''
    local p=":$PATH:"
    [[ -n ${OCS_BIN:-} ]] && p=${p//":$OCS_BIN:"/:}
    p=${p#:}; p=${p%:}
    OCS_BIN=''
    if [[ $OCS_PATH_TOOLS == 1 && -n $1 && -d $1/bin ]]; then
        OCS_BIN=$1/bin
        p="$OCS_BIN:$p"
    elif [[ -n $1 && -L $1/bin ]]; then
        _ocs_warn "tools $(readlink "$1/bin") missing → ocs tools $(cat "$1/install/version" 2>/dev/null)"
    fi
    export PATH=$p OCS_BIN
    hash -r
}

_ocs_has_group() {
    if command -v getent >/dev/null 2>&1; then getent group "$1" >/dev/null; else grep -q "^$1:" /etc/group; fi
}

# group-share a folder: setgid dirs 2770, files g+rw, no access for others (own files only unless root)
_ocs_perms_dir() { # dir
    local d=$1 own=() left
    _ocs_has_group "$OCS_GROUP" || { _ocs_warn "group $OCS_GROUP does not exist (sudo ./install.sh -s)"; return 1; }
    ((EUID)) && own=(-user "$(id -u)")
    find "$d" "${own[@]}" -exec chgrp -h "$OCS_GROUP" {} + 2>/dev/null
    find "$d" "${own[@]}" -type d -exec chmod 2770 {} + 2>/dev/null
    find "$d" "${own[@]}" -type f -exec chmod g+rw,o-rwx {} + 2>/dev/null
    left=$(find "$d" ! -group "$OCS_GROUP" 2>/dev/null | wc -l)
    if ((left)); then
        _ocs_warn "$d: $left file(s) owned by other users still need fixing: sudo ocs fix-perms ${d##*/}"
        return 1
    fi
    return 0
}

_ocs_fix_perms() { # [cluster | --all]
    local i rc=0 n=0
    _ocs_load || return 1
    if [[ ${1:-} == --all ]]; then
        for i in "$OCS_ROOT/.git" "$OCS_ROOT/tools"; do
            [[ -d $i ]] && { _ocs_perms_dir "$i" || rc=1; }
        done
        for i in "${!_OCS_N[@]}"; do
            [[ -n ${_OCS_R[i]} ]] || continue
            _ocs_perms_dir "${_OCS_R[i]}" || rc=1
            ((n++))
        done
    else
        _ocs_target_dir "${1:-}" || return 1
        _ocs_perms_dir "$_T_DIR" || rc=1
        n=1
    fi
    ((rc)) || _ocs_ok "permissions fixed on $n folder(s) (group $OCS_GROUP)"
    return $rc
}

_ocs_cd() { # [cluster] [subdir]
    _ocs_load || return 1
    _ocs_target_dir "${1:-}" || return 1
    local d=$_T_DIR${2:+/$2}
    [[ -d $d ]] || { _ocs_err "no such folder: $d"; return 1; }
    if [[ -n ${_OCS_EXEC:-} ]]; then printf '%s\n' "$d"; else cd -- "$d" || return; fi
}

_ocs_dir() { # [cluster]
    _ocs_load || return 1
    _ocs_target_dir "${1:-}" || return 1
    printf '%s\n' "$_T_DIR"
}

# ---------------------------------------------------------------------- git ---

_ocs_gitignore() {
    cat <<'EOF'
# ocs: secrets and generated files never go to git
*/secrets/
*/auth/
*/ssh/
*/workdir/
*/workdir.*/
*/backup/
*/bin
tools/
*.kubeconfig
EOF
}

_ocs_precommit() {
    cat <<'EOF'
#!/bin/sh
# ocs: refuse commits that contain secrets
added=$(git diff --cached -U0 --no-color | grep '^+' | grep -v '^+++')
bad=$(printf '%s\n' "$added" | grep -nE '"auths"[[:space:]]*:|BEGIN [A-Z ]*PRIVATE KEY|client-key-data|kubeadmin|[Tt]oken[[:space:]]*:')
pw=$(printf '%s\n' "$added" | grep -nE '(password|pullSecret)[[:space:]]*:' | grep -vE '\{\{[A-Z0-9_]+\}\}')
if [ -n "$bad$pw" ]; then
    echo "ocs pre-commit: staged changes look like they contain secrets:" >&2
    printf '%s\n%s\n' "$bad" "$pw" | grep . | cut -c1-80 | sed 's/^/   /' >&2
    echo "Put secrets in <cluster>/secrets/ and use {{PLACEHOLDERS}} (or commit with --no-verify)." >&2
    exit 1
fi
EOF
}

# create OCS_ROOT as a git repo with .gitignore and the secret-blocking hook (idempotent)
_ocs_root_init() {
    local r=$OCS_ROOT
    [[ -d $r ]] || { _ocs_err "$r does not exist (sudo ./install.sh -s)"; return 1; }
    [[ -f $r/.gitignore ]] || _ocs_gitignore >"$r/.gitignore"
    mkdir -p "$r/tools"
    command -v git >/dev/null 2>&1 || { _ocs_warn "git not installed: folders are not versioned"; return 0; }
    if [[ ! -d $r/.git ]]; then
        git -C "$r" init -q --shared=group || return 1
    fi
    _ocs_precommit >"$r/.git/hooks/pre-commit"
    # shellcheck disable=SC2016
    printf '%s\n' '#!/bin/sh' \
        '# ocs: git ignores core.sharedRepository for some files (COMMIT_EDITMSG, ...): keep .git group-writable' \
        'find "$(git rev-parse --git-dir)" -user "$(id -u)" ! -perm -g+w -exec chmod g+w {} + 2>/dev/null' \
        'exit 0' >"$r/.git/hooks/post-commit"
    chmod 0775 "$r/.git/hooks/pre-commit" "$r/.git/hooks/post-commit"
}

_ocs_in_group() { # [user]  without user: groups of this process (what file access uses)
    id -nG ${1:+"$1"} 2>/dev/null | tr ' ' '\n' | grep -qxF "$OCS_GROUP"
}

# Root only: group, OCS_ROOT (root:group 2770, setgid), git repo + hooks, git safe.directory.
# Optionally adds a user to the group. Idempotent; install.sh -s uses it too.
_ocs_root_setup() { # [user-to-add]
    local u=${1:-} p
    ((EUID == 0)) || { _ocs_err "must run as root: ocs root-setup (runs sudo itself)"; return 1; }
    if ! _ocs_has_group "$OCS_GROUP"; then
        if command -v groupadd >/dev/null 2>&1; then groupadd "$OCS_GROUP"; else addgroup "$OCS_GROUP" >/dev/null; fi ||
            { _ocs_err "could not create group $OCS_GROUP"; return 1; }
        _ocs_ok "created group $OCS_GROUP"
    fi
    if [[ -n $u && $u != root ]] && ! _ocs_in_group "$u"; then
        # gpasswd also handles IPA/SSSD users (usermod only knows /etc/passwd)
        if command -v gpasswd >/dev/null 2>&1; then gpasswd -a "$u" "$OCS_GROUP" >/dev/null
        elif command -v usermod >/dev/null 2>&1; then usermod -aG "$OCS_GROUP" "$u"
        else addgroup "$u" "$OCS_GROUP"; fi ||
            { _ocs_err "could not add $u to $OCS_GROUP (is $OCS_GROUP a local group? getent group $OCS_GROUP)"; return 1; }
        _ocs_ok "added $u to group $OCS_GROUP"
    fi
    install -d -o root -g "$OCS_GROUP" -m 2770 "$OCS_ROOT" && chgrp "$OCS_GROUP" "$OCS_ROOT" && chmod 2770 "$OCS_ROOT" ||
        { _ocs_err "could not create $OCS_ROOT"; return 1; }
    _ocs_root_init || _ocs_warn "git repo setup failed"
    for p in "$OCS_ROOT/.git" "$OCS_ROOT/.gitignore" "$OCS_ROOT/tools"; do
        [[ -e $p ]] || continue
        chgrp -R "$OCS_GROUP" "$p" && chmod -R g+rwX,o-rwx "$p"
        [[ -d $p ]] && find "$p" -type d -exec chmod g+s {} +
    done
    if command -v git >/dev/null 2>&1; then
        # several people write the repo: git must not refuse it ("dubious ownership")
        git config --system --get-all safe.directory 2>/dev/null | grep -qxF "$OCS_ROOT" ||
            git config --system --add safe.directory "$OCS_ROOT"
    fi
    _ocs_ok "$OCS_ROOT ready (group $OCS_GROUP$(command -v git >/dev/null 2>&1 && echo ', git repo'))"
}

# Put the current user into OCS_GROUP (sudo) and make the group active in this shell.
_ocs_group_join() {
    local me=${USER:-$(id -un)}
    if ! _ocs_in_group "$me"; then
        ((EUID == 0)) && { _ocs_root_setup "$me"; return; }
        command -v sudo >/dev/null 2>&1 || { _ocs_err "ask an admin: usermod -aG $OCS_GROUP $me"; return 1; }
        _ocs_ask "  Add $me to group $OCS_GROUP with sudo? [Y/n] "
        [[ ${REPLY,,} == n* ]] && return 1
        sudo env OCS_ROOT="$OCS_ROOT" OCS_GROUP="$OCS_GROUP" bash "$_OCS_SELF" root-setup "$me" || return 1
    fi
    _ocs_in_group && return 0
    # the group exists in the user database now, but not in this already running shell
    if [[ -z ${_OCS_EXEC:-} && $- == *i* ]] && command -v newgrp >/dev/null 2>&1; then
        _ocs_ask "  Activate group $OCS_GROUP in this shell now (restarts it with newgrp, selection is kept)? [Y/n] "
        if [[ ${REPLY,,} != n* ]]; then
            _ocs_info "shell restarted with group $OCS_GROUP: repeat your command"
            exec newgrp "$OCS_GROUP"
        fi
    fi
    _ocs_warn "group $OCS_GROUP becomes active after: newgrp $OCS_GROUP (or a new login)"
    return 1
}

# OCS_ROOT must exist and be writable by this shell; offers to create it and to join the group with sudo.
_ocs_root_ensure() {
    [[ -d $OCS_ROOT && -w $OCS_ROOT ]] && return 0
    if [[ ! -e $OCS_ROOT ]]; then
        if ((EUID == 0)); then _ocs_root_setup; return; fi
        _ocs_warn "$OCS_ROOT does not exist"
        command -v sudo >/dev/null 2>&1 || { _ocs_err "create it as root: ocs root-setup <user>"; return 1; }
        _ocs_ask "  Create it now with sudo (group $OCS_GROUP, ${USER:-$(id -un)} is added to it)? [Y/n] "
        [[ ${REPLY,,} == n* ]] && return 1
        sudo env OCS_ROOT="$OCS_ROOT" OCS_GROUP="$OCS_GROUP" bash "$_OCS_SELF" root-setup "${USER:-$(id -un)}" || return 1
        [[ -w $OCS_ROOT ]] && return 0
    fi
    if ! _ocs_in_group; then
        _ocs_warn "${USER:-$(id -un)} has no write access to $OCS_ROOT (not in group $OCS_GROUP)"
        _ocs_group_join || return 1
        [[ -w $OCS_ROOT ]] && return 0
    fi
    _ocs_err "$OCS_ROOT is not writable for group $OCS_GROUP (ls -ld $OCS_ROOT); repair: ocs root-setup"
    return 1
}

_ocs_git_add() { # cluster-folder
    command -v git >/dev/null 2>&1 && [[ -d $OCS_ROOT/.git ]] || return 0
    git -C "$OCS_ROOT" add -- "${1#"$OCS_ROOT"/}/install" "${1#"$OCS_ROOT"/}/manifests" 2>/dev/null
    _ocs_info "staged in git: ${1##*/}/install ${1##*/}/manifests  (commit: git -C $OCS_ROOT commit)"
}

# --------------------------------------------------------------------- init ---

_ocs_tpl_install_config() { # name domain method pubkey
    local name=$1 dom=$2 m=$3 pub=$4 cp=3 wk=2 plat
    case $m in sno) cp=1 wk=0 ;; upi) wk=0 ;; esac
    cat <<EOF
apiVersion: v1
baseDomain: $dom
metadata:
  name: $name
networking:
  networkType: OVNKubernetes
  machineNetwork:
  - cidr: 10.0.0.0/24            # TODO
  clusterNetwork:
  - cidr: 10.128.0.0/14
    hostPrefix: 23
  serviceNetwork:
  - 172.30.0.0/16
controlPlane:
  name: master
  replicas: $cp
compute:
- name: worker
  replicas: $wk
EOF
    if [[ $m == ipi ]]; then
        cat <<'EOF'
platform:
  baremetal:
    apiVIPs:
    - 10.0.0.5                   # TODO
    ingressVIPs:
    - 10.0.0.6                   # TODO
    provisioningNetwork: Disabled
    hosts:
    - name: master-0             # TODO: one entry per host
      role: master
      bmc:
        address: redfish-virtualmedia://10.0.1.10/redfish/v1/Systems/1
        username: '{{BMC_USER}}'
        password: '{{BMC_PASSWORD}}'
        disableCertificateVerification: true
      bootMACAddress: 00:00:00:00:00:00
      rootDeviceHints:
        deviceName: /dev/sda
EOF
    else
        plat='platform:'$'\n''  none: {}'
        printf '%s\n' "$plat"
    fi
    printf "pullSecret: '{{PULL_SECRET}}'\nsshKey: '%s'\n" "$pub"
}

_ocs_tpl_agent_config() { # name
    cat <<EOF
apiVersion: v1beta1
kind: AgentConfig
metadata:
  name: $1
rendezvousIP: 10.0.0.10          # TODO
hosts:
- hostname: master-0
  role: master
  interfaces:
  - name: eno1
    macAddress: 00:00:00:00:00:00   # TODO
  rootDeviceHints:
    deviceName: /dev/sda
EOF
}

_ocs_init() { # name [--dirs-only] [--method ...] [--version x.y.z] [--env e] [--domain d] [--desc text] [--site s] [--backup HH:MM]
    local name='' m=ipi ver='' env=dev dom=example.com desc='' d sub pub dirs=0 made=() site='' bkt=''
    while (($#)); do
        case $1 in
            --dirs-only | -d) dirs=1 ;;
            --method | -t) m=$2; shift ;;
            --version) ver=$2; shift ;;
            --env | -e) env=$2; shift ;;
            --domain) dom=$2; shift ;;
            --desc) desc=$2; shift ;;
            --site) site=$2; shift ;;
            --backup) bkt=$2; shift ;;
            -*) _ocs_err "unknown option $1"; return 2 ;;
            *) name=$1 ;;
        esac
        shift
    done
    [[ $name =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || {
        _ocs_err "usage: ocs init <name> [--dirs-only] [--method ipi|upi|assisted|sno] [--version x.y.z] [--env prod] [--domain example.com] [--desc text] [--site s] [--backup HH:MM]"
        _ocs_err "name must be a DNS label (lowercase letters, digits, -)"; return 2; }
    case $m in ipi | upi | assisted | sno) ;; *) _ocs_err "method must be ipi, upi, assisted or sno"; return 2 ;; esac
    [[ -z $ver || $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || { _ocs_err "bad version '$ver'"; return 2; }
    d=$OCS_ROOT/$name
    _ocs_root_ensure || return 1

    # --dirs-only: just the folder layout; also completes an existing folder, never writes files
    if ((dirs)); then
        for sub in "${_OCS_SUBDIRS[@]}"; do
            [[ -d $d/$sub ]] && continue
            (umask 007 && mkdir -p -- "$d/$sub") || { _ocs_err "could not create $d/$sub"; return 1; }
            made+=("$sub")
        done
        _ocs_perms_dir "$d"
        _ocs_audit init "$name" "dirs-only created=${#made[@]}"
        if ((${#made[@]})); then
            _ocs_ok "$d: created ${made[*]}"
        else
            _ocs_ok "$d: all folders already exist"
        fi
        return 0
    fi

    command -v ssh-keygen >/dev/null 2>&1 || { _ocs_err "ssh-keygen not found"; return 1; }
    [[ -e $d ]] && { _ocs_err "$d already exists (ocs init $name --dirs-only completes missing folders)"; return 1; }

    (
        umask 007
        for sub in "${_OCS_SUBDIRS[@]}"; do mkdir -p "$d/$sub" || exit 1; done
        for sub in install/openshift manifests/mcp manifests/mc manifests/operators manifests/network; do
            : >"$d/$sub/.gitkeep"
        done
        printf '%s\n' "$m" >"$d/install/method"
        if [[ -n $ver ]]; then
            printf '%s\n' "$ver" >"$d/install/version"
            ln -s "../tools/$ver" "$d/bin"
        fi
        ssh-keygen -q -t ed25519 -N '' -C "core@$name" -f "$d/ssh/id_ed25519" || exit 1
        : >"$d/ssh/known_hosts"
        cat >"$d/secrets/values.env" <<'EOF'
# Values for {{PLACEHOLDERS}} in install/*.yaml (rendered by `ocs prepare`). Never committed.
# PULL_SECRET comes from secrets/pull-secret.json (https://console.redhat.com/openshift/install/pull-secret)
BMC_USER=
BMC_PASSWORD=
EOF
    ) || { _ocs_err "could not create $d"; rm -rf -- "$d"; return 1; }

    pub=$(<"$d/ssh/id_ed25519.pub")
    if [[ $m == assisted ]]; then
        cat >"$d/install/README" <<EOF
Assisted Installer cluster: installation runs from console.redhat.com / the assisted service.
- put the cluster id into install/cluster-id
- after install: download kubeconfig + kubeadmin-password into auth/
- node ssh key (paste into the assisted UI): ssh/id_ed25519.pub
EOF
        : >"$d/install/cluster-id"
    else
        _ocs_tpl_install_config "$name" "$dom" "$m" "$pub" >"$d/install/install-config.yaml"
        [[ $m == sno ]] && _ocs_tpl_agent_config "$name" >"$d/install/agent-config.yaml"
    fi

    _ocs_root_init >/dev/null 2>&1
    _ocs_perms_dir "$d"
    _ocs_git_add "$d"
    _ocs_audit init "$name" "method=$m version=${ver:--}"
    _ocs_ok "created $d ($m)"
    cat >&2 <<EOF
   next:
     1. edit   $d/install/*.yaml  (TODO lines)
     2. put    pull secret → $d/secrets/pull-secret.json, values → $d/secrets/values.env
     3. tools  ocs tools ${ver:-<version>} $([[ $m == ipi ]] && echo "--baremetal $name") --use $name
     4.        ocs prepare $name
   clusters.conf line (ocs edit -s), kubeconfig column empty = $d/auth/kubeconfig:
     $name | ${site} | $env | https://api.$name.$dom:6443 | | ${desc:-$m cluster} | ${bkt}
EOF
}

# ------------------------------------------------------------------ prepare ---

_ocs_render() { # src dst  ({{KEY}} -> value from _OCS_VALS)
    local c k left
    c=$(<"$1")
    for k in "${!_OCS_VALS[@]}"; do c=${c//"{{$k}}"/"${_OCS_VALS[$k]}"}; done
    left=$(grep -oE '\{\{[A-Z0-9_]+\}\}' <<<"$c" | sort -u | tr '\n' ' ')
    [[ -z $left ]] || { _ocs_err "${1##*/}: no value for $left(secrets/values.env)"; return 1; }
    (umask 007 && printf '%s\n' "$c" >"$2")
}

_ocs_prepare() { # [cluster] [--manifests] [--force]
    local q='' mf=0 force=0 d m wd f k v line tool n=0
    while (($#)); do
        case $1 in
            --manifests) mf=1 ;;
            --force) force=1 ;;
            -*) _ocs_err "unknown option $1"; return 2 ;;
            *) q=$1 ;;
        esac
        shift
    done
    _ocs_load || return 1
    _ocs_target_dir "$q" || return 1
    d=$_T_DIR wd=$_T_DIR/workdir
    m=$(cat "$d/install/method" 2>/dev/null)
    m=${m:-ipi}
    [[ $m == assisted ]] && { _ocs_err "${d##*/} is an Assisted Installer cluster: nothing to prepare"; return 1; }
    tool=openshift-install
    [[ $m == ipi ]] && tool=openshift-baremetal-install

    if ((mf)); then
        [[ -d $wd/openshift ]] || { _ocs_err "$wd/openshift missing: run '$tool create manifests --dir $wd' first"; return 1; }
        for f in "$d"/install/openshift/*.yaml "$d"/install/openshift/*.yml; do
            [[ -f $f ]] || continue
            (umask 007 && cp -f -- "$f" "$wd/openshift/") && ((n++))
        done
        _ocs_ok "copied $n custom manifest(s) into $wd/openshift"
        printf '   next: %s create cluster --dir %s\n' "$tool" "$wd" >&2
        return 0
    fi

    if [[ -e $wd/.openshift_install_state.json || -e $wd/metadata.json ]]; then
        ((force)) || { _ocs_err "$wd holds an installation (state/metadata). --force moves it aside to workdir.<timestamp>"; return 1; }
        mv -- "$wd" "$wd.$(printf '%(%Y%m%d-%H%M%S)T' -1)" && mkdir -m 2770 "$wd" || return 1
    fi

    declare -gA _OCS_VALS=()
    if [[ -r $d/secrets/pull-secret.json ]]; then
        v=$(tr -d '\n\r' <"$d/secrets/pull-secret.json")
        _OCS_VALS[PULL_SECRET]=$v
    fi
    if [[ -r $d/secrets/values.env ]]; then
        while IFS= read -r line || [[ -n $line ]]; do
            [[ $line =~ ^[[:space:]]*([A-Z0-9_]+)=(.*)$ ]] || continue
            k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
            [[ $v == \"*\" || $v == \'*\' ]] && v=${v:1:-1}
            [[ -n $v ]] && _OCS_VALS[$k]=$v
        done <"$d/secrets/values.env"
    fi

    for f in install-config.yaml agent-config.yaml; do
        [[ -f $d/install/$f ]] || continue
        _ocs_render "$d/install/$f" "$wd/$f" || return 1
        ((n++))
    done
    ((n)) || { _ocs_err "no install/*.yaml in $d"; return 1; }
    # keep a copy: openshift-install consumes (deletes) install-config.yaml
    cp -f -- "$wd/install-config.yaml" "$d/secrets/install-config.rendered.yaml" 2>/dev/null
    if [[ $m == sno ]] && compgen -G "$d/install/openshift/*.y*ml" >/dev/null; then
        mkdir -p "$wd/openshift" && cp -f -- "$d"/install/openshift/*.y*ml "$wd/openshift/"
    fi
    _ocs_perms_dir "$wd" >/dev/null 2>&1
    _ocs_audit prepare "${d##*/}"
    _ocs_ok "rendered $n file(s) into $wd"
    case $m in
        sno) printf '   next: %s agent create image --dir %s\n' "$tool" "$wd" >&2 ;;
        upi) printf '   next: %s create manifests --dir %s && ocs prepare %s --manifests && %s create ignition-configs --dir %s\n' \
            "$tool" "$wd" "${d##*/}" "$tool" "$wd" >&2 ;;
        *) printf '   next: %s create manifests --dir %s && ocs prepare %s --manifests && %s create cluster --dir %s\n' \
            "$tool" "$wd" "${d##*/}" "$tool" "$wd" >&2 ;;
    esac
    printf '   after install: cp %s/auth/* %s/auth/   (ocs migrate does it too)\n' "$wd" "$d" >&2
}

# -------------------------------------------------------------------- tools ---

_ocs_tools() { # [version] [--baremetal [cluster]] [--use cluster]
    local ver='' bm=0 bmq='' use='' arch sfx dest tmp f img ps i d u
    while (($#)); do
        case $1 in
            --baremetal) bm=1; [[ -n ${2:-} && $2 != -* ]] && { bmq=$2; shift; } ;;
            --use) use=$2; shift ;;
            -*) _ocs_err "unknown option $1"; return 2 ;;
            *) ver=$1 ;;
        esac
        shift
    done
    if [[ -z $ver ]]; then
        [[ -d $OCS_ROOT/tools ]] || { _ocs_info "no tools installed ($OCS_ROOT/tools)"; return 0; }
        _ocs_load quiet
        for dest in "$OCS_ROOT"/tools/*/; do
            [[ -d $dest ]] || continue
            ver=${dest%/}; ver=${ver##*/} u=''
            for i in "${!_OCS_N[@]}"; do
                [[ -n ${_OCS_R[i]} && $(readlink "${_OCS_R[i]}/bin" 2>/dev/null) == "../tools/$ver" ]] && u+=" ${_OCS_N[i]}"
            done
            printf '  %s%-10s%s %s%s%s %s\n' "$_oc_b" "$ver" "$_oc_0" "$_oc_d" \
                "$(cd "$dest" && ls -1 | tr '\n' ' ')" "$_oc_0" "${u:+→$u}"
        done
        return 0
    fi
    [[ $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.]+)?$ ]] || { _ocs_err "bad version '$ver' (e.g. 4.18.3)"; return 2; }
    _ocs_root_ensure || return 1
    case $(uname -m) in
        x86_64) sfx=linux arch=x86_64 ;;
        aarch64 | arm64) sfx=linux-arm64 arch=aarch64 ;;
        *) _ocs_err "unsupported architecture $(uname -m)"; return 1 ;;
    esac
    dest=$OCS_ROOT/tools/$ver
    mkdir -p "$dest" || return 1
    tmp=$(mktemp -d) || return 1
    for f in openshift-client openshift-install; do
        [[ $f == openshift-client && -x $dest/oc ]] && continue
        [[ $f == openshift-install && -x $dest/openshift-install ]] && continue
        _ocs_info "downloading $f $ver"
        if ! curl -fsSL --retry 2 -o "$tmp/$f.tgz" "$OCS_MIRROR/$ver/$f-$sfx-$ver.tar.gz" || ! tar -xzf "$tmp/$f.tgz" -C "$dest"; then
            _ocs_err "download failed: $OCS_MIRROR/$ver/$f-$sfx-$ver.tar.gz"
            rm -rf -- "$tmp"; return 1
        fi
    done
    rm -rf -- "$tmp" "$dest/README.md"
    if ((bm)) && [[ ! -x $dest/openshift-baremetal-install ]]; then
        _ocs_load || return 1
        _ocs_target_dir "$bmq" || return 1
        ps=$_T_DIR/secrets/pull-secret.json
        [[ -r $ps ]] || { _ocs_err "pull secret needed for --baremetal: $ps"; return 1; }
        img="$OCS_RELEASE_IMAGE:$ver-$arch"
        _ocs_info "extracting openshift-baremetal-install from $img"
        "$dest/oc" adm release extract --registry-config "$ps" --command=openshift-baremetal-install --to "$dest" "$img" ||
            { _ocs_err "extract failed"; return 1; }
    fi
    _ocs_perms_dir "$dest" >/dev/null 2>&1
    _ocs_ok "tools $ver: $(cd "$dest" && ls -1 | tr '\n' ' ')"
    if [[ -n $use ]]; then
        _ocs_load || return 1
        _ocs_target_dir "$use" || return 1
        d=$_T_DIR
        ln -sfn "../tools/$ver" "$d/bin" && printf '%s\n' "$ver" >"$d/install/version"
        _ocs_ok "${d##*/} uses tools $ver"
        [[ ${OCS_CLUSTER:-} == "${d##*/}" ]] && _ocs_path_set "$d"
    fi
    return 0
}

# ---------------------------------------------------------------------- ssh ---

_ocs_keyfile() { # cluster-folder -> REPLY (private key copy, 0600, owned by the caller)
    local d=$1 k src='' dst
    for k in id_ed25519 id_rsa id_ecdsa; do [[ -r $d/ssh/$k ]] && { src=$d/ssh/$k; break; }; done
    [[ -n $src ]] || { _ocs_err "no readable ssh key in $d/ssh (id_ed25519 / id_rsa)"; return 1; }
    dst="$OCS_RUNTIME_DIR/${OCS_SESSION:-${BASHPID:-$$}}/ssh/${d##*/}.key"
    _ocs_mkdir "${dst%/*}" || return 1
    if [[ ! -s $dst || $src -nt $dst ]]; then
        (umask 077 && cp -f -- "$src" "$dst" && chmod 0600 "$dst") || return 1
    fi
    REPLY=$dst
}

_ocs_ssh_opts() { # cluster-folder key -> _SSH_OPTS
    _SSH_OPTS=(-i "$2" -o IdentitiesOnly=yes -o BatchMode=no -o StrictHostKeyChecking=accept-new
        -o UserKnownHostsFile="$1/ssh/known_hosts" -o ConnectTimeout=10)
}

# nodes of the current cluster -> _NODE_N / _NODE_R (roles) / _NODE_S (status) / _NODE_IP,
# _NODE_ERR = error output of oc/kubectl
_ocs_nodes() { # [label-selector]
    local n s r a v ip rest out errf
    _NODE_N=() _NODE_R=() _NODE_S=() _NODE_IP=() _NODE_ERR=''
    errf=$(mktemp) || return 1
    out=$(_ocs_kctl get nodes ${1:+-l "$1"} -o wide --no-headers --request-timeout="${OCS_TIMEOUT}s" 2>"$errf")
    _NODE_ERR=$(<"$errf")
    rm -f -- "$errf"
    while read -r n s r a v ip rest; do
        [[ -n $n ]] || continue
        _NODE_N+=("$n") _NODE_S+=("$s") _NODE_R+=("$r") _NODE_IP+=("$ip")
    done <<<"$out"
    ((${#_NODE_N[@]}))
}

# TLS verification failure in an oc/kubectl error (unknown CA, custom API certificate, ...)
_ocs_tls_error() { # error-text
    [[ $1 == *x509:* || $1 == *"certificate signed by unknown authority"* || $1 == *"tls: failed to verify"* ]]
}

# Turn a kubeconfig (a temporary copy) into one that skips TLS verification:
# CA entries removed, insecure-skip-tls-verify: true next to every server.
_ocs_kc_insecure() { # file
    local tmp
    tmp=$(mktemp) || return 1
    awk '
        /^[ \t]*(certificate-authority|certificate-authority-data|insecure-skip-tls-verify):/ { next }
        { print }
        match($0, /^[ \t]*server:/) { printf "%sinsecure-skip-tls-verify: true\n", substr($0, 1, RLENGTH - 7) }
    ' "$1" >"$tmp" && cat "$tmp" >"$1"
    rm -f -- "$tmp"
}

_ocs_ssh() { # [node] [ssh args / command...]
    local q=${1:-} i d target='' hits=() items=() w=4
    _ocs_load || return 1
    [[ -n ${OCS_CLUSTER:-} ]] || { _ocs_err "select a cluster first (ocs <cluster>)"; return 1; }
    _ocs_target_dir "" || return 1
    d=$_T_DIR
    (($#)) && shift
    _ocs_keyfile "$d" || return 1
    local key=$REPLY
    if [[ $q =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        target=$q
    else
        _ocs_nodes || { _ocs_err "could not list nodes of $OCS_CLUSTER"; [[ -n $q ]] && target=$q; }
        if [[ -z $target ]]; then
            for i in "${!_NODE_N[@]}"; do [[ ${_NODE_N[i]} == "$q" ]] && hits=("$i"); done
            ((${#hits[@]})) || for i in "${!_NODE_N[@]}"; do [[ -n $q && ${_NODE_N[i]} == *"$q"* ]] && hits+=("$i"); done
            if ((${#hits[@]} == 1)); then
                target=${_NODE_IP[hits[0]]}
            else
                ((${#hits[@]})) || hits=("${!_NODE_N[@]}")
                for i in "${hits[@]}"; do ((${#_NODE_N[i]} > w)) && w=${#_NODE_N[i]}; done
                for i in "${hits[@]}"; do
                    local st=$_oc_g
                    [[ ${_NODE_S[i]} == Ready ]] || st=$_oc_r
                    items+=("$i"$'\t'"$st●$_oc_0"$'\t'"$(printf '%s%-*s%s' "$_oc_b" "$w" "${_NODE_N[i]}" "$_oc_0")"$'\t'"$(printf '%s%-15s%s %s' "$_oc_d" "${_NODE_IP[i]}" "$_oc_0" "${_NODE_R[i]}")")
                done
                _ocs_pick "ssh @ $OCS_CLUSTER" "" "" "" "${items[@]}" || return 1
                target=${_NODE_IP[REPLY]}
                q=${_NODE_N[REPLY]}
            fi
        fi
    fi
    _ocs_ssh_opts "$d" "$key"
    _ocs_audit ssh "$OCS_CLUSTER" "node=${q:-$target}${*:+ cmd=\"$*\"}"
    _ocs_info "ssh core@$target ${q:+($q)}"
    ssh "${_SSH_OPTS[@]}" "core@$target" "$@"
}

# -------------------------------------------------------------------- apply ---

_ocs_apply() { # [-y] [path...]   paths relative to <cluster>/manifests
    local yes=0 d f out rc t files=() changed=() errs=() mc=0 ans
    local -a targets=()
    while (($#)); do
        case $1 in
            -y | --yes) yes=1 ;;
            -*) _ocs_err "unknown option $1"; return 2 ;;
            *) targets+=("$1") ;;
        esac
        shift
    done
    _ocs_load || return 1
    [[ -n ${OCS_CLUSTER:-} ]] || { _ocs_err "select a cluster first (ocs <cluster>)"; return 1; }
    _ocs_target_dir "" || return 1
    d=$_T_DIR
    _ocs_has_kctl || { _ocs_err "oc not found"; return 1; }
    ((${#targets[@]})) || targets=("$d/manifests")
    for t in "${targets[@]}"; do
        # relative paths are taken from <cluster>/manifests first
        [[ $t != /* && -e $d/manifests/$t ]] && t=$d/manifests/$t
        if [[ -d $t ]]; then
            while IFS= read -r f; do files+=("$f"); done < <(find "$t" -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) | sort)
        elif [[ -f $t ]]; then
            files+=("$t")
        else
            _ocs_err "not found: $t"; return 1
        fi
    done
    ((${#files[@]})) || { _ocs_info "no manifests under ${targets[*]}"; return 0; }

    for f in "${files[@]}"; do
        out=$(_ocs_kctl diff -f "$f" 2>&1); rc=$?
        case $rc in
            0) printf '  %s=%s %s\n' "$_oc_d" "$_oc_0" "${f#"$d"/}" >&2 ;;
            1)
                changed+=("$f")
                grep -qE '^kind:[[:space:]]*MachineConfig(Pool)?[[:space:]]*$' "$f" && mc=1
                printf '  %s~%s %s%s%s\n' "$_oc_y" "$_oc_0" "$_oc_b" "${f#"$d"/}" "$_oc_0" >&2
                while IFS= read -r line; do
                    case $line in
                        '+++'* | '---'*) printf '      %s%s%s\n' "$_oc_d" "$line" "$_oc_0" ;;
                        +*) printf '      %s%s%s\n' "$_oc_g" "$line" "$_oc_0" ;;
                        -*) printf '      %s%s%s\n' "$_oc_r" "$line" "$_oc_0" ;;
                        @@*) printf '      %s%s%s\n' "$_oc_c" "$line" "$_oc_0" ;;
                        *) printf '      %s\n' "$line" ;;
                    esac
                done <<<"$out" >&2
                ;;
            *) errs+=("$f"); printf '  %s✗%s %s\n%s\n' "$_oc_r" "$_oc_0" "${f#"$d"/}" "$(sed 's/^/      /' <<<"$out")" >&2 ;;
        esac
    done
    if ((${#errs[@]})); then _ocs_err "${#errs[@]} manifest(s) failed validation, nothing applied"; return 1; fi
    if ((${#changed[@]} == 0)); then _ocs_ok "$OCS_CLUSTER is up to date (${#files[@]} manifest(s))"; return 0; fi
    ((mc)) && _ocs_warn "MachineConfig / MachineConfigPool changes: nodes of the affected pools will drain and reboot"
    if ((!yes)); then
        if _ocs_is_prod "${OCS_ENV:-}"; then
            _ocs_ask "  PROD: type the cluster name to apply ${#changed[@]} change(s) to $OCS_CLUSTER: "
            [[ $REPLY == "$OCS_CLUSTER" ]] || { _ocs_info "cancelled"; return 1; }
        else
            _ocs_ask "  Apply ${#changed[@]} change(s) to $OCS_CLUSTER? [y/N] "
            ans=$REPLY
            [[ ${ans,,} == y* ]] || { _ocs_info "cancelled"; return 1; }
        fi
    fi
    rc=0
    for f in "${changed[@]}"; do _ocs_kctl apply -f "$f" || rc=1; done
    _ocs_audit apply "$OCS_CLUSTER" "files=\"$(printf '%s ' "${changed[@]#"$d"/}")\" rc=$rc"
    if ((rc)); then _ocs_err "some manifests failed to apply"; else _ocs_ok "applied ${#changed[@]} change(s)"; fi
    return $rc
}

# ------------------------------------------------------------------- backup ---
#
# Scheduled etcd backups: clusters.conf columns "site" and "backup" (HH:MM) per cluster.
# A bastion runs `ocs backup etcd --due -s <site>` from ocs-etcd-backup.timer (set-timer):
# a cluster is due when its time has passed today and there is no backup since that time.
# Missed runs are caught up, failures retried up to OCS_BACKUP_RETRIES times a day.

# /etc/ocs/backup.env (local per bastion, not synced): OCS_BACKUP_ROOT, OCS_BACKUP_KEEP, ...
_ocs_backup_env() {
    local f=${OCS_SYSTEM_CONFIG%/*}/backup.env line k
    [[ -r $f ]] || return 0
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^[[:space:]]*(OCS_BACKUP_[A-Z_]+)=[\"\']?([^\"\']*)[\"\']?[[:space:]]*$ ]] || continue
        k=${BASH_REMATCH[1]}
        # a value given on the command line / environment wins
        [[ ${_OCS_BENV_CLI:-} == *"|$k|"* ]] && continue
        printf -v "$k" '%s' "${BASH_REMATCH[2]}"
    done <"$f"
}

_ocs_backup_base() { # index -> REPLY (folder holding the <timestamp> backup folders)
    if [[ -n ${OCS_BACKUP_ROOT:-} ]]; then REPLY=$OCS_BACKUP_ROOT/${_OCS_N[$1]}/etcd; else REPLY=${_OCS_R[$1]}/backup/etcd; fi
}

# a backup folder is complete with a non-empty etcd snapshot and static resources archive
# (a folder still being copied, e.g. by ocs sync from the other bastion, does not count)
_ocs_backup_complete() { # folder
    local f ok=0
    for f in "$1"/snapshot_*.db; do [[ -f $f && -s $f ]] && { ok=1; break; }; done
    ((ok)) || return 1
    for f in "$1"/static_kuberesources_*.tar.gz; do [[ -f $f && -s $f ]] && return 0; done
    return 1
}

_ocs_backup_last() { # index -> REPLY newest complete backup folder name (YYYYMMDD-HHMMSS[-n]) or ''
    local b n
    _ocs_backup_base "$1"; b=$REPLY
    REPLY=''
    while IFS= read -r n; do
        [[ -n $n ]] && _ocs_backup_complete "$b/$n" && { REPLY=$n; return 0; }
    done < <(cd "$b" 2>/dev/null && ls -1d [0-9]*-[0-9]* 2>/dev/null | sort -rV)
    return 0
}

_ocs_backup_tries() { # name [inc|reset] -> REPLY attempts today
    local f=$OCS_BACKUP_STATE/tries.$1 day cnt=0 d
    printf -v day '%(%Y%m%d)T' -1
    if [[ -r $f ]]; then
        read -r d cnt <"$f"
        [[ $d == "$day" && $cnt =~ ^[0-9]+$ ]] || cnt=0
    fi
    case ${2:-} in
        inc) cnt=$((cnt + 1)) ;;
        reset) cnt=0 ;;
    esac
    if [[ -n ${2:-} ]]; then
        { mkdir -p "$OCS_BACKUP_STATE" && printf '%s %s\n' "$day" "$cnt" >"$f"; } 2>/dev/null
    fi
    REPLY=$cnt
}

# no complete backup since the most recent scheduled time (today's once it has passed, else
# yesterday's: a backup missed while the bastion was down is caught up right away) -> 0
_ocs_backup_due() { # index
    local bt=${_OCS_B[$1]} day hm now
    [[ -n $bt && -n ${_OCS_R[$1]} ]] || return 1
    printf -v now '%(%s)T' -1
    printf -v day '%(%Y%m%d)T' "$now"
    printf -v hm '%(%H%M)T' "$now"
    ((10#$hm >= 10#${bt/:/})) || printf -v day '%(%Y%m%d)T' $((now - 86400))
    _ocs_backup_last "$1"
    [[ $REPLY < "$day-${bt/:/}00" ]]
}

_ocs_backup_cp_nodes() { # kubeconfig -> _NODE_* of the control-plane nodes, _NODE_ERR
    local l
    for l in node-role.kubernetes.io/master node-role.kubernetes.io/control-plane; do
        KUBECONFIG=$1 _ocs_nodes "$l" && return 0
        # the API answered: try the other label; an error (TLS, auth, network) is the same for both
        [[ -n $_NODE_ERR ]] && return 1
    done
    return 1
}

_ocs_last_line() { # text -> last non-empty line, shortened
    local l=${1%$'\n'}
    l=${l##*$'\n'}
    printf '%s' "${l:0:200}"
}

# Credentials of this shell for a cluster (--with-current-user): the active KUBECONFIG of the
# selected cluster, else this terminal session's `ocs login`.
_ocs_backup_user_kc() { # index -> REPLY kubeconfig
    local name=${_OCS_N[$1]}
    if [[ $name == "${OCS_CLUSTER:-}" && -r ${KUBECONFIG:-} && $KUBECONFIG != /dev/null ]]; then
        REPLY=$KUBECONFIG
        return 0
    fi
    _ocs_creds_kc "$name"
    [[ -r $REPLY ]]
}

# kubeadmin password file of a cluster folder -> REPLY ('' if none)
_ocs_kubeadmin_file() { # cluster-folder
    local f
    REPLY=''
    for f in "$1/auth/kubeadmin-password" "$1/auth/kubeadmin"; do
        [[ -r $f && -s $f ]] && { REPLY=$f; return 0; }
    done
    return 1
}

# oc login as kubeadmin into an empty kubeconfig. The API CA is taken from auth/kubeconfig when it has
# one; only on a certificate error the login is repeated without TLS verification (_OCS_KA_TLS=insecure).
# -> _OCS_KA_ERR last error line on failure
_ocs_backup_kubeadmin_login() { # index password-file kubeconfig-out
    local i=$1 pwf=$2 out=$3 d=${_OCS_R[$1]} api=${_OCS_A[$1]} pw ca='' caf='' msg rc
    local -a args=(--server="$api" -u kubeadmin)
    _OCS_KA_ERR='' _OCS_KA_TLS=''
    command -v oc >/dev/null 2>&1 || { _OCS_KA_ERR='oc not found'; return 1; }
    IFS= read -r pw <"$pwf" || [[ -n $pw ]] || { _OCS_KA_ERR="$pwf is empty"; return 1; }
    pw=${pw%$'\r'}
    if [[ -r $d/auth/kubeconfig ]]; then
        ca=$(sed -n 's/^[[:space:]]*certificate-authority-data:[[:space:]]*//p' "$d/auth/kubeconfig" | head -1)
        # next to the kubeconfig: removed together with it (<kubeconfig>.ca) by the caller
        if [[ -n $ca ]] && caf=$out.ca && (umask 077 && : >"$caf"); then
            if printf '%s' "$ca" | base64 -d >"$caf" 2>/dev/null; then
                args+=(--certificate-authority="$caf")
            else
                rm -f -- "$caf"; caf=''
            fi
        fi
    fi
    # password on stdin (printf is a builtin: never visible in ps); stdin is no terminal, so oc does not prompt
    # shellcheck disable=SC2086
    msg=$( (umask 077 && printf '%s\n' "$pw" | KUBECONFIG=$out oc login "${args[@]}" --request-timeout="${OCS_TIMEOUT}s" $OCS_LOGIN_ARGS) 2>&1)
    rc=$?
    if ((rc)) && _ocs_tls_error "$msg"; then
        _ocs_warn "${_OCS_N[i]}: TLS verification failed for kubeadmin login ($(_ocs_last_line "$msg")); retrying without certificate verification"
        _OCS_KA_TLS=insecure
        args=(--server="$api" -u kubeadmin --insecure-skip-tls-verify=true)
        : >"$out"
        # shellcheck disable=SC2086
        msg=$( (umask 077 && printf '%s\n' "$pw" | KUBECONFIG=$out oc login "${args[@]}" --request-timeout="${OCS_TIMEOUT}s" $OCS_LOGIN_ARGS) 2>&1)
        rc=$?
    fi
    pw=''
    # oc login stores only a path to --certificate-authority (relative when next to the kubeconfig):
    # embed it with --flatten. Should that fail, <kubeconfig>.ca stays until the caller removes both.
    if ((rc == 0)) && [[ -n $caf && -s $out ]]; then
        if KUBECONFIG=$out oc config view --raw --flatten >"$out.flat" 2>/dev/null && [[ -s $out.flat ]]; then
            cat -- "$out.flat" >"$out"
        fi
        rm -f -- "$out.flat"
    fi
    if ((rc)) || [[ ! -s $out ]]; then
        _OCS_KA_ERR=$(printf '%s\n' "$msg" | grep -iE 'error|fail|unauthor|denied|refused|timeout|x509' | tail -1)
        _OCS_KA_ERR=${_OCS_KA_ERR:-$(_ocs_last_line "$msg")}
        # the password prompt of oc has no newline and ends up in front of the message
        _OCS_KA_ERR=${_OCS_KA_ERR#Password: }
        return 1
    fi
}

# One backup per cluster at a time (timer and manual runs, any user): flock on <backup folder>/.ocs-backup.lock
_ocs_backup_etcd_one() { # index [user]
    local base fd rc
    _ocs_backup_base "$1"; base=$REPLY
    if [[ -z ${_OCS_R[$1]} ]] || ! command -v flock >/dev/null 2>&1 || ! mkdir -p "$base" 2>/dev/null; then
        _ocs_backup_etcd_run "$@"
        return
    fi
    exec {fd}>>"$base/.ocs-backup.lock" || { _ocs_backup_etcd_run "$@"; return; }
    if ! flock -n "$fd"; then
        exec {fd}>&-
        _ocs_warn "${_OCS_N[$1]}: another etcd backup of this cluster is running, skipped"
        return 2
    fi
    _ocs_backup_etcd_run "$@"; rc=$?
    exec {fd}>&-
    return $rc
}

_ocs_backup_etcd_run() { # index [user]   user: credentials of this shell instead of the cluster folder's
    local i=$1 user=${2:-} name=${_OCS_N[$1]} d=${_OCS_R[$1]} src='' tmpkc key base ts dest m ip rdir rc=0 n who='' tls='' ka=''
    # creds: where the node lookup credentials came from (shown and audited); kaerr: why kubeadmin was not used
    local creds=kubeconfig kaerr='' via=''
    [[ -n $d ]] || { _ocs_warn "$name: no cluster folder ($OCS_ROOT/$name), skipped"; return 2; }
    if [[ -n $user ]]; then
        _ocs_backup_user_kc "$i" || { _ocs_err "$name: not logged in in this session (ocs login $name, or ocs $name)"; return 1; }
        src=$REPLY creds=session
    elif _ocs_kubeadmin_file "$d"; then
        # 1st choice: kubeadmin with auth/kubeadmin-password (the scheduled backups need no personal login)
        ka=$REPLY
    else
        # 2nd choice: the cluster's installer kubeconfig
        src=$d/auth/kubeconfig
        [[ -r $src ]] || { _ocs_err "$name: neither auth/kubeadmin-password nor auth/kubeconfig readable in $d (or use --with-current-user)"; return 1; }
    fi
    _ocs_keyfile "$d" || { _ocs_err "$name: no ssh key in $d/ssh"; return 1; }
    key=$REPLY
    _ocs_backup_base "$i"; base=$REPLY
    mkdir -p "$base" 2>/dev/null && [[ -w $base ]] || { _ocs_err "$name: backup folder not writable: $base"; return 1; }

    # the credentials only find a Ready control-plane node; the backup itself runs over ssh.
    # Normal TLS first; only on a certificate verification error once more without it (warned + audited).
    tmpkc=$(mktemp) || return 1
    if [[ -n $ka ]]; then
        if _ocs_backup_kubeadmin_login "$i" "$ka" "$tmpkc"; then
            # the identity the API reports for the new token (kubeadmin is "kube:admin")
            who=$(KUBECONFIG=$tmpkc oc whoami --request-timeout="${OCS_TIMEOUT}s" 2>/dev/null)
            if [[ -n $who ]]; then
                creds=kubeadmin tls=$_OCS_KA_TLS
            else
                kaerr="login not confirmed by oc whoami"
            fi
        else
            kaerr=$_OCS_KA_ERR
        fi
        if [[ -n $kaerr ]]; then
            src=$d/auth/kubeconfig
            if [[ ! -r $src ]]; then
                rm -f -- "$tmpkc" "$tmpkc.ca"
                _ocs_err "$name: kubeadmin login failed ($kaerr) and $src is not readable"
                _ocs_audit backup "$name" "result=failed creds=none kubeadmin_error=\"$kaerr\""
                return 1
            fi
            _ocs_warn "$name: kubeadmin login failed ($kaerr); using auth/kubeconfig"
            : >"$tmpkc"
        fi
    fi
    [[ -n $src ]] && cp -f -- "$src" "$tmpkc"
    _ocs_backup_cp_nodes "$tmpkc"
    if ((!${#_NODE_N[@]})) && _ocs_tls_error "$_NODE_ERR"; then
        _ocs_warn "$name: TLS verification failed ($(_ocs_last_line "$_NODE_ERR")); retrying without certificate verification"
        tls=insecure
        _ocs_kc_insecure "$tmpkc" && _ocs_backup_cp_nodes "$tmpkc"
    fi
    if [[ -n $user ]]; then
        who=$(KUBECONFIG=$tmpkc _ocs_kctl whoami --request-timeout="${OCS_TIMEOUT}s" 2>/dev/null)
        [[ -n $who ]] || { rm -f -- "$tmpkc" "$tmpkc.ca"; _ocs_err "$name: session login not valid any more (ocs login $name)"; return 1; }
    fi
    # the kubeadmin token is only needed for the lookup: revoke it
    [[ $creds == kubeadmin ]] && KUBECONFIG=$tmpkc oc logout --request-timeout="${OCS_TIMEOUT}s" >/dev/null 2>&1
    rm -f -- "$tmpkc" "$tmpkc.ca"
    local aud="creds=$creds${who:+ as=$who}${tls:+ tls=$tls}${kaerr:+ kubeadmin_error=\"$kaerr\"}"
    ip=''
    for n in "${!_NODE_N[@]}"; do [[ ${_NODE_S[n]} == Ready ]] && { ip=${_NODE_IP[n]}; m=${_NODE_N[n]}; break; }; done
    if [[ -z $ip ]]; then
        if ((${#_NODE_N[@]})); then
            _ocs_err "$name: no control-plane node is Ready"
        elif [[ -n $_NODE_ERR ]]; then
            _ocs_err "$name: cannot list control-plane nodes${who:+ as $who}: $(_ocs_last_line "$_NODE_ERR")"
        elif [[ -n $who ]]; then
            _ocs_err "$name: no control-plane node visible to $who (may $who list nodes, e.g. cluster-reader?)"
        else
            _ocs_err "$name: no control-plane node found (API reachable? kubeconfig valid?)"
        fi
        _ocs_audit backup "$name" "result=failed $aud"
        return 1
    fi

    printf -v ts '%(%Y%m%d-%H%M%S)T' -1
    # never reuse an existing backup folder (two runs within the same second)
    n=1 dest=$base/$ts
    while [[ -e $dest || -e $base/ocs-${dest##*/} ]]; do dest=$base/$ts-$((++n)); done
    ts=${dest##*/}
    rdir=/home/core/assets/backup/ocs-$ts
    _ocs_ssh_opts "$d" "$key"
    _SSH_OPTS+=(-o BatchMode=yes)
    case $creds in
        kubeadmin) via="as $who, auth/kubeadmin-password" ;;
        session) via="as $who, session login" ;;
        *) via="auth/kubeconfig" ;;
    esac
    _ocs_info "$name: etcd backup on $m ($ip) [$via]${tls:+ (TLS not verified)} → $dest"
    if ! ssh "${_SSH_OPTS[@]}" "core@$ip" sudo /usr/local/bin/cluster-backup.sh "$rdir" >"$base/.last.log" 2>&1; then
        _ocs_err "$name: cluster-backup.sh failed (see $base/.last.log)"; rc=1
    elif ! (set -o pipefail; umask 007 && ssh "${_SSH_OPTS[@]}" "core@$ip" sudo tar -cz -C "${rdir%/*}" "${rdir##*/}" | tar -xz -C "$base"); then
        _ocs_err "$name: copying the backup failed"; rc=1
    elif ! mv -- "$base/${rdir##*/}" "$dest"; then
        _ocs_err "$name: could not move the backup into $dest"; rc=1
    fi
    ssh "${_SSH_OPTS[@]}" "core@$ip" sudo rm -rf "$rdir" >/dev/null 2>&1
    if ((rc == 0)) && ! _ocs_backup_complete "$dest"; then
        _ocs_err "$name: incomplete backup (needs non-empty snapshot_*.db and static_kuberesources_*.tar.gz)"; rc=1
    fi
    if ((rc)); then
        rm -rf -- "$dest" "${base:?}/${rdir##*/}"
        _ocs_audit backup "$name" "result=failed $aud"
        return 1
    fi
    chgrp -R "$OCS_GROUP" "$dest" 2>/dev/null
    chmod -R g+rw,o-rwx "$dest" 2>/dev/null
    # retention: newest OCS_BACKUP_KEEP timestamped folders
    mapfile -t n < <(cd "$base" && ls -1d [0-9]*-[0-9]* 2>/dev/null | sort -rV | tail -n +$((OCS_BACKUP_KEEP + 1)))
    ((${#n[@]})) && (cd "$base" && rm -rf -- "${n[@]}")
    _ocs_audit backup "$name" "result=ok dest=$dest $aud"
    _ocs_ok "$name: $(du -sh "$dest" 2>/dev/null | cut -f1) in $dest (kept: $(cd "$base" && ls -1d [0-9]*-[0-9]* | wc -l)/$OCS_BACKUP_KEEP)"
}

_ocs_backup_usage() {
    cat <<EOF
usage: ocs backup etcd [cluster]                              one cluster (default: current / picker)
       ocs backup etcd --all | -s site | -e env | -m regex    all matching clusters, one after the other
       ocs backup etcd --due -s site                          clusters whose "backup" time has passed today
       ocs backup etcd set-timer -s site [--tick MIN]         scheduled backups of a site on this bastion
       ocs backup etcd unset-timer                            remove the timer of this bastion
       ocs backup etcd status [-s site]                       schedule, last backup, today's state
  options : --keep N (default $OCS_BACKUP_KEEP)      aliases: ocs etcd backup ... / ocs etcdbackup ...
            --with-current-user   find the control-plane node with the credentials of this shell
                                  (active cluster / ocs login of this session) instead of
                                  kubeadmin / auth/kubeconfig; manual runs only, the user must be
                                  allowed to list nodes. The node ssh key is still used.
  schedule: clusters.conf columns "site" and "backup" (HH:MM); empty backup = no scheduled backup
  uses    : node lookup: $OCS_ROOT/<cluster>/auth/kubeadmin-password (oc login as kubeadmin, token revoked
            afterwards), else / if that login fails auth/kubeconfig; backup: the ssh/ key
            settings: ${OCS_SYSTEM_CONFIG%/*}/backup.env
  TLS     : the node lookup verifies the API certificate (kubeadmin login: CA from auth/kubeconfig);
            only on a certificate error (x509) it is
            retried once without verification, with a warning and tls=insecure in the audit log
EOF
}

_ocs_backup() { # etcd ...
    local what=${1:-} q='' all=0 due=0 user='' i rc fails=() ok=0 sel=() pat='' envf='' sitef='' cnt
    [[ $what == etcd ]] || { _ocs_backup_usage >&2; return 2; }
    shift
    _ocs_has_help "$@" && { _ocs_backup_usage; return 0; }
    _OCS_BENV_CLI=''
    _ocs_backup_env
    case ${1:-} in
        set-timer | unset-timer)
            if ((EUID != 0)); then
                command -v sudo >/dev/null 2>&1 || { _ocs_err "run as root"; return 1; }
                sudo -- "$_OCS_SELF" backup etcd "$@"
                return
            fi
            if [[ $1 == set-timer ]]; then shift; _ocs_backup_set_timer "$@"; else _ocs_backup_unset_timer; fi
            return ;;
        status) shift; _ocs_backup_status "$@"; return ;;
        -h | --help | help) _ocs_backup_usage; return 0 ;;
    esac
    while (($#)); do
        case $1 in
            --all | -a) all=1 ;;
            --due) due=1 ;;
            -s | --site) sitef=${2:-}; shift ;;
            -e | --env) envf=${2:-}; shift ;;
            -m | --match) pat=${2:-}; shift ;;
            --keep) OCS_BACKUP_KEEP=${2:-}; shift ;;
            --with-current-user | --current-user) user=1 ;;
            -*) _ocs_backup_usage >&2; return 2 ;;
            *) q=$1 ;;
        esac
        shift
    done
    [[ $OCS_BACKUP_KEEP =~ ^[0-9]+$ ]] && ((OCS_BACKUP_KEEP > 0)) || { _ocs_err "--keep must be > 0"; return 2; }
    if [[ -n $user ]] && ((due)); then
        _ocs_err "--with-current-user is for manual runs; scheduled backups use <cluster>/auth/kubeconfig"; return 2
    fi
    command -v ssh >/dev/null 2>&1 || { _ocs_err "ssh not found"; return 1; }
    _ocs_load || return 1

    if ((due)); then
        # the timer of a bastion only ever handles its own site
        [[ -n $sitef ]] || { _ocs_err "--due needs -s <site>"; return 2; }
        _ocs_filters "$pat" "$envf" "$sitef" || return 1
        for i in "${!_OCS_N[@]}"; do
            _ocs_backup_due "$i" || continue
            _ocs_backup_tries "${_OCS_N[i]}"
            ((REPLY >= OCS_BACKUP_RETRIES)) && continue
            sel+=("$i")
        done
        ((${#sel[@]})) || return 0
    elif ((all)) || [[ -n $pat || -n $envf || -n $sitef ]]; then
        [[ -z $q ]] || { _ocs_err "give either a cluster name or --all / -s / -e / -m"; return 2; }
        _ocs_filters "$pat" "$envf" "$sitef" || return 1
        for i in "${!_OCS_N[@]}"; do
            if [[ -n ${_OCS_R[i]} ]]; then sel+=("$i"); else _ocs_warn "${_OCS_N[i]}: no cluster folder, skipped"; fi
        done
        ((${#sel[@]})) || { _ocs_err "no matching cluster has a folder in $OCS_ROOT"; return 1; }
    else
        _ocs_target "$q" || return 1
        sel=("$REPLY")
    fi

    # one after the other: never several etcd backups at the same time
    for i in "${sel[@]}"; do
        _ocs_backup_etcd_one "$i" "$user"; rc=$?
        if ((rc == 0)); then
            ((ok++))
            ((due)) && _ocs_backup_tries "${_OCS_N[i]}" reset
        elif ((rc == 1)); then
            fails+=("${_OCS_N[i]}")
            if ((due)); then
                _ocs_backup_tries "${_OCS_N[i]}" inc; cnt=$REPLY
                if ((cnt >= OCS_BACKUP_RETRIES)); then
                    _ocs_err "${_OCS_N[i]}: giving up for today after $cnt attempts"
                else
                    _ocs_warn "${_OCS_N[i]}: attempt $cnt/$OCS_BACKUP_RETRIES failed, retried next run"
                fi
            fi
        fi
    done
    if ((${#fails[@]})); then _ocs_err "etcd backup failed: ${fails[*]}"; return 1; fi
    ((${#sel[@]} > 1 || due)) && _ocs_ok "etcd backups done: $ok cluster(s)"
    return 0
}

_ocs_backup_timer_site() { # -> REPLY site of this bastion's timer ('' if none)
    REPLY=$(sed -n 's/^ExecStart=.* --due -s \([^ ]*\).*/\1/p' /etc/systemd/system/ocs-etcd-backup.service 2>/dev/null | head -1)
}

_ocs_backup_set_timer() { # -s site [--tick MIN]
    local site='' tick=${OCS_BACKUP_TICK:-10} u=/etc/systemd/system bin i cnt=0 none=()
    while (($#)); do
        case $1 in
            -s | --site) site=${2:-}; shift ;;
            --tick) tick=${2:-}; shift ;;
            *) _ocs_backup_usage >&2; return 2 ;;
        esac
        shift
    done
    [[ $site =~ ^[A-Za-z0-9._,-]+$ ]] || { _ocs_err "usage: ocs backup etcd set-timer -s <site> [--tick MIN]"; return 2; }
    [[ $tick =~ ^[0-9]+$ ]] && ((tick >= 1 && tick <= 60)) || { _ocs_err "--tick: minutes 1-60"; return 2; }
    _ocs_load || return 1
    _ocs_filters '' '' "$site" || { _ocs_err "set the site column in clusters.conf first (ocs edit -s)"; return 1; }
    for i in "${!_OCS_N[@]}"; do
        if [[ -n ${_OCS_B[i]} ]]; then ((cnt++)); else none+=("${_OCS_N[i]}"); fi
    done
    bin=$(command -v ocs 2>/dev/null || echo /usr/local/bin/ocs)
    [[ $bin == /* ]] || bin=/usr/local/bin/ocs
    if [[ ! -d $u ]]; then
        _ocs_warn "no systemd: add a cron entry instead:  */$tick * * * * root $bin backup etcd --due -s $site"
        return 0
    fi
    cat >"$u/ocs-etcd-backup.service" <<UNITEOF
[Unit]
Description=ocs: scheduled etcd backups of site $site
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=HOME=/root NO_COLOR=1
EnvironmentFile=-${OCS_SYSTEM_CONFIG%/*}/backup.env
ExecStart=$bin backup etcd --due -s $site
Nice=10
UNITEOF
    cat >"$u/ocs-etcd-backup.timer" <<UNITEOF
[Unit]
Description=ocs etcd backup check every $tick min (site $site)

[Timer]
OnBootSec=3min
# first run 1 min after the timer starts: OnUnitActiveSec alone never fires when the service
# has not run yet, and OnBootSec has long passed when the timer is enabled on a running host
OnActiveSec=1min
OnUnitActiveSec=${tick}min
AccuracySec=30s
Persistent=true

[Install]
WantedBy=timers.target
UNITEOF
    if [[ -d /run/systemd/system ]]; then
        if systemctl daemon-reload && systemctl enable ocs-etcd-backup.timer >/dev/null 2>&1 && systemctl restart ocs-etcd-backup.timer; then
            _ocs_ok "ocs-etcd-backup.timer: site $site, checked every $tick min"
        else
            _ocs_warn "could not enable ocs-etcd-backup.timer"
        fi
    else
        _ocs_warn "systemd not running: units written to $u, timer not active"
    fi
    _ocs_info "$cnt cluster(s) of site $site have a backup time${none:+; without (manual only): ${none[*]}}"
    _ocs_backup_status -s "$site"
}

_ocs_backup_unset_timer() {
    local u=/etc/systemd/system
    [[ -f $u/ocs-etcd-backup.timer ]] || { _ocs_info "no backup timer on this bastion"; return 0; }
    systemctl disable --now ocs-etcd-backup.timer >/dev/null 2>&1
    rm -f -- "$u/ocs-etcd-backup.timer" "$u/ocs-etcd-backup.service"
    systemctl daemon-reload >/dev/null 2>&1
    _ocs_ok "backup timer removed from this bastion"
}

_ocs_backup_status() { # [-s site]
    local site='' tsite i last when state w=4 hm kept tries
    [[ ${1:-} == -s || ${1:-} == --site ]] && site=${2:-}
    _ocs_backup_env
    _ocs_backup_timer_site; tsite=$REPLY
    if [[ -n $tsite ]]; then
        printf '%s⎈ etcd backup%s  timer on this bastion: site %s%s%s' "$_oc_c" "$_oc_0" "$_oc_b" "$tsite" "$_oc_0"
        [[ -d /run/systemd/system ]] && printf ', %s' "$(systemctl is-active ocs-etcd-backup.timer 2>/dev/null)"
        printf '\n'
    else
        printf '%s⎈ etcd backup%s  %sno timer on this bastion (ocs backup etcd set-timer -s <site>)%s\n' "$_oc_c" "$_oc_0" "$_oc_d" "$_oc_0"
    fi
    site=${site:-$tsite}
    _ocs_load || return 1
    if [[ -n $site ]]; then _ocs_filters '' '' "$site" || return 1; fi
    for i in "${!_OCS_N[@]}"; do ((${#_OCS_N[i]} > w)) && w=${#_OCS_N[i]}; done
    printf -v hm '%(%H%M)T' -1
    # KEPT: backup folders / OCS_BACKUP_KEEP (the folders retention counts; older ones are removed)
    printf '%s  %-*s  %-6s  %-6s  %-19s  %-7s  %s%s\n' "$_oc_d" "$w" NAME SITE BACKUP "LAST BACKUP" KEPT TODAY "$_oc_0"
    for i in "${!_OCS_N[@]}"; do
        when=- last='' kept=-
        if [[ -n ${_OCS_R[i]} ]]; then
            _ocs_backup_last "$i"; last=$REPLY
            [[ -n $last ]] && when="${last:0:4}-${last:4:2}-${last:6:2} ${last:9:2}:${last:11:2}:${last:13:2}"
            _ocs_backup_base "$i"
            kept=$(cd "$REPLY" 2>/dev/null && ls -1d [0-9]*-[0-9]* 2>/dev/null | wc -l)
            kept="${kept:-0}/$OCS_BACKUP_KEEP"
        fi
        _ocs_backup_tries "${_OCS_N[i]}"; tries=$REPLY
        # same rule as the timer (--due), incl. a missed run of yesterday
        if [[ -z ${_OCS_R[i]} ]]; then
            state="${_oc_d}no folder${_oc_0}"
        elif [[ -z ${_OCS_B[i]} ]]; then
            state="${_oc_d}not scheduled (manual only)${_oc_0}"
        elif ! _ocs_backup_due "$i"; then
            if ((10#$hm >= 10#${_OCS_B[i]/:/})); then
                state="${_oc_g}✓ done${_oc_0}"
            else
                state="${_oc_c}planned ${_OCS_B[i]}${_oc_0}"
            fi
        elif ((tries >= OCS_BACKUP_RETRIES)); then
            state="${_oc_r}✗ failed ${tries}x, gave up for today${_oc_0}"
        elif ((tries)); then
            state="${_oc_r}✗ failed ${tries}x${_oc_0}, retry next run"
        else
            state="${_oc_y}due, next run${_oc_0}"
        fi
        printf '  %s%-*s%s  %-6s  %-6s  %-19s  %-7s  %s\n' "$_oc_b" "$w" "${_OCS_N[i]}" "$_oc_0" "${_OCS_S[i]:--}" "${_OCS_B[i]:--}" "$when" "$kept" "$state"
    done
}

# ------------------------------------------------------------------ migrate ---

_ocs_migrate() { # cluster src-dir [--ssh-key file] [--version x.y.z] [--apply] [--link]
    local name='' src='' key='' ver='' apply=0 link=0 d f rel m='' plan=() k ps
    while (($#)); do
        case $1 in
            --ssh-key) key=$2; shift ;;
            --version) ver=$2; shift ;;
            --apply) apply=1 ;;
            --link) link=1 apply=1 ;;
            -*) _ocs_err "unknown option $1"; return 2 ;;
            *) if [[ -z $name ]]; then name=$1; else src=${1%/}; fi ;;
        esac
        shift
    done
    [[ -n $name && -d $src ]] || {
        _ocs_err "usage: ocs migrate <cluster> <old-dir> [--ssh-key file] [--version x.y.z] [--apply] [--link]"; return 2; }
    [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || { _ocs_err "bad cluster name"; return 2; }
    src=$(cd "$src" && pwd -P) || return 1
    d=$OCS_ROOT/$name
    [[ $src == "$d" || $src == "$d"/* ]] && { _ocs_err "source is inside the target"; return 1; }

    # plan entries: "source<TAB>destination (relative to the cluster folder)"
    while IFS= read -r f; do
        rel=${f#"$src"/}
        case ${f##*/} in
            kubeconfig | kubeadmin-password) [[ $rel == */auth/* || $rel == auth/* ]] && plan+=("$f"$'\t'"auth/${f##*/}") ;;
            install-config.yaml* | install-config*.yaml*) plan+=("$f"$'\t'"secrets/${f##*/}") ;;
            agent-config.yaml*) plan+=("$f"$'\t'"install/agent-config.yaml") ;;
            metadata.json | .openshift_install_state.json | .openshift_install.log | *.ign | terraform.*)
                [[ $rel == openshift/* || $rel == */openshift/* || $rel == */auth/* ]] || plan+=("$f"$'\t'"workdir/${f##*/}") ;;
            id_rsa | id_ed25519 | id_ecdsa | id_rsa.pub | id_ed25519.pub | id_ecdsa.pub | known_hosts)
                plan+=("$f"$'\t'"ssh/${f##*/}") ;;
            pull-secret*.json | pull-secret*.txt) plan+=("$f"$'\t'"secrets/pull-secret.json") ;;
        esac
        [[ $rel == openshift/*.y*ml || $rel == */openshift/*.y*ml ]] && [[ ${f##*/} != 99_openshift-cluster-api* ]] &&
            plan+=("$f"$'\t'"install/openshift/${f##*/}")
    done < <(find "$src" -maxdepth 4 \( -name .cache -o -name .local -o -name .config \) -prune -o -type f -print 2>/dev/null | sort)
    if [[ -n $key ]]; then
        [[ -r $key ]] || { _ocs_err "cannot read $key"; return 1; }
        plan+=("$key"$'\t'"ssh/${key##*/}")
        [[ -r $key.pub ]] && plan+=("$key.pub"$'\t'"ssh/${key##*/}.pub")
    fi
    ((${#plan[@]})) || { _ocs_err "nothing recognisable in $src (auth/, install-config*.yaml, metadata.json, ssh keys ...)"; return 1; }

    [[ -f $src/metadata.json ]] && m=$(grep -oE '"(baremetal|none|vsphere|aws|gcp|azure)"' "$src/metadata.json" | head -1 | tr -d '"')
    case $m in baremetal) m=ipi ;; none) m=upi ;; '') m=ipi ;; esac

    printf '%s⎈ migrate%s %s → %s  %s(method %s)%s\n' "$_oc_c" "$_oc_0" "$src" "$d" "$_oc_d" "$m" "$_oc_0" >&2
    for f in "${plan[@]}"; do printf '   %s%s%s → %s\n' "$_oc_d" "${f%%$'\t'*}" "$_oc_0" "${f#*$'\t'}" >&2; done
    printf '   %s+ install/install-config.yaml with {{PULL_SECRET}}, secrets/pull-secret.json extracted%s\n' "$_oc_d" "$_oc_0" >&2
    ((apply)) || { _ocs_info "dry run. Re-run with --apply (copy) or --link (copy, then replace $src by a symlink)"; return 0; }

    _ocs_root_ensure || return 1
    (
        umask 007
        for k in "${_OCS_SUBDIRS[@]}"; do mkdir -p "$d/$k" || exit 1; done
        for f in "${plan[@]}"; do
            mkdir -p "$d/$(dirname "${f#*$'\t'}")" && cp -p -- "${f%%$'\t'*}" "$d/${f#*$'\t'}" || exit 1
        done
    ) || { _ocs_err "copy failed"; return 1; }
    [[ -f $d/install/method ]] || printf '%s\n' "$m" >"$d/install/method"
    if [[ -n $ver ]]; then
        printf '%s\n' "$ver" >"$d/install/version"; ln -sfn "../tools/$ver" "$d/bin"
    fi

    # git-safe install-config: pull secret → secrets/pull-secret.json, placeholder in install/
    for f in "$d"/secrets/install-config*.yaml*; do
        [[ -f $f && ! -e $d/install/install-config.yaml ]] || continue
        ps=$(sed -n "s/^pullSecret:[[:space:]]*'\(.*\)'[[:space:]]*$/\1/p" "$f" | head -1)
        [[ -z $ps ]] && ps=$(sed -n 's/^pullSecret:[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$f" | head -1)
        [[ -n $ps && ! -e $d/secrets/pull-secret.json ]] && (umask 007 && printf '%s\n' "$ps" >"$d/secrets/pull-secret.json")
        sed -E "s/^(pullSecret:).*/\1 '{{PULL_SECRET}}'/; s/^([[:space:]]*password:).*/\1 '{{BMC_PASSWORD}}'/" "$f" >"$d/install/install-config.yaml"
        _ocs_warn "install/install-config.yaml: pull secret and BMC passwords replaced by placeholders; check before committing"
    done
    [[ -e $d/secrets/values.env ]] || printf '# {{KEY}} values for install/*.yaml\nBMC_PASSWORD=\n' >"$d/secrets/values.env"
    [[ -e $d/ssh/known_hosts ]] || : >"$d/ssh/known_hosts"

    _ocs_root_init >/dev/null 2>&1
    _ocs_perms_dir "$d"
    _ocs_git_add "$d"
    if ((link)); then
        f="$src.pre-ocs-$(printf '%(%Y%m%d)T' -1)"
        if mv -- "$src" "$f" 2>/dev/null && ln -s -- "$d" "$src"; then
            _ocs_ok "$src → $d (original kept in $f)"
        else
            _ocs_warn "could not replace $src by a symlink (permissions?)"
        fi
    fi
    _ocs_audit migrate "$name" "src=$src"
    _ocs_ok "migrated into $d"
    printf '   clusters.conf: leave the kubeconfig column of %s empty to use %s/auth/kubeconfig (ocs edit -s)\n' "$name" "$d" >&2
}

# --------------------------------------------------------------------- sync ---
#
# Two-way sync of OCS_ROOT and /etc/ocs between two bastions (rsync over ssh, run as root).
#
# Each run, under a lock held on both sides:
#   1. scan both sides (type, size, mtime, mode, owner, group, link target)
#   2. compare each side with the common baseline of the last successful run:
#        changed on one side only          -> copied / deleted on the other side
#        changed on both, now identical    -> nothing
#        changed on both, different        -> conflict: newer mtime wins, the loser goes to conflicts/
#        deleted on one side, changed on other -> the change wins (no data loss)
#        no baseline (first run)           -> union, newer wins, nothing is deleted
#   3. deletions are moved to trash/, never removed directly
#   4. rsync -aHAX of the selected paths only (delta transfer, temp file + rename: no partial files)
#   5. rescan; paths identical on both sides form the new baseline (stored on both sides).
#      An interrupted run leaves the old baseline, so the next run simply resumes.
# Files written in the last OCS_SYNC_SETTLE seconds are left for the next run.
# A run that would delete more than OCS_SYNC_MAX_DELETE % of the files is refused (--force).

# 2: .git and backup.env are no longer synced (both sides must exclude the same paths)
OCS_SYNC_PROTO=3

_ocs_sync_log() { # level message
    local f=$OCS_SYNC_DIR/sync.log
    case $1 in
        err) _ocs_err "$2" ;;
        warn) _ocs_warn "$2" ;;
        ok) _ocs_ok "$2" ;;
        *) [[ -n ${_OCS_SYNC_QUIET:-} ]] || _ocs_info "$2" ;;
    esac
    printf '%(%F %T %z)T %-4s %s\n' -1 "$1" "$2" >>"$f" 2>/dev/null
    command -v logger >/dev/null 2>&1 && logger -t ocs-sync -- "$1: $2" 2>/dev/null
    return 0
}

_ocs_sync_env() { # load /etc/ocs/sync.env (never synced: it names the peer)
    local f=${OCS_SYSTEM_CONFIG%/*}/sync.env line
    _OCS_SYNC_ENV=$f
    [[ -r $f ]] || return 0
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^[[:space:]]*(OCS_SYNC_[A-Z_]+)=[\"\']?([^\"\']*)[\"\']?[[:space:]]*$ ]] || continue
        printf -v "${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[2]}"
    done <"$f"
}

_ocs_sync_env_set() { # KEY value  (rewrites one line of sync.env, keeps the rest)
    local f=$_OCS_SYNC_ENV tmp
    tmp=$(mktemp "$f.XXXX") || return 1
    { [[ -r $f ]] && grep -v "^$1=" "$f"; printf '%s=%s\n' "$1" "$2"; } >"$tmp"
    chmod 0644 "$tmp" && mv -f -- "$tmp" "$f"
}

_ocs_sync_trees() { _ST_ID=(root etc) _ST_DIR=("${OCS_ROOT%/}" "${OCS_SYSTEM_CONFIG%/*}"); }

_ocs_sync_treedir() { # id -> REPLY
    local i
    _ocs_sync_trees
    for i in "${!_ST_ID[@]}"; do [[ ${_ST_ID[i]} == "$1" ]] && { REPLY=${_ST_DIR[i]}; return 0; }; done
    return 1
}

# tree<TAB>path<TAB>type<TAB>size<TAB>mtime<TAB>mode<TAB>user<TAB>group<TAB>link<TAB>selinux<TAB>acl
# "#OK<TAB>tree" after each tree; "#NOSEL" / "#NOACL" when this host cannot report labels / ACLs
# (both sides then leave that attribute out of the comparison). acl: extended entries only ("" = none).
_ocs_sync_scan() {
    local i d zfmt='%Z' acl=1 bad=$'*[\t\n]*'
    if ! { command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; }; then zfmt='-'; echo '#NOSEL'; fi
    command -v getfacl >/dev/null 2>&1 || { acl=0; echo '#NOACL'; }
    _ocs_sync_trees
    for i in "${!_ST_ID[@]}"; do
        d=${_ST_DIR[i]}
        [[ -d $d ]] || { printf '#MISSING\t%s\n' "${_ST_ID[i]}"; continue; }
        {
            if ((acl)); then
                getfacl -R -s -E -p -P -- "$d" 2>/dev/null | awk -v root="$d/" '
                    function unesc(s,  o, i) { o = ""
                        while ((i = match(s, /\\[0-7][0-7][0-7]/)) > 0) {
                            o = o substr(s, 1, i - 1) sprintf("%c", substr(s, i + 1, 1) * 64 + substr(s, i + 2, 1) * 8 + substr(s, i + 3, 1))
                            s = substr(s, i + 4) }
                        return o s }
                    /^# file: / { p = unesc(substr($0, 9)); p = (index(p, root) == 1) ? substr(p, length(root) + 1) : ""; a = ""; next }
                    /^#/ { next }
                    /^$/ { if (p != "") print "#A\t" p "\t" a; p = ""; next }
                    { a = a (a == "" ? "" : ",") $0 }
                    END { if (p != "") print "#A\t" p "\t" a }'
            fi
            find "$d" -mindepth 1 \( -name .ocs-sync -o -name '*.swp' -o -name '*~' -o -name '.*.tmp' \
                -o -name 'index.lock' -o -name .ocs-backup.lock -o -name "$bad" -o -path "$d/sync.env" -o -path "$d/sync.env.*" \
                -o -path "${OCS_ROOT%/}/.git" -o -path "${OCS_SYSTEM_CONFIG%/*}/backup.env" \) -prune \
                -o -printf "${_ST_ID[i]}\t%P\t%y\t%s\t%T@\t%m\t%u\t%g\t%l\t$zfmt\n"
        } | awk -F'\t' '$1 == "#A" { zA[$2] = $3; next } { print $0 "\t" (($2 in zA) ? zA[$2] : "") }'
        ((PIPESTATUS[0])) && continue
        printf '#OK\t%s\n' "${_ST_ID[i]}"
    done
}

# current type/size/mtime of paths (stdin, one per line) of a tree -> "path<TAB>type<TAB>size<TAB>mtime"
# (missing paths are not printed)
_ocs_sync_stat() { # tree
    local d p
    _ocs_sync_treedir "$1" || return 1
    d=$REPLY
    while IFS= read -r p; do _ocs_sync_safe_path "$p" && printf '%s\0' "$d/$p"; done |
        xargs -0r bash -c 'find "$@" -maxdepth 0 -printf "%p\t%y\t%s\t%T@\n" 2>/dev/null; exit 0' ocs-stat |
        awk -v r="$d/" 'index($0, r) == 1 { print substr($0, length(r) + 1) }'
}

# content checksums: stdin "tree<TAB>path" -> "tree<TAB>path<TAB>sha256" (regular files only)
_ocs_sync_sums() {
    local tree p
    while IFS=$'\t' read -r tree p; do
        _ocs_sync_treedir "$tree" && _ocs_sync_safe_path "$p" || continue
        [[ -f $REPLY/$p && ! -L $REPLY/$p ]] || continue
        printf '%s\t%s\t%s\n' "$tree" "$p" "$(sha256sum <"$REPLY/$p" | cut -d' ' -f1)"
    done
}

# Lock = lease: the running sync renews it every OCS_SYNC_LEASE_RENEW seconds (both hosts).
# A holder of this host is taken over only when its process is gone; a holder of the other host
# only when the lease was not renewed for OCS_SYNC_LEASE seconds.
OCS_SYNC_LEASE=1800 OCS_SYNC_LEASE_RENEW=300
_ocs_sync_lock() { # holder
    local d=$OCS_SYNC_DIR/lock age now h stale=0
    { mkdir -p "$OCS_SYNC_DIR" && chmod 0700 "$OCS_SYNC_DIR"; } || return 1
    if ! mkdir "$d" 2>/dev/null; then
        printf -v now '%(%s)T' -1
        age=$(stat -c %Y "$d" 2>/dev/null || echo "$now")
        h=$(cat "$d/holder" 2>/dev/null)
        # holder is "<host>:<pid>"
        if [[ ${h%:*} == "$(_ocs_sync_host)" && ${h##*:} =~ ^[0-9]+$ ]]; then
            kill -0 "${h##*:}" 2>/dev/null || stale=1
        elif ((now - age > OCS_SYNC_LEASE)); then
            stale=1
        fi
        if ((stale)); then
            rm -rf -- "$d"
            mkdir "$d" 2>/dev/null || { echo "BUSY"; return 1; }
        else
            echo "BUSY $(cat "$d/holder" 2>/dev/null)"
            return 1
        fi
    fi
    printf '%s\n' "$1" >"$d/holder"
    echo OK
}

_ocs_sync_touch() { # holder  -> renew the lease
    local d=$OCS_SYNC_DIR/lock
    [[ $(cat "$d/holder" 2>/dev/null) == "$1" ]] && touch -- "$d"
    return 0
}

_ocs_sync_unlock() { # holder
    local d=$OCS_SYNC_DIR/lock
    [[ $(cat "$d/holder" 2>/dev/null) == "$1" ]] && rm -rf -- "$d"
    return 0
}

_ocs_sync_safe_path() { [[ -n $1 && $1 != /* && /$1/ != */../* && $1 != *$'\n'* ]]; }

# stdin: "del|bak<TAB>tree<TAB>path"; deletions go to trash/<ts>, replaced paths to conflicts/<ts>
# prints "<moved> <failed>"; fails when a path could not be moved aside
_ocs_sync_ops() { # timestamp
    local ts=$1 op tree p d src dst moved=0 failed=0 dlist=()
    [[ $ts =~ ^[0-9-]+$ ]] || { echo "bad timestamp" >&2; return 1; }
    while IFS=$'\t' read -r op tree p; do
        _ocs_sync_treedir "$tree" || continue
        d=$REPLY
        _ocs_sync_safe_path "$p" || continue
        src=$d/$p
        [[ -e $src || -L $src ]] || continue
        case $op in
            bak) dst=$OCS_SYNC_DIR/conflicts/$ts${d}/$p ;;
            del)
                if [[ -d $src && ! -L $src ]]; then dlist+=("$tree/$p"); continue; fi
                dst=$OCS_SYNC_DIR/trash/$ts${d}/$p
                ;;
            *) continue ;;
        esac
        if mkdir -p -- "${dst%/*}" && mv -f -- "$src" "$dst"; then moved=$((moved + 1)); else failed=$((failed + 1)); fi
    done
    # deleted folders: only when empty (anything new inside was kept on purpose)
    if ((${#dlist[@]})); then
        while IFS= read -r p; do
            _ocs_sync_treedir "${p%%/*}" || continue
            # keep the (empty) folder in trash too, so a restore brings the whole structure back
            rmdir -- "$REPLY/${p#*/}" 2>/dev/null && moved=$((moved + 1)) && mkdir -p -- "$OCS_SYNC_DIR/trash/$ts$REPLY/${p#*/}"
        done < <(printf '%s\n' "${dlist[@]}" | sort -r)
    fi
    echo "$moved $failed"
    ((failed == 0))
}

_ocs_sync_gc() { # remove trash/conflicts older than OCS_SYNC_KEEP_DAYS
    local k
    for k in trash conflicts; do
        [[ -d $OCS_SYNC_DIR/$k ]] && find "$OCS_SYNC_DIR/$k" -mindepth 1 -maxdepth 1 -type d \
            -mtime +"$OCS_SYNC_KEEP_DAYS" -exec rm -rf {} + 2>/dev/null
    done
    return 0
}

_ocs_sync_host() { hostname -f 2>/dev/null || uname -n; }

# Runs on the peer as the forced command of the sync key: only these operations are possible.
_ocs_sync_agent() {
    local cmd=${SSH_ORIGINAL_COMMAND:-$*} a last
    ((EUID == 0)) || { echo "ocs sync-agent must run as root" >&2; return 1; }
    _ocs_sync_env
    set -f
    # shellcheck disable=SC2086
    set -- $cmd
    set +f
    case ${1:-} in
        hello)
            printf 'proto=%s version=%s host=%s time=%(%s)T root=%s etc=%s rsync=%s group=%s\n' "$OCS_SYNC_PROTO" \
                "$OCS_VERSION" "$(_ocs_sync_host)" -1 "$OCS_ROOT" "${OCS_SYSTEM_CONFIG%/*}" \
                "$(command -v rsync >/dev/null && echo yes || echo no)" \
                "$({ getent group "$OCS_GROUP" 2>/dev/null || grep "^$OCS_GROUP:" /etc/group; } | cut -d: -f3 | head -1)" ;;
        scan) _ocs_sync_scan ;;
        lock) [[ ${2:-} =~ ^[A-Za-z0-9._:-]+$ ]] && _ocs_sync_lock "$2" ;;
        unlock) [[ ${2:-} =~ ^[A-Za-z0-9._:-]+$ ]] && _ocs_sync_unlock "$2" ;;
        touch) [[ ${2:-} =~ ^[A-Za-z0-9._:-]+$ ]] && _ocs_sync_touch "$2" ;;
        stat) [[ ${2:-} =~ ^[a-z]+$ ]] && _ocs_sync_stat "$2" ;;
        sums) _ocs_sync_sums ;;
        state-get) [[ ${2:-} =~ ^[A-Za-z0-9._-]+$ ]] && cat -- "$OCS_SYNC_DIR/state.$2" 2>/dev/null; return 0 ;;
        state-put)
            [[ ${2:-} =~ ^[A-Za-z0-9._-]+$ ]] || return 1
            { mkdir -p "$OCS_SYNC_DIR" && chmod 0700 "$OCS_SYNC_DIR"; } && cat >"$OCS_SYNC_DIR/state.$2.new" &&
                mv -f -- "$OCS_SYNC_DIR/state.$2.new" "$OCS_SYNC_DIR/state.$2" && echo OK ;;
        ops) _ocs_sync_ops "${2:-}" ;;
        gc) _ocs_sync_gc ;;
        rsync)
            # only rsync servers on the synced trees, backups only below OCS_SYNC_DIR
            [[ ${2:-} == --server ]] || { echo "refused" >&2; return 1; }
            last=${*: -1}; last=${last%/}
            [[ $last == "${OCS_ROOT%/}" || $last == "${OCS_SYSTEM_CONFIG%/*}" ]] || { echo "refused path $last" >&2; return 1; }
            for a; do
                [[ $a == --backup-dir=* && ${a#*=} != "$OCS_SYNC_DIR"/* ]] && { echo "refused backup dir" >&2; return 1; }
            done
            exec "$@" ;;
        *) echo "ocs sync-agent: refused '${cmd:0:60}'" >&2; return 1 ;;
    esac
}

_ocs_sync_sshcmd() { # -> _SSH (array) and _SSH_STR (for rsync -e)
    # shellcheck disable=SC2206
    _SSH=($OCS_SYNC_SSH -i "$OCS_SYNC_DIR/id_ed25519" -o BatchMode=yes -o IdentitiesOnly=yes
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$OCS_SYNC_DIR/known_hosts"
        -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4
        -o ControlMaster=auto -o ControlPath="$OCS_SYNC_DIR/cm-%r@%h:%p" -o ControlPersist=120)
    printf -v _SSH_STR '%q ' "${_SSH[@]}"
}

_ocs_sync_peer() { "${_SSH[@]}" "root@$_OCS_PEER" "$@"; }

# Drop the paths of a transfer list whose destination changed since the scan (type, size or file
# mtime). Paths moved aside on purpose (ops list) are expected to be absent. -> REPLY dropped count
_ocs_sync_revalidate() { # tree scan-of-destination ops-of-destination current list
    local n
    n=$(awk -F'\t' -v t="$1" -v keep="$5.keep" '
        FILENAME==ARGV[1] { if ($1==t) zE[$2]=($3=="d") ? "d" : $3"\t"$4"\t"$5; next }
        FILENAME==ARGV[2] { if ($2==t) zE[$3]="-"; next }
        FILENAME==ARGV[3] { zC[$1]=($2=="d") ? "d" : $2"\t"$3"\t"$4; next }
        { e=($0 in zE) ? zE[$0] : "-"; c=($0 in zC) ? zC[$0] : "-"
          if (e==c) print > keep; else n++ }
        END { print n+0 }' "$2" "$3" "$4" "$5")
    if [[ -f $5.keep ]]; then mv -f -- "$5.keep" "$5"; else : >"$5"; fi
    REPLY=${n:-0}
}

# awk signature of a scan line (fields 3..11, tab-joined): content + metadata, directory mtimes ignored.
# old=1: signature of protocol 2 (no SELinux label / ACL), used against baselines written by it.
# nosel / noacl: a side cannot report labels / ACLs, so they are not compared at all.
_OCS_SYNC_AWK_SIG='function sg(v, old,  a, x, r){ split(v, a, "\t"); x=a[3]; sub(/\..*/,"",x)
  if(a[1]=="d") r=a[1]"|"a[4]"|"a[5]"|"a[6]; else if(a[1]=="l") r=a[1]"|"a[5]"|"a[6]"|"a[7]
  else r=a[1]"|"a[2]"|"x"|"a[4]"|"a[5]"|"a[6]
  if(!old && a[1]!="l"){ if(!nosel) r=r"|"a[8]; if(!noacl) r=r"|"a[9] }
  return r }
  function fv(){ return $3"\t"$4"\t"$5"\t"$6"\t"$7"\t"$8"\t"$9"\t"$10"\t"$11 }'

# awk note: names like RS, RT, FS, NR are gawk built-ins; arrays use a "z" prefix
# "same<TAB>tree<TAB>path<TAB>push|pull": changed on both sides to equal metadata; the caller compares
# the contents and treats a difference as a conflict (winner: push = this side newer, pull = peer newer).
_ocs_sync_plan() { # base local remote now localwins-on-tie
    awk -F'\t' -v now="$4" -v settle="$OCS_SYNC_SETTLE" -v tie="$5" "$_OCS_SYNC_AWK_SIG"'
    { f = (FILENAME==ARGV[1]) ? 1 : (FILENAME==ARGV[2]) ? 2 : 3 }
    /^#NOSEL/ { if (f > 1) nosel=1; next }
    /^#NOACL/ { if (f > 1) noacl=1; next }
    /^#/ { next }
    { k=$1"\t"$2; zK[k]=1 }
    f==1 { zBV[k]=fv(); zBO[k]=(NF < 11); next }
    f==2 { zLV[k]=fv(); zLT[k]=$3; zLM[k]=$5+0; next }
    f==3 { zRV[k]=fv(); zRT[k]=$3; zRM[k]=$5+0; next }
    END {
      for (k in zK) {
        old=(k in zBO)?zBO[k]:0
        b=(k in zBV)?sg(zBV[k],old):""; l=(k in zLV)?sg(zLV[k],old):""; r=(k in zRV)?sg(zRV[k],old):""
        L=(k in zLV)?sg(zLV[k],0):""; R=(k in zRV)?sg(zRV[k],0):""
        lc=(l!=b); rc=(r!=b)
        if (!lc && !rc) {
          # baseline of protocol 2: label / ACL differences between the sides are settled once
          if (!old || L==R) continue
          lc=1; rc=1
        }
        inflight=((lc && zLT[k]=="f" && zLM[k]>now-settle) || (rc && zRT[k]=="f" && zRM[k]>now-settle))
        if (lc && rc && L==R) {
          # identical metadata on both sides: only a both-sides change of a file needs a content check
          if (b!="" && zLT[k]=="f") {
            if (inflight) print "skip\t"k
            else print "same\t"k"\t"((zLM[k]>zRM[k] || (zLM[k]==zRM[k] && tie)) ? "push" : "pull")
          }
          continue
        }
        if (inflight) { print "skip\t"k; continue }
        l=L; r=R
        if (lc && !rc) {
          if (l=="") print "rdel\t"k
          else { if (r!="" && zRT[k]!=zLT[k]) print "rbak\t"k; print "push\t"k }
          continue
        }
        if (rc && !lc) {
          if (r=="") print "ldel\t"k
          else { if (l!="" && zRT[k]!=zLT[k]) print "lbak\t"k; print "pull\t"k }
          continue
        }
        if (l=="") { print "pull\t"k; continue }
        if (r=="") { print "push\t"k; continue }
        if (zLM[k]>zRM[k] || (zLM[k]==zRM[k] && tie)) { if (zRT[k]!=zLT[k]) print "rbak\t"k; print "pushc\t"k }
        else { if (zRT[k]!=zLT[k]) print "lbak\t"k; print "pullc\t"k }
      }
    }' "$1" "$2" "$3"
}

# new baseline: paths identical on both sides; keep the old entry where they still differ.
# Prints "#diff<TAB>N" last: number of paths that still differ.
_ocs_sync_newstate() { # base local remote
    awk -F'\t' "$_OCS_SYNC_AWK_SIG"'
    { f = (FILENAME==ARGV[1]) ? 1 : (FILENAME==ARGV[2]) ? 2 : 3 }
    /^#NOSEL/ { if (f > 1) nosel=1; next }
    /^#NOACL/ { if (f > 1) noacl=1; next }
    /^#/ { next }
    { k=$1"\t"$2 }
    f==1 { zBL[k]=$0; next }
    f==2 { zLL[k]=$0; zLV[k]=fv(); zK[k]=1; next }
    f==3 { zRV[k]=fv(); zK[k]=1; next }
    END {
      d=0
      for (k in zK) {
        if ((k in zLV) && (k in zRV) && sg(zLV[k],0)==sg(zRV[k],0)) print zLL[k]
        else { d++; if (k in zBL) print zBL[k] }
      }
      print "#diff\t" d
    }' "$1" "$2" "$3"
}

_ocs_sync_usage() {
    cat <<EOF
usage: ocs sync [peer] [--dry-run] [--force] [-q]   two-way sync with the peer (default: peer from sync.env)
       ocs sync setup <peer> [--interval MIN]       key + authorization on the peer, timer (run on both bastions)
       ocs sync interval <MIN>                      change the timer interval
       ocs sync status                              last run, timer, recent log
       ocs sync conflicts                           conflict / trash copies (kept $OCS_SYNC_KEEP_DAYS days)
  synced : ${OCS_ROOT%/}  ${OCS_SYSTEM_CONFIG%/*}
  not    : ${OCS_ROOT%/}/.git  ${OCS_SYSTEM_CONFIG%/*}/backup.env  ${OCS_SYSTEM_CONFIG%/*}/sync.env (local per bastion)
  state  : $OCS_SYNC_DIR
EOF
}

_ocs_has_help() { # args...  -> 0 when -h / --help is among them
    local a
    for a; do [[ $a == -h || $a == --help ]] && return 0; done
    return 1
}

_ocs_sync() {
    _ocs_has_help "$@" && { _ocs_sync_usage; return 0; }
    _ocs_sync_env
    case ${1:-} in
        setup) shift; _ocs_sync_setup "$@" ;;
        interval) shift; _ocs_sync_interval "$@" ;;
        status) _ocs_sync_status ;;
        conflicts) _ocs_sync_conflicts ;;
        -h | --help | help) _ocs_sync_usage ;;
        *) _ocs_sync_run "$@" ;;
    esac
}

_ocs_sync_run() { # [peer] [--dry-run] [--force] [-q]
    local peer=${OCS_SYNC_PEER:-} dry=0 force=0 me hello kv t0 t1 rt skew rproto rhost rroot retc tmp ts holder
    local lgen rgen tie=0 n_del n_base pct i tree d k rc=0 res failed=0 a ndiff='?' ntotal='?' hb nl nr nb post=0
    local -A cnts=()
    while (($#)); do
        case $1 in
            -n | --dry-run) dry=1 ;;
            -f | --force) force=1 ;;
            -q | --quiet) _OCS_SYNC_QUIET=1 ;;
            -*) _ocs_sync_usage >&2; return 2 ;;
            *) peer=$1 ;;
        esac
        shift
    done
    ((EUID == 0)) || { _ocs_err "ocs sync must run as root"; return 1; }
    [[ -n $peer ]] || { _ocs_err "no peer: ocs sync <host> or ocs sync setup <host>"; return 2; }
    [[ $peer =~ ^[A-Za-z0-9._-]+$ ]] || { _ocs_err "bad peer name '$peer'"; return 2; }
    command -v rsync >/dev/null 2>&1 || { _ocs_err "rsync not installed"; return 1; }
    [[ -r $OCS_SYNC_DIR/id_ed25519 ]] || { _ocs_err "no sync key: run ocs sync setup $peer"; return 1; }
    _OCS_PEER=$peer
    _ocs_sync_sshcmd
    me=$(_ocs_sync_host)

    printf -v t0 '%(%s)T' -1
    if command -v timeout >/dev/null 2>&1; then
        hello=$(timeout 30 "${_SSH[@]}" -o ControlMaster=no -o ControlPath=none "root@$_OCS_PEER" hello 2>&1)
    else
        hello=$(_ocs_sync_peer hello 2>&1)
    fi || { _ocs_sync_log err "$peer unreachable${hello:+: ${hello##*$'\n'}}"; return 1; }
    printf -v t1 '%(%s)T' -1
    for kv in $hello; do
        case $kv in
            proto=*) rproto=${kv#*=} ;; time=*) rt=${kv#*=} ;; host=*) rhost=${kv#*=} ;;
            root=*) rroot=${kv#*=} ;; etc=*) retc=${kv#*=} ;; rsync=no) _ocs_sync_log err "$peer: rsync not installed"; return 1 ;;
        esac
    done
    [[ ${rproto:-} == "$OCS_SYNC_PROTO" ]] || { _ocs_sync_log err "$peer: incompatible ocs (sync protocol ${rproto:-?}); update both bastions"; return 1; }
    [[ $rroot == "${OCS_ROOT%/}" && $retc == "${OCS_SYSTEM_CONFIG%/*}" ]] ||
        { _ocs_sync_log err "$peer uses other paths ($rroot, $retc)"; return 1; }
    [[ $rhost =~ ^[A-Za-z0-9._-]+$ && $rhost != "$me" ]] || { _ocs_sync_log err "$peer reports host '$rhost' (same host?)"; return 1; }
    skew=$((rt - (t0 + t1) / 2)); skew=${skew#-}
    ((skew <= OCS_SYNC_MAX_SKEW)) || { _ocs_sync_log err "clock difference to $peer is ${skew}s (max $OCS_SYNC_MAX_SKEW): fix time sync (chrony) first"; return 1; }

    holder="$me:$$"
    tmp=$(mktemp -d "$OCS_SYNC_DIR/run.XXXX") || { _ocs_sync_log err "cannot create a temporary folder in $OCS_SYNC_DIR"; return 1; }
    res=$(_ocs_sync_lock "$holder") || { rm -rf -- "$tmp"; _ocs_sync_log info "local sync already running (${res#BUSY }), skipped"; return 0; }
    res=$(_ocs_sync_peer lock "$holder") || {
        _ocs_sync_unlock "$holder"
        rm -rf -- "$tmp"
        _ocs_sync_log info "$peer is busy (${res#BUSY }), skipped"
        return 0
    }
    # renew both leases while running (a long first sync must not look stale to the other host)
    (
        # sleep in the background + wait: a TERM ends the sleep as well (no orphan left behind)
        trap 'kill "$sp" 2>/dev/null; exit 0' TERM
        while :; do
            sleep "$OCS_SYNC_LEASE_RENEW" & sp=$!
            wait "$sp"
            _ocs_sync_touch "$holder"
            _ocs_sync_peer touch "$holder"
        done
    ) </dev/null >/dev/null 2>&1 &
    hb=$!
    # shellcheck disable=SC2064
    trap "kill $hb 2>/dev/null; _ocs_sync_peer unlock '$holder' >/dev/null 2>&1; _ocs_sync_unlock '$holder'; rm -rf -- '$tmp'; trap - RETURN INT TERM" RETURN
    trap 'return 130' INT TERM

    # baseline: the newer of the two copies (an interrupted run may have written only one)
    cat -- "$OCS_SYNC_DIR/state.$rhost" >"$tmp/base.l" 2>/dev/null || : >"$tmp/base.l"
    _ocs_sync_peer state-get "$me" >"$tmp/base.r" 2>/dev/null || : >"$tmp/base.r"
    lgen=$(sed -n '1s/^#gen\t//p' "$tmp/base.l"); rgen=$(sed -n '1s/^#gen\t//p' "$tmp/base.r")
    if ((${rgen:-0} > ${lgen:-0})); then cp -- "$tmp/base.r" "$tmp/base"; else cp -- "$tmp/base.l" "$tmp/base"; fi

    _ocs_sync_scan >"$tmp/l"
    _ocs_sync_peer scan >"$tmp/r" || { _ocs_sync_log err "remote scan failed"; return 1; }
    for a in l r; do
        if grep -q '^#MISSING' "$tmp/$a" || (($(grep -c '^#OK' "$tmp/$a") != 2)); then
            _ocs_sync_log err "incomplete scan on $([[ $a == l ]] && echo "$me" || echo "$peer") (missing folder / mount?): nothing done"
            return 1
        fi
    done

    printf -v ts '%(%Y%m%d-%H%M%S)T' -1
    [[ $me < $rhost ]] && tie=1
    if ! _ocs_sync_plan "$tmp/base" "$tmp/l" "$tmp/r" "$t1" "$tie" >"$tmp/plan.u" 2>"$tmp/awk.err"; then
        _ocs_sync_log err "planning failed, nothing done: $(head -1 "$tmp/awk.err")"
        return 1
    fi
    # changed on both sides to the same size and mtime: compare the contents, a difference is a conflict
    if grep -q '^same' "$tmp/plan.u"; then
        awk -F'\t' '$1=="same" {print $2"\t"$3}' "$tmp/plan.u" >"$tmp/same"
        _ocs_sync_sums <"$tmp/same" >"$tmp/sums.l"
        if _ocs_sync_peer sums <"$tmp/same" >"$tmp/sums.r"; then
            awk -F'\t' 'FILENAME==ARGV[1] {zS[$1"\t"$2]=$3; next}
                FILENAME==ARGV[2] {zT[$1"\t"$2]=$3; next}
                $1=="same" { k=$2"\t"$3; if ((k in zS) && (k in zT) && zS[k]!=zT[k]) print $4"c\t"k }' \
                "$tmp/sums.l" "$tmp/sums.r" "$tmp/plan.u" >"$tmp/plan.c"
            cat -- "$tmp/plan.c" >>"$tmp/plan.u"
        else
            _ocs_sync_log warn "could not compare contents on $peer; same-size changes are checked next run"
        fi
        sed -i '/^same\t/d' "$tmp/plan.u"
    fi
    sort -t$'\t' -k2,2 -k3,3 "$tmp/plan.u" >"$tmp/plan"
    while IFS=$'\t' read -r a _; do cnts[$a]=$((${cnts[$a]:-0} + 1)); done <"$tmp/plan"

    n_base=$(grep -vc '^#' "$tmp/base")
    n_del=$((${cnts[ldel]:-0} + ${cnts[rdel]:-0}))
    # without a baseline nothing can have been deleted: a delete in the plan is a bug, never act on it
    if ((n_base == 0 && n_del)); then
        _ocs_sync_log err "internal error: deletions planned without a baseline, nothing done"
        return 1
    fi
    # a whole top-level folder (a cluster) disappearing is never taken over silently
    k=$(awk -F'\t' '($1=="ldel" || $1=="rdel") && $2=="root" && $3 !~ /\// {print $3}' "$tmp/plan" | tr '\n' ' ')
    if [[ -n $k ]] && ((!force)); then
        _ocs_sync_log err "folder(s) $k deleted on one side: refusing to delete them on the other. If intended: ocs sync $peer --force"
        return 1
    fi
    # per tree: a tree that had files but is empty on one side (not mounted?) is never mirrored, and
    # a run may not delete more than OCS_SYNC_MAX_DELETE % of a tree (small numbers excepted)
    _ocs_sync_trees
    for tree in "${_ST_ID[@]}"; do
        nb=$(awk -F'\t' -v t="$tree" '$1==t' "$tmp/base" | wc -l)
        nl=$(awk -F'\t' -v t="$tree" '$1==t' "$tmp/l" | wc -l)
        nr=$(awk -F'\t' -v t="$tree" '$1==t' "$tmp/r" | wc -l)
        _ocs_sync_treedir "$tree"; d=$REPLY
        if ((nb && (nl == 0 || nr == 0))) && ((!force)); then
            _ocs_sync_log err "$d is empty on $( ((nl == 0)) && echo "$me" || echo "$peer") but had $nb paths (not mounted?): nothing done. If intended: ocs sync $peer --force"
            return 1
        fi
        for a in l r; do
            k=$(awk -F'\t' -v a="${a}del" -v t="$tree" '$1==a && $2==t' "$tmp/plan" | wc -l)
            n_del=$([[ $a == l ]] && echo "$nl" || echo "$nr")
            pct=$((n_del ? k * 100 / n_del : 100))
            if ((k > 20 && pct > OCS_SYNC_MAX_DELETE && !force)); then
                _ocs_sync_log err "refusing to delete $k of $n_del paths of $d on $([[ $a == l ]] && echo "$me" || echo "$peer") (${pct}% > ${OCS_SYNC_MAX_DELETE}%). Check both sides, then: ocs sync $peer --force"
                return 1
            fi
        done
    done

    printf -v res 'sent %s, received %s, deleted here %s / on %s %s, conflicts %s, postponed %s' \
        $((${cnts[push]:-0} + ${cnts[pushc]:-0})) $((${cnts[pull]:-0} + ${cnts[pullc]:-0})) "${cnts[ldel]:-0}" \
        "$peer" "${cnts[rdel]:-0}" $((${cnts[pushc]:-0} + ${cnts[pullc]:-0})) "${cnts[skip]:-0}"
    if ((dry)); then
        [[ -s $tmp/plan ]] || res='nothing to transfer, both sides identical'
        printf '%s⎈ ocs sync %s ⇄ %s%s  (dry run: %s)\n' "$_oc_c" "$me" "$rhost" "$_oc_0" "$res" >&2
        while IFS=$'\t' read -r a tree k; do
            _ocs_sync_treedir "$tree"; d=$REPLY
            case $a in
                push) printf '  %s→%s %s/%s\n' "$_oc_g" "$_oc_0" "$d" "$k" ;;
                pull) printf '  %s←%s %s/%s\n' "$_oc_g" "$_oc_0" "$d" "$k" ;;
                pushc) printf '  %s→ conflict, this side newer%s %s/%s\n' "$_oc_y" "$_oc_0" "$d" "$k" ;;
                pullc) printf '  %s← conflict, %s newer%s %s/%s\n' "$_oc_y" "$peer" "$_oc_0" "$d" "$k" ;;
                ldel) printf '  %s✗ delete here%s %s/%s\n' "$_oc_r" "$_oc_0" "$d" "$k" ;;
                rdel) printf '  %s✗ delete on %s%s %s/%s\n' "$_oc_r" "$peer" "$_oc_0" "$d" "$k" ;;
                skip) printf '  %s… being written, next run%s %s/%s\n' "$_oc_d" "$_oc_0" "$d" "$k" ;;
            esac
        done <"$tmp/plan"
        return 0
    fi

    # 1. replaced paths and deletions (to conflicts/ and trash/)
    awk -F'\t' '$1=="lbak"{print "bak\t"$2"\t"$3} $1=="ldel"{print "del\t"$2"\t"$3}' "$tmp/plan" >"$tmp/ops.l"
    awk -F'\t' '$1=="rbak"{print "bak\t"$2"\t"$3} $1=="rdel"{print "del\t"$2"\t"$3}' "$tmp/plan" >"$tmp/ops.r"
    if [[ -s $tmp/ops.l ]] && ! k=$(_ocs_sync_ops "$ts" <"$tmp/ops.l"); then
        _ocs_sync_log err "could not move ${k#* } path(s) aside into $OCS_SYNC_DIR on $me (disk full?): nothing transferred"
        return 1
    fi
    if [[ -s $tmp/ops.r ]] && ! k=$(_ocs_sync_peer ops "$ts" <"$tmp/ops.r"); then
        _ocs_sync_log err "could not move ${k#* } path(s) aside on $peer (disk full?): nothing transferred"
        return 1
    fi

    # 2. transfers: per tree and direction; conflict winners keep the loser in conflicts/
    _ocs_sync_trees
    for i in "${!_ST_ID[@]}"; do
        tree=${_ST_ID[i]} d=${_ST_DIR[i]}
        for a in push pushc pull pullc; do
            awk -F'\t' -v a="$a" -v t="$tree" '$1==a && $2==t {print $3}' "$tmp/plan" >"$tmp/list"
            [[ -s $tmp/list ]] || continue
            # the destination may have been edited since the scan: such paths wait for the next run
            if [[ $a == push* ]]; then
                _ocs_sync_peer stat "$tree" <"$tmp/list" >"$tmp/cur" || { failed=1; continue; }
                _ocs_sync_revalidate "$tree" "$tmp/r" "$tmp/ops.r" "$tmp/cur" "$tmp/list"
            else
                _ocs_sync_stat "$tree" <"$tmp/list" >"$tmp/cur"
                _ocs_sync_revalidate "$tree" "$tmp/l" "$tmp/ops.l" "$tmp/cur" "$tmp/list"
            fi
            post=$((post + REPLY))
            [[ -s $tmp/list ]] || continue
            local -a ro=()
            # shellcheck disable=SC2206
            ro=($OCS_SYNC_RSYNC_OPTS --files-from="$tmp/list" -e "$_SSH_STR")
            # conflicts: the loser goes to conflicts/; -I also transfers equal size + mtime (contents differ)
            [[ $a == *c ]] && ro+=(-I --backup --backup-dir="$OCS_SYNC_DIR/conflicts/$ts$d")
            if [[ $a == push* ]]; then
                rsync "${ro[@]}" -- "$d/" "root@$peer:$d/" 2>>"$tmp/rsync.err"
            else
                rsync "${ro[@]}" -- "root@$peer:$d/" "$d/" 2>>"$tmp/rsync.err"
            fi
            rc=$?
            # 24: a source file vanished meanwhile (picked up next run)
            ((rc == 0 || rc == 24)) || failed=1
        done
    done
    [[ -s $tmp/rsync.err ]] && _ocs_sync_log warn "rsync: $(grep -v '^$' "$tmp/rsync.err" | tail -3 | tr '\n' ' ')"
    ((post)) && _ocs_sync_log info "$post path(s) changed during the sync: transferred next run"

    # 3. new baseline from what is now identical on both sides
    _ocs_sync_scan >"$tmp/l2"
    if _ocs_sync_peer scan >"$tmp/r2" && (($(grep -c '^#OK' "$tmp/r2") == 2 && $(grep -c '^#OK' "$tmp/l2") == 2)); then
        if _ocs_sync_newstate "$tmp/base" "$tmp/l2" "$tmp/r2" >"$tmp/ns" 2>"$tmp/awk.err" && [[ $(tail -1 "$tmp/ns") == '#diff'* ]]; then
            ndiff=$(tail -1 "$tmp/ns" | cut -f2)
            ntotal=$(grep -vc '^#' "$tmp/l2")
            { printf '#gen\t%(%s)T\n' -1; grep -v '^#diff' "$tmp/ns"; } >"$tmp/state"
            cp -f -- "$tmp/state" "$OCS_SYNC_DIR/state.$rhost.new" && mv -f -- "$OCS_SYNC_DIR/state.$rhost.new" "$OCS_SYNC_DIR/state.$rhost"
            _ocs_sync_peer state-put "$me" <"$tmp/state" >/dev/null || failed=1
        else
            # never store a broken baseline: the next run starts from the old one
            _ocs_sync_log err "baseline update failed: $(head -1 "$tmp/awk.err")"
            failed=1
        fi
    else
        failed=1
    fi
    _ocs_sync_gc
    _ocs_sync_peer gc >/dev/null 2>&1
    # result: what was transferred + the verified state after the run (rescan of both sides)
    if [[ $ndiff == 0 ]]; then
        k="both sides identical ($ntotal paths)"
    else
        k="$ndiff of $ntotal paths still differ (postponed or failed), next run retries"
    fi
    [[ -s $tmp/plan ]] || res='nothing to transfer'
    {
        printf 'time=%(%F %T %z)T\npeer=%s\nresult=%s\n' -1 "$peer" "$([[ $failed == 0 ]] && echo ok || echo failed)"
        printf 'summary=%s\nstate=%s\n' "$res" "$k"
    } >"$OCS_SYNC_DIR/last"
    if ((failed)); then
        _ocs_sync_log err "sync with $peer incomplete: $res; $k"
        return 1
    fi
    if [[ $ndiff == 0 ]]; then
        _ocs_sync_log ok "sync with $peer: $res; $k"
    else
        _ocs_sync_log warn "sync with $peer: $res; $k"
    fi
    ((${cnts[pushc]:-0} + ${cnts[pullc]:-0})) && _ocs_sync_log warn "conflicts resolved (newer wins), losers in $OCS_SYNC_DIR/conflicts/$ts"
    return 0
}

_ocs_sync_timer_write() { # interval-minutes
    local u=/etc/systemd/system bin
    bin=$(command -v ocs 2>/dev/null || echo /usr/local/bin/ocs)
    [[ $bin == /* ]] || bin=/usr/local/bin/ocs
    if [[ ! -d $u ]]; then
        _ocs_warn "no systemd: add a cron entry instead:  */$1 * * * * root $bin sync -q"
        return 0
    fi
    cat >"$u/ocs-sync.service" <<EOF
[Unit]
Description=ocs: two-way sync of $OCS_ROOT and ${OCS_SYSTEM_CONFIG%/*} with the peer bastion
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=HOME=/root NO_COLOR=1
ExecStart=$bin sync -q
Nice=10
IOSchedulingClass=idle
EOF
    cat >"$u/ocs-sync.timer" <<EOF
[Unit]
Description=ocs sync every $1 minute(s)

[Timer]
OnBootSec=5min
# first run 1 min after the timer starts: OnUnitActiveSec alone never fires when the service
# has not run yet, and OnBootSec has long passed when the timer is enabled on a running host
OnActiveSec=1min
OnUnitActiveSec=${1}min
RandomizedDelaySec=30
Persistent=true

[Install]
WantedBy=timers.target
EOF
    if [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload && systemctl enable ocs-sync.timer >/dev/null 2>&1 && systemctl restart ocs-sync.timer &&
            _ocs_ok "timer ocs-sync.timer: every $1 min" || _ocs_warn "could not enable ocs-sync.timer"
    else
        _ocs_warn "systemd not running: units written to $u, timer not active"
    fi
}

_ocs_sync_interval() { # minutes
    ((EUID == 0)) || { _ocs_err "run as root"; return 1; }
    [[ ${1:-} =~ ^[0-9]+$ ]] && (($1 >= 1 && $1 <= 1440)) || { _ocs_err "usage: ocs sync interval <minutes 1-1440>"; return 2; }
    _ocs_sync_env_set OCS_SYNC_INTERVAL "$1" || return 1
    _ocs_sync_timer_write "$1"
}

_ocs_sync_setup() { # peer [--interval MIN]
    local peer='' iv=${OCS_SYNC_INTERVAL:-60} me pub line bin out
    while (($#)); do
        case $1 in
            --interval) iv=${2:-}; shift ;;
            -*) _ocs_sync_usage >&2; return 2 ;;
            *) peer=$1 ;;
        esac
        shift
    done
    ((EUID == 0)) || { _ocs_err "run as root: ocs sync setup <peer>"; return 1; }
    [[ $peer =~ ^[A-Za-z0-9._-]+$ ]] || { _ocs_sync_usage >&2; return 2; }
    [[ $iv =~ ^[0-9]+$ ]] && ((iv >= 1 && iv <= 1440)) || { _ocs_err "--interval: minutes 1-1440"; return 2; }
    for bin in rsync ssh-keygen find; do command -v "$bin" >/dev/null 2>&1 || { _ocs_err "$bin not installed"; return 1; }; done
    find /dev/null -maxdepth 0 -printf '' 2>/dev/null || { _ocs_err "GNU find required (findutils)"; return 1; }
    me=$(_ocs_sync_host)
    { mkdir -p "$OCS_SYNC_DIR" && chmod 0700 "$OCS_SYNC_DIR"; } || return 1
    [[ -r $OCS_SYNC_DIR/id_ed25519 ]] || ssh-keygen -q -t ed25519 -N '' -C "ocs-sync@$me" -f "$OCS_SYNC_DIR/id_ed25519" || return 1
    pub=$(<"$OCS_SYNC_DIR/id_ed25519.pub")
    bin=$(command -v ocs 2>/dev/null || echo /usr/local/bin/ocs)
    [[ $bin == /* ]] || bin=/usr/local/bin/ocs
    line="command=\"$bin sync-agent\",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding $pub"

    _ocs_info "authorizing $me on root@$peer (uses your current ssh access; may ask for a password)"
    # shellcheck disable=SC2086
    if ! $OCS_SYNC_SSH -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$OCS_SYNC_DIR/known_hosts" "root@$peer" \
        "umask 077; mkdir -p ~/.ssh; f=~/.ssh/authorized_keys; touch \$f; grep -vF 'ocs-sync@$me' \$f >\$f.ocs; printf '%s\n' '$line' >>\$f.ocs; mv -f \$f.ocs \$f; command -v restorecon >/dev/null 2>&1 && restorecon -R ~/.ssh; true"; then
        _ocs_warn "could not log in as root@$peer. Add this line to /root/.ssh/authorized_keys on $peer, then re-run:"
        printf '%s\n' "$line" >&2
        return 1
    fi
    _OCS_PEER=$peer
    _ocs_sync_sshcmd
    if ! out=$(_ocs_sync_peer hello 2>&1); then
        if [[ $out == *sync-agent* || $out == *"command not found"* || $out == *"No such file"* ]]; then
            _ocs_err "$peer runs an older ocs (or none) without 'ocs sync-agent': install the current version there (sudo ./install.sh -s), then re-run this setup"
        else
            _ocs_err "the sync key does not work yet on $peer: $out"
        fi
        return 1
    fi
    [[ $out == *"proto=$OCS_SYNC_PROTO "* ]] || { _ocs_err "$peer runs an incompatible ocs: $out (update it first)"; return 1; }
    _ocs_ok "sync key authorized on $peer (forced command: ocs sync-agent)"
    [[ " $out " == *" group=$({ getent group "$OCS_GROUP" 2>/dev/null || grep "^$OCS_GROUP:" /etc/group; } | cut -d: -f3 | head -1) "* ]] ||
        _ocs_warn "group $OCS_GROUP has a different GID on $peer: owners are mapped by name, keep users/groups identical on both"

    _ocs_sync_env_set OCS_SYNC_PEER "$peer" && _ocs_sync_env_set OCS_SYNC_INTERVAL "$iv" || return 1
    _ocs_sync_timer_write "$iv"
    cat >&2 <<EOF
   next:
     on $peer:  ocs sync setup $me --interval $iv
     here:      ocs sync --dry-run   then   ocs sync
EOF
}

# "next     2026-12-04 15:27:45 (in 4 min) · last 15:17:29" from systemd
# systemd timespan ("1d 2h 3min 4.5s", "750ms") -> REPLY whole seconds; fails for "", "0", "n/a", "infinity"
_ocs_timespan_s() {
    local t n u sum=0
    for t in $1; do
        [[ $t =~ ^([0-9]+)(\.[0-9]+)?([^0-9.]*)$ ]] || return 1
        n=${BASH_REMATCH[1]} u=${BASH_REMATCH[3]}
        case $u in
            y) sum=$((sum + n * 31557600)) ;; month) sum=$((sum + n * 2630016)) ;; w) sum=$((sum + n * 604800)) ;;
            d) sum=$((sum + n * 86400)) ;; h) sum=$((sum + n * 3600)) ;; min) sum=$((sum + n * 60)) ;;
            s | '') sum=$((sum + n)) ;; ms | us | µs | ns) ;;
            *) return 1 ;;
        esac
    done
    ((sum > 0)) || return 1
    REPLY=$sum
}

# next run of a timer as epoch seconds -> REPLY. Realtime (OnCalendar) or monotonic (OnActiveSec /
# OnUnitActiveSec: time since boot, converted with /proc/uptime).
_ocs_timer_next() { # unit
    local v up mono now
    v=$(systemctl show "$1" -p NextElapseUSecRealtime --value 2>/dev/null)
    if [[ -n $v && $v != n/a && $v != 0 ]] && REPLY=$(date -d "$v" +%s 2>/dev/null); then
        return 0
    fi
    v=$(systemctl show "$1" -p NextElapseUSecMonotonic --value 2>/dev/null)
    _ocs_timespan_s "$v" || return 1
    mono=$REPLY
    read -r up _ </proc/uptime 2>/dev/null || return 1
    printf -v now '%(%s)T' -1
    REPLY=$((now + mono - ${up%.*}))
}

_ocs_sync_timer_line() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]] || return 0
    local la ns now st
    st=$(systemctl is-active ocs-sync.timer 2>/dev/null)
    if [[ $st != active ]]; then
        printf '   %-8s %stimer %s%s\n' next "$_oc_r" "${st:-missing}" "$_oc_0"
        return 0
    fi
    # a run in progress: its result is written when it finishes
    if [[ $(systemctl is-active ocs-sync.service 2>/dev/null) == activating ]]; then
        la=$(systemctl show ocs-sync.service -p ExecMainStartTimestamp --value 2>/dev/null)
        printf '   %-8s %srunning now%s%s\n' now "$_oc_y" "${la:+ (since $(date -d "$la" +%T 2>/dev/null || echo "$la"))}" "$_oc_0"
    fi
    la=$(systemctl show ocs-sync.timer -p LastTriggerUSec --value 2>/dev/null)
    printf -v now '%(%s)T' -1
    if _ocs_timer_next ocs-sync.timer; then
        ns=$REPLY
        printf '   %-8s %s (in %s min)' next "$(date -d "@$ns" '+%F %T')" $(((ns - now + 59) / 60))
    else
        printf '   %-8s %s' next '-'
    fi
    [[ -n $la && $la != n/a ]] && printf '  %s· last trigger %s%s' "$_oc_d" "$(date -d "$la" +%T 2>/dev/null || echo "$la")" "$_oc_0"
    printf '\n'
}

_ocs_sync_status() {
    local f=$OCS_SYNC_DIR/last line
    printf '%s⎈ ocs sync%s  peer: %s%s%s  interval: %s min\n' "$_oc_c" "$_oc_0" "$_oc_b" "${OCS_SYNC_PEER:-not set up}" "$_oc_0" "${OCS_SYNC_INTERVAL:-?}"
    if [[ -r $f ]]; then
        while IFS='=' read -r k line; do
            case $k in
                result) [[ $line == ok ]] && line="${_oc_g}✓ ok${_oc_0}" || line="${_oc_r}✗ $line${_oc_0}" ;;
            esac
            printf '   %-8s %s\n' "$k" "$line"
        done <"$f"
    elif [[ ! -r $OCS_SYNC_DIR/sync.log ]]; then
        printf '   %sno run yet (no state yet)%s\n' "$_oc_d" "$_oc_0"
    fi
    _ocs_sync_timer_line
    [[ -r $OCS_SYNC_DIR/sync.log ]] && { printf '   %slast log lines:%s\n' "$_oc_d" "$_oc_0"; tail -n 5 "$OCS_SYNC_DIR/sync.log" | sed 's/^/     /'; }
    return 0
}

# lists copies with their original path; older runs stored them under "root/" and "etc/"
_ocs_sync_conflicts() {
    local k d f orig found=0 rt=${OCS_ROOT%/} et=${OCS_SYSTEM_CONFIG%/*}
    for k in conflicts trash; do
        [[ -d $OCS_SYNC_DIR/$k ]] || continue
        for d in "$OCS_SYNC_DIR/$k"/*/; do
            [[ -d $d ]] || continue
            d=${d%/}
            printf '%s%s %s%s  %s(%s)%s\n' "$_oc_b" "$k" "${d##*/}" "$_oc_0" "$_oc_d" \
                "$([[ $k == conflicts ]] && echo 'replaced by the newer version from the other side' || echo 'deleted on the other side')" "$_oc_0"
            while IFS= read -r f; do
                case /$f in
                    "$rt"/* | "$et"/*) orig=/$f ;;
                    /root/*) orig=$rt/${f#root/} ;;
                    /etc/*) orig=$et/${f#etc/} ;;
                    *) orig=/$f ;;
                esac
                printf '   %s\n' "$orig"
                ((found++))
            done < <(cd "$d" && find . \( -type f -o -type l \) | sed 's#^\./##' | sort)
        done
    done
    ((found)) || { _ocs_info "no conflict or trash copies"; return 0; }
    printf '%scopy of a file: %s/<conflicts|trash>/<time><original path>%s\n' "$_oc_d" "$OCS_SYNC_DIR" "$_oc_0"
    printf '%srestore: cp -a %s/conflicts/<time><path> <path>   (kept %s days)%s\n' "$_oc_d" "$OCS_SYNC_DIR" "$OCS_SYNC_KEEP_DAYS" "$_oc_0"
}

# ---------------------------------------------------------------- misc ---

# Mask credentials in a command line before it is logged (history file, syslog, audit):
# --token / --password values, Bearer and sha256~ tokens, *PASSWORD* / *TOKEN* / *SECRET* = values,
# and -p <password> of login commands.
_ocs_redact() { # text -> REPLY
    local t=$1 out re
    local -a res=(
        '(--token[= ]+|--password[= ]+|[Bb]earer[[:space:]]+|sha256~)[^[:space:]"'"'"']+'
        '([A-Za-z0-9_]*([Pp][Aa][Ss][Ss]([Ww][Oo]?[Rr]?[Dd])?|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt])[A-Za-z0-9_]*=)[^[:space:]]+'
    )
    [[ $t == *login* ]] && res+=('((^|[[:space:]])-p[[:space:]]*)[^[:space:]]+')
    for re in "${res[@]}"; do
        out=''
        while [[ $t =~ $re ]]; do
            out+="${t%%"${BASH_REMATCH[0]}"*}${BASH_REMATCH[1]}***"
            t=${t#*"${BASH_REMATCH[0]}"}
        done
        t=$out$t
    done
    REPLY=$t
}

_ocs_audit() { # action cluster [extra key=value]
    [[ $OCS_AUDIT == 1 ]] || return 0
    local sc=${SSH_CLIENT:-} msg
    msg="action=$1 cluster=$2 owner=${_OCS_OWNER:-?} user=${USER:-?} from=${sc%% *} session=${OCS_SESSION:-?}"
    [[ -n ${3:-} ]] && { _ocs_redact "$3"; msg+=" $REPLY"; }
    _ocs_mkdir "$OCS_STATE_DIR" && printf '%(%F %T)T %s\n' -1 "$msg" >>"$OCS_STATE_DIR/audit.log" 2>/dev/null
    command -v logger >/dev/null 2>&1 && logger -t ocs -- "$msg" 2>/dev/null
    return 0
}

_ocs_template() {
    cat <<'EOF'
# ocs cluster definitions
#
# name | site | env | api | kubeconfig | description | backup
#
#   name        unique id, used as `ocs <name>` (letters, digits, . _ -)
#   site        location of the cluster (ocs -s <site>, ocs backup etcd set-timer -s <site>)
#   env         prod / stage / test / dev / lab ...  (prod => red badge + confirmation)
#   api         https://api.<cluster>.<domain>:6443
#   kubeconfig  path to a static kubeconfig (e.g. installer auth/kubeconfig; ~ allowed),
#               empty => <OCS_ROOT>/<name>/auth/kubeconfig when the cluster folder exists
#               or "login" => no static credentials: switching or `ocs login` asks
#               username + password; the login lives only in the current terminal session
#   description free text
#   backup      daily etcd backup time HH:MM (24h); empty = no scheduled backup
#
#   site, kubeconfig and backup may stay empty, but keep every | separator.
#   The OAuth address (443 check) is discovered from the API, like oc login does.
#   Older column orders are still read; install.sh rewrites them in this order.
#
# /etc/ocs/clusters.conf is loaded first, ~/.config/ocs/clusters.conf overrides by name.

# name     | site | env   | api                                   | kubeconfig                        | description         | backup
# prod-ist | ist  | prod  | https://api.prod-ist.example.com:6443 |                                   | Production Istanbul | 01:30
# stage-01 | ist  | stage | https://api.stage-01.example.com:6443 | login                             | Staging             |
# lab-sno  | ank  | lab   | https://api.lab-sno.example.com:6443  | /home/kni/lab-sno/auth/kubeconfig | SNO lab             | 02:15
EOF
}

_ocs_edit() { # [-s|--system]
    local f=$OCS_USER_CONFIG
    [[ ${1:-} == -s || ${1:-} == --system ]] && f=$OCS_SYSTEM_CONFIG
    if [[ ! -e $f ]]; then
        mkdir -p -- "${f%/*}" && _ocs_template >"$f" || return 1
    fi
    "${VISUAL:-${EDITOR:-vi}}" "$f"
}

# Detailed usage of one command: ocs <command> --help  (aliases share the text of their command)
_ocs_usage() { # command -> 0 when known
    local root=$OCS_ROOT grp=$OCS_GROUP
    case $1 in
        login) _ocs_login_usage; return 0 ;;
        history | hist) _ocs_history_usage; return 0 ;;
        sync) _ocs_sync_usage; return 0 ;;
        backup | etcd | etcdbackup) _ocs_backup_usage; return 0 ;;
        help | -h | --help) _ocs_help; return 0 ;;
    esac
    case $1 in
        '' | pick | menu) cat <<EOF
usage: ocs [-m regex] [-s site] [-e env]
  Interactive cluster picker: API ready state, logged-in user and version per cluster.
  Type to filter by name, arrows / ctrl-n / ctrl-p to move, enter to switch, esc to cancel.
  -m regex   only clusters whose name matches (like grep -iE); a single match switches directly
  -s site    only clusters of this site (comma list allowed)
  -e env     only this environment (prefix, e.g. prod, stage)
  fzf is used when installed (OCS_FZF=0 forces the built-in picker).
EOF
        ;;
        select | sel | use | sw | switch) cat <<EOF
usage: ocs <name>
       ocs select <name>            (aliases: sel, use, sw, switch)
  Switch this shell to a cluster. <name> may be the exact name, a unique prefix or a unique
  substring; several matches open the picker. Use "select" for names that clash with a command.
  Production clusters ask for confirmation (OCS_CONFIRM_PROD=0 disables it).
  ocs -        back to the previous cluster of this shell
EOF
        ;;
        -) cat <<EOF
usage: ocs -
  Switch back to the previous cluster of this shell.
EOF
        ;;
        ls | list) cat <<EOF
usage: ocs ls [-s site] [-e env] [-m regex]      (alias: list)
  List the defined clusters (no network access): name, site, environment, API host,
  credentials (static kubeconfig / session login / login needed), description, backup time.
  -s site    only clusters of this site (comma list allowed)
  -e env     only this environment (prefix)
  -m regex   only cluster names matching regex (like grep -iE)
EOF
        ;;
        st | status) cat <<EOF
usage: ocs status [-s site] [-e env] [-m regex]  (alias: st)
  Check all (matching) clusters in parallel: API (6443 /readyz), OAuth (443 /healthz),
  identity (oc whoami) and cluster version. Timeout per check: OCS_TIMEOUT (${OCS_TIMEOUT}s).
  The OAuth address is discovered from the API (/.well-known/oauth-authorization-server).
  -s site    only clusters of this site (comma list allowed)
  -e env     only this environment (prefix)
  -m regex   only cluster names matching regex (like grep -iE)
EOF
        ;;
        cur | current | info) cat <<EOF
usage: ocs current                  (aliases: cur, info)
  Show the cluster of this shell: environment, API, user, namespace, KUBECONFIG,
  cluster folder and the oc client in use.
EOF
        ;;
        ns | project) cat <<EOF
usage: ocs ns [namespace]           (alias: project)
  Set the namespace of the current cluster for this shell; without an argument a picker
  lists the projects / namespaces.
EOF
        ;;
        logout) cat <<EOF
usage: ocs logout [cluster | -a]
  Log out of a "login" cluster of this terminal session (the token is revoked on the server).
  cluster    cluster to log out of (default: the current cluster, else a picker)
  -a, --all  every login of this session
  Logins also end when the terminal closes (OCS_LOGOUT_ON_EXIT=1 revokes the tokens).
EOF
        ;;
        run | exec) cat <<EOF
usage: ocs run <cluster> [--] <command...>   (alias: exec)
  Run one command against a cluster without switching this shell, e.g.
    ocs run prod-ist -- oc get nodes
EOF
        ;;
        each | all) cat <<EOF
usage: ocs each [-s site] [-e env] [-m regex] [-y] [--] <command...>   (alias: all)
  Run a command on every matching cluster that has credentials, one after the other.
  -s site    only clusters of this site (comma list allowed)
  -e env     only this environment (prefix)
  -m regex   only cluster names matching regex (like grep -iE)
  -y, --yes  no confirmation when production clusters are included
  example:   ocs each -s ist -- oc get clusterversion
EOF
        ;;
        sh | shell) cat <<EOF
usage: ocs shell [cluster]          (alias: sh)
  Start a bash subshell bound to a cluster (picker if omitted); exit returns to this shell
  with its own cluster unchanged.
EOF
        ;;
        off | reset | unset) cat <<EOF
usage: ocs off                      (aliases: reset, unset)
  Deselect the cluster in this shell (KUBECONFIG=/dev/null while OCS_GUARD=1).
EOF
        ;;
        edit | config) cat <<EOF
usage: ocs edit [-s]                (alias: config)
  Open the cluster definitions in \$VISUAL / \$EDITOR (created from a template when missing).
  default    user file   $OCS_USER_CONFIG
  -s         system file $OCS_SYSTEM_CONFIG (needs write access: sudo ocs edit -s)
  columns:   name | site | env | api | kubeconfig | description | backup
EOF
        ;;
        version | -v | --version) cat <<EOF
usage: ocs version
  Print the installed version and the file this shell has loaded.
EOF
        ;;
        reload) cat <<EOF
usage: ocs reload
  Reload ocs in this shell (done automatically on the next ocs command after an update).
EOF
        ;;
        cd) cat <<EOF
usage: ocs cd [cluster] [subdir]
  cd into $root/<cluster>[/subdir] (default: the current cluster), e.g. ocs cd prod-ist auth
EOF
        ;;
        dir) cat <<EOF
usage: ocs dir [cluster]
  Print the cluster folder $root/<cluster> (default: the current cluster).
EOF
        ;;
        init) cat <<EOF
usage: ocs init <name> [--method ipi|upi|assisted|sno] [--version x.y.z] [--env env]
                [--domain domain] [--desc text] [--site site] [--backup HH:MM]
       ocs init <name> --dirs-only
  Create the cluster folder $root/<name>: folder skeleton, node ssh key and an
  install-config template for the method; prints the matching clusters.conf line.
  -t, --method    ipi (default), upi, assisted or sno
  --version       OpenShift version (tools / templates)
  -e, --env       environment for the suggested clusters.conf line (default dev)
  --domain        base domain (default example.com)
  --desc          description for the clusters.conf line
  --site          site for the clusters.conf line
  --backup        daily etcd backup time HH:MM for the clusters.conf line
  -d, --dirs-only only the folders (no key, no templates); also completes an existing folder
EOF
        ;;
        prepare) cat <<EOF
usage: ocs prepare [cluster] [--manifests] [--force]
  Render install/ + secrets/ of the cluster folder into workdir/ for openshift-install
  (default: the current cluster) and print the next installer commands.
  --manifests  copy install/openshift/*.yaml into workdir/openshift (after "create manifests")
  --force      move an existing installation in workdir/ aside (workdir.<timestamp>)
EOF
        ;;
        tools) cat <<EOF
usage: ocs tools                                  list installed versions and their clusters
       ocs tools <x.y.z> [--baremetal [cluster]] [--use cluster]
  Download oc / kubectl / openshift-install of a version into $root/tools/<x.y.z>
  (mirror: OCS_MIRROR). The bin/ of the selected cluster is put first in PATH.
  --baremetal [cluster]  also extract openshift-baremetal-install (uses the cluster's pull secret)
  --use cluster          link <cluster>/bin to this version
EOF
        ;;
        ssh) cat <<EOF
usage: ocs ssh [node] [ssh args / command...]
  ssh core@<node> of the current cluster with the cluster key ($root/<cluster>/ssh).
  [node] is a node name (exact, else substring) or an IP; without one a picker lists the nodes.
  example: ocs ssh master-0 sudo crictl ps
EOF
        ;;
        apply) cat <<EOF
usage: ocs apply [-y] [path...]
  Show "oc diff" and apply manifests to the current cluster: $root/<cluster>/manifests,
  or the given files / folders (relative paths are taken from manifests/ first).
  -y, --yes   apply without asking
EOF
        ;;
        migrate) cat <<EOF
usage: ocs migrate <cluster> <old-dir> [--ssh-key file] [--version x.y.z] [--apply | --link]
  Copy an existing install folder (auth/, install-config, agent-config, manifests, ssh keys,
  pull secret) into the cluster folder layout. Dry run by default: shows the plan.
  --ssh-key file   node ssh key to copy into ssh/
  --version x.y.z  OpenShift version of the cluster
  --apply          copy the files
  --link           copy, then replace <old-dir> by a symlink to the new folder
EOF
        ;;
        fix-perms) cat <<EOF
usage: ocs fix-perms [cluster | --all]
  Repair group sharing of a cluster folder (default: the current cluster): group $grp,
  folders 2770 (setgid), files group read/write, no access for others.
  --all   every cluster folder plus tools/ and .git
EOF
        ;;
        root-setup) cat <<EOF
usage: ocs root-setup [user]        (runs itself through sudo)
  Create or repair $root: group $grp, permissions, git repository and hooks.
  [user] is added to $grp.
EOF
        ;;
        join | join-group) cat <<EOF
usage: ocs join                     (alias: join-group)
  Add yourself to group $grp (sudo) and activate the group in this shell.
EOF
        ;;
        *) return 1 ;;
    esac
}

_ocs_help() {
    local b=$_oc_b c=$_oc_c d=$_oc_d z=$_oc_0
    cat >&2 <<EOF
${b}${c}⎈ ocs${z} ${d}v$OCS_VERSION — OpenShift Cluster Supertool${z}

  ${b}ocs${z}                       interactive cluster picker (API ready / user / version)
  ${b}ocs -m${z} <regex>            only clusters whose name matches (like grep -iE); one match switches directly
  ${b}ocs -s${z} <site> | ${b}-e${z} <env>     picker limited to a site / environment (combinable with -m)
  ${b}ocs${z} <name>                switch (cluster name: exact, prefix or substring)
  ${b}ocs -${z}                     back to previous cluster
  ${b}ocs select${z} <name>         same, for names clashing with subcommands (alias: use)
  ${b}ocs ls${z} [-s site] [-e env] [-m regex]     list clusters, credentials, backup time
  ${b}ocs status${z} [-s site] [-e env] [-m regex] API (6443), OAuth (443), identity and version (parallel)
  ${b}ocs current${z}               show active cluster, user, namespace
  ${b}ocs ns${z} [namespace]        switch namespace (picker if omitted)
  ${b}ocs login${z} [name]          login to a "login" cluster (asks username/password), this session only
  ${b}ocs login${z} --all | -s site | -e env | -m regex
                            one username/password for all matching "login" clusters
  ${b}ocs logout${z} [name | -a]    log out (token revoked) of one / all clusters
  ${b}ocs run${z} <name> -- cmd     run one command against a cluster without switching
  ${b}ocs each${z} [-s site] [-e env] [-m regex] [-y] -- cmd
                            run a command on many clusters
  ${b}ocs shell${z} [name]          subshell bound to a cluster (exit to return)
  ${b}ocs off${z}                   deselect cluster in this shell
  ${b}ocs edit${z} [-s]             edit user (or -s system) config

  ${b}${c}cluster folders commands${z} ${d}($OCS_ROOT/<cluster>)${z}
  ${b}ocs init${z} <name> [--method ipi|upi|assisted|sno] [--version x.y.z] [--env e] [--domain d]
           [--desc text] [--site s] [--backup HH:MM]
                            folder skeleton, node ssh key, install-config template
  ${b}ocs init${z} <name> --dirs-only folders only (no key / templates); also completes an existing folder
  ${b}ocs prepare${z} [name] [--manifests] [--force]
                            render install/ + secrets/ into workdir/ for openshift-install
  ${b}ocs migrate${z} <name> <old-dir> [--ssh-key f] [--version v] [--apply|--link]
                            copy an existing install dir into the folder layout (dry run by default)
  ${b}ocs cd${z} [name] [subdir]      cd into the cluster folder        ${b}ocs dir${z} [name]   print it
  ${b}ocs tools${z} [ver] [--baremetal [name]] [--use name]
                            oc/openshift-install per version; the cluster's bin/ is put first in PATH
  ${b}ocs ssh${z} [node] [cmd]        ssh core@node with the cluster key (picker if omitted)
  ${b}ocs apply${z} [-y] [path...]    diff + apply manifests/ (or given paths) to the current cluster
  ${b}ocs backup etcd${z} [name | --all | -s site | -e env | -m regex] [--keep N] [--with-current-user]
                            etcd snapshot via a control-plane node (node lookup: auth/kubeadmin-password,
                            else auth/kubeconfig, or this shell's login with --with-current-user; node ssh key)
  ${b}ocs backup etcd set-timer${z} -s site | unset-timer | status
                            scheduled backups of a site on this bastion ("backup" column, HH:MM)
  ${b}ocs fix-perms${z} [name|--all]  group-share a folder ($OCS_GROUP)
  ${b}ocs root-setup${z} [user]       create/repair $OCS_ROOT (group, git); adds [user] to $OCS_GROUP
  ${b}ocs join${z}                  add yourself to $OCS_GROUP (sudo) and activate it in this shell
  ${b}ocs sync${z} [peer] [--dry-run] | setup <peer> [--interval MIN] | interval MIN | status | conflicts
                            two-way sync of $OCS_ROOT and ${OCS_SYSTEM_CONFIG%/*} with the other bastion (root)
  ${b}ocs history${z} [-n N] [-c cluster] [-g text] [-v]
                            command log (ocs + all commands while a cluster is selected)
  ${b}ocs version${z}               installed version and the file this shell has loaded
  ${b}ocs reload${z}                reload ocs in this shell (automatic after an update)
  ${b}ocs help${z}                  this help
  ${b}ocs${z} <command> ${b}--help${z}      detailed usage of a command

  ${d}aliases: select=sel/use/sw/switch  status=st  ls=list  current=cur/info  ns=project  run=exec
           each=all  shell=sh  off=reset/unset  edit=config  history=hist  join=join-group
           backup etcd = etcd backup = etcdbackup${z}

  ${d}config : $OCS_SYSTEM_CONFIG, $OCS_USER_CONFIG
  state  : $OCS_STATE_DIR   session: $OCS_RUNTIME_DIR/${OCS_SESSION:-<pid>}${z}
EOF
}

# Re-source the library in this shell (picks up a newer install without opening a new shell).
_ocs_reload() {
    local f=${1:-$_OCS_SELF} old=$OCS_VERSION
    [[ -r $f ]] || { _ocs_err "cannot read $f"; return 1; }
    _OCS_RELOADING=1
    # shellcheck source=/dev/null
    . "$f"
    _OCS_RELOADING=''
    _ocs_colors
    if [[ $old != "$OCS_VERSION" ]]; then _ocs_ok "ocs updated: v$old → v$OCS_VERSION"; else _ocs_ok "ocs reloaded (v$OCS_VERSION)"; fi
}

ocs() {
    if [[ -z ${_OCS_RELOADING:-} && -r $_OCS_SELF && $(_ocs_mtime "$_OCS_SELF") != "${_OCS_SELF_MTIME:-}" ]]; then
        _ocs_colors
        _ocs_reload && { ocs "$@"; return; }
    fi
    _ocs_colors
    _ocs_owner
    _ocs_session
    local cmd=${1:-} _OCS_M='' _OCS_FE='' _OCS_FS=''
    (($#)) && shift
    # `-m REGEX` before or after the command: ocs -m prod / ocs ls -m prod / ocs status -m ist
    # filters before or after the command: ocs -s ist / ocs ls -e prod / ocs status -s ist -m ocp
    case $cmd in
        -m | -m?* | --match | --match=* | -e | --env | --env=* | -s | --site | --site=*)
            _ocs_opts "$cmd" "$@" || return
            shift $((_OCS_SHIFT - 1))
            cmd=${1:-}
            (($#)) && shift
            ;;
    esac
    # ocs <command> --help: detailed usage (only right after the command, so that
    # "ocs run x -- oc --help" and "ocs ssh node cmd --help" still reach the command)
    if [[ ${1:-} == -h || ${1:-} == --help ]] && _ocs_usage "$cmd"; then
        return 0
    fi
    case $cmd in
        '' | pick | menu | ls | list | st | status)
            _ocs_opts "$@" || return
            shift "$_OCS_SHIFT"
            ;;
    esac
    # root-only commands: re-run through sudo (a shell function is invisible to sudo, and sudo's
    # secure_path usually lacks /usr/local/bin, so the library is called by its full path)
    case $cmd in
        sync | root-setup)
            if ((EUID != 0)) && ! _ocs_has_help "$@"; then
                command -v sudo >/dev/null 2>&1 || { _ocs_err "ocs $cmd must run as root"; return 1; }
                sudo -- "$_OCS_SELF" "$cmd" "$@"
                return
            fi
            ;;
    esac
    case $cmd in
        '' | pick | menu) _ocs_select "" ;;
        -) _ocs_prev ;;
        select | sel | use | sw | switch) _ocs_select "${1:-}" ;;
        ls | list) _ocs_list ;;
        st | status) _ocs_status ;;
        cur | current | info) _ocs_current ;;
        ns | project) _ocs_ns "$@" ;;
        login) _ocs_login "$@" ;;
        logout) _ocs_logout "$@" ;;
        run | exec) _ocs_run "$@" ;;
        each | all) _ocs_each "$@" ;;
        sh | shell) _ocs_shell "$@" ;;
        off | reset | unset) _ocs_off ;;
        edit | config) _ocs_edit "$@" ;;
        help | -h | --help) _ocs_help ;;
        version | -v | --version) echo "ocs $OCS_VERSION ($_OCS_SELF)" ;;
        reload) _ocs_reload ;;
        history | hist) _ocs_history "$@" ;;
        sync) (_ocs_sync "$@") ;;
        sync-agent) _ocs_sync_agent "$@" ;;
        cd) _ocs_cd "$@" ;;
        dir) _ocs_dir "$@" ;;
        init) _ocs_init "$@" ;;
        prepare) _ocs_prepare "$@" ;;
        tools) _ocs_tools "$@" ;;
        ssh) _ocs_ssh "$@" ;;
        apply) _ocs_apply "$@" ;;
        backup) _ocs_backup "$@" ;;
        etcd) [[ ${1:-} == backup ]] && shift; _ocs_backup etcd "$@" ;;
        etcdbackup) _ocs_backup etcd "$@" ;;

        migrate) _ocs_migrate "$@" ;;
        fix-perms) _ocs_fix_perms "$@" ;;
        root-init) _ocs_root_init ;;
        root-setup) _ocs_root_setup "$@" ;;
        join | join-group) _ocs_group_join && _ocs_ok "${USER:-$(id -un)} is in group $OCS_GROUP" ;;
        -*) _ocs_err "unknown option $cmd"; _ocs_help; return 2 ;;
        *) _ocs_select "$cmd" ;;
    esac
}

# ------------------------------------------------------------ shell glue ---

# ------------------------------------------------------------------ history ---

# one line per command:
#   <time> <tz>  cluster=  ns=  user=<OCP user>  rc=  dur=  owner=<person>  linux=<account>  session=  cmd=<command>
_ocs_hist_write() { # start-epoch duration rc cluster ns ocp-user command
    [[ $OCS_HISTORY == 1 ]] || return 0
    local cmd=${7//$'\n'/ ⏎ } f=$OCS_STATE_DIR/history.log lu=${USER:-$(id -un 2>/dev/null)} ou=${6:--} sc=${SSH_CLIENT:-}
    cmd=${cmd//$'\t'/ }
    _ocs_redact "$cmd"; cmd=$REPLY
    ou=${ou// /_}
    _ocs_mkdir "$OCS_STATE_DIR" || return 0
    (umask 077 && printf '%(%F %T %z)T  cluster=%s  ns=%s  user=%s  rc=%s  dur=%ss  owner=%s  linux=%s  session=%s  cmd=%s\n' "$1" \
        "${4:--}" "${5:--}" "$ou" "$3" "$2" "${_OCS_OWNER:-?}" "${lu:-?}" "${OCS_SESSION:-?}" "$cmd" >>"$f") 2>/dev/null
    if [[ $OCS_HISTORY_SYSLOG == 1 ]] && command -v logger >/dev/null 2>&1; then
        logger -t ocs-history -- "cluster=${4:--} ns=${5:--} user=$ou rc=$3 dur=${2}s owner=${_OCS_OWNER:-?} linux=${lu:-?} from=${sc%% *} session=${OCS_SESSION:-?} cmd=$cmd" 2>/dev/null
    fi
    return 0
}

# exec mode (`ocs` run as a script): one line per invocation
_ocs_hist_exec() { # rc
    [[ -n ${_OCS_EXEC_CMD:-} ]] || return 0
    local now
    printf -v now '%(%s)T' -1
    _ocs_hist_write "$((now - (SECONDS - _OCS_EXEC_T0)))" "$((SECONDS - _OCS_EXEC_T0))" "$1" "${OCS_CLUSTER:--}" \
        "${_OCS_NS:--}" "${OCS_WHO:--}" "$_OCS_EXEC_CMD"
    _OCS_EXEC_CMD=''
}

_ocs_hist_rotate() {
    local f=$OCS_STATE_DIR/history.log sz
    [[ -f $f ]] || return 0
    sz=$(stat -c %s -- "$f" 2>/dev/null || stat -f %z -- "$f" 2>/dev/null) || return 0
    ((sz > OCS_HISTORY_MAX_MB * 1048576)) && mv -f -- "$f" "$f.1" 2>/dev/null
    return 0
}

_ocs_history_usage() {
    cat <<EOF
usage: ocs history [-n N] [-c cluster] [-g text] [-v] [--raw]
  -n N        last N entries (default 50)
  -c cluster  only entries of this cluster (substring)
  -g text     only entries containing text (case-insensitive)
  -v          also show person, Linux account and session
  --raw       print the log lines as stored
  log: $OCS_STATE_DIR/history.log (+ .1), syslog tag ocs-history
EOF
}

# pad by characters, not bytes ("→", "✓" are multi-byte)
_ocs_padr() { # text width -> REPLY
    REPLY=$1
    ((${#REPLY} < $2)) && REPLY+=$(printf '%*s' $(($2 - ${#REPLY})) '')
    return 0
}

_ocs_history() { # [-n N] [-c cluster] [-g text] [-v] [--raw]
    local cnt=50 cl='' g='' raw=0 verbose=0 f=$OCS_STATE_DIR/history.log line i k w re_new re_old
    local -a T=() C=() N=() U=() R=() D=() O=() L=() S=() X=() h=() wd=()
    while (($#)); do
        case $1 in
            -n) cnt=${2:-}; shift ;;
            -c) cl=${2:-}; shift ;;
            -g) g=${2:-}; shift ;;
            -v | --verbose) verbose=1 ;;
            --raw) raw=1 ;;
            -h | --help) _ocs_history_usage; return 0 ;;
            -[0-9]*) cnt=${1#-} ;;
            *) _ocs_history_usage >&2; return 2 ;;
        esac
        shift
    done
    [[ $cnt =~ ^[0-9]+$ ]] || { _ocs_err "-n needs a number"; return 2; }
    [[ -r $f || -r $f.1 ]] || { _ocs_info "no history yet ($f)"; return 0; }
    re_new='^([0-9-]+ [0-9:]+) [+-][0-9]+  cluster=([^ ]*)  ns=([^ ]*)  user=([^ ]*)  rc=([^ ]*)  dur=([^ ]*)  owner=([^ ]*)  linux=([^ ]*)  session=([^ ]*)  cmd=(.*)$'
    re_old='^([0-9-]+ [0-9:]+) [+-][0-9]+  owner=([^ ]*)  user=([^ ]*)  session=([^ ]*)  cluster=([^ ]*)  ns=([^ ]*)  rc=([^ ]*)  ([0-9-]+)s  (.*)$'
    while IFS= read -r line; do
        if ((raw)); then printf '%s\n' "$line"; continue; fi
        if [[ $line =~ $re_new ]]; then
            T+=("${BASH_REMATCH[1]}") C+=("${BASH_REMATCH[2]}") N+=("${BASH_REMATCH[3]}") U+=("${BASH_REMATCH[4]}")
            R+=("${BASH_REMATCH[5]}") D+=("${BASH_REMATCH[6]}") O+=("${BASH_REMATCH[7]}") L+=("${BASH_REMATCH[8]}")
            S+=("${BASH_REMATCH[9]}") X+=("${BASH_REMATCH[10]}")
        elif [[ $line =~ $re_old ]]; then   # format of ocs <= 0.1.0 (no OCP user)
            T+=("${BASH_REMATCH[1]}") O+=("${BASH_REMATCH[2]}") L+=("${BASH_REMATCH[3]}") S+=("${BASH_REMATCH[4]}")
            C+=("${BASH_REMATCH[5]}") N+=("${BASH_REMATCH[6]}") R+=("${BASH_REMATCH[7]}") D+=("${BASH_REMATCH[8]}s")
            U+=(-) X+=("${BASH_REMATCH[9]}")
        else
            continue
        fi
        i=$((${#T[@]} - 1))
        if [[ -n $cl && ${C[i]} != *"$cl"* ]]; then
            unset 'T[i]' 'C[i]' 'N[i]' 'U[i]' 'R[i]' 'D[i]' 'O[i]' 'L[i]' 'S[i]' 'X[i]'
            T=("${T[@]}") C=("${C[@]}") N=("${N[@]}") U=("${U[@]}") R=("${R[@]}") D=("${D[@]}")
            O=("${O[@]}") L=("${L[@]}") S=("${S[@]}") X=("${X[@]}")
        fi
    done < <({ [[ -r $f.1 ]] && cat -- "$f.1"; [[ -r $f ]] && cat -- "$f"; } |
        { if [[ -n $g ]]; then grep -iF -- "$g"; else cat; fi; } |
        { if [[ -n $cl ]]; then grep -F -- "$cl"; else cat; fi; } | tail -n $((cnt * 4 + 50)))
    ((raw)) && return 0
    ((${#T[@]})) || { _ocs_info "no matching entries"; return 0; }

    # last N, then column widths from what is shown
    k=$((${#T[@]} > cnt ? ${#T[@]} - cnt : 0))
    h=(TIME CLUSTER NAMESPACE "OCP USER" RESULT DURATION OWNER LINUX SESSION)
    for i in "${!h[@]}"; do wd[i]=${#h[i]}; done
    wd[0]=19 wd[4]=6
    for ((i = k; i < ${#T[@]}; i++)); do
        for w in 1:C 2:N 3:U 5:D 6:O 7:L 8:S; do
            local -n col=${w#*:}
            ((${#col[i]} > wd[${w%%:*}])) && wd[${w%%:*}]=${#col[i]}
            unset -n col
        done
    done
    line=''
    for i in 0 1 2 3 4 5; do _ocs_padr "${h[i]}" "${wd[i]}"; line+="$REPLY  "; done
    if ((verbose)); then for i in 6 7 8; do _ocs_padr "${h[i]}" "${wd[i]}"; line+="$REPLY  "; done; fi
    printf '%s%sCOMMAND%s\n' "$_oc_d" "$line" "$_oc_0"
    for ((i = k; i < ${#T[@]}; i++)); do
        line="$_oc_d${T[i]}$_oc_0  "
        _ocs_padr "${C[i]}" "${wd[1]}"; line+="$_oc_c$REPLY$_oc_0  "
        _ocs_padr "${N[i]}" "${wd[2]}"; line+="$_oc_c$REPLY$_oc_0  "
        _ocs_padr "${U[i]}" "${wd[3]}"; line+="$_oc_g$REPLY$_oc_0  "
        if [[ ${R[i]} == 0 ]]; then _ocs_padr "✓ ok" "${wd[4]}"; line+="$_oc_g$REPLY$_oc_0  "
        else _ocs_padr "✗ ${R[i]}" "${wd[4]}"; line+="$_oc_r$REPLY$_oc_0  "; fi
        line+="$_oc_d$(printf '%*s' "${wd[5]}" "${D[i]}")$_oc_0  "
        if ((verbose)); then
            for w in 6:O 7:L 8:S; do
                local -n col=${w#*:}
                _ocs_padr "${col[i]}" "${wd[${w%%:*}]}"; line+="$REPLY  "
                unset -n col
            done
        fi
        printf '%s%s%s%s\n' "$line" "$_oc_b" "${X[i]}" "$_oc_0"
    done
}

# ------------------------------------------------------------------ prompt ---
#
# ┌─ prod-ist  fatih.solen:default  ~/dir  2026-12-02 11:17:38
# └─ $            (non-UTF-8 locale:  "> $" without the frame)

_ocs_prompt_hook() {
    local rc=$? n cmd now dur start cl HISTTIMEFORMAT=
    # history: the command that just finished (the history number moved)
    if [[ $OCS_HISTORY == 1 ]]; then
        n=$HISTCMD
        if [[ -z ${_OCS_H_LAST:-} ]]; then
            _OCS_H_LAST=$n
        elif [[ $n != "$_OCS_H_LAST" ]]; then
            _OCS_H_LAST=$n
            # `history 1` (not `fc -ln -1`: in a subshell that returns the entry before)
            cmd=$(history 1)
            [[ $cmd =~ ^[[:space:]]*[0-9]+\*?[[:space:]]+ ]] && cmd=${cmd#"${BASH_REMATCH[0]}"}
            if [[ -n $cmd && ( -n ${_OCS_H_CL:-} || $cmd == ocs || $cmd == "ocs "* ) ]]; then
                # _OCS_T0 = start of the command (set by PS0); without it the duration is unknown ("-")
                # and the start time is taken as now
                printf -v now '%(%s)T' -1
                if [[ -n ${_OCS_T0:-} ]]; then
                    dur=$((SECONDS - _OCS_T0))
                    start=$((now - dur))
                else
                    dur=- start=$now
                fi
                cl=${_OCS_H_CL:--}
                [[ ${OCS_CLUSTER:-} != "${_OCS_H_CL:-}" ]] && cl+="→${OCS_CLUSTER:--}"
                _ocs_hist_write "$start" "$dur" "$rc" "$cl" "${_OCS_H_NS:--}" "${_OCS_H_WHO:--}" "$cmd"
            fi
        fi
        _OCS_T0=''
    fi

    _OCS_PL1=''
    if [[ -n ${OCS_CLUSTER:-} && -n ${KUBECONFIG:-} ]]; then
        _ocs_ns_refresh
        local who=''
        [[ $OCS_PROMPT_USER == 1 && -n ${OCS_WHO:-} ]] && who="$OCS_WHO:"
        if [[ -z ${NO_COLOR:-} ]]; then
            _ocs_env_style "${OCS_ENV:-}"
            _OCS_PL1=$'\001'"$REPLY"$'\002'" ${OCS_CLUSTER} "$'\001\e[0m\002 \001\e[0;32m\002'"$who"$'\001\e[0;36m\002'"${_OCS_NS}"$'\001\e[0m\002  '
        else
            _OCS_PL1="[${OCS_CLUSTER}] $who${_OCS_NS}  "
        fi
    else
        _OCS_NS=''
    fi
    _OCS_H_CL=${OCS_CLUSTER:-} _OCS_H_NS=${_OCS_NS:-} _OCS_H_WHO=${OCS_CLUSTER:+${OCS_WHO:-}}
    return $rc
}

_ocs_prompt_install() {
    local tpl top bot g='' z='' blue='' dim='' loc=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
    if [[ -z ${NO_COLOR:-} ]]; then
        g='\[\e[1;32m\]' z='\[\e[0m\]' blue='\[\e[1;94m\]' dim='\[\e[2m\]'
    fi
    if [[ ${loc,,} == *utf-8* || ${loc,,} == *utf8* ]]; then
        # without a cluster badge keep one space between the frame and the folder
        top="$g┌─$z"'${_OCS_PL1:- }' bot="$g└─$z"
    else
        # box-drawing characters need a UTF-8 terminal
        top='${_OCS_PL1}' bot="$g>$z"
    fi
    tpl="$top$blue"'\w'"$z  $dim"'\D{%Y-%m-%d %H:%M:%S}'"$z"'\n'"$bot"' \$ '
    if [[ $OCS_PROMPT == 1 ]]; then
        if [[ $PS1 != *_OCS_PL1* ]]; then
            # remember the user's prompt (without the badge prefix of older ocs versions)
            _OCS_PS1_ORIG=${PS1#'${_OCS_PS1}'}
        fi
        PS1=$tpl
    elif [[ $PS1 == *_OCS_PL1* ]]; then
        PS1=${_OCS_PS1_ORIG:-'\u@\h:\w\$ '}
    fi
}

_ocs_complete() {
    local cur=${COMP_WORDS[COMP_CWORD]} prev=${COMP_WORDS[COMP_CWORD - 1]}
    local cmds='-m -s -e select ls status current ns login logout run each shell off edit cd dir init prepare migrate tools ssh apply backup fix-perms root-setup history sync etcdbackup join reload version help'
    _ocs_load quiet 2>/dev/null
    if ((COMP_CWORD == 1)); then
        mapfile -t COMPREPLY < <(compgen -W "$cmds ${_OCS_N[*]}" -- "$cur")
    elif ((COMP_CWORD == 2)); then
        case $prev in
            select | sel | use | sw | switch | run | exec | sh | shell)
                mapfile -t COMPREPLY < <(compgen -W "${_OCS_N[*]}" -- "$cur") ;;
            logout) mapfile -t COMPREPLY < <(compgen -W "-a ${_OCS_N[*]}" -- "$cur") ;;
            login) mapfile -t COMPREPLY < <(compgen -W "--all -s -e -m --help ${_OCS_N[*]}" -- "$cur") ;;
            ls | list | st | status) mapfile -t COMPREPLY < <(compgen -W '-s -e -m --help' -- "$cur") ;;
            cd | dir | prepare | migrate | fix-perms | init) mapfile -t COMPREPLY < <(compgen -W "${_OCS_N[*]}" -- "$cur") ;;
            backup) mapfile -t COMPREPLY < <(compgen -W 'etcd' -- "$cur") ;;
            etcd) mapfile -t COMPREPLY < <(compgen -W 'backup' -- "$cur") ;;
            etcdbackup) mapfile -t COMPREPLY < <(compgen -W "set-timer unset-timer status --all --due --with-current-user --keep -s -e -m ${_OCS_N[*]}" -- "$cur") ;;
            sync) mapfile -t COMPREPLY < <(compgen -W 'setup interval status conflicts --dry-run --force' -- "$cur") ;;
            ssh) _ocs_has_kctl && mapfile -t COMPREPLY < <(compgen -W "$(_ocs_kctl get nodes -o name --request-timeout=2s 2>/dev/null | sed 's#^node/##')" -- "$cur") ;;
            apply) [[ -n ${OCS_CLUSTER:-} && -d $OCS_ROOT/$OCS_CLUSTER/manifests ]] &&
                mapfile -t COMPREPLY < <(cd "$OCS_ROOT/$OCS_CLUSTER/manifests" && compgen -f -- "$cur") ;;
            each | all) mapfile -t COMPREPLY < <(compgen -W '-s -e -m -y -- --help' -- "$cur") ;;
            edit | config) mapfile -t COMPREPLY < <(compgen -W '-s --help' -- "$cur") ;;
            *) [[ $cur == -* ]] && mapfile -t COMPREPLY < <(compgen -W '--help' -- "$cur") ;;
        esac
    elif [[ ${COMP_WORDS[1]} == run || ${COMP_WORDS[1]} == each ]]; then
        mapfile -t COMPREPLY < <(compgen -c -- "$cur")
    fi
}

# Remove a shell/session dir; session tokens are revoked on the server first (in the background).
_ocs_drop_dir() {
    local d=${1%/} f
    if [[ $OCS_LOGOUT_ON_EXIT == 1 ]] && compgen -G "$d/creds/*.kubeconfig" >/dev/null && command -v oc >/dev/null 2>&1; then
        mv -f -- "$d" "$d.closing" 2>/dev/null || return 0
        (
            for f in "$d.closing"/creds/*.kubeconfig; do
                KUBECONFIG=$f oc logout --request-timeout=5s
            done
            rm -rf -- "$d.closing"
        ) >/dev/null 2>&1 </dev/null &
        disown 2>/dev/null
    else
        rm -rf -- "$d"
    fi
}

_ocs_cleanup_stale() {
    local d p
    [[ -d $OCS_RUNTIME_DIR ]] || return 0
    for d in "$OCS_RUNTIME_DIR"/*/; do
        [[ -d $d ]] || continue
        p=${d%/}; p=${p##*/}
        [[ $p =~ ^[0-9]+$ ]] || continue
        kill -0 "$p" 2>/dev/null || _ocs_drop_dir "$d"
    done
}

_ocs_cleanup_self() { _ocs_drop_dir "$OCS_RUNTIME_DIR/${BASHPID:-$$}"; }

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    _ocs_session
    _ocs_owner
    _OCS_EXEC=1 _OCS_EXEC_T0=$SECONDS _OCS_EXEC_CMD="ocs $*"
    # the peer's sync agent is called many times per run: not a user command
    [[ ${1:-} == sync-agent ]] && _OCS_EXEC_CMD=''
    ocs "$@"
    _rc=$?
    _ocs_hist_exec "$_rc"
    # runtime files of this process (ssh key copies, isolated kubeconfigs, logins of its own session)
    [[ -d $OCS_RUNTIME_DIR/$$ ]] && _ocs_drop_dir "$OCS_RUNTIME_DIR/$$"
    exit $_rc
fi

_ocs_colors
_ocs_owner
_ocs_session
complete -F _ocs_complete ocs
_ocs_cleanup_stale

if [[ $- == *i* ]]; then
    # keep an EXIT trap the user already has: ocs cleanup runs first, then the user's command
    _ocs_old_exit=$(trap -p EXIT)
    if [[ -z $_ocs_old_exit ]]; then
        trap '_ocs_cleanup_self' EXIT
    elif [[ $_ocs_old_exit != *_ocs_cleanup_self* ]]; then
        eval "_ocs_old_exit=(${_ocs_old_exit})"
        # shellcheck disable=SC2064
        trap "_ocs_cleanup_self; ${_ocs_old_exit[2]}" EXIT
    fi
    unset _ocs_old_exit

    # the hook drives both the prompt and the command history log
    if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == 'declare -a'* ]]; then
        [[ " ${PROMPT_COMMAND[*]} " == *" _ocs_prompt_hook "* ]] || PROMPT_COMMAND=(_ocs_prompt_hook "${PROMPT_COMMAND[@]}")
    else
        # shellcheck disable=SC2128,SC2178
        [[ ${PROMPT_COMMAND:-} == *_ocs_prompt_hook* ]] || PROMPT_COMMAND="_ocs_prompt_hook${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
    fi
    # PS0 (bash >= 4.4) is expanded right before a command runs: records its start for the duration
    [[ ${PS0:-} == *_OCS_T0* ]] || PS0='${_OCS_T0:0:$((_OCS_T0=SECONDS,0))}'"${PS0:-}"
    _ocs_prompt_install
    _ocs_hist_rotate

    if [[ -n ${OCS_CLUSTER:-} && ${KUBECONFIG:-} == "$OCS_RUNTIME_DIR/"* && ${KUBECONFIG:-} != "$OCS_RUNTIME_DIR/${BASHPID:-$$}/"* ]]; then
        if _ocs_load quiet && _ocs_find "$OCS_CLUSTER" && _ocs_src_kc "$REPLY" && [[ $_OCS_SRC != none ]]; then
            _ocs_find "$OCS_CLUSTER" && OCS_VERIFY=0 _ocs_use "$REPLY" noconfirm 2>/dev/null
        else
            _ocs_off 2>/dev/null
        fi
    fi

    if [[ -z ${OCS_CLUSTER:-} ]]; then
        if [[ $OCS_AUTO_RESTORE == 1 && -r $OCS_STATE_DIR/last ]] && _ocs_load quiet && _ocs_find "$(<"$OCS_STATE_DIR/last")"; then
            OCS_VERIFY=0 _ocs_use "$REPLY" || { [[ $OCS_GUARD == 1 ]] && export KUBECONFIG=/dev/null; }
        elif [[ $OCS_GUARD == 1 && -z ${KUBECONFIG:-} ]]; then
            export KUBECONFIG=/dev/null
        fi
    fi
fi
