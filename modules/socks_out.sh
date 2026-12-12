#!/usr/bin/env bash
# ==============================================================================
# NexusNode Custom SOCKS5 Outbound (Landing Proxy) Engine
# ==============================================================================

SOCKS_CONF="${NEXUS_DIR}/socks_outbound.conf"

load_socks_outbound() {
    SOCKS_OUT_HOST=""
    SOCKS_OUT_PORT=""
    SOCKS_OUT_USER=""
    SOCKS_OUT_PASS=""
    SOCKS_OUT_SCOPE=""
    [[ -f "$SOCKS_CONF" ]] && source "$SOCKS_CONF" 2>/dev/null || true
}

is_socks_out_enabled_for() {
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
    if [[ "$raw" =~ ^socks(5h?|4a?)?:// ]]; then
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
    local xray_cfg="${NEXUS_DIR}/xray/config.json"
    local sb_cfg="${NEXUS_DIR}/sing-box/config.json"
    if ! command -v jq >/dev/null 2>&1; then
        if [[ -f "$xray_cfg" || -f "$sb_cfg" ]]; then
            ui_err "未检测到 jq，无法同步更新现有节点路由配置。"
            return 1
        fi
        return 0
    fi

    local failed=0
    if [[ -f "$xray_cfg" ]]; then
        if ! nx_owned "$xray_cfg"; then
            ui_warn "Xray 配置归属校验失败，已跳过路由热更新并保留原文件: ${xray_cfg}"
            failed=1
        else
            local patch tmp_dir tmp_x
            patch=$(build_xray_routing_json)
            tmp_dir=$(umask 077 && mktemp -d "${NEXUS_DIR}/xray/.tmp.XXXXXX") || return 1
            tmp_x="${tmp_dir}/config.json"
            if echo "$patch" | jq -e '.routing' >/dev/null 2>&1; then
                (umask 077; jq --argjson p "$patch" '.outbounds = $p.outbounds | .routing = $p.routing' "$xray_cfg" > "$tmp_x" 2>/dev/null)
            else
                (umask 077; jq --argjson p "$patch" 'del(.routing) | .outbounds = $p.outbounds' "$xray_cfg" > "$tmp_x" 2>/dev/null)
            fi
            if [[ -s "$tmp_x" ]] && "${NEXUS_BIN}/xray" run -test -c "$tmp_x" >/dev/null 2>&1; then
                ensure_nexus_user
                chown "${NEXUS_USER}" "$tmp_x" 2>/dev/null || true
                chmod 600 "$tmp_x"
                if mv -f "$tmp_x" "$xray_cfg" && nx_record "$xray_cfg"; then
                    rmdir "$tmp_dir" 2>/dev/null || rm -rf -- "$tmp_dir"
                    if service_ctl restart nexus-xray >/dev/null 2>&1 && sleep 1 && ui_service_active nexus-xray; then
                        ui_ok "已同步更新 Xray 节点出口路由"
                    else
                        ui_err "Xray 路由配置已写入，但服务重启失败，请检查日志。"
                        failed=1
                    fi
                else
                    rm -rf -- "$tmp_dir"
                    failed=1
                fi
            else
                rm -rf -- "$tmp_dir"
                ui_warn "Xray 配置热更新校验失败，已保留原配置 ${xray_cfg}"
                failed=1
            fi
        fi
    fi

    if [[ -f "$sb_cfg" ]]; then
        if ! nx_owned "$sb_cfg"; then
            ui_warn "sing-box 配置归属校验失败，已跳过路由热更新并保留原文件: ${sb_cfg}"
            failed=1
        else
            local patch tmp_dir tmp_s
            patch=$(build_singbox_routing_json)
            tmp_dir=$(umask 077 && mktemp -d "${NEXUS_DIR}/sing-box/.tmp.XXXXXX") || return 1
            tmp_s="${tmp_dir}/config.json"
            (umask 077; jq --argjson p "$patch" '.outbounds = $p.outbounds | .route = $p.route' "$sb_cfg" > "$tmp_s" 2>/dev/null)
            if [[ -s "$tmp_s" ]] && "${NEXUS_BIN}/sing-box" check -c "$tmp_s" >/dev/null 2>&1; then
                ensure_nexus_user
                chown "${NEXUS_USER}" "$tmp_s" 2>/dev/null || true
                chmod 600 "$tmp_s"
                if mv -f "$tmp_s" "$sb_cfg" && nx_record "$sb_cfg"; then
                    rmdir "$tmp_dir" 2>/dev/null || rm -rf -- "$tmp_dir"
                    if service_ctl restart nexus-singbox >/dev/null 2>&1 && sleep 1 && ui_service_active nexus-singbox; then
                        ui_ok "已同步更新 sing-box 节点出口路由"
                    else
                        ui_err "sing-box 路由配置已写入，但服务重启失败，请检查日志。"
                        failed=1
                    fi
                else
                    rm -rf -- "$tmp_dir"
                    failed=1
                fi
            else
                rm -rf -- "$tmp_dir"
                ui_warn "sing-box 配置热更新校验失败，已保留原配置 ${sb_cfg}"
                failed=1
            fi
        fi
    fi
    return "$failed"
}

configure_socks_outbound() {
    local raw_input="${1:-}"
    local scope_arg="${2:-}"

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
        local files=() idx=1
        if ls "${NEXUS_DIR}/links/"*.txt >/dev/null 2>&1; then
            printf "\n  ${C_BOLD}[选择应用出口的节点]${C_RESET}\n"
            for f in "${NEXUS_DIR}/links/"*.txt; do
                files+=("$f")
                printf "  ${C_GREEN}%d.${C_RESET} %s\n" "$idx" "$(basename "$f" .txt)"
                ((idx++))
            done
        fi
        printf "  ${C_GRAY}直接回车 = 全部节点 (含以后新建) · 也可输入 xray / singbox${C_RESET}\n"
        local pick=""
        ui_ask "选择节点编号或回车全部应用" "all" pick
        if [[ "$pick" == "all" || -z "$pick" ]]; then
            scope="all"
        elif [[ "$pick" == "xray" || "$pick" == "singbox" ]]; then
            scope="$pick"
        elif [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#files[@]} )); then
            local bname
            bname="$(basename "${files[$((pick - 1))]}" .txt)"
            if [[ "$bname" =~ ^xray_([a-z0-9-]+)_([0-9]+)$ ]]; then
                scope="xray-${BASH_REMATCH[1]}-${BASH_REMATCH[2]}"
            elif [[ "$bname" =~ ^singbox_([a-z0-9-]+)_([0-9]+)$ ]]; then
                scope="sb-${BASH_REMATCH[1]}-${BASH_REMATCH[2]}"
            else
                scope="all"
            fi
        else
            ui_err "无效编号。"
            return 1
        fi
    elif [[ ! "$scope" =~ ^(all|xray|singbox|(xray|sb)-[a-z0-9-]+-[0-9]+)$ ]]; then
        ui_err "无效的作用范围: ${scope}"
        return 1
    fi

    nx_available "$SOCKS_CONF" || return 1
    cat > "$SOCKS_CONF" <<EOF
SOCKS_OUT_HOST=$(printf '%q' "$PARSED_SOCKS_HOST")
SOCKS_OUT_PORT=$(printf '%q' "$PARSED_SOCKS_PORT")
SOCKS_OUT_USER=$(printf '%q' "$PARSED_SOCKS_USER")
SOCKS_OUT_PASS=$(printf '%q' "$PARSED_SOCKS_PASS")
SOCKS_OUT_SCOPE=$(printf '%q' "$scope")
EOF
    chmod 600 "$SOCKS_CONF" && nx_record "$SOCKS_CONF" || return 1
    ui_ok "已保存 SOCKS5 出口: ${PARSED_SOCKS_HOST}:${PARSED_SOCKS_PORT} (作用范围: ${scope})"
    apply_all_routing
}

disable_socks_outbound() {
    nx_remove "$SOCKS_CONF" || return 1
    if ! apply_all_routing; then
        ui_err "已清除 SOCKS5 出口配置，但部分节点路由同步失败，请检查日志。"
        return 1
    fi
    ui_ok "已清除 SOCKS5 出口配置。"
}
