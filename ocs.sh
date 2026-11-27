#!/usr/bin/env bash
# shellcheck disable=SC2030,SC2031
#
# ocs - OpenShift Cluster Switcher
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

OCS_VERSION="0.1.0"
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

# ---------------------------------------------------------------- helpers ---

_ocs_colors() {
    if [[ -t 2 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
        _oc_0=$'\e[0m' _oc_b=$'\e[1m' _oc_d=$'\e[2m' _oc_r=$'\e[31m' _oc_g=$'\e[32m'
        _oc_y=$'\e[33m' _oc_c=$'\e[36m' _oc_m=$'\e[35m'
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
        stag* | stg* | preprod* | uat*)   REPLY=$'\e[1;30;43m' ;;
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
# name | env | api | kubeconfig | description
#   kubeconfig: path to a static kubeconfig (e.g. installer auth/kubeconfig),
#               or empty / "login" => no static credentials, `ocs login` (per terminal session)

_ocs_load() {
    local quiet=${1:-} f line name env api kc desc i idx
    _OCS_N=() _OCS_E=() _OCS_A=() _OCS_K=() _OCS_D=()
    for f in "$OCS_SYSTEM_CONFIG" "$OCS_USER_CONFIG"; do
        [[ -r $f ]] || continue
        while IFS= read -r line || [[ -n $line ]]; do
            _ocs_trim "$line"; line=$REPLY
            [[ -z $line || $line == \#* ]] && continue
            IFS='|' read -r name env api kc desc <<<"$line"
            _ocs_trim "$name"; name=$REPLY
            _ocs_trim "$env";  env=${REPLY:-other}
            _ocs_trim "$api";  api=${REPLY%/}
            _ocs_trim "$kc";   kc=$REPLY
            _ocs_trim "$desc"; desc=$REPLY
            if [[ ! $name =~ ^[A-Za-z0-9._-]+$ || -z $api ]]; then
                if [[ -z $quiet && $_OCS_WARNED != *"|$f:$line|"* ]]; then
                    _ocs_warn "${f}: invalid line skipped: $line"
                    _OCS_WARNED+="|$f:$line|"
                fi
                continue
            fi
            [[ $api == *://* ]] || api="https://$api"
            # shellcheck disable=SC2088
            case $kc in
                login) kc='' ;;
                '~' | '~/'*) kc=$HOME${kc#\~} ;;
            esac
            idx=${#_OCS_N[@]}
            for i in "${!_OCS_N[@]}"; do
                [[ ${_OCS_N[i]} == "$name" ]] && { idx=$i; break; }
            done
            _OCS_N[idx]=$name _OCS_E[idx]=$env _OCS_A[idx]=$api _OCS_K[idx]=$kc _OCS_D[idx]=$desc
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
# Keep only clusters whose name matches REGEX (case-insensitive, like `grep -iE`).
_ocs_filter() { # regex
    local re=${1,,} i fn=() fe=() fa=() fk=() fd=()
    for i in "${!_OCS_N[@]}"; do
        [[ ${_OCS_N[i],,} =~ $re ]] || continue
        fn+=("${_OCS_N[i]}") fe+=("${_OCS_E[i]}") fa+=("${_OCS_A[i]}") fk+=("${_OCS_K[i]}") fd+=("${_OCS_D[i]}")
    done
    _OCS_N=("${fn[@]}") _OCS_E=("${fe[@]}") _OCS_A=("${fa[@]}") _OCS_K=("${fk[@]}") _OCS_D=("${fd[@]}")
    ((${#_OCS_N[@]})) || { _ocs_err "no cluster name matches '$1'"; return 1; }
}

# Parse a leading "-m REGEX" -> _OCS_M (regex), _OCS_SHIFT (args consumed)
_ocs_opt_m() {
    _OCS_M='' _OCS_SHIFT=0
    case ${1:-} in
        -m | --match)
            [[ -n ${2:-} ]] || { _ocs_err "-m needs a pattern"; return 2; }
            _OCS_M=$2 _OCS_SHIFT=2 ;;
        -m?*) _OCS_M=${1#-m} _OCS_SHIFT=1 ;;
        --match=*) _OCS_M=${1#*=} _OCS_SHIFT=1 ;;
    esac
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
    _OCS_NW=4 _OCS_EW=3 _OCS_HW=4
    for i in "${!_OCS_N[@]}"; do
        h=${_OCS_A[i]#*://}; h=${h%%/*}
        ((${#_OCS_N[i]} > _OCS_NW)) && _OCS_NW=${#_OCS_N[i]}
        ((${#_OCS_E[i]} > _OCS_EW)) && _OCS_EW=${#_OCS_E[i]}
        ((${#h} > _OCS_HW)) && _OCS_HW=${#h}
    done
}

_ocs_line() { # index [extra-column] -> REPLY, plus _L_PRE / _L_NAME / _L_POST for the picker
    local i=$1 extra=${2:-} mark='  ' host
    if [[ ${_OCS_N[i]} == "${OCS_CLUSTER:-}" ]]; then
        if [[ -n $_oc_0 ]]; then mark="${_oc_g}●${_oc_0} "; else mark='* '; fi
    fi
    host=${_OCS_A[i]#*://}; host=${host%%/*}
    _ocs_badge "${_OCS_E[i]}" "$_OCS_EW"
    _L_PRE="$mark$REPLY"
    printf -v _L_NAME '%s%-*s%s' "$_oc_b" "$_OCS_NW" "${_OCS_N[i]}" "$_oc_0"
    printf -v _L_POST ' %s%-*s%s  %s%s' "$_oc_d" "$_OCS_HW" "$host" "$_oc_0" "${extra:+$extra  }" "${_OCS_D[i]}"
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
            --query="$query" --header='enter: select · esc: cancel')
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
        list=$((rows - 5))
        ((list < 3)) && list=3
        ((sel < top)) && top=$sel
        ((sel >= top + list)) && top=$((sel - list + 1))

        out=$'\e[H\e[2J'
        out+=" ${_oc_b}${_oc_c}⎈ ${title}${_oc_0}  ${_oc_d}${n}/${#keys[@]}${_oc_0}"$'\n'
        out+=" ${_oc_y}❯${_oc_0} ${query}${_oc_d}▏${_oc_0}"$'\n\n'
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
    local i items=() preview=''
    _OCS_ST=()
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
        items+=("$i"$'\t'"$_L_PRE"$'\t'"$_L_NAME"$'\t'"$_L_POST"$'\t'"${_OCS_A[i]}"$'\t'"$kc")
    done
    preview='printf "API         : %s\nCredentials : %s\nreadyz      : " {5} {6}; '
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
    _OCS_NS_KC=''
    _ocs_mkdir "$OCS_STATE_DIR" && printf '%s\n' "$name" >"$OCS_STATE_DIR/last"
    _ocs_audit switch "$name"
    _ocs_summary "$i"

    if [[ -n ${_OCS_EXEC:-} ]]; then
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
    if [[ -n ${_OCS_M:-} ]]; then
        _ocs_filter "$_OCS_M" || return 1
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
    if [[ $OCS_GUARD == 1 ]]; then export KUBECONFIG=/dev/null; else unset KUBECONFIG; fi
    _OCS_PS1=''
    _ocs_ok "no cluster selected"
}

# ------------------------------------------------------------------ login ---

_ocs_login() { # [cluster]
    local i name api dest tmp who
    (($# <= 1)) && [[ ${1:-} != -* ]] || { _ocs_err "usage: ocs login [cluster]"; return 2; }
    _ocs_load || return 1
    if [[ -n ${1:-} ]]; then
        _ocs_resolve "$1" || return 1
    elif [[ -n ${OCS_CLUSTER:-} ]] && _ocs_find "$OCS_CLUSTER"; then
        :
    else
        _ocs_pick_cluster "" || return 1
    fi
    i=$REPLY name=${_OCS_N[$REPLY]} api=${_OCS_A[$REPLY]}
    if [[ -n ${_OCS_K[i]} ]]; then
        _ocs_err "$name uses a static kubeconfig (${_OCS_K[i]}); set its kubeconfig column to 'login' to use ocs login"
        return 1
    fi
    command -v oc >/dev/null 2>&1 || { _ocs_err "oc not found in PATH"; return 1; }

    local -a args=(--server="$api")
    [[ $OCS_LOGIN_INSECURE == 1 ]] && args+=(--insecure-skip-tls-verify=true)
    _ocs_ask "  Username for $name${OCS_LOGIN_USER:+ [$OCS_LOGIN_USER]}: "
    REPLY=${REPLY:-$OCS_LOGIN_USER}
    [[ -n $REPLY ]] || { _ocs_info "cancelled"; return 1; }
    args+=(-u "$REPLY")

    _ocs_creds_kc "$name"; dest=$REPLY
    tmp="${dest%/*}/.$name.$$.tmp"
    _ocs_mkdir "${dest%/*}" || return 1
    rm -f -- "$tmp"
    _ocs_info "oc login → $api  (only for this terminal session)"
    # shellcheck disable=SC2086
    if ! (
        umask 077
        { : </dev/tty; } 2>/dev/null && exec </dev/tty
        KUBECONFIG=$tmp oc login "${args[@]}" $OCS_LOGIN_ARGS
    ); then
        rm -f -- "$tmp"
        _ocs_err "login failed"
        return 1
    fi
    mv -f -- "$tmp" "$dest" || return 1
    who=$(KUBECONFIG=$dest oc whoami --request-timeout="${OCS_TIMEOUT}s" 2>/dev/null)
    _ocs_audit login "$name" "as=${who:-?}"
    _ocs_use "$i" noconfirm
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
    if [[ -n ${_OCS_M:-} ]]; then _ocs_filter "$_OCS_M" || return 1; fi
    _ocs_widths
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
}

# Parallel health/identity probe of all clusters -> _OCS_ST[i] (formatted status columns)
_ocs_probe() { # timeout
    local t=$1 i tmp code who ver src api_s auth_s oldint intr=0 rc
    _OCS_ST=()
    command -v curl >/dev/null 2>&1 || return 1
    tmp=$(mktemp -d) || return 1
    oldint=$(trap -p INT)
    trap 'intr=1' INT
    (
        for i in "${!_OCS_N[@]}"; do
            (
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
                printf '%s\n%s\n%s\n%s\n' "$code" "$who" "$ver" "$src" >"$tmp/$i"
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
        { read -r code; read -r who; read -r ver; read -r src; } <"$tmp/$i" 2>/dev/null
        # text padded separately: printf widths count bytes, and the symbols are multi-byte
        case $code in
            200) api_s="${_oc_g}✓ $(printf '%-5s' ready)${_oc_0}" ;;
            000) api_s="${_oc_r}✗ $(printf '%-5s' down)${_oc_0}" ;;
            *)   api_s="${_oc_y}! $(printf '%-5s' "$code")${_oc_0}" ;;
        esac
        if [[ -n $who ]]; then
            printf -v auth_s '%s%-22.22s%s' "$_oc_g" "$who" "$_oc_0"
        elif [[ $src == none ]]; then
            auth_s="${_oc_y}↪ $(printf '%-20s' 'login needed')${_oc_0}"
        else
            printf -v auth_s '%s%-22s%s' "$_oc_d" "-" "$_oc_0"
        fi
        _OCS_ST[i]="$api_s  $auth_s  ${_oc_m}$(printf '%-8s' "${ver:--}")${_oc_0}"
    done
    rm -rf -- "$tmp"
}

_ocs_status() {
    local i
    _ocs_load || return 1
    if [[ -n ${_OCS_M:-} ]]; then _ocs_filter "$_OCS_M" || return 1; fi
    command -v curl >/dev/null 2>&1 || { _ocs_err "curl not found"; return 1; }
    _ocs_info "checking ${#_OCS_N[@]} clusters (timeout ${OCS_TIMEOUT}s)…"
    _ocs_probe "$OCS_TIMEOUT"
    _ocs_widths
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

_ocs_each() { # [-e env] [-m glob] [-y] [--] cmd...
    local envf='' pat='' yes=0 i rc fails=() sel=() prods=()
    while (($#)); do
        case $1 in
            -e | --env)   envf=$2; shift 2 ;;
            -m | --match) pat=$2; shift 2 ;;
            -y | --yes)   yes=1; shift ;;
            --) shift; break ;;
            -*) _ocs_err "unknown option $1"; return 2 ;;
            *) break ;;
        esac
    done
    (($#)) || { _ocs_err "usage: ocs each [-e env] [-m glob] [-y] [--] <command...>"; return 2; }
    _ocs_load || return 1
    if [[ -n $pat ]]; then _ocs_filter "$pat" || return 1; fi
    for i in "${!_OCS_N[@]}"; do
        [[ -z $envf || ${_OCS_E[i],,} == "${envf,,}"* ]] || continue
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

# ---------------------------------------------------------------- misc ---

_ocs_audit() { # action cluster [extra key=value]
    [[ $OCS_AUDIT == 1 ]] || return 0
    local msg="action=$1 cluster=$2 owner=$_OCS_OWNER user=${USER:-?} from=${SSH_CLIENT%% *} session=${OCS_SESSION:-?}"
    [[ -n ${3:-} ]] && msg+=" $3"
    _ocs_mkdir "$OCS_STATE_DIR" && printf '%(%F %T)T %s\n' -1 "$msg" >>"$OCS_STATE_DIR/audit.log" 2>/dev/null
    command -v logger >/dev/null 2>&1 && logger -t ocs -- "$msg" 2>/dev/null
    return 0
}

_ocs_template() {
    cat <<'EOF'
# ocs cluster definitions
#
# name | env | api | kubeconfig | description
#
#   name        unique id, used as `ocs <name>` (letters, digits, . _ -)
#   env         prod / stage / test / dev / lab ...  (prod => red badge + confirmation)
#   api         https://api.<cluster>.<domain>:6443
#   kubeconfig  path to a static kubeconfig (e.g. installer auth/kubeconfig; ~ allowed)
#               or "login" => no static credentials: switching or `ocs login` asks
#               username + password; the login lives only in the current terminal session
#   description free text
#
# /etc/ocs/clusters.conf is loaded first, ~/.config/ocs/clusters.conf overrides by name.

# prod-ist  | prod  | https://api.prod-ist.example.com:6443  | ~/clusters/prod-ist/auth/kubeconfig | Production Istanbul
# stage-01  | stage | https://api.stage-01.example.com:6443  | login                               | Staging
# lab-sno   | lab   | https://api.lab-sno.example.com:6443   | /home/kni/lab-sno/auth/kubeconfig   | SNO lab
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

_ocs_help() {
    local b=$_oc_b c=$_oc_c d=$_oc_d z=$_oc_0
    cat >&2 <<EOF
${b}${c}⎈ ocs${z} ${d}v$OCS_VERSION — OpenShift Cluster Switcher${z}

  ${b}ocs${z}                       interactive cluster picker (API ready / user / version)
  ${b}ocs -m${z} <regex>            only clusters whose name matches (like grep -iE); one match switches directly
  ${b}ocs${z} <name>                switch (cluster name: exact, prefix or substring)
  ${b}ocs -${z}                     back to previous cluster
  ${b}ocs select${z} <name>         same, for names clashing with subcommands (alias: use)
  ${b}ocs ls${z} [-m regex]         list clusters and credential state
  ${b}ocs status${z} [-m regex]     API health, identity and version of all clusters (parallel)
  ${b}ocs current${z}               show active cluster, user, namespace
  ${b}ocs ns${z} [namespace]        switch namespace (picker if omitted)
  ${b}ocs login${z} [name]          login to a "login" cluster (asks username/password), this session only
  ${b}ocs logout${z} [name | -a]    log out (token revoked) of one / all clusters
  ${b}ocs run${z} <name> -- cmd     run one command against a cluster without switching
  ${b}ocs each${z} [-e env] [-m regex] [-y] -- cmd
                            run a command on many clusters
  ${b}ocs shell${z} [name]          subshell bound to a cluster (exit to return)
  ${b}ocs off${z}                   deselect cluster in this shell
  ${b}ocs edit${z} [-s]             edit user (or -s system) config
  ${b}ocs version${z}               installed version and the file this shell has loaded
  ${b}ocs reload${z}                reload ocs in this shell (automatic after an update)
  ${b}ocs help${z}                  this help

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
    local cmd=${1:-} _OCS_M=''
    (($#)) && shift
    # `-m REGEX` before or after the command: ocs -m prod / ocs ls -m prod / ocs status -m ist
    case $cmd in
        -m | -m?* | --match | --match=*)
            _ocs_opt_m "$cmd" "$@" || return
            shift $((_OCS_SHIFT - 1))
            cmd=${1:-}
            (($#)) && shift
            ;;
        ls | list | st | status)
            _ocs_opt_m "$@" || return
            shift "$_OCS_SHIFT"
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
        -*) _ocs_err "unknown option $cmd"; _ocs_help; return 2 ;;
        *) _ocs_select "$cmd" ;;
    esac
}

# ------------------------------------------------------------ shell glue ---

_ocs_prompt_hook() {
    local rc=$?
    if [[ -n ${OCS_CLUSTER:-} && -n ${KUBECONFIG:-} ]]; then
        _ocs_ns_refresh
        if [[ -z ${NO_COLOR:-} ]]; then
            local who=''
            [[ $OCS_PROMPT_USER == 1 && -n ${OCS_WHO:-} ]] && who=$'\001\e[0;32m\002'"$OCS_WHO"
            _ocs_env_style "${OCS_ENV:-}"
            _OCS_PS1=$'\001'"$REPLY"$'\002'" ${OCS_CLUSTER} "$'\001\e[0m\002'"$who"$'\001\e[0;36m\002'":${_OCS_NS}"$'\001\e[0m\002 '
        else
            _OCS_PS1="[${OCS_CLUSTER}${OCS_WHO:+ $OCS_WHO}:${_OCS_NS}] "
        fi
    else
        _OCS_PS1=''
    fi
    return $rc
}

_ocs_complete() {
    local cur=${COMP_WORDS[COMP_CWORD]} prev=${COMP_WORDS[COMP_CWORD - 1]}
    local cmds='-m select ls status current ns login logout run each shell off edit reload version help'
    _ocs_load quiet 2>/dev/null
    if ((COMP_CWORD == 1)); then
        mapfile -t COMPREPLY < <(compgen -W "$cmds ${_OCS_N[*]}" -- "$cur")
    elif ((COMP_CWORD == 2)); then
        case $prev in
            select | sel | use | sw | switch | login | run | exec | sh | shell)
                mapfile -t COMPREPLY < <(compgen -W "${_OCS_N[*]}" -- "$cur") ;;
            logout) mapfile -t COMPREPLY < <(compgen -W "-a ${_OCS_N[*]}" -- "$cur") ;;
            each | all) mapfile -t COMPREPLY < <(compgen -W '-e -m -y --' -- "$cur") ;;
            edit) mapfile -t COMPREPLY < <(compgen -W '-s' -- "$cur") ;;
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
    _OCS_EXEC=1
    ocs "$@"
    exit $?
fi

_ocs_colors
_ocs_owner
_ocs_session
complete -F _ocs_complete ocs
_ocs_cleanup_stale

if [[ $- == *i* ]]; then
    [[ -z $(trap -p EXIT) ]] && trap '_ocs_cleanup_self' EXIT

    if [[ $OCS_PROMPT == 1 && $PS1 != *_OCS_PS1* ]]; then
        if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == 'declare -a'* ]]; then
            PROMPT_COMMAND=(_ocs_prompt_hook "${PROMPT_COMMAND[@]}")
        else
            # shellcheck disable=SC2128,SC2178
            PROMPT_COMMAND="_ocs_prompt_hook${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
        fi
        PS1='${_OCS_PS1}'"$PS1"
    fi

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
