#!/usr/bin/env bash
# Host-local receipts stay outside the portable node configuration. Never source them.
NX_STATE=/var/lib/nexusnode
NX_APP=/opt/NexusNode/managed
NX_COMMANDS=/usr/local/bin
NX_SYSTEMD=/etc/systemd/system
NX_OPENRC=/etc/init.d
NX_RUN=/run
NX_SYSCTL=/etc/sysctl.d/99-nexusnode.conf
NX_ID=''
export NEXUS_BIN="$NX_STATE/bin"
export NEXUS_LOG="$NX_STATE/log/install.log"

nx_plain_path() {
    [[ ! -L $1 && $(readlink -f -- "$1" 2>/dev/null) == "$1" ]]
}

nx_load_id() {
    NX_ID=''
    nx_plain_path "$NX_STATE" && [[ -d $NX_STATE && -O $NX_STATE ]] &&
        nx_plain_path "$NX_STATE/owner" && [[ -f $NX_STATE/owner && -O $NX_STATE/owner ]] &&
        nx_plain_path "$NX_STATE/receipts" && [[ -d $NX_STATE/receipts && -O $NX_STATE/receipts ]] &&
        read -r NX_ID < "$NX_STATE/owner" && [[ $NX_ID =~ ^[0-9a-f]{32}$ ]]
}

nx_init() {
    if [[ ! -e $NX_STATE && ! -L $NX_STATE ]]; then
        mkdir -m 755 "$NX_STATE" && mkdir -m 700 "$NX_STATE/receipts" || return 1
        tr -d '-' < /proc/sys/kernel/random/uuid > "$NX_STATE/owner" || return 1
    fi
    nx_load_id || {
        ui_err '安装标识缺失或异常，已保留原文件。'
        ui_info "请勿手动删除现有数据目录；核对 ${NX_STATE} 残留文件后再执行恢复或清理。"
        return 1
    }
    nx_directory "$NEXUS_BIN" && nx_directory "$NX_STATE/log" || return 1
    if [[ ! -e $NEXUS_LOG && ! -L $NEXUS_LOG ]]; then
        (umask 077; set -C; : > "$NEXUS_LOG") && nx_record "$NEXUS_LOG" inode || return 1
    fi
    nx_owned "$NEXUS_LOG" inode
}

# Derive receipt names from caller-selected paths. No path read from a file is
# ever fed to rm. Track inode as well as digest to recognize replaced files.
nx_receipt() {
    local key
    [[ $NX_ID =~ ^[0-9a-f]{32}$ ]] || return 1
    key=$(printf '%s' "$1" | sha256sum) || return 1
    printf '%s/receipts/%s' "$NX_STATE" "${key%% *}"
}

nx_signature() {
    local path=$1 kind=${2:-file} value='' inode
    inode=$(stat -c '%d:%i' "$path") || return 1
    case $kind in
        link) [[ -L $path ]] && value=$(readlink "$path") || return 1 ;;
        dir) nx_plain_path "$path" && [[ -d $path ]] || return 1 ;;
        inode|file)
            nx_plain_path "$path" && [[ -f $path ]] || return 1
            if [[ $kind == file ]]; then value=$(sha256sum < "$path") || return 1; fi ;;
        *) return 1 ;;
    esac
    printf '%s %s %s %s' "$NX_ID" "$kind" "$inode" "$value"
}

nx_record() {
    local receipt sig tmp
    receipt=$(nx_receipt "$1") && sig=$(nx_signature "$@") || return 1
    tmp=$(mktemp "${receipt}.tmp.XXXXXX") || return 1
    if printf '%s\n' "$sig" > "$tmp" && mv -f "$tmp" "$receipt"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

# Re-entrant per-install write lock (coordinates concurrent write operations across terminals/CLI).
# Uses flock when available, falling back to atomic mkdir lock. Exported so synchronous child hooks inherit re-entrancy.
export NX_LOCK_HELD=${NX_LOCK_HELD:-0}

nx_with_lock() {
    local wait_sec=0
    if [[ ${1:-} == --wait=* ]]; then
        wait_sec=${1#--wait=}
        shift
    fi
    if (( NX_LOCK_HELD > 0 )); then
        "$@"
        return $?
    fi
    if [[ ! -d $NX_STATE ]]; then
        local rc_nl=0
        export NX_LOCK_HELD=1
        "$@" || rc_nl=$?
        export NX_LOCK_HELD=0
        return "$rc_nl"
    fi
    local lockfile="$NX_STATE/.tx.lock" rc=0
    if command -v flock >/dev/null 2>&1; then
        local fd
        exec {fd}> "$lockfile" || { ui_err '无法打开操作锁文件。'; return 1; }
        if (( wait_sec > 0 )); then
            flock -w "$wait_sec" "$fd" || { exec {fd}>&-; ui_warn '已有其他 NexusNode 写操作正在执行，请稍后重试。'; return 1; }
        else
            flock -n "$fd" || { exec {fd}>&-; ui_warn '已有其他 NexusNode 写操作正在执行，请稍后重试。'; return 1; }
        fi
        export NX_LOCK_HELD=1
        export NX_LOCK_FD="$fd"
        "$@" || rc=$?
        export NX_LOCK_HELD=0
        export NX_LOCK_FD=""
        exec {fd}>&-
        return "$rc"
    else
        local lockdir="$NX_STATE/.tx.lock.d"
        if ! mkdir "$lockdir" 2>/dev/null; then
            ui_warn '已有其他 NexusNode 写操作正在执行，请稍后重试。'
            return 1
        fi
        export NX_LOCK_HELD=1
        "$@" || rc=$?
        export NX_LOCK_HELD=0
        rmdir "$lockdir" 2>/dev/null || true
        return "$rc"
    fi
}

nx_node_tag() {
    local key=$1 mode=$2 port=$3
    if [[ $key == xray ]]; then
        printf 'xray-%s-%s' "$mode" "$port"
    elif [[ $key == singbox ]]; then
        printf 'sb-%s-%s' "$mode" "$port"
    else
        return 1
    fi
}


# ------------------------------------------------------------------------------
# tsubasa: one service, exit.toml (service level) and peers.toml (one [name]
# section per client). These readers live here so the inventory, the header and
# the uninstall checks work without core/tsubasa.sh.
# ------------------------------------------------------------------------------
nx_tsubasa_exit() { printf '%s/tsubasa/exit.toml' "$NEXUS_DIR"; }
nx_tsubasa_peers() { printf '%s/tsubasa/peers.toml' "$NEXUS_DIR"; }

nx_tsubasa_has_config() {
    local file
    for file in "$NEXUS_DIR"/tsubasa/{exit,peers}.toml; do
        [[ ! -e $file && ! -L $file ]] || return 0
    done
    return 1
}

nx_tsubasa_deployed() {
    local exit_ peers
    exit_=$(nx_tsubasa_exit); peers=$(nx_tsubasa_peers)
    [[ -f $exit_ && ! -L $exit_ && -f $peers && ! -L $peers ]] &&
        nx_owned "$exit_" && nx_owned "$peers"
}

# Client names in file order. Only names this panel writes are recognised.
nx_tsubasa_clients() {
    local peers; peers=$(nx_tsubasa_peers)
    [[ -f $peers && ! -L $peers ]] || return 1
    awk '{ l=$0; sub(/^[[:space:]]+/, "", l); sub(/[[:space:]]+$/, "", l)
           if (l ~ /^\[[a-z0-9][a-z0-9-]*\]$/) print substr(l, 2, length(l) - 2) }' "$peers"
}

# password | ips of one client section, quotes and brackets removed.
nx_tsubasa_client_field() {
    local peers name=$1 field=$2 v
    peers=$(nx_tsubasa_peers)
    [[ -f $peers && ! -L $peers ]] || return 1
    v=$(awk -v want="[$name]" -v field="$field" '
        { l=$0; sub(/^[[:space:]]+/, "", l); sub(/[[:space:]]+$/, "", l) }
        l ~ /^\[/ { insec = (l == want); next }
        insec {
            k=l; sub(/=.*$/, "", k); gsub(/[[:space:]]/, "", k)
            if (k == field) {
                v=l; sub(/^[^=]*=[[:space:]]*/, "", v); gsub(/"/, "", v)
                sub(/^\[/, "", v); sub(/\]$/, "", v)
                sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v)
                print v; exit
            }
        }' "$peers") || return 1
    [[ -n $v ]] || return 1
    # Newline terminated: a caller that pipes it into `read` must not lose the last line.
    printf '%s\n' "$v"
}

# The panel writes simple quoted strings or bare scalars. A trailing # starts
# a comment only outside quotes. Reject malformed quotes rather than guessing.
nx_tsubasa_field() {
    local file=$1 key=$2
    [[ -f $file && ! -L $file ]] || return 1
    awk -v want="$key" '
        { eq=index($0,"="); if (!eq) next
          k=substr($0,1,eq-1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
          if (k != want) next
          v=substr($0,eq+1); sub(/^[[:space:]]+/, "", v)
          if (v ~ /^"[^"]*"[[:space:]]*(#.*)?$/) {
              sub(/^"/, "", v); sub(/".*/, "", v)
          } else {
              sub(/#.*/, "", v); sub(/[[:space:]]+$/, "", v)
              if (v ~ /["[:space:]]/) exit 1
          }
          if (!length(v)) exit 1
          printf "%s", v; found=1; exit }
        END { if (!found) exit 1 }' "$file"
}

# A "# nexus-<key>: value" comment line of exit.toml written by this panel.
nx_tsubasa_meta() {
    local file=$1 key=$2 v
    [[ -f $file && ! -L $file ]] || return 1
    v=$(sed -nE "s/^#[[:space:]]*nexus-${key}:[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p" "$file" | head -n 1)
    [[ -n $v ]] || return 1
    printf '%s' "$v"
}

nx_tsubasa_port() {
    local listen; listen=$(nx_tsubasa_field "$(nx_tsubasa_exit)" listen) || return 1
    [[ $listen =~ :([1-9][0-9]{0,4})$ ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}"
}

# A link file is verified structurally against the client section it claims:
# password, port, name and the query the deployed mode allows.
# 0 = matches, 2 = stale or mismatched, 1 = unreadable or not ours.
nx_tsubasa_verify_link() {
    local link=$1 base=${1##*/} name peers exit_ port tcp_port pass mode sni look_host
    local line query lines=0 udp_ok=0 tcp_ok=0
    [[ $base =~ ^tsubasa_([a-z0-9][a-z0-9-]{0,31})\.txt$ ]] || return 1
    name=${BASH_REMATCH[1]}
    NX_LINK_KEY=tsubasa; NX_LINK_MODE=''; NX_LINK_PORT=''; NX_LINK_TAG=$name
    NX_LINK_CFG=''; NX_LINK_TOTAL=0; NX_LINK_MATCH_LEGACY=0
    peers=$(nx_tsubasa_peers); exit_=$(nx_tsubasa_exit)
    [[ -f $link && ! -L $link ]] && nx_owned "$link" || return 1
    [[ -f $peers && ! -L $peers ]] && nx_owned "$peers" || return 1
    [[ -f $exit_ && ! -L $exit_ ]] && nx_owned "$exit_" || return 1
    port=$(nx_tsubasa_port) || return 1
    NX_LINK_PORT=$port
    NX_LINK_CFG=$peers
    pass=$(nx_tsubasa_client_field "$name" password) || return 2
    NX_LINK_TOTAL=$(nx_tsubasa_clients | wc -l)
    mode=$(nx_tsubasa_meta "$exit_" mode) || return 1
    case $mode in
        udp|dual|quic|faketcp) ;;
        *) return 1 ;;
    esac
    sni=$(nx_tsubasa_meta "$exit_" sni || true)
    tcp_port=$(nx_tsubasa_field "$exit_" tcp-listen || true); tcp_port=${tcp_port#:}
    look_host=$(nx_tsubasa_field "$exit_" look-site || true); look_host=${look_host%:*}
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -n $line ]] || continue
        (( ++lines ))
        [[ $line =~ ^tsubasa://([0-9a-f]{32})@(\[[0-9a-fA-F:]+\]|[^:/?#]+):([1-9][0-9]{0,4})(\?[^#]*)?#(.+)$ ]] || return 2
        # The TCP fallback line of a dual deployment listens on its own port.
        case "$mode:${BASH_REMATCH[4]#\?}" in
            dual:transport=tcp\&sni=*) [[ ${BASH_REMATCH[3]} == "$tcp_port" ]] || return 2 ;;
            *) [[ ${BASH_REMATCH[3]} == "$port" ]] || return 2 ;;
        esac
        [[ ${BASH_REMATCH[1]} == "$pass" ]] || return 2
        query=${BASH_REMATCH[4]#\?}
        case "$mode:$query" in
            udp:obfs=tls) [[ ${BASH_REMATCH[5]} == "$name" ]] || return 2 ;;
            dual:obfs=tls) [[ ${BASH_REMATCH[5]} == "$name" ]] || return 2; udp_ok=1 ;;
            dual:transport=tcp\&sni=*)
                # The TCP fallback carries its own node name; yamabiko refuses duplicates.
                [[ $query == "transport=tcp&sni=$sni" && ${BASH_REMATCH[5]} == "$name-tcp" ]] || return 2
                tcp_ok=1 ;;
            quic:look=quic\&sni=*) [[ $query == "look=quic&sni=$look_host" && ${BASH_REMATCH[5]} == "$name" ]] || return 2 ;;
            faketcp:transport=faketcp-auto\&obfs=tls) [[ ${BASH_REMATCH[5]} == "$name" ]] || return 2 ;;
            *) return 2 ;;
        esac
    done < "$link"
    (( lines >= 1 )) || return 2
    if [[ $mode == dual ]]; then (( udp_ok && tcp_ok && lines == 2 )) || return 2; else (( lines == 1 )) || return 2; fi
    return 0
}

nx_parse_link_file() {
    local name=${1##*/}
    if [[ $name =~ ^tsubasa_([a-z0-9][a-z0-9-]{0,31})\.txt$ ]]; then
        NX_LINK_KEY=tsubasa; NX_LINK_MODE=''; NX_LINK_PORT=''; NX_LINK_TAG=${BASH_REMATCH[1]}
        return 0
    fi
    [[ $name =~ ^(xray|singbox)_([a-z0-9-]+)_([1-9][0-9]{0,4})\.txt$ ]] || return 1
    NX_LINK_KEY=${BASH_REMATCH[1]}
    NX_LINK_MODE=${BASH_REMATCH[2]}
    NX_LINK_PORT=${BASH_REMATCH[3]}
    (( 10#$NX_LINK_PORT >= 1 && 10#$NX_LINK_PORT <= 65535 )) || return 1
    NX_LINK_PORT=$((10#$NX_LINK_PORT))
    NX_LINK_TAG=$(nx_node_tag "$NX_LINK_KEY" "$NX_LINK_MODE" "$NX_LINK_PORT") || return 1
}

# Verify a node link file strictly matches a unique inbound (key + port + tag) in its managed config.
# Returns:
#   0 = verified 1-to-1 match (sets NX_LINK_KEY/MODE/PORT/TAG, NX_LINK_CFG, NX_LINK_TOTAL, NX_LINK_MATCH_LEGACY)
#   1 = unrecognized link, missing ownership, or unreadable config
#   2 = stale/mismatched link (port absent or occupied by a different tag)
#   3 = duplicate tag / duplicate port / conflicting links
nx_verify_node_link() {
    local link=$1 dir field cfg status_out other
    NX_LINK_KEY=''; NX_LINK_MODE=''; NX_LINK_PORT=''; NX_LINK_TAG=''; NX_LINK_CFG=''; NX_LINK_TOTAL=0; NX_LINK_MATCH_LEGACY=0
    nx_parse_link_file "$link" || return 1
    if [[ $NX_LINK_KEY == tsubasa ]]; then nx_tsubasa_verify_link "$link"; return $?; fi
    if [[ $NX_LINK_KEY == xray ]]; then dir=xray; field=port; else dir=sing-box; field=listen_port; fi
    cfg="$NEXUS_DIR/$dir/config.json"
    NX_LINK_CFG="$cfg"
    nx_owned "$link" && nx_owned "$cfg" || return 1
    command -v jq >/dev/null 2>&1 || return 1
    status_out=$(jq -er --arg k "$field" --argjson p "$NX_LINK_PORT" --arg tag "$NX_LINK_TAG" '
        if (.inbounds | type) != "array" then "bad"
        else
            (.inbounds | length) as $total |
            (.inbounds | map(select(.[$k] == $p))) as $by_port |
            (.inbounds | map(select(.tag == $tag))) as $by_tag |
            if ($by_port | length) > 1 or ($by_tag | length) > 1 then "dup"
            elif ($by_port | length) == 0 then "stale"
            elif ($by_port[0].tag // "") == $tag then "ok \($total) 0"
            elif ($by_port[0].tag // "") == "" then "ok \($total) 1"
            else "stale"
            end
        end
    ' "$cfg" 2>/dev/null) || return 1
    case "$status_out" in
        ok\ *)
            read -r _ NX_LINK_TOTAL NX_LINK_MATCH_LEGACY <<< "$status_out"
            # Check for duplicate link files pointing to the same (key, port)
            local link_count=0
            for other in "$NEXUS_DIR/links/${NX_LINK_KEY}_"*"_${NX_LINK_PORT}.txt"; do
                [[ -e $other || -L $other ]] && (( ++link_count ))
            done
            if (( link_count > 1 )); then
                return 3
            fi
            return 0
            ;;
        stale) return 2 ;;
        dup) return 3 ;;
        *) return 1 ;;
    esac
}

# One inventory for the panel, link output and outbound picker. A link is
# optional metadata for an inbound, never evidence that the inbound exists.
nx_inbounds() {
    local cfg=$1
    shift
    [[ -f $cfg && ! -L $cfg ]] && nx_owned "$cfg" &&
        jq -er "$@" "$cfg" 2>/dev/null
}

nx_node_inventory() {
    local filter=${1:-} key cfg field rows port tag f sig idx rc label name
    local -A linked=()
    NX_NAMES=() NX_LINKS=() NX_SIGS=() NX_TAGS=() NX_STALE=() NX_LIST_ERRORS=0
    for key in singbox xray; do
        [[ -z $filter || $filter == "$key" ]] || continue
        if [[ $key == xray ]]; then cfg="$NEXUS_DIR/xray/config.json"; field=port
        else cfg="$NEXUS_DIR/sing-box/config.json"; field=listen_port; fi
        [[ -e $cfg || -L $cfg ]] || continue
        if ! sig=$(nx_signature "$cfg" 2>/dev/null) || ! rows=$(nx_inbounds "$cfg" --arg k "$field" '
            .inbounds | select(type == "array") | map(
                [(.[$k] // "?" | tostring), (.tag // "" | tostring)] | @tsv) | join("\n")'); then
            ui_warn "无法读取受管配置，请检查 $cfg"
            NX_LIST_ERRORS=1
            continue
        fi
        [[ -n $rows ]] || continue
        while IFS=$'\t' read -r port tag; do
            label="${key}_端口_${port}"
            if [[ $tag =~ ^(xray|sb)-([a-z0-9-]+)-([0-9]+)$ && ${BASH_REMATCH[3]} == "$port" ]]; then
                label="${key}_${BASH_REMATCH[2]}_${port}"
            fi
            idx=${#NX_NAMES[@]}
            NX_NAMES+=("$label"); NX_SIGS+=("$sig"); NX_LINKS+=(''); NX_TAGS+=('')
            if [[ $port =~ ^[1-9][0-9]{0,4}$ ]]; then linked["$key:$port"]=$idx; fi
            if [[ ( $key == xray && $tag == xray-* ) || ( $key == singbox && $tag == sb-* ) ]]; then
                NX_TAGS[idx]=$tag
            fi
        done <<< "$rows"
    done
    if [[ -z $filter || $filter == tsubasa ]] && nx_tsubasa_deployed; then
        if sig=$(nx_signature "$(nx_tsubasa_peers)" 2>/dev/null); then
            while IFS= read -r name; do
                [[ -n $name ]] || continue
                idx=${#NX_NAMES[@]}
                NX_NAMES+=("tsubasa_${name}"); NX_SIGS+=("$sig"); NX_LINKS+=(''); NX_TAGS+=('')
                linked["tsubasa:$name"]=$idx
            done < <(nx_tsubasa_clients)
        else
            NX_LIST_ERRORS=1
        fi
    fi
    for f in "$NEXUS_DIR"/links/*.txt; do
        [[ -e $f || -L $f ]] || continue
        [[ -z $filter || ${f##*/} == "${filter}_"* ]] || continue
        rc=0; nx_verify_node_link "$f" || rc=$?
        if (( rc == 2 )); then NX_STALE+=("$f"); continue; fi
        if (( rc != 0 )) || [[ ! -s $f ]]; then NX_LIST_ERRORS=1; continue; fi
        if [[ $NX_LINK_KEY == tsubasa ]]; then idx=${linked["tsubasa:$NX_LINK_TAG"]:-}
        else idx=${linked["$NX_LINK_KEY:$NX_LINK_PORT"]:-}; fi
        [[ -n $idx ]] || continue
        NX_LINKS[idx]=$f
        label=${f##*/}; NX_NAMES[idx]=${label%.txt}
    done
}

nx_print_nodes() {
    # With a core selected, list metadata only. Bare `nx links` keeps its CLI output.
    local filter=${1:-} i f label
    nx_node_inventory "$filter"
    if (( ! ${#NX_NAMES[@]} && ! NX_LIST_ERRORS )); then ui_info '当前尚未部署任何节点。'; fi
    for i in "${!NX_NAMES[@]}"; do
        label=${NX_NAMES[i]}
        [[ -z $filter ]] || label=${label#"${filter}_"}
        printf '  %s%d.%s %s%s%s\n' "$C_GREEN" "$((i+1))" "$C_RESET" "$C_BOLD" "$label" "$C_RESET"
        f=${NX_LINKS[i]}
        if [[ -z $f ]]; then
            ui_warn '节点已配置，分享链接缺失或无法核实。'
        elif [[ -n $filter ]]; then
            continue
        elif [[ ${NX_NAMES[i]} == tsubasa_* ]]; then
            ui_info "导出完整配置：nx links tsubasa ${NX_NAMES[i]#tsubasa_}"
        elif nx_owned "$f"; then
            printf '     %s%s%s\n\n' "$C_CYAN" "$(<"$f")" "$C_RESET"
        else
            ui_warn '分享链接已变化，请刷新后重试。'
        fi
    done
    if (( NX_LIST_ERRORS )); then ui_warn '部分记录无法核实，已隐藏对应链接。'; fi
    if (( ${#NX_STALE[@]} )); then ui_warn "已隐藏 ${#NX_STALE[@]} 条失效链接。"; fi
}

nx_owned() {
    local receipt sig
    receipt=$(nx_receipt "$1") && [[ -f $receipt && ! -L $receipt ]] &&
        sig=$(nx_signature "$@") && [[ $(<"$receipt") == "$sig" ]]
}

nx_available() {
    if [[ ! -e $1 && ! -L $1 ]]; then return 0; fi
    nx_owned "$@" || { ui_warn "保留未登记或已变更的文件  $1"; return 1; }
}

nx_directory() {
    if [[ ! -e $1 ]]; then
        nx_plain_path "$1" && mkdir -m 755 "$1" && nx_record "$1" dir
    else
        nx_plain_path "$1" && [[ -d $1 ]]
    fi
}

nx_remove() {
    local receipt
    receipt=$(nx_receipt "$1") || return 1
    if [[ -e $1 || -L $1 ]]; then
        nx_available "$@" || return 1
        if [[ ${2:-} == dir ]]; then
            rmdir "$1" 2>/dev/null || { ui_warn "保留非空目录  $1"; return 1; }
        else
            rm -f -- "$1" || return 1
        fi
    fi
    rm -f -- "$receipt"
}

nx_register_commands() {
    local alias dest=$1/nexus.sh
    for alias in "$NX_COMMANDS/nexus" "$NX_COMMANDS/nx"; do
        if [[ ! -e $alias && ! -L $alias ]]; then
            ln -s "$dest" "$alias" && nx_record "$alias" link || return 1
        elif ! nx_owned "$alias" link; then
            ui_warn "保留现有命令  $alias"
            ui_warn "该命令可能仍调用旧版，卸载请使用 bash $dest uninstall"
        fi
    done
}

nx_app_files=(nexus.sh install.sh lib/{ui,env,ownership,cleanup,net,update}.sh core/{xray,singbox,tsubasa}.sh modules/{doctor,tune,socks_out,warp}.sh)

nx_install_app() {
    local src=$1 rel
    nx_init || return 1
    nx_directory "${NX_APP%/*}" && nx_directory "$NX_APP" || return 1
    for rel in lib core modules; do nx_directory "$NX_APP/$rel" || return 1; done
    local old="$NX_APP/modules/migrate.sh"
    if [[ -e $(nx_receipt "$old") ]]; then nx_available "$old" || return 1; fi
    nx_replace_app "$src" || return 1
    nx_retire_old_module
}

# An old installation may still own the discontinued module. Keep local edits.
nx_retire_old_module() {
    local old="$NX_APP/modules/migrate.sh"
    if [[ -e $(nx_receipt "$old") ]]; then nx_remove "$old" || return 1; fi
}

# Keep the old inodes and their receipts together until the startup probe succeeds.
# This also protects the one-time bootstrap upgrade from a partial install.
nx_replace_app() (
    local src=$1 probe=${2:-:} rel f rec backup records rc=2
    local -a changed=()
    backup=$(mktemp -d "$NX_APP/.previous.XXXXXX") || exit 1
    records=$(mktemp -d "$NX_STATE/receipts/.previous.XXXXXX") || { rmdir "$backup"; exit 1; }
    trap 'rm -rf -- "$backup" "$records"' EXIT
    mkdir -p "$backup"/{core,lib,modules} || exit 1
    for rel in "${nx_app_files[@]}" .version; do
        f=$NX_APP/$rel
        [[ -f $src/$rel && ! -L $src/$rel ]] && nx_available "$f" || exit 1
        rec=$(nx_receipt "$f") || exit 1
        if [[ -e $f ]]; then ln "$f" "$backup/$rel" || exit 1; fi
        if [[ -e $rec ]]; then ln "$rec" "$records/${rec##*/}" || exit 1; fi
    done
    trap '' INT TERM HUP
    for rel in "${nx_app_files[@]}" .version; do
        f=$NX_APP/$rel
        install -m 755 "$src/$rel" "$backup/new" && nx_available "$f" && mv -f "$backup/new" "$f" || break
        changed+=("$rel")
        nx_record "$f" || break
        if [[ $rel == .version ]] && "$probe" "$NX_APP/nexus.sh"; then exit 0; fi
    done
    for rel in "${changed[@]}"; do
        f=$NX_APP/$rel
        rec=$(nx_receipt "$f") || { rc=4; continue; }
        if [[ -f $backup/$rel ]]; then mv -f "$backup/$rel" "$f" || rc=4
        else rm -f "$f" || rc=4; fi
        if [[ -f $records/${rec##*/} ]]; then
            [[ $records/${rec##*/} -ef $rec ]] || mv -f "$records/${rec##*/}" "$rec" || rc=4
        else rm -f "$rec" || rc=4; fi
    done
    if (( rc == 4 )); then trap - EXIT; fi
    exit "$rc"
)

nx_service_cmd() {
    case $1 in
        nexus-xray) echo "$NEXUS_BIN/xray run -c $NEXUS_DIR/xray/config.json" ;;
        nexus-singbox) echo "$NEXUS_BIN/sing-box run -c $NEXUS_DIR/sing-box/config.json" ;;
        nexus-warp) echo "$NEXUS_BIN/wireproxy -c $NEXUS_DIR/warp/wireproxy.conf" ;;
        nexus-tsubasa) echo "$NEXUS_BIN/tsubasa-tun -config $NEXUS_DIR/tsubasa/exit.toml" ;;
        *) return 1 ;;
    esac
}

# The one place that decides a process state: 0 running, 1 gone, 2 zombie, 3 unknown
# (invalid pid, or /proc/<pid> exists but its state cannot be read).
nx_pid_state() {
    local stat=''
    [[ $1 =~ ^[1-9][0-9]+$ ]] || return 3
    [[ -e /proc/$1 ]] || return 1
    # Read in the current shell: a command substitution subshell would run inherited
    # ERR traps when the process exits between polls and /proc/<pid> disappears.
    if ! { IFS= read -r stat < "/proc/$1/stat" || [[ -n $stat ]]; } 2>/dev/null; then
        [[ -e /proc/$1 ]] && return 3
        return 1
    fi
    stat=${stat##*) }
    case ${stat%% *} in
        Z|X) return 2 ;;
        '') return 3 ;;
    esac
    return 0
}

nx_pid_alive() { nx_pid_state "$1"; }

# Confirmed to no longer run: gone, or a zombie nobody reaped (common in containers
# without an init). An unreadable state is never taken as "exited".
nx_pid_exited() {
    local s=0
    nx_pid_state "$1" || s=$?
    (( s == 1 || s == 2 ))
}

nx_pid_uid() {
    local key real _
    while read -r key real _; do
        [[ $key == Uid: ]] && { printf '%s' "$real"; return 0; }
    done < "/proc/$1/status"
    return 1
}

nx_pid_matches() {
    local pid=$1 cmd args exe uid
    [[ $pid =~ ^[1-9][0-9]+$ ]] && cmd=$(nx_service_cmd "$2") || return 1
    nx_pid_alive "$pid" && nx_owned "${cmd%% *}" || return 1
    # Never let a read fail inside a subshell (the process may exit at any moment);
    # an empty result is treated as "not ours" / "exe unreadable" exactly as before.
    args=$( { tr '\0' ' ' < "/proc/$pid/cmdline"; } 2>/dev/null || :) && [[ $args == "$cmd " ]] || return 1
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null || :)
    if [[ -n $exe ]]; then
        # A binary replaced on disk while running (e.g. re-enabling WARP) reads as "<path> (deleted)".
        [[ ${exe% (deleted)} == "${cmd%% *}" ]]
        return
    fi
    # Without CAP_SYS_PTRACE (e.g. Podman/Docker containers) root cannot read the exe link
    # of a process owned by another user. Fall back to evidence that stays readable: the
    # exact cmdline above, the dedicated service account and, on systemd, the unit's cgroup.
    [[ -n ${NEXUS_USER:-} ]] && uid=$(id -u "$NEXUS_USER" 2>/dev/null) || return 1
    [[ $(nx_pid_uid "$pid" 2>/dev/null || :) == "$uid" ]] || return 1
    if [[ ${INIT_SYSTEM:-} == systemd ]]; then
        grep -Eq "^[0-9]+:[^:]*:(/.*)?/$2\\.service\$" "/proc/$pid/cgroup" || return 1
    fi
}

# Check the live manager too. A local unit can be shadowed, modified or
# replaced by a drop-in even if the original file is still on disk.
nx_check_service() {
    local svc=$1 mode=${2:-existing} unit other pid='' file fragment overrides reload
    nx_service_cmd "$svc" >/dev/null || return 1
    unit="$NX_SYSTEMD/$svc.service"; other="$NX_OPENRC/$svc"
    if [[ $INIT_SYSTEM != systemd ]]; then unit="$NX_OPENRC/$svc"; other="$NX_SYSTEMD/$svc.service"; fi
    [[ ! -e $other && ! -L $other ]] || return 1
    file="$NX_RUN/$svc-$NX_ID.pid"
    if [[ ! -e $unit && ! -L $unit ]]; then
        [[ $mode == new && ! -e $file && ! -L $file && ! -e $NX_RUN/$svc.pid ]] || return 1
        if [[ $INIT_SYSTEM == systemd ]]; then
            [[ ! -d $NX_SYSTEMD/$svc.service.d && ! -d $NX_RUN/systemd/system/$svc.service.d ]] || return 1
            [[ $(systemctl show "$svc.service" -p LoadState --value 2>/dev/null) == not-found ]] || return 1
            # Some systemd versions return nonzero for properties of a missing unit.
            overrides=$(systemctl show "$svc.service" -p DropInPaths --value 2>/dev/null) || true
            [[ -z $overrides ]] || return 1
        else
            [[ ! -e /etc/conf.d/$svc ]] || return 1
        fi
        return 0
    fi
    nx_owned "$unit" && grep -Fxq "# NexusNode $NX_ID" "$unit" || return 1
    if [[ $INIT_SYSTEM == systemd ]]; then
        fragment=$(systemctl show "$svc.service" -p FragmentPath --value) &&
        overrides=$(systemctl show "$svc.service" -p DropInPaths --value) &&
        reload=$(systemctl show "$svc.service" -p NeedDaemonReload --value) &&
        pid=$(systemctl show "$svc.service" -p MainPID --value) || return 1
        [[ $fragment == "$unit" && -z $overrides && $reload == no ]] || return 1
        [[ $pid == 0 ]] || nx_pid_matches "$pid" "$svc"
    else
        [[ ! -e /etc/conf.d/$svc && ! -L $file ]] || return 1
        if [[ -e $file ]]; then
            if [[ -f $file ]] && read -r pid < "$file"; then
                if nx_pid_matches "$pid" "$svc"; then
                    :
                elif nx_pid_exited "$pid"; then
                    # A crashed process leaves a stale pidfile. OpenRC still tracks it and
                    # clears it on stop/restart, so only background mode removes it here.
                    if [[ ! -d $NX_RUN/openrc && $mode != check ]]; then rm -f "$file" || return 1; fi
                else
                    return 1
                fi
            else
                return 1
            fi
        elif [[ -d $NX_RUN/openrc ]] && rc-service "$svc" status >/dev/null 2>&1; then
            return 1
        fi
    fi
}

nx_guard_service() {
    nx_check_service "$@" || { ui_warn "无法确认服务归属，已跳过  $1"; return 1; }
}

# True only when the pidfile names a process that no longer runs.
nx_pidfile_stale() {
    local pid
    [[ -f $1 && ! -L $1 ]] && read -r pid < "$1" && nx_pid_exited "$pid"
}

# A transaction that could not fully undo itself keeps its work directory for manual
# recovery. Registering it lets nx rm / uninstall recognise it as ours and clear it;
# an unregistered leftover still stops uninstall for the operator to review.
nx_keep_recovery() {
    nx_record "$1" dir 2>/dev/null || ui_warn "恢复记录未能登记，卸载前需人工处理  $1"
}

# Registered recovery directories: one core's, or all of them. A failed node delete
# (delete.*) is deliberately not listed: uninstall stops on it for the operator.
nx_recovery_dirs() {
    local d socks=${SOCKS_CONF:-$NEXUS_DIR/socks_outbound.conf}
    local -a found=()
    case ${1:-all} in
        xray) found=("$NEXUS_DIR"/xray/.tx.*) ;;
        singbox) found=("$NEXUS_DIR"/sing-box/.tx.*) ;;
        tsubasa) found=("$NEXUS_DIR"/tsubasa/.tx.*) ;;
        *) found=("$NEXUS_DIR"/{xray,sing-box,tsubasa}/.tx.* "$NX_STATE"/routing.* "$socks".tx.*) ;;
    esac
    for d in "${found[@]}"; do
        [[ -d $d && ! -L $d ]] && nx_owned "$d" dir && printf '%s\n' "$d"
    done
    return 0
}

# Removing a core or the whole install also removes the backups of what is being removed.
nx_clear_recovery() {
    local d failed=0
    while IFS= read -r d; do
        [[ -n $d ]] || continue
        ui_warn "清理本程序保留的恢复记录  $d"
        rm -rf -- "$d" && nx_remove "$d" || failed=1
    done < <(nx_recovery_dirs "${1:-all}")
    return "$failed"
}

# A process that died leaves its pidfile (and on OpenRC a "crashed" state) behind,
# which blocks every later start or deploy. Reset it only while the recorded pid is dead.
nx_clear_crashed_service() {
    local svc=$1 file="$NX_RUN/$1-$NX_ID.pid"
    [[ -e $file || -L $file ]] || return 0
    nx_pidfile_stale "$file" || return 1
    if [[ -d $NX_RUN/openrc ]]; then rc-service "$svc" zap >/dev/null 2>&1 || return 1; fi
    rm -f -- "$file" && [[ ! -e $file ]]
}

nx_background() {
    local action=$1 svc=$2 pidfile="$NX_RUN/$2-$NX_ID.pid" pid cmd i
    if [[ -f $pidfile ]]; then
        read -r pid < "$pidfile" || return 1
        if nx_pid_exited "$pid"; then
            rm -f "$pidfile" || return 1
        else
            nx_pid_matches "$pid" "$svc" && kill -TERM "$pid" || return 1
            # tsubasa reverts its gateway rules on SIGTERM; give it more than the default 5s.
            if [[ $svc == nexus-tsubasa ]]; then
                for i in {1..200}; do nx_pid_exited "$pid" && break; sleep 0.1; done
            else
                for i in {1..50}; do nx_pid_exited "$pid" && break; sleep 0.1; done
            fi
            nx_pid_exited "$pid" && rm -f "$pidfile" || return 1
        fi
    fi
    if [[ $action != stop ]]; then
        if [[ $svc == nexus-singbox ]] && declare -F nx_restore_hops >/dev/null 2>&1; then
            nx_restore_hops 2>/dev/null || true
        fi
        cmd=$(nx_service_cmd "$svc") || return 1
        local -a args
        read -ra args <<< "$cmd"
        (
            if [[ -n "${NX_LOCK_FD:-}" ]]; then eval "exec ${NX_LOCK_FD}>&-" 2>/dev/null || true; fi
            unset NX_LOCK_HELD NX_LOCK_FD
            nohup "${args[@]}" >> "$NX_STATE/log/$svc.log" 2>&1 </dev/null &
            echo "$!" > "$pidfile"
        )
        read -r pid < "$pidfile" || return 1
        sleep 1
        if ! nx_pid_matches "$pid" "$svc"; then
            if nx_pid_exited "$pid"; then rm -f "$pidfile"; fi
            return 1
        fi
    fi
}

# Only for files replaced by rename under the write lock. A hard link preserves
# the inode in the receipt. Across filesystems, restore a copy and re-register.
nx_snapshot_file() {
    local file=$1 save=$2 receipt
    nx_available "$file" || return 1
    receipt=$(nx_receipt "$file") || return 1
    if [[ -f $file ]]; then
        ln "$file" "$save.hl" 2>/dev/null || cp -p "$file" "$save.copy" || return 1
    fi
    if [[ -e $receipt || -L $receipt ]]; then
        [[ -f $receipt && ! -L $receipt ]] && cp -p "$receipt" "$save.rec" || return 1
    fi
}

nx_restore_file() {
    local file=$1 save=$2 receipt tmp
    receipt=$(nx_receipt "$file") || return 1
    [[ ! -L $file && ! -L $receipt ]] || return 1
    if [[ -f $save.hl ]]; then
        [[ $save.hl -ef $file ]] || mv -f -- "$save.hl" "$file" || return 1
    elif [[ -f $save.copy ]]; then
        tmp=$(mktemp "${file}.restore.XXXXXX") || return 1
        cp -p "$save.copy" "$tmp" && mv -f -- "$tmp" "$file" || { rm -f -- "$tmp"; return 1; }
        nx_record "$file" && nx_owned "$file"
        return $?
    else
        rm -f -- "$file" || return 1
    fi
    if [[ -f $save.rec ]]; then
        mv -f -- "$save.rec" "$receipt" || return 1
    else
        rm -f -- "$receipt" || return 1
    fi
    [[ ! -e $file ]] || nx_owned "$file"
}

# Publish a validated download as one batch, including its ownership records.
nx_install_download() {
    local work=$1 file failed=0
    local -a changed=()
    shift
    for file in "$@"; do
        nx_snapshot_file "$NEXUS_BIN/$file" "$work/$file" || { rm -rf -- "$work"; return 1; }
    done
    for file in "$@"; do
        if mv -f -- "$work/new/$file" "$NEXUS_BIN/$file"; then
            changed+=("$file")
            nx_record "$NEXUS_BIN/$file" && continue
        fi
        for file in "${changed[@]}"; do
            nx_restore_file "$NEXUS_BIN/$file" "$work/$file" || failed=1
        done
        if (( failed )); then
            ui_err "内核安装回退不完整，已保留恢复文件  $work"
        else
            rm -rf -- "$work"
            ui_err '内核安装失败，已恢复安装前的文件。'
        fi
        return 1
    done
    rm -rf -- "$work"
}

nx_save_link() {
    local key=$1 mode=$2 port=$3 link=$4 old file="$NEXUS_DIR/links/${1}_${2}_${3}.txt"
    [[ $key =~ ^(xray|singbox)$ && $mode =~ ^[a-z0-9-]+$ && $port =~ ^[0-9]+$ ]] || return 1
    nx_available "$file" || return 1
    local tmp
    tmp=$(mktemp "$file.tmp.XXXXXX") || return 1
    printf '%s\n' "$link" > "$tmp" && mv -f -- "$tmp" "$file" && nx_record "$file" || {
        rm -f -- "$tmp"
        return 1
    }
    for old in "$NEXUS_DIR/links/${key}_"*"_$port.txt"; do
        if [[ $old != "$file" ]] && nx_owned "$old"; then nx_remove "$old" || return 1; fi
    done
}
