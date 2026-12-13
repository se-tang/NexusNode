#!/usr/bin/env bash
# ==============================================================================
# NexusNode Xray-core Engine (Multi-Inbound Coexistence + WARP/SOCKS5 Routing)
# ==============================================================================

ensure_xray_binary() {
    local file
    for file in "$NEXUS_BIN"/{xray,geoip.dat,geosite.dat}; do nx_available "$file" || return 1; done
    if [[ -x "${NEXUS_BIN}/xray" ]] && "${NEXUS_BIN}/xray" version >/dev/null 2>&1; then
        return 0
    fi
    local arch wp_arch="64"
    arch=$(uname -m)
    case "$arch" in
        aarch64|arm64) wp_arch="arm64-v8a" ;;
        x86_64|amd64)  wp_arch="64" ;;
    esac

    local work
    work=$(mktemp -d "$NX_STATE/download.XXXXXX") || return 1
    mkdir -p "$work/new" || { rm -rf -- "$work"; return 1; }
    if ! run_step "下载官方最新 Xray-core 二进制内核" "
        curl -fsSL https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${wp_arch}.zip -o ${work}/xray.zip &&
        unzip -qo ${work}/xray.zip xray geoip.dat geosite.dat -d ${work}/new/ &&
        chmod +x ${work}/new/xray
    "; then
        rm -rf -- "$work"
        return 1
    fi
    if [[ ! -x "${work}/new/xray" || ! -s "${work}/new/geoip.dat" || ! -s "${work}/new/geosite.dat" ]] ||
       ! "${work}/new/xray" version >/dev/null 2>&1; then
        rm -rf -- "$work"
        ui_err "下载的 Xray-core 或 Geo 文件不完整，已中止安装。"
        return 1
    fi
    local -a installed=()
    local ok=1
    for file in xray geoip.dat geosite.dat; do
        if mv -f "${work}/new/${file}" "${NEXUS_BIN}/${file}" && nx_record "${NEXUS_BIN}/${file}"; then
            installed+=("$file")
        else
            ok=0
            break
        fi
    done
    rm -rf -- "$work"
    if (( ! ok )); then
        for file in "${installed[@]}"; do
            nx_remove "${NEXUS_BIN}/${file}" 2>/dev/null || rm -f -- "${NEXUS_BIN}/${file}"
        done
        return 1
    fi
}

upgrade_xray_binary() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock upgrade_xray_binary "$@"; return $?; fi
    if [[ ! -x "${NEXUS_BIN}/xray" ]]; then
        ui_info "未安装 Xray-core，已跳过。"
        return 0
    fi
    local file cfg="${NEXUS_DIR}/xray/config.json"
    for file in "$NEXUS_BIN"/{xray,geoip.dat,geosite.dat}; do nx_available "$file" || return 1; done
    if [[ -e "$NX_SYSTEMD/nexus-xray.service" || -e "$NX_OPENRC/nexus-xray" ]]; then
        nx_guard_service nexus-xray || return 1
    fi

    local cur_ver latest_ver arch wp_arch="64"
    cur_ver=$("${NEXUS_BIN}/xray" version 2>/dev/null | awk 'NR==1{print $2}' || true)
    latest_ver=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 5 --max-time 10 https://github.com/XTLS/Xray-core/releases/latest 2>/dev/null | awk -F'/v' '{print $NF}' || true)
    if [[ -n "$latest_ver" && "$cur_ver" == "$latest_ver" ]]; then
        ui_ok "Xray-core 已是最新版本 (v${cur_ver})"
        return 0
    fi

    arch=$(uname -m)
    case "$arch" in
        aarch64|arm64) wp_arch="arm64-v8a" ;;
        x86_64|amd64)  wp_arch="64" ;;
    esac

    local work was_active=0 new_ver=""
    work=$(mktemp -d "$NX_STATE/upgrade.XXXXXX") || return 1
    mkdir -p "$work/new" "$work/old" || { rm -rf -- "$work"; return 1; }

    if ! run_step "下载最新 Xray-core ${latest_ver:+v${latest_ver} }与 Geo 规则库" "
        curl -fsSL https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${wp_arch}.zip -o ${work}/xray.zip &&
        unzip -qo ${work}/xray.zip xray geoip.dat geosite.dat -d ${work}/new/ &&
        chmod +x ${work}/new/xray
    "; then
        rm -rf -- "$work"
        return 1
    fi

    new_ver=$("${work}/new/xray" version 2>/dev/null | awk 'NR==1{print $2}' || true)
    if [[ -z "$new_ver" ]]; then
        ui_err "新下载的 Xray-core 无法运行，已保留原版本。"
        rm -rf -- "$work"
        return 1
    fi
    if [[ -f "$cfg" ]] && ! XRAY_LOCATION_ASSET="${work}/new" "${work}/new/xray" run -test -c "$cfg" >/dev/null 2>&1; then
        ui_err "新版 Xray-core (v${new_ver}) 与当前配置不兼容，已保留原版本。"
        rm -rf -- "$work"
        return 1
    fi

    ui_service_active nexus-xray && was_active=1
    local -A existed=()
    local -a touched=()
    for file in xray geoip.dat geosite.dat; do
        if [[ -f "${NEXUS_BIN}/${file}" ]]; then
            existed["$file"]=1
            cp -a "${NEXUS_BIN}/${file}" "${work}/old/${file}" || { rm -rf -- "$work"; return 1; }
        else
            existed["$file"]=0
        fi
    done

    # Stop the running service BEFORE replacing the binary on disk so /proc/<pid>/exe
    # never becomes "(deleted)" and breaks ownership checks on restart or rollback.
    if (( was_active )); then
        if ! service_ctl stop nexus-xray >/dev/null 2>&1; then
            rm -rf -- "$work"
            ui_err "无法停止运行中的 nexus-xray 服务，已中止更新并保留原版本。"
            return 1
        fi
    fi

    local swapped=1
    for file in xray geoip.dat geosite.dat; do
        if mv -f "${work}/new/${file}" "${NEXUS_BIN}/${file}"; then
            touched+=("$file")
            if ! nx_record "${NEXUS_BIN}/${file}"; then
                swapped=0
                break
            fi
        else
            swapped=0
            break
        fi
    done

    if (( swapped )) && (( was_active )); then
        if ! service_ctl start nexus-xray >/dev/null 2>&1 || ! sleep 1 || ! ui_service_active nexus-xray || ! nx_check_service nexus-xray 2>/dev/null; then
            swapped=0
        fi
    fi

    if (( ! swapped )); then
        if (( was_active )) && ui_service_active nexus-xray; then
            service_ctl stop nexus-xray >/dev/null 2>&1 || true
        fi
        local restore_ok=1 rollback_ok=1
        for file in "${touched[@]}"; do
            if [[ "${existed[$file]:-0}" == "1" ]]; then
                local rb_tmp="${NEXUS_BIN}/${file}.rollback"
                if ! cp -a "${work}/old/${file}" "$rb_tmp" || ! mv -f "$rb_tmp" "${NEXUS_BIN}/${file}" || ! nx_record "${NEXUS_BIN}/${file}"; then
                    rm -f "$rb_tmp"
                    restore_ok=0
                    rollback_ok=0
                fi
            else
                local rec_rm
                rec_rm=$(nx_receipt "${NEXUS_BIN}/${file}" 2>/dev/null || true)
                rm -f -- "${NEXUS_BIN}/${file}" || { restore_ok=0; rollback_ok=0; }
                [[ -n "$rec_rm" ]] && rm -f -- "$rec_rm"
            fi
        done
        if (( ! restore_ok )); then
            ui_err "Xray-core 更新后启动失败，且旧文件或归属记录回退异常，备份已保留在 ${work}/old。"
            return 1
        fi
        if (( was_active )); then
            if ! service_ctl start nexus-xray >/dev/null 2>&1 || ! sleep 1 || ! ui_service_active nexus-xray || ! nx_check_service nexus-xray 2>/dev/null; then
                rollback_ok=0
            fi
        fi
        rm -rf -- "$work"
        if (( rollback_ok )); then
            ui_err "Xray-core 更新后启动失败，已自动回退到原版本。"
        else
            ui_err "Xray-core 更新后启动失败，已恢复旧文件但服务未能重启，请检查日志。"
        fi
        return 1
    fi

    rm -rf -- "$work"
    ui_ok "Xray-core 已更新: v${cur_ver:-未知} -> v${new_ver}"
}

upgrade_xray_geodata() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock upgrade_xray_geodata "$@"; return $?; fi
    if [[ ! -x "${NEXUS_BIN}/xray" ]]; then
        ui_info "未安装 Xray-core，已跳过 Geo 数据更新。"
        return 0
    fi
    local file cfg="${NEXUS_DIR}/xray/config.json"
    for file in "$NEXUS_BIN"/{xray,geoip.dat,geosite.dat}; do nx_available "$file" || return 1; done
    if [[ -e "$NX_SYSTEMD/nexus-xray.service" || -e "$NX_OPENRC/nexus-xray" ]]; then
        nx_guard_service nexus-xray || return 1
    fi

    local work was_active=0
    work=$(mktemp -d "$NX_STATE/geodata.XXXXXX") || return 1
    mkdir -p "$work/new" "$work/old" || { rm -rf -- "$work"; return 1; }

    if ! run_step "下载最新 GeoIP 与 GeoSite 规则库" "
        curl -fsSL https://github.com/v2fly/geoip/releases/latest/download/geoip.dat -o ${work}/new/geoip.dat &&
        curl -fsSL https://github.com/v2fly/domain-list-community/releases/latest/download/dlc.dat -o ${work}/new/geosite.dat
    "; then
        rm -rf -- "$work"
        return 1
    fi

    if [[ ! -s "${work}/new/geoip.dat" || ! -s "${work}/new/geosite.dat" ]]; then
        rm -rf -- "$work"
        ui_err "下载的 Geo 规则库为空，已保留原文件。"
        return 1
    fi

    if [[ -f "$cfg" ]] && ! XRAY_LOCATION_ASSET="${work}/new" "${NEXUS_BIN}/xray" run -test -c "$cfg" >/dev/null 2>&1; then
        rm -rf -- "$work"
        ui_err "新版 Geo 规则库校验失败，已保留原文件。"
        return 1
    fi

    ui_service_active nexus-xray && was_active=1
    local -A existed=()
    local -a touched=()
    for file in geoip.dat geosite.dat; do
        if [[ -f "${NEXUS_BIN}/${file}" ]]; then
            existed["$file"]=1
            cp -a "${NEXUS_BIN}/${file}" "${work}/old/${file}" || { rm -rf -- "$work"; return 1; }
        else
            existed["$file"]=0
        fi
    done

    local swapped=1
    for file in geoip.dat geosite.dat; do
        if mv -f "${work}/new/${file}" "${NEXUS_BIN}/${file}"; then
            touched+=("$file")
            if ! nx_record "${NEXUS_BIN}/${file}"; then
                swapped=0
                break
            fi
        else
            swapped=0
            break
        fi
    done

    if (( swapped )) && (( was_active )); then
        if ! service_ctl restart nexus-xray >/dev/null 2>&1 || ! sleep 1 || ! ui_service_active nexus-xray || ! nx_check_service nexus-xray 2>/dev/null; then
            swapped=0
        fi
    fi

    if (( ! swapped )); then
        local restore_ok=1 rollback_ok=1
        for file in "${touched[@]}"; do
            if [[ "${existed[$file]:-0}" == "1" ]]; then
                local rb_tmp="${NEXUS_BIN}/${file}.rollback"
                if ! cp -a "${work}/old/${file}" "$rb_tmp" || ! mv -f "$rb_tmp" "${NEXUS_BIN}/${file}" || ! nx_record "${NEXUS_BIN}/${file}"; then
                    rm -f "$rb_tmp"
                    restore_ok=0
                    rollback_ok=0
                fi
            else
                local rec_rm
                rec_rm=$(nx_receipt "${NEXUS_BIN}/${file}" 2>/dev/null || true)
                rm -f -- "${NEXUS_BIN}/${file}" || { restore_ok=0; rollback_ok=0; }
                [[ -n "$rec_rm" ]] && rm -f -- "$rec_rm"
            fi
        done
        if (( ! restore_ok )); then
            ui_err "Geo 规则库更新失败，且原文件或归属记录回退异常，备份已保留在 ${work}/old。"
            return 1
        fi
        if (( was_active )); then
            if ! service_ctl restart nexus-xray >/dev/null 2>&1 || ! sleep 1 || ! ui_service_active nexus-xray || ! nx_check_service nexus-xray 2>/dev/null; then
                rollback_ok=0
            fi
        fi
        rm -rf -- "$work"
        if (( rollback_ok )); then
            ui_err "Geo 规则库更新后重启失败，已自动回退到原文件。"
        else
            ui_err "Geo 规则库更新后重启失败，已恢复原文件但服务未能重启，请检查日志。"
        fi
        return 1
    fi

    rm -rf -- "$work"
    ui_ok "Xray GeoIP / GeoSite 规则库已更新。"
}

build_xray_outbounds() {
    local j
    j=$(build_xray_routing_json)
    j="${j#\{}"
    j="${j%\}}"
    printf '  %s\n' "$j"
}

generate_xray_reality_keys() {
    local keys
    keys=$("${NEXUS_BIN}/xray" x25519 2>/dev/null) || {
        ui_err "生成 X25519 密钥对失败。"
        return 1
    }
    REALITY_PRIV_KEY=$(echo "$keys" | awk -F': ' '/Private[[:space:]]*[Kk]ey/ {print $2}' | tr -d ' "\r\n')
    REALITY_PUB_KEY=$(echo "$keys" | awk -F': ' '/(Public[[:space:]]*[Kk]ey|Password)/ {print $2}' | head -n 1 | tr -d ' "\r\n')
    if [[ -z "$REALITY_PRIV_KEY" || -z "$REALITY_PUB_KEY" ]]; then
        ui_err "解析 Xray X25519 密钥失败。"
        return 1
    fi
}

upsert_xray_inbound() {
    local inbound_json="$1"
    local port="$2"
    local cfg="${NEXUS_DIR}/xray/config.json"
    local routing_json tmp_dir tmp destination=${3:-$cfg}
    routing_json=$(build_xray_routing_json) || return 1
    tmp_dir=$(umask 077 && mktemp -d "${NEXUS_DIR}/xray/.tmp.XXXXXX") || return 1
    tmp="${tmp_dir}/config.json"

    if [[ -s "$cfg" ]]; then
        if ! command -v jq >/dev/null 2>&1 || ! jq -e '.inbounds | type == "array"' "$cfg" >/dev/null 2>&1; then
            ui_err "无法解析现有 Xray 配置，已取消操作以避免覆盖已有节点。"
            rm -rf -- "$tmp_dir"
            return 1
        fi
        local jq_ok=0
        if echo "$routing_json" | jq -e '.routing' >/dev/null 2>&1; then
            (umask 077; jq --argjson inb "$inbound_json" --argjson p "$port" --argjson r "$routing_json" \
                '.inbounds = ((.inbounds // []) | map(select(.port != $p))) + [$inb] | .outbounds = $r.outbounds | .routing = $r.routing' \
                "$cfg" > "$tmp" 2>/dev/null) && [[ -s "$tmp" ]] && jq_ok=1
        else
            (umask 077; jq --argjson inb "$inbound_json" --argjson p "$port" --argjson r "$routing_json" \
                'del(.routing) | .inbounds = ((.inbounds // []) | map(select(.port != $p))) + [$inb] | .outbounds = $r.outbounds' \
                "$cfg" > "$tmp" 2>/dev/null) && [[ -s "$tmp" ]] && jq_ok=1
        fi
        if (( ! jq_ok )); then
            ui_err "合并现有 Xray 配置失败，已保留原有节点配置。"
            rm -rf -- "$tmp_dir"
            return 1
        fi
    else
        local outbounds_block
        outbounds_block=$(build_xray_outbounds)
        (umask 077; cat > "$tmp" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    ${inbound_json}
  ],
${outbounds_block}
}
EOF
        )
    fi

    chmod 600 "$tmp" || { rm -rf -- "$tmp_dir"; return 1; }
    if ! "${NEXUS_BIN}/xray" run -test -c "$tmp" >/dev/null 2>&1; then
        ui_err "Xray 配置文件校验失败："
        "${NEXUS_BIN}/xray" run -test -c "$tmp" || true
        rm -rf -- "$tmp_dir"
        return 1
    fi
    ensure_nexus_user
    if ! chown "$NEXUS_USER" "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$destination"; then
        rm -rf -- "$tmp_dir"
        return 1
    fi
    rmdir "$tmp_dir" 2>/dev/null || rm -rf -- "$tmp_dir"
}

deploy_xray_transaction() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock deploy_xray_transaction "$@"; return $?; fi
    local inbound_json=$1 port=$2 mode=$3 link_text=$4 work rc=0 SOCKS_IGNORE=0
    local cfg="$NEXUS_DIR/xray/config.json"
    [[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 && $mode =~ ^[a-z0-9-]+$ ]] || return 1
    nx_available "$cfg" && nx_plan_node_routes "$cfg" port "$port" "xray-$mode-$port" || return 1
    work=$(umask 077 && mktemp -d "$NEXUS_DIR/xray/.tx.XXXXXX") || return 1
    if upsert_xray_inbound "$inbound_json" "$port" "$work/cand_config.json"; then
        nx_commit_node "$work" xray "$port" "$mode" "$link_text" tcp || rc=$?
    else
        rc=1
    fi
    if (( rc != 2 )); then rm -rf -- "$work"; fi
    return "$rc"
}

deploy_xray_service() {
    local port="$1"
    local cfg="${NEXUS_DIR}/xray/config.json"
    if ! "${NEXUS_BIN}/xray" run -test -c "$cfg" >/dev/null 2>&1; then
        ui_err "Xray 配置文件校验失败："
        "${NEXUS_BIN}/xray" run -test -c "$cfg" || true
        return 1
    fi
    ensure_nexus_user
    chown "$NEXUS_USER" "$cfg" && chmod 600 "$cfg" && nx_record "$cfg" || return 1
    open_firewall_port "$port" "tcp"
    create_service "nexus-xray" "${NEXUS_BIN}/xray run -c ${cfg}" "NexusNode Xray Service"
}

# Usage: deploy_xray_node [vision|xhttp|tcp-tls|ws-tls|grpc-tls|trojan] [port] [sni]
deploy_xray_node() {
    local mode="${1:-vision}"
    local port="${2:-}"
    local sni="${3:-}"

    nx_with_lock true || return 1
    nx_guard_service nexus-xray new && nx_available "$NEXUS_DIR/xray/config.json" || return 1
    nx_with_lock ensure_xray_binary || return 1

    local pub_ip url_ip uuid
    pub_ip=$(get_public_ip)
    if [[ -z "$pub_ip" ]]; then
        ui_err "无法获取服务器公网 IP。"
        return 1
    fi
    url_ip=$(format_ip_for_url "$pub_ip")
    uuid=$("${NEXUS_BIN}/xray" uuid)
    nx_directory "${NEXUS_DIR}/xray" && nx_directory "${NEXUS_DIR}/xray/certs" || return 1

    # Domain-based protocols (tcp-tls, ws-tls, grpc-tls, trojan)
    if [[ "$mode" == "tcp-tls" || "$mode" == "ws-tls" || "$mode" == "grpc-tls" || "$mode" == "trojan" ]]; then
        if [[ -z "$sni" ]]; then
            prompt_required_domain "$pub_ip" || return 1
        else
            TLS_DOMAIN="$(validate_sni "$sni")" || return 1
            DOMAIN_IS_CF=0
            check_domain_direct_status "$TLS_DOMAIN" "$pub_ip" || DOMAIN_IS_CF=$?
        fi

        if [[ -z "$port" ]]; then
            local def_port
            if [[ "$mode" != "tcp-tls" && "${DOMAIN_IS_CF:-0}" -eq 1 ]]; then
                def_port=$(get_cf_https_port) || return 1
                [[ -n $def_port ]] || return 1
                if [[ "$NON_INTERACTIVE" == "true" ]]; then
                    port="$def_port"
                else
                    ui_ask "监听端口 (CF 端口)" "$def_port" port
                    port="$(get_valid_port "$port")" || return 1
                fi
            else
                def_port=$(random_high_port) || return 1
                if [[ "$NON_INTERACTIVE" == "true" ]]; then
                    port="$def_port"
                else
                    ui_ask "监听端口" "$def_port" port "随机"
                    port="$(get_valid_port "$port")" || return 1
                fi
            fi
        else
            port="$(get_valid_port "$port")" || return 1
        fi

        prompt_cert_for_domain "${NEXUS_DIR}/xray/certs" "$TLS_DOMAIN" "$DOMAIN_IS_CF" || return 1
    else
        # Reality protocols (vision, xhttp)
        if [[ -z "$port" ]]; then
            local def_port
            def_port=$(random_high_port) || return 1
            if [[ "$NON_INTERACTIVE" == "true" ]]; then
                port="$def_port"
            else
                ui_ask "监听端口" "$def_port" port "随机"
                port="$(get_valid_port "$port")" || return 1
            fi
        else
            port="$(get_valid_port "$port")" || return 1
        fi

        if [[ -z "$sni" ]]; then
            prompt_camouflage_sni sni 1
        else
            sni="$(validate_sni "$sni")" || return 1
            if ! is_allowed_reality_sni "$sni"; then
                ui_err "手动指定的域名不符合 Reality 伪装规范（禁止 Apple/CDN/动态域名）: ${sni}"
                return 1
            fi
        fi
    fi

    local tag="xray-${mode}-${port}"
    local inbound_json="" share_link="" title="" extra=""
    case "$mode" in
        vision)
            generate_xray_reality_keys || return 1
            local short_id
            short_id=$(openssl rand -hex 4)
            inbound_json=$(cat <<EOF
{
  "tag": "${tag}",
  "listen": "::",
  "port": ${port},
  "protocol": "vless",
  "settings": {
    "clients": [{ "id": "${uuid}", "flow": "xtls-rprx-vision" }],
    "decryption": "none"
  },
  "streamSettings": {
    "network": "tcp",
    "security": "reality",
    "realitySettings": {
      "show": false,
      "dest": "${sni}:443",
      "xver": 0,
      "serverNames": ["${sni}"],
      "privateKey": "${REALITY_PRIV_KEY}",
      "shortIds": ["${short_id}"]
    }
  },
  "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
}
EOF
)
            title="Xray VLESS-TCP+Reality (Vision)"
            extra="SNI: ${sni} | ShortID: ${short_id}"
            share_link="vless://${uuid}@${url_ip}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${REALITY_PUB_KEY}&sid=${short_id}&type=tcp#Nexus-Vision-${pub_ip}"
            ;;
        xhttp)
            generate_xray_reality_keys || return 1
            local short_id xhttp_path xhttp_path_json xhttp_path_enc
            short_id=$(openssl rand -hex 4)
            xhttp_path="/$(openssl rand -hex 4)"
            if [[ "$NON_INTERACTIVE" != "true" ]]; then
                ui_ask "XHTTP 路径" "$xhttp_path" xhttp_path "随机"
                [[ "$xhttp_path" != /* ]] && xhttp_path="/${xhttp_path}"
            fi
            xhttp_path_json=$(json_escape "$xhttp_path")
            xhttp_path_enc=$(nx_url_encode "$xhttp_path")
            inbound_json=$(cat <<EOF
{
  "tag": "${tag}",
  "listen": "::",
  "port": ${port},
  "protocol": "vless",
  "settings": {
    "clients": [{ "id": "${uuid}" }],
    "decryption": "none"
  },
  "streamSettings": {
    "network": "xhttp",
    "security": "reality",
    "xhttpSettings": { "path": "${xhttp_path_json}", "mode": "auto" },
    "realitySettings": {
      "show": false,
      "dest": "${sni}:443",
      "xver": 0,
      "serverNames": ["${sni}"],
      "privateKey": "${REALITY_PRIV_KEY}",
      "shortIds": ["${short_id}"]
    }
  }
}
EOF
)
            title="Xray VLESS-XHTTP-Reality"
            extra="SNI: ${sni} | Path: ${xhttp_path} | ShortID: ${short_id}"
            share_link="vless://${uuid}@${url_ip}:${port}?encryption=none&security=reality&sni=${sni}&fp=chrome&pbk=${REALITY_PUB_KEY}&sid=${short_id}&type=xhttp&path=${xhttp_path_enc}&mode=auto#Nexus-XHTTP-${pub_ip}"
            ;;
        tcp-tls)
            inbound_json=$(cat <<EOF
{
  "tag": "${tag}",
  "listen": "::",
  "port": ${port},
  "protocol": "vless",
  "settings": {
    "clients": [{ "id": "${uuid}", "flow": "xtls-rprx-vision" }],
    "decryption": "none"
  },
  "streamSettings": {
    "network": "tcp",
    "security": "tls",
    "tlsSettings": {
      "certificates": [
        { "certificateFile": "${TLS_CERT_FILE}", "keyFile": "${TLS_KEY_FILE}" }
      ]
    }
  },
  "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
}
EOF
)
            title="Xray VLESS-TCP+TLS+Vision"
            extra="SNI: ${TLS_DOMAIN} | Flow: xtls-rprx-vision"
            share_link="vless://${uuid}@${TLS_DOMAIN}:${port}?encryption=none&security=tls&sni=${TLS_DOMAIN}&fp=chrome&allowInsecure=${TLS_INSECURE}&type=tcp&flow=xtls-rprx-vision#Nexus-VisionTLS-${TLS_DOMAIN}"
            ui_warn "TCP+TLS+Vision 不支持 Cloudflare 小黄云代理，请保持域名灰云直连。"
            ;;
        ws-tls)
            local ws_path="/ws" ws_path_json ws_path_enc
            if [[ "$NON_INTERACTIVE" != "true" ]]; then
                ui_ask "请输入 WebSocket 路径" "/ws" ws_path
                [[ "$ws_path" != /* ]] && ws_path="/${ws_path}"
            fi
            ws_path_json=$(json_escape "$ws_path")
            ws_path_enc=$(nx_url_encode "$ws_path")
            inbound_json=$(cat <<EOF
{
  "tag": "${tag}",
  "listen": "::",
  "port": ${port},
  "protocol": "vless",
  "settings": {
    "clients": [{ "id": "${uuid}" }],
    "decryption": "none"
  },
  "streamSettings": {
    "network": "ws",
    "security": "tls",
    "tlsSettings": {
      "alpn": ["http/1.1"],
      "certificates": [
        { "certificateFile": "${TLS_CERT_FILE}", "keyFile": "${TLS_KEY_FILE}" }
      ]
    },
    "wsSettings": { "path": "${ws_path_json}" }
  }
}
EOF
)
            title="Xray VLESS-WS+TLS"
            extra="SNI: ${TLS_DOMAIN} | Path: ${ws_path}"
            share_link="vless://${uuid}@${TLS_DOMAIN}:${port}?encryption=none&security=tls&sni=${TLS_DOMAIN}&alpn=http%2F1.1&allowInsecure=${TLS_INSECURE}&type=ws&host=${TLS_DOMAIN}&path=${ws_path_enc}#Nexus-WS-${TLS_DOMAIN}"
            ;;
        grpc-tls)
            local grpc_svc="grpc" grpc_svc_json grpc_svc_enc
            if [[ "$NON_INTERACTIVE" != "true" ]]; then
                ui_ask "请输入 gRPC ServiceName" "grpc" grpc_svc
            fi
            grpc_svc_json=$(json_escape "$grpc_svc")
            grpc_svc_enc=$(nx_url_encode "$grpc_svc")
            inbound_json=$(cat <<EOF
{
  "tag": "${tag}",
  "listen": "::",
  "port": ${port},
  "protocol": "vless",
  "settings": {
    "clients": [{ "id": "${uuid}" }],
    "decryption": "none"
  },
  "streamSettings": {
    "network": "grpc",
    "security": "tls",
    "tlsSettings": {
      "alpn": ["h2"],
      "certificates": [
        { "certificateFile": "${TLS_CERT_FILE}", "keyFile": "${TLS_KEY_FILE}" }
      ]
    },
    "grpcSettings": { "serviceName": "${grpc_svc_json}" }
  }
}
EOF
)
            title="Xray VLESS-gRPC+TLS"
            extra="SNI: ${TLS_DOMAIN} | ServiceName: ${grpc_svc}"
            share_link="vless://${uuid}@${TLS_DOMAIN}:${port}?encryption=none&security=tls&sni=${TLS_DOMAIN}&allowInsecure=${TLS_INSECURE}&type=grpc&serviceName=${grpc_svc_enc}&mode=gun#Nexus-gRPC-${TLS_DOMAIN}"
            ui_warn "若使用 Cloudflare 小黄云，请在 CF 后台「网络 (Network)」开启 gRPC 开关。"
            ;;
        trojan)
            local t_mode="1" password net_type="tcp" extra_stream="" extra_link="type=tcp" grpc_svc="trojan-grpc"
            password=$(openssl rand -hex 12)
            if [[ "$NON_INTERACTIVE" != "true" ]]; then
                ui_ask "传输方式 (1: TLS-TCP, 2: gRPC+TLS)" "1" t_mode
            fi
            if [[ "$t_mode" == "2" ]]; then
                net_type="grpc"
                [[ "$NON_INTERACTIVE" != "true" ]] && ui_ask "请输入 gRPC ServiceName" "trojan-grpc" grpc_svc
                extra_stream=", \"grpcSettings\": { \"serviceName\": \"$(json_escape "$grpc_svc")\" }"
                extra_link="type=grpc&serviceName=$(nx_url_encode "$grpc_svc")&mode=gun"
            fi
            inbound_json=$(cat <<EOF
{
  "tag": "${tag}",
  "listen": "::",
  "port": ${port},
  "protocol": "trojan",
  "settings": {
    "clients": [{ "password": "${password}" }]
  },
  "streamSettings": {
    "network": "${net_type}",
    "security": "tls",
    "tlsSettings": {
      "certificates": [
        { "certificateFile": "${TLS_CERT_FILE}", "keyFile": "${TLS_KEY_FILE}" }
      ]
    }${extra_stream}
  }
}
EOF
)
            title="Xray Trojan-${net_type^^}"
            extra="SNI: ${TLS_DOMAIN} | Network: ${net_type}"
            share_link="trojan://${password}@${TLS_DOMAIN}:${port}?security=tls&sni=${TLS_DOMAIN}&allowInsecure=${TLS_INSECURE}&${extra_link}#Nexus-Trojan-${TLS_DOMAIN}"
            if [[ "$net_type" == "grpc" ]]; then
                ui_warn "若使用 Cloudflare 小黄云，请在 CF 后台「网络 (Network)」开启 gRPC 开关。"
            else
                ui_warn "原生 Trojan (TCP) 不支持 Cloudflare 小黄云，请保持灰云直连。"
            fi
            ;;
        *)
            ui_err "未知 Xray 协议模式: ${mode}"
            return 1
            ;;
    esac

    nx_with_lock deploy_xray_transaction "$inbound_json" "$port" "$mode" "$share_link" || return 1
    ui_node_card "$title" "${TLS_DOMAIN:-$pub_ip}" "$port" "$extra" "$share_link"
}
