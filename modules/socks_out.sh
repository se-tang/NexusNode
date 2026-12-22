#!/usr/bin/env bash
# ==============================================================================
# NexusNode Custom SOCKS5 Outbound (Landing Proxy) Engine
# ==============================================================================

SOCKS_CONF="${NEXUS_DIR}/socks_outbound.conf"

_nx_unescape_bash_q() {
    local s="$1" out="" i=0 n=${#1} ch
    if [[ "$s" == \'*\' && $n -ge 2 ]]; then
        printf '%s' "${s:1:n-2}"
        return
    elif [[ "$s" == \"*\" && $n -ge 2 ]]; then
        s="${s:1:n-2}"
        n=${#s}
    fi
    while (( i < n )); do
        ch="${s:i:1}"
        if [[ "$ch" == '\' ]] && (( i + 1 < n )); then
            (( i++ ))
            out+="${s:i:1}"
        else
            out+="$ch"
        fi
        (( i++ ))
    done
    printf '%s' "$out"
}

load_socks_outbound() {
    SOCKS_OUT_HOST=""
    SOCKS_OUT_PORT=""
    SOCKS_OUT_USER=""
    SOCKS_OUT_PASS=""
    SOCKS_OUT_SCOPE=""
    SOCKS_OUT_STATE="none"
    [[ -e "$SOCKS_CONF" || -L "$SOCKS_CONF" ]] || return 0
    if [[ ! -f "$SOCKS_CONF" || -L "$SOCKS_CONF" ]] || ! nx_owned "$SOCKS_CONF" 2>/dev/null; then
        SOCKS_OUT_STATE="untrusted"
        return 0
    fi
    # Structured JSON format (lossless for spaces, quotes, backslashes, UTF-8)
    if grep -q '^[[:space:]]*{' "$SOCKS_CONF" 2>/dev/null; then
        if command -v jq >/dev/null 2>&1 && jq -e 'type == "object" and (.host | type == "string")' "$SOCKS_CONF" >/dev/null 2>&1; then
            {
                IFS= read -r -d '' SOCKS_OUT_HOST &&
                IFS= read -r -d '' SOCKS_OUT_PORT &&
                IFS= read -r -d '' SOCKS_OUT_USER &&
                IFS= read -r -d '' SOCKS_OUT_PASS &&
                IFS= read -r -d '' SOCKS_OUT_SCOPE
            } < <(jq -j '[(.host // ""), ((.port // "") | tostring), (.user // ""), (.pass // ""), (.scope // "")] | map(. + "\u0000") | add' "$SOCKS_CONF" 2>/dev/null) || {
                SOCKS_OUT_STATE="untrusted"; SOCKS_OUT_HOST=""; SOCKS_OUT_PORT=""; SOCKS_OUT_SCOPE=""; return 0
            }
        else
            SOCKS_OUT_STATE="untrusted"
            return 0
        fi
    else
        # Legacy key=value format compatibility (supports printf %q backslash escapes & quotes)
        local line key val
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            [[ -z "$line" || "$line" == \#* ]] && continue
            [[ "$line" == *=* ]] || { SOCKS_OUT_STATE="untrusted"; SOCKS_OUT_HOST=""; SOCKS_OUT_PORT=""; SOCKS_OUT_SCOPE=""; return 0; }
            key="${line%%=*}"
            val=$(_nx_unescape_bash_q "${line#*=}")
            case "$key" in
                SOCKS_OUT_HOST)  SOCKS_OUT_HOST="$val" ;;
                SOCKS_OUT_PORT)  SOCKS_OUT_PORT="$val" ;;
                SOCKS_OUT_USER)  SOCKS_OUT_USER="$val" ;;
                SOCKS_OUT_PASS)  SOCKS_OUT_PASS="$val" ;;
                SOCKS_OUT_SCOPE) SOCKS_OUT_SCOPE="$val" ;;
                *) SOCKS_OUT_STATE="untrusted"; SOCKS_OUT_HOST=""; SOCKS_OUT_PORT=""; SOCKS_OUT_SCOPE=""; return 0 ;;
            esac
        done < "$SOCKS_CONF"
    fi
    if [[ -n "$SOCKS_OUT_HOST" && "$SOCKS_OUT_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$SOCKS_OUT_PORT <= 65535 )); then
        SOCKS_OUT_STATE="valid"
    else
        SOCKS_OUT_STATE="untrusted"
        SOCKS_OUT_HOST=""
        SOCKS_OUT_PORT=""
        SOCKS_OUT_SCOPE=""
    fi
}

is_socks_out_enabled_for() {
    [[ "${SOCKS_IGNORE:-0}" == "1" ]] && return 1
    local core="$1" # xray | singbox
    load_socks_outbound
    [[ -z "$SOCKS_OUT_HOST" || -z "$SOCKS_OUT_PORT" ]] && return 1
    case "$core" in
        xray)    [[ "$SOCKS_OUT_SCOPE" == "all" || "$SOCKS_OUT_SCOPE" == "xray" || "$SOCKS_OUT_SCOPE" == xray-* ]] ;;
        singbox) [[ "$SOCKS_OUT_SCOPE" == "all" || "$SOCKS_OUT_SCOPE" == "singbox" || "$SOCKS_OUT_SCOPE" == sb-* ]] ;;
        *)       return 1 ;;
    esac
}

socks_scope_tag_for() {
    local core="$1"
    if [[ "$core" == "xray" && "$SOCKS_OUT_SCOPE" == xray-* ]]; then
        printf '%s' "$SOCKS_OUT_SCOPE"
    elif [[ "$core" == "singbox" && "$SOCKS_OUT_SCOPE" == sb-* ]]; then
        printf '%s' "$SOCKS_OUT_SCOPE"
    fi
}

url_decode() {
    local s="${1//\\/\\\\}"
    s="${s//%/\\x}"
    printf '%b' "$s"
}

# Parse: socks5://, socks5h://, socks://, ip:port:user:pass, ip:port
parse_socks5_input() {
    local raw="$1"
    raw="$(echo "$raw" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    raw="${raw%%#*}"
    raw="${raw%%\?*}"

    local host="" port="" user="" pass=""
    if [[ "$raw" =~ ^socks(5h?)?:// ]]; then
        local body="${raw#*://}"
        body="${body%%/*}"
        if [[ "$body" == *@* ]]; then
            local auth="${body%@*}"
            local addr="${body##*@}"
            if [[ "$auth" == *:* ]]; then
                user="$(url_decode "${auth%%:*}")"
                pass="$(url_decode "${auth#*:}")"
            else
                user="$(url_decode "$auth")"
            fi
            body="$addr"
        fi
        if [[ "$body" =~ ^\[([0-9a-fA-F:]+)\]:([0-9]+)$ ]]; then
            host="${BASH_REMATCH[1]}"
            port="${BASH_REMATCH[2]}"
        elif [[ "$body" =~ ^([^:]+):([0-9]+)$ ]]; then
            host="${BASH_REMATCH[1]}"
            port="${BASH_REMATCH[2]}"
        fi
    elif [[ "$raw" =~ ^[a-zA-Z0-9+.-]+:// ]]; then
        # Reject unsupported schemes like socks4://, socks4a://, http://
        return 1
    elif [[ "$raw" =~ ^\[([0-9a-fA-F:]+)\]:([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        # ip:port or ip:port:user:pass
        IFS=':' read -r f1 f2 f3 f4 <<< "$raw"
        if [[ -n "$f1" && "$f2" =~ ^[0-9]+$ ]]; then
            host="$f1"
            port="$f2"
            user="${f3:-}"
            pass="${f4:-}"
        fi
    fi

    if [[ -z "$host" || ! "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        return 1
    fi

    PARSED_SOCKS_HOST="$host"
    PARSED_SOCKS_PORT="$port"
    PARSED_SOCKS_USER="$user"
    PARSED_SOCKS_PASS="$pass"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

# Unified outbound+routing builder for Xray-core (handles direct, WARP, and SOCKS5)
build_xray_routing_json() {
    local warp_on="false" socks_on="false" socks_tag=""
    if [[ "${WARP_OVERRIDE:-}" == "enable" ]]; then
        warp_on="true"
    elif [[ "${WARP_OVERRIDE:-}" != "disable" ]]; then
        is_warp_active && warp_on="true"
    fi
    if is_socks_out_enabled_for "xray"; then
        socks_on="true"
        socks_tag=$(socks_scope_tag_for "xray")
    fi

    local default_tag="direct"
    [[ "$socks_on" == "true" && -z "$socks_tag" ]] && default_tag="socks-out"

    local outbounds='['
    if [[ "$socks_on" == "true" ]]; then
        local h_esc u_esc p_esc
        h_esc=$(json_escape "$SOCKS_OUT_HOST")
        if [[ -n "$SOCKS_OUT_USER" ]]; then
            u_esc=$(json_escape "$SOCKS_OUT_USER")
            p_esc=$(json_escape "$SOCKS_OUT_PASS")
            outbounds+="{\"tag\":\"socks-out\",\"protocol\":\"socks\",\"settings\":{\"servers\":[{\"address\":\"${h_esc}\",\"port\":${SOCKS_OUT_PORT},\"users\":[{\"user\":\"${u_esc}\",\"pass\":\"${p_esc}\"}]}]}},"
        else
            outbounds+="{\"tag\":\"socks-out\",\"protocol\":\"socks\",\"settings\":{\"servers\":[{\"address\":\"${h_esc}\",\"port\":${SOCKS_OUT_PORT}}]}},"
        fi
    fi
    outbounds+='{"tag":"direct","protocol":"freedom"}'
    if [[ "$warp_on" == "true" ]]; then
        outbounds+=',{"tag":"warp-out","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":40000}]}}'
    fi
    outbounds+=',{"tag":"block","protocol":"blackhole"}]'

    if [[ "$warp_on" != "true" && "$socks_on" != "true" ]]; then
        printf '{"outbounds":%s}' "$outbounds"
        return 0
    fi

    local strategy="AsIs"
    [[ "$warp_on" == "true" ]] && strategy="IPIfNonMatch"
    local -a rules=()
    if [[ "$socks_on" == "true" ]]; then
        rules+=('{"type":"field","ip":["geoip:private"],"outboundTag":"direct"}')
    fi
    if [[ "$warp_on" == "true" ]]; then
        rules+=('{"type":"field","domain":["geosite:openai","geosite:anthropic","geosite:netflix","geosite:disney","geosite:google"],"outboundTag":"warp-out"}')
    fi
    if [[ "$socks_on" == "true" && -n "$socks_tag" ]]; then
        local t_esc
        t_esc=$(json_escape "$socks_tag")
        rules+=("{\"type\":\"field\",\"inboundTag\":[\"${t_esc}\"],\"outboundTag\":\"socks-out\"}")
    fi
    rules+=("{\"type\":\"field\",\"network\":\"tcp,udp\",\"outboundTag\":\"${default_tag}\"}")

    local IFS=','
    printf '{"outbounds":%s,"routing":{"domainStrategy":"%s","rules":[%s]}}' "$outbounds" "$strategy" "${rules[*]}"
}

# Unified outbound+route builder for sing-box (handles direct, WARP, and SOCKS5)
build_singbox_routing_json() {
    local warp_on="false" socks_on="false" socks_tag=""
    if [[ "${WARP_OVERRIDE:-}" == "enable" ]]; then
        warp_on="true"
    elif [[ "${WARP_OVERRIDE:-}" != "disable" ]]; then
        is_warp_active && warp_on="true"
    fi
    if is_socks_out_enabled_for "singbox"; then
        socks_on="true"
        socks_tag=$(socks_scope_tag_for "singbox")
    fi

    local final_tag="direct"
    [[ "$socks_on" == "true" && -z "$socks_tag" ]] && final_tag="socks-out"

    local outbounds='[{"type":"direct","tag":"direct"}'
    if [[ "$socks_on" == "true" ]]; then
        local h_esc u_esc p_esc
        h_esc=$(json_escape "$SOCKS_OUT_HOST")
        if [[ -n "$SOCKS_OUT_USER" ]]; then
            u_esc=$(json_escape "$SOCKS_OUT_USER")
            p_esc=$(json_escape "$SOCKS_OUT_PASS")
            outbounds+=",{\"type\":\"socks\",\"tag\":\"socks-out\",\"server\":\"${h_esc}\",\"server_port\":${SOCKS_OUT_PORT},\"username\":\"${u_esc}\",\"password\":\"${p_esc}\"}"
        else
            outbounds+=",{\"type\":\"socks\",\"tag\":\"socks-out\",\"server\":\"${h_esc}\",\"server_port\":${SOCKS_OUT_PORT}}"
        fi
    fi
    if [[ "$warp_on" == "true" ]]; then
        outbounds+=',{"type":"socks","tag":"warp-out","server":"127.0.0.1","server_port":40000}'
    fi
    outbounds+=']'

    local -a rules=()
    if [[ "$socks_on" == "true" ]]; then
        rules+=('{"ip_is_private":true,"outbound":"direct"}')
    fi
    if [[ "$warp_on" == "true" ]]; then
        rules+=('{"domain_suffix":["openai.com","chatgpt.com","oaistatic.com","oaiusercontent.com","anthropic.com","claude.ai","netflix.com","google.com"],"outbound":"warp-out"}')
    fi
    if [[ "$socks_on" == "true" && -n "$socks_tag" ]]; then
        local t_esc
        t_esc=$(json_escape "$socks_tag")
        rules+=("{\"inbound\":[\"${t_esc}\"],\"outbound\":\"socks-out\"}")
    fi

    if (( ${#rules[@]} > 0 )); then
        local IFS=','
        printf '{"outbounds":%s,"route":{"rules":[%s],"final":"%s"}}' "$outbounds" "${rules[*]}" "$final_tag"
    else
        printf '{"outbounds":%s,"route":{"final":"direct"}}' "$outbounds"
    fi
}

apply_all_routing() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock apply_all_routing "$@"; return $?; fi
    local xray_cfg="${NEXUS_DIR}/xray/config.json"
    local sb_cfg="${NEXUS_DIR}/sing-box/config.json"
    if ! command -v jq >/dev/null 2>&1; then
        if [[ -f "$xray_cfg" || -f "$sb_cfg" ]]; then
            ui_err "未检测到 jq，无法同步更新现有节点路由配置。"
            return 1
        fi
        return 0
    fi

    local work=""
    work=$(umask 077 && mktemp -d "${NX_STATE:-/tmp}/routing.XXXXXX") || return 1
    local -a cores=()
    [[ -f "$xray_cfg" ]] && cores+=("xray")
    [[ -f "$sb_cfg" ]] && cores+=("singbox")
    if (( ${#cores[@]} == 0 )); then
        rm -rf -- "$work"
        return 0
    fi

    # Phase 1: Prepare & validate ALL existing cores BEFORE mutating ANY live file or service.
    local core cfg bin patch cand cur_norm cand_norm
    local -A changed=() was_active=() cfg_path=() svc_name=()
    cfg_path[xray]="$xray_cfg"; svc_name[xray]="nexus-xray"
    cfg_path[singbox]="$sb_cfg"; svc_name[singbox]="nexus-singbox"

    ensure_nexus_user
    for core in "${cores[@]}"; do
        cfg="${cfg_path[$core]}"
        if ! nx_owned "$cfg"; then
            ui_warn "${core} 配置归属校验失败，已取消路由热更新并保留原文件: ${cfg}"
            rm -rf -- "$work"
            return 1
        fi
        cand="$work/${core}_new.json"
        if [[ "$core" == "xray" ]]; then
            patch=$(build_xray_routing_json)
            if echo "$patch" | jq -e '.routing' >/dev/null 2>&1; then
                (umask 077; jq --argjson p "$patch" '.outbounds = $p.outbounds | .routing = $p.routing' "$cfg" > "$cand" 2>/dev/null)
            else
                (umask 077; jq --argjson p "$patch" 'del(.routing) | .outbounds = $p.outbounds' "$cfg" > "$cand" 2>/dev/null)
            fi
        else
            patch=$(build_singbox_routing_json)
            (umask 077; jq --argjson p "$patch" '.outbounds = $p.outbounds | .route = $p.route' "$cfg" > "$cand" 2>/dev/null)
        fi
        if [[ ! -s "$cand" ]]; then
            ui_warn "${core} 候选路由配置生成失败，已取消操作并保留原配置。"
            rm -rf -- "$work"
            return 1
        fi
        cur_norm=$(jq -S . "$cfg" 2>/dev/null || true)
        cand_norm=$(jq -S . "$cand" 2>/dev/null || true)
        if [[ -n "$cur_norm" && "$cur_norm" == "$cand_norm" ]]; then
            changed[$core]=0
            continue
        fi
        # Validate candidate with core binary
        if [[ "$core" == "xray" ]]; then
            if ! "${NEXUS_BIN}/xray" run -test -c "$cand" >/dev/null 2>&1; then
                ui_warn "Xray 配置热更新校验失败，已取消操作并保留原配置。"
                rm -rf -- "$work"
                return 1
            fi
        else
            if ! "${NEXUS_BIN}/sing-box" check -c "$cand" >/dev/null 2>&1; then
                ui_warn "sing-box 配置热更新校验失败，已取消操作并保留原配置。"
                rm -rf -- "$work"
                return 1
            fi
        fi
        if ! chown "${NEXUS_USER}" "$cand" || ! chmod 600 "$cand"; then
            ui_err "设置 ${core} 候选配置权限失败，已取消操作。"
            rm -rf -- "$work"
            return 1
        fi
        # A plain copy for comparison, plus the verified snapshot (inode/copy + receipt) used to restore.
        if ! cp -a "$cfg" "$work/${core}_old.json" || ! nx_snapshot_file "$cfg" "$work/${core}_old"; then
            rm -rf -- "$work"
            return 1
        fi
        ui_service_active "${svc_name[$core]}" && was_active[$core]=1 || was_active[$core]=0
        changed[$core]=1
    done

    # Phase 2: Commit changed configs atomically and restart ONLY changed & originally-running services.
    local -a committed=()
    local failed=0
    for core in "${cores[@]}"; do
        (( ${changed[$core]:-0} )) || continue
        cfg="${cfg_path[$core]}"
        local stage="${cfg}.route.$$"
        if ! cp -a "$work/${core}_new.json" "$stage" || ! mv -f "$stage" "$cfg"; then
            rm -f -- "$stage"
            failed=1
            break
        fi
        # Record immediately once live file was replaced so a subsequent nx_record failure ALSO triggers rollback!
        committed+=("$core")
        if ! nx_record "$cfg"; then
            failed=1
            break
        fi
    done

    if (( ! failed )); then
        for core in "${committed[@]}"; do
            if (( ${was_active[$core]:-0} )); then
                if ! nx_restart_verified "${svc_name[$core]}" >/dev/null 2>&1; then
                    ui_err "${core} 路由配置已写入，但服务重启失败，正在回退全部变更。"
                    failed=1
                    break
                fi
                ui_ok "已同步更新 ${core} 节点出口路由"
            fi
        done
    fi

    if (( failed )); then
        local rb_failed=0
        for core in "${committed[@]}"; do
            cfg="${cfg_path[$core]}"
            # Restore through the verified primitive and compare the bytes. A core whose
            # original config is not provably back is never restarted: it would run the
            # new routing (e.g. towards a WARP that is being stopped).
            if ! nx_restore_file "$cfg" "$work/${core}_old" || ! cmp -s "$cfg" "$work/${core}_old.json"; then
                rb_failed=1
                ui_err "${core} 原配置回退失败，未重启该服务，请检查 ${cfg}。"
                continue
            fi
            if (( ${was_active[$core]:-0} )); then
                if ! nx_restart_verified "${svc_name[$core]}" >/dev/null 2>&1; then
                    rb_failed=1
                    ui_err "${core} 已回退原配置，但服务未能恢复运行，请检查 ${svc_name[$core]}。"
                fi
            fi
        done
        # Keep the original configs whenever any part of the rollback did not complete.
        if (( rb_failed )); then
            nx_keep_recovery "$work"
            ui_err "路由回退未完成，原配置备份保留在 ${work}"
            return 2
        fi
        rm -rf -- "$work"
        return 1
    fi

    rm -rf -- "$work"
    return 0
}

_nx_validate_cli_scope_exists() {
    local scope="$1" cfg field
    if [[ "$scope" == xray-* ]]; then
        cfg="${NEXUS_DIR}/xray/config.json"
        [[ -f "$cfg" ]] && nx_owned "$cfg" && command -v jq >/dev/null 2>&1 &&
            jq -e --arg tag "$scope" '.inbounds | type == "array" and (map(select(.tag == $tag)) | length) == 1' "$cfg" >/dev/null 2>&1
    elif [[ "$scope" == sb-* ]]; then
        cfg="${NEXUS_DIR}/sing-box/config.json"
        [[ -f "$cfg" ]] && nx_owned "$cfg" && command -v jq >/dev/null 2>&1 &&
            jq -e --arg tag "$scope" '.inbounds | type == "array" and (map(select(.tag == $tag)) | length) == 1' "$cfg" >/dev/null 2>&1
    else
        return 0
    fi
}

configure_socks_outbound() {
    local raw_input="${1:-}"
    local scope_arg="${2:-}"
    nx_with_lock true || return 1

    load_socks_outbound
    if [[ -n "$SOCKS_OUT_HOST" ]]; then
        ui_info "当前已配置 SOCKS5 出口: ${SOCKS_OUT_HOST}:${SOCKS_OUT_PORT} (范围: ${SOCKS_OUT_SCOPE})"
    fi

    if [[ -z "$raw_input" ]]; then
        ui_ask "粘贴 SOCKS5 出口 (支持 socks5://user:pass@ip:port 或 ip:port:user:pass)" "" raw_input
    fi
    if ! parse_socks5_input "$raw_input"; then
        ui_err "无法解析 SOCKS5 地址，请检查格式。"
        return 1
    fi

    local scope="$scope_arg"
    if [[ -z "$scope" ]]; then
        local idx n=0
        local -a pickable=()
        nx_node_inventory
        if (( ${#NX_NAMES[@]} )); then
            printf "\n  ${C_BOLD}[选择应用出口的节点]${C_RESET}\n"
            for idx in "${!NX_NAMES[@]}"; do
                # tsubasa clients carry no SOCKS5 tag; they are not offered here.
                [[ -n ${NX_TAGS[idx]} ]] || continue
                pickable+=("$idx")
                printf "  ${C_GREEN}%d.${C_RESET} %s\n" "$((++n))" "${NX_NAMES[idx]}"
            done
        fi
        printf "  ${C_GRAY}直接回车 = 全部节点 (含以后新建) · 也可输入 xray / singbox${C_RESET}\n"
        local pick=""
        ui_ask "选择节点编号或回车全部应用" "all" pick
        if [[ "$pick" == "all" || -z "$pick" ]]; then
            scope="all"
        elif [[ "$pick" == "xray" || "$pick" == "singbox" ]]; then
            scope="$pick"
        elif idx=$(ui_menu_index "$pick" "${#pickable[@]}"); then
            idx=${pickable[idx]}
            scope=${NX_TAGS[idx]}
            if [[ -z $scope ]] || ! _nx_validate_cli_scope_exists "$scope"; then
                ui_err '无法确认该节点的唯一标识，请刷新列表后重试。'
                return 1
            fi
        else
            ui_err "无效编号。"
            return 1
        fi
    elif [[ ! "$scope" =~ ^(all|xray|singbox|(xray|sb)-[a-z0-9-]+-[0-9]+)$ ]]; then
        ui_err "无效的作用范围: ${scope}"
        return 1
    elif [[ "$scope" == xray-* || "$scope" == sb-* ]]; then
        if ! _nx_validate_cli_scope_exists "$scope"; then
            ui_err "指定节点 ${scope} 不存在于当前受管配置中，已取消操作。"
            return 1
        fi
    fi

    nx_with_lock _commit_socks_outbound "$PARSED_SOCKS_HOST" "$PARSED_SOCKS_PORT" "$PARSED_SOCKS_USER" "$PARSED_SOCKS_PASS" "$scope"
}

_commit_socks_outbound() {
    local host="$1" port="$2" user="$3" pass="$4" scope="$5"
    _nx_validate_cli_scope_exists "$scope" || { ui_err "所选节点已变化，请重新选择。"; return 1; }
    nx_available "$SOCKS_CONF" || return 1
    local work tmp_conf rc=0
    work=$(umask 077 && mktemp -d "${SOCKS_CONF}.tx.XXXXXX") || return 1
    if [[ -f $SOCKS_CONF ]] && ! cp -p "$SOCKS_CONF" "$work/original"; then rm -rf -- "$work"; return 1; fi
    nx_snapshot_file "$SOCKS_CONF" "$work/old" || { rm -rf -- "$work"; return 1; }
    tmp_conf="$work/new"
    if command -v jq >/dev/null 2>&1; then
        if ! jq -n --arg h "$host" --argjson p "$((10#$port))" --arg u "$user" --arg pw "$pass" --arg s "$scope" \
            '{host:$h, port:$p, user:$u, pass:$pw, scope:$s}' > "$tmp_conf"; then
            rm -rf -- "$work"
            return 1
        fi
    else
        cat > "$tmp_conf" <<EOF || { rm -rf -- "$work"; return 1; }
SOCKS_OUT_HOST=$(printf '%q' "$host")
SOCKS_OUT_PORT=$(printf '%q' "$port")
SOCKS_OUT_USER=$(printf '%q' "$user")
SOCKS_OUT_PASS=$(printf '%q' "$pass")
SOCKS_OUT_SCOPE=$(printf '%q' "$scope")
EOF
    fi
    if ! chmod 600 "$tmp_conf" || ! mv -f "$tmp_conf" "$SOCKS_CONF"; then
        rm -rf -- "$work"
        return 1
    fi
    if ! nx_record "$SOCKS_CONF"; then
        rc=1
    else
        apply_all_routing || rc=$?
    fi
    if (( rc )); then
        _nx_undo_socks_change "$work" || return 2
        ui_err "应用 SOCKS5 路由失败，已恢复原有出口设置。"
        return "$rc"
    fi
    rm -rf -- "$work"
    ui_ok "已保存 SOCKS5 出口: ${host}:${port} (作用范围: ${scope})"
}

disable_socks_outbound() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock disable_socks_outbound "$@"; return $?; fi
    nx_available "$SOCKS_CONF" || return 1
    local work rc=0
    work=$(umask 077 && mktemp -d "${SOCKS_CONF}.tx.XXXXXX") || return 1
    # The hard-linked snapshot keeps the original data even after the file is unlinked.
    if [[ -f $SOCKS_CONF ]] && ! cp -p "$SOCKS_CONF" "$work/original"; then rm -rf -- "$work"; return 1; fi
    nx_snapshot_file "$SOCKS_CONF" "$work/old" || { rm -rf -- "$work"; return 1; }
    if ! nx_remove "$SOCKS_CONF"; then
        # nx_remove can fail after deleting the file (its receipt could not be removed).
        _nx_undo_socks_change "$work" || return 2
        ui_err "清除 SOCKS5 出口配置失败，已保持原有设置。"
        return 1
    fi
    apply_all_routing || rc=$?
    if (( rc )); then
        _nx_undo_socks_change "$work" || return 2
        ui_err "路由同步失败，已恢复原有 SOCKS5 出口配置，请检查日志。"
        return "$rc"
    fi
    rm -rf -- "$work"
    ui_ok "已清除 SOCKS5 出口配置。"
}

# Put the SOCKS5 config and its receipt back exactly as snapshotted. The snapshot is
# deleted only once the original is provably back; otherwise it is kept and registered.
_nx_undo_socks_change() {
    local work=$1 back=0
    if nx_restore_file "$SOCKS_CONF" "$work/old"; then
        if [[ -f $work/original ]]; then cmp -s "$SOCKS_CONF" "$work/original" && back=1
        elif [[ ! -e $SOCKS_CONF && ! -L $SOCKS_CONF ]]; then back=1; fi
    fi
    if (( back )); then
        rm -rf -- "$work"
        return 0
    fi
    nx_keep_recovery "$work"
    if [[ -f $work/original ]]; then
        ui_err "原 SOCKS5 出口配置恢复失败，备份保留在 ${work}/original"
    else
        ui_err "SOCKS5 出口配置未能恢复为空，请检查 ${SOCKS_CONF}，恢复记录  ${work}"
    fi
    return 1
}
