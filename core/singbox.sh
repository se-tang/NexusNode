#!/usr/bin/env bash
# ==============================================================================
# NexusNode sing-box Engine (Multi-Inbound Coexistence + WARP/SOCKS5 Routing)
# ==============================================================================

ensure_singbox_binary() {
    nx_available "$NEXUS_BIN/sing-box" || return 1
    if [[ -x "${NEXUS_BIN}/sing-box" ]] && "${NEXUS_BIN}/sing-box" version >/dev/null 2>&1; then
        return 0
    fi

    local arch sb_arch="amd64" libc_suffix=""
    arch=$(uname -m)
    case "$arch" in
        aarch64|arm64) sb_arch="arm64" ;;
        x86_64|amd64)  sb_arch="amd64" ;;
    esac
    [[ -f /etc/alpine-release ]] && libc_suffix="-musl"

    local ver
    ver=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 5 --max-time 10 https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null | awk -F'/v' '{print $NF}' || true)
    [[ ! "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && ver="1.12.12"

    local pkg_name="sing-box-${ver}-linux-${sb_arch}${libc_suffix}"
    local work
    work=$(mktemp -d "$NX_STATE/download.XXXXXX") || return 1
    mkdir -p "$work/new" || { rm -rf -- "$work"; return 1; }
    if ! run_step "下载官方 sing-box v${ver}${libc_suffix} 高性能内核" "
        curl -fsSL https://github.com/SagerNet/sing-box/releases/download/v${ver}/${pkg_name}.tar.gz -o ${work}/sb.tar.gz &&
        tar -xzf ${work}/sb.tar.gz -C ${work} &&
        mv ${work}/${pkg_name}/sing-box ${work}/new/sing-box &&
        chmod +x ${work}/new/sing-box
    "; then
        rm -rf -- "$work"
        return 1
    fi
    if [[ ! -x "${work}/new/sing-box" ]] || ! "${work}/new/sing-box" version >/dev/null 2>&1; then
        rm -rf -- "$work"
        ui_err "下载的 sing-box 无法运行，已保留原有文件。"
        return 1
    fi
    nx_install_download "$work" sing-box
}

upgrade_singbox_binary() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock upgrade_singbox_binary "$@"; return $?; fi
    if [[ ! -x "${NEXUS_BIN}/sing-box" ]]; then
        ui_info "未安装 sing-box，已跳过。"
        return 0
    fi
    local cfg="${NEXUS_DIR}/sing-box/config.json"
    nx_available "$NEXUS_BIN/sing-box" || return 1
    if [[ -e "$NX_SYSTEMD/nexus-singbox.service" || -e "$NX_OPENRC/nexus-singbox" ]]; then
        nx_guard_service nexus-singbox || return 1
    fi

    local cur_ver ver arch sb_arch="amd64" libc_suffix=""
    cur_ver=$("${NEXUS_BIN}/sing-box" version 2>/dev/null | awk '/sing-box version/ {print $3; exit}' || true)
    ver=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 5 --max-time 10 https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null | awk -F'/v' '{print $NF}' || true)
    if [[ ! "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ui_err "无法获取 sing-box 最新版本号，请检查网络连接。"
        return 1
    fi
    if [[ -n "$cur_ver" && "$cur_ver" == "$ver" ]]; then
        ui_ok "sing-box 已是最新版本 (v${cur_ver})"
        return 0
    fi

    arch=$(uname -m)
    case "$arch" in
        aarch64|arm64) sb_arch="arm64" ;;
        x86_64|amd64)  sb_arch="amd64" ;;
    esac
    [[ -f /etc/alpine-release ]] && libc_suffix="-musl"

    local pkg_name="sing-box-${ver}-linux-${sb_arch}${libc_suffix}"
    local work was_active=0 new_ver=""
    work=$(mktemp -d "$NX_STATE/upgrade.XXXXXX") || return 1
    mkdir -p "$work/new" "$work/old" || { rm -rf -- "$work"; return 1; }

    if ! run_step "下载最新 sing-box v${ver}${libc_suffix} 内核" "
        curl -fsSL https://github.com/SagerNet/sing-box/releases/download/v${ver}/${pkg_name}.tar.gz -o ${work}/sb.tar.gz &&
        tar -xzf ${work}/sb.tar.gz -C ${work} &&
        mv ${work}/${pkg_name}/sing-box ${work}/new/sing-box &&
        chmod +x ${work}/new/sing-box
    "; then
        rm -rf -- "$work"
        return 1
    fi

    new_ver=$("${work}/new/sing-box" version 2>/dev/null | awk '/sing-box version/ {print $3; exit}' || true)
    if [[ -z "$new_ver" ]]; then
        ui_err "新下载的 sing-box 无法运行，已保留原版本。"
        rm -rf -- "$work"
        return 1
    fi
    if [[ -f "$cfg" ]] && ! "${work}/new/sing-box" check -c "$cfg" >/dev/null 2>&1; then
        ui_err "新版 sing-box (v${new_ver}) 与当前配置不兼容，已保留原版本。"
        rm -rf -- "$work"
        return 1
    fi

    ui_service_active nexus-singbox && was_active=1
    cp -a "${NEXUS_BIN}/sing-box" "${work}/old/sing-box" || { rm -rf -- "$work"; return 1; }

    # Stop the running service BEFORE replacing the binary on disk so /proc/<pid>/exe
    # never becomes "(deleted)" and breaks ownership checks on restart or rollback.
    if (( was_active )); then
        if ! service_ctl stop nexus-singbox >/dev/null 2>&1; then
            rm -rf -- "$work"
            ui_err "无法停止运行中的 nexus-singbox 服务，已中止更新并保留原版本。"
            return 1
        fi
    fi

    local swapped=1
    if ! mv -f "${work}/new/sing-box" "${NEXUS_BIN}/sing-box" || ! nx_record "${NEXUS_BIN}/sing-box"; then
        swapped=0
    fi
    if (( swapped )) && (( was_active )); then
        if ! service_ctl start nexus-singbox >/dev/null 2>&1 || ! sleep 1 || ! ui_service_active nexus-singbox || ! nx_check_service nexus-singbox 2>/dev/null; then
            swapped=0
        fi
    fi

    if (( ! swapped )); then
        if (( was_active )) && ui_service_active nexus-singbox; then
            service_ctl stop nexus-singbox >/dev/null 2>&1 || true
        fi
        local restore_ok=1 rollback_ok=1 rb_tmp="${NEXUS_BIN}/sing-box.rollback"
        if ! cp -a "${work}/old/sing-box" "$rb_tmp" || ! mv -f "$rb_tmp" "${NEXUS_BIN}/sing-box" || ! nx_record "${NEXUS_BIN}/sing-box"; then
            rm -f "$rb_tmp"
            restore_ok=0
            rollback_ok=0
        fi
        if (( ! restore_ok )); then
            ui_err "sing-box 更新后启动失败，且旧文件或归属记录回退异常，备份已保留在 ${work}/old。"
            return 1
        fi
        if (( was_active )); then
            if ! service_ctl start nexus-singbox >/dev/null 2>&1 || ! sleep 1 || ! ui_service_active nexus-singbox || ! nx_check_service nexus-singbox 2>/dev/null; then
                rollback_ok=0
            fi
        fi
        rm -rf -- "$work"
        if (( rollback_ok )); then
            ui_err "sing-box 更新后启动失败，已自动回退到原版本。"
        else
            ui_err "sing-box 更新后启动失败，已恢复旧文件但服务未能重启，请检查日志。"
        fi
        return 1
    fi

    rm -rf -- "$work"
    ui_ok "sing-box 已更新: v${cur_ver:-未知} -> v${new_ver}"
}

build_singbox_routing() {
    local j
    j=$(build_singbox_routing_json)
    j="${j#\{}"
    j="${j%\}}"
    printf '  %s\n' "$j"
}

upsert_singbox_inbound() {
    local inbound_json="$1"
    local port="$2"
    local cfg="${NEXUS_DIR}/sing-box/config.json"
    local routing_json tmp_dir tmp
    routing_json=$(build_singbox_routing_json) || return 1
    tmp_dir=$(umask 077 && mktemp -d "${NEXUS_DIR}/sing-box/.tmp.XXXXXX") || return 1
    tmp="${tmp_dir}/config.json"

    if [[ -s "$cfg" ]]; then
        if ! command -v jq >/dev/null 2>&1 || ! jq -e '.inbounds | type == "array"' "$cfg" >/dev/null 2>&1; then
            ui_err "无法解析现有 sing-box 配置，已取消操作以避免覆盖已有节点。"
            rm -rf -- "$tmp_dir"
            return 1
        fi
        if ! (umask 077; jq --argjson inb "$inbound_json" --argjson p "$port" --argjson r "$routing_json" \
            '.inbounds = ((.inbounds // []) | map(select(.listen_port != $p))) + [$inb] | .outbounds = $r.outbounds | .route = $r.route' \
            "$cfg" > "$tmp" 2>/dev/null) || [[ ! -s "$tmp" ]]; then
            ui_err "合并现有 sing-box 配置失败，已保留原有节点配置。"
            rm -rf -- "$tmp_dir"
            return 1
        fi
    else
        local routing_block
        routing_block=$(build_singbox_routing)
        (umask 077; cat > "$tmp" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [
    ${inbound_json}
  ],
${routing_block}
}
EOF
        )
    fi

    chmod 600 "$tmp" || { rm -rf -- "$tmp_dir"; return 1; }
    if ! "${NEXUS_BIN}/sing-box" check -c "$tmp" >/dev/null 2>&1; then
        ui_err "sing-box 配置文件校验失败："
        "${NEXUS_BIN}/sing-box" check -c "$tmp" || true
        rm -rf -- "$tmp_dir"
        return 1
    fi
    ensure_nexus_user
    if ! chown "$NEXUS_USER" "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$cfg"; then
        rm -rf -- "$tmp_dir"
        return 1
    fi
    rmdir "$tmp_dir" 2>/dev/null || rm -rf -- "$tmp_dir"
}

deploy_singbox_service() {
    local port="$1"
    shift
    local protos=("$@")
    [[ ${#protos[@]} -eq 0 ]] && protos=("tcp")
    local cfg="${NEXUS_DIR}/sing-box/config.json"

    if ! "${NEXUS_BIN}/sing-box" check -c "$cfg" >/dev/null 2>&1; then
        ui_err "sing-box 配置文件校验失败："
        "${NEXUS_BIN}/sing-box" check -c "$cfg" || true
        return 1
    fi
    ensure_nexus_user
    chown "$NEXUS_USER" "$cfg" && chmod 600 "$cfg" && nx_record "$cfg" || return 1
    for p in "${protos[@]}"; do
        open_firewall_port "$port" "$p"
    done
    create_service "nexus-singbox" "${NEXUS_BIN}/sing-box run -c ${cfg}" "NexusNode sing-box Service"
}

# Stage a 365-day ECC self-signed cert in stage_dir without touching final_cert_dir.
stage_self_signed_tls() {
    local stage_dir="$1" final_cert_dir="$2" sni="${3:-}" pub_ip="${4:-}"
    nx_available "$final_cert_dir/cert.pem" && nx_available "$final_cert_dir/key.pem" || return 1
    if [[ -z "$sni" ]]; then
        prompt_camouflage_sni sni 0
    fi
    TLS_DOMAIN="$(validate_sni "$sni")" || return 1
    local san="DNS:${TLS_DOMAIN}"
    [[ -n "$pub_ip" && "$pub_ip" != *:* ]] && san="${san},IP:${pub_ip}"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -nodes -days 365 \
        -keyout "${stage_dir}/key.pem" \
        -out "${stage_dir}/cert.pem" \
        -subj "/CN=${TLS_DOMAIN}" \
        -addext "subjectAltName=${san}" >/dev/null 2>&1 || {
        ui_err "生成 365 天 ECC 自签证书失败。"
        return 1
    }
    TLS_CERT_FILE="${final_cert_dir}/cert.pem"
    TLS_KEY_FILE="${final_cert_dir}/key.pem"
    TLS_INSECURE=1
    TLS_CERT_SHA256="$(openssl x509 -in "${stage_dir}/cert.pem" -noout -fingerprint -sha256 2>/dev/null | awk -F= '{print $2}' | tr -d ':\r\n' | tr 'A-F' 'a-f')"
    [[ -n "$TLS_CERT_SHA256" ]] || { ui_err "读取自签证书指纹失败。"; return 1; }
}

_build_singbox_candidate_file() {
    local inbound_json="$1" port="$2" out_file="$3"
    local cfg="${NEXUS_DIR}/sing-box/config.json"
    local routing_json
    routing_json=$(build_singbox_routing_json) || return 1
    if [[ -s "$cfg" ]]; then
        if ! command -v jq >/dev/null 2>&1 || ! jq -e '.inbounds | type == "array"' "$cfg" >/dev/null 2>&1; then
            ui_err "无法解析现有 sing-box 配置，已取消操作以避免覆盖已有节点。"
            return 1
        fi
        if ! (umask 077; jq --argjson inb "$inbound_json" --argjson p "$port" --argjson r "$routing_json" \
            '.inbounds = ((.inbounds // []) | map(select(.listen_port != $p))) + [$inb] | .outbounds = $r.outbounds | .route = $r.route' \
            "$cfg" > "$out_file" 2>/dev/null) || [[ ! -s "$out_file" ]]; then
            ui_err "合并现有 sing-box 配置失败，已保留原有节点配置。"
            return 1
        fi
    else
        local routing_block
        routing_block=$(build_singbox_routing)
        (umask 077; cat > "$out_file" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [
    ${inbound_json}
  ],
${routing_block}
}
EOF
        )
    fi
    chmod 600 "$out_file"
}

# Atomic node commit for sing-box: validates candidate config against staged cert BEFORE touching live files,
# commits certs + config + service + link + hop rules, cleans obsolete protocol resources, and rolls back on failure.
deploy_singbox_transaction() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock deploy_singbox_transaction "$@"; return $?; fi
    local inbound_json="$1" port="$2" mode="$3" link_text="$4" proto_csv="${5:-tcp}"
    local cert_dir="${6:-}" arg7="${7:-}" arg8="${8:-}"
    local staged_src="" cert_domain="" cert_ip="" hop_range=""
    if [[ -n "$arg7" && -d "$arg7" ]]; then
        staged_src="$arg7"
        hop_range="$arg8"
    elif [[ -n "$cert_dir" && -n "$arg7" ]]; then
        cert_domain="$arg7"
        cert_ip="$arg8"
    else
        hop_range="$arg8"
    fi

    local cfg="${NEXUS_DIR}/sing-box/config.json"
    local SOCKS_IGNORE=0 work rc=0
    [[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 && $mode =~ ^[a-z0-9-]+$ ]] || return 1
    if [[ ${9:-0} == 1 ]]; then nx_recheck_auto_port "$port" || return 1; fi
    nx_check_deploy_snapshot "$cfg" "${10:-}" && nx_check_deploy_snapshot "$NX_STATE/hop-$port" "${11:-}" || return 1
    nx_available "$cfg" && nx_plan_node_routes "$cfg" listen_port "$port" "sb-$mode-$port" || return 1
    if [[ -n "$cert_dir" ]]; then
        nx_available "$cert_dir/cert.pem" && nx_available "$cert_dir/key.pem" || return 1
    fi

    # Pre-validate hop range & overlap BEFORE touching any live file!
    if [[ "$mode" == "hy2" && -n "$hop_range" ]]; then
        if [[ ! "$hop_range" =~ ^[1-9][0-9]{0,4}:[1-9][0-9]{0,4}$ ]]; then
            ui_err "无效的端口跳跃范围格式: ${hop_range}"
            return 1
        fi
        local hs="${hop_range%:*}" he="${hop_range#*:}"
        if (( 10#$hs < 1 || 10#$he > 65535 || 10#$hs > 10#$he )); then
            ui_err "端口跳跃范围越界: ${hop_range}"
            return 1
        fi
        nx_check_hop_overlap "$port" "$((10#$hs))" "$((10#$he))" || return 1
    fi

    work=$(umask 077 && mktemp -d "${NEXUS_DIR}/sing-box/.tx.XXXXXX") || return 1

    # Prepare staged cert inside $work/staged_cert
    if [[ -n "$staged_src" && -f "$staged_src/cert.pem" && -f "$staged_src/key.pem" ]]; then
        mkdir -p "$work/staged_cert" || { rm -rf -- "$work"; return 1; }
        cp -a "$staged_src/cert.pem" "$work/staged_cert/cert.pem" &&
            cp -a "$staged_src/key.pem" "$work/staged_cert/key.pem" || { rm -rf -- "$work"; return 1; }
    elif [[ -n "$cert_dir" && -n "$cert_domain" ]]; then
        mkdir -p "$work/staged_cert" || { rm -rf -- "$work"; return 1; }
        local san="DNS:${cert_domain}"
        [[ -n "$cert_ip" && "$cert_ip" != *:* ]] && san="${san},IP:${cert_ip}"
        if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -nodes -days 365 \
            -keyout "$work/staged_cert/key.pem" \
            -out "$work/staged_cert/cert.pem" \
            -subj "/CN=${cert_domain}" \
            -addext "subjectAltName=${san}" >/dev/null 2>&1; then
            rm -rf -- "$work"
            return 1
        fi
    fi

    # Build & validate candidate config WITHOUT touching live config or live certs!
    if ! _build_singbox_candidate_file "$inbound_json" "$port" "$work/cand_config.json"; then
        rm -rf -- "$work"
        return 1
    fi
    cp -a "$work/cand_config.json" "$work/check_config.json" || { rm -rf -- "$work"; return 1; }
    if [[ -n "$cert_dir" && -f "$work/staged_cert/cert.pem" ]] && command -v jq >/dev/null 2>&1; then
        jq --arg fc "$cert_dir/cert.pem" --arg fk "$cert_dir/key.pem" \
           --arg sc "$work/staged_cert/cert.pem" --arg sk "$work/staged_cert/key.pem" \
           'walk(if type == "string" then (if . == $fc then $sc elif . == $fk then $sk else . end) else . end)' \
           "$work/cand_config.json" > "$work/check_config.json" 2>/dev/null || { rm -rf -- "$work"; return 1; }
    fi
    if ! "${NEXUS_BIN}/sing-box" check -c "$work/check_config.json" >/dev/null 2>&1; then
        ui_err "sing-box 配置文件校验失败："
        "${NEXUS_BIN}/sing-box" check -c "$work/check_config.json" || true
        rm -rf -- "$work"
        return 1
    fi

    ensure_nexus_user
    nx_commit_node "$work" singbox "$port" "$mode" "$link_text" "$proto_csv" "$cert_dir" "$hop_range" || rc=$?
    if (( rc != 2 )); then rm -rf -- "$work"; else nx_keep_recovery "$work"; fi
    (( rc == 0 )) || return "$rc"

    local port_cert_dir="${NEXUS_DIR}/sing-box/certs/${port}"
    if [[ -z "$cert_dir" && -d "$port_cert_dir" ]]; then
        local cf
        for cf in "$port_cert_dir"/{cert,key}.pem; do
            if [[ -e "$cf" || -L "$cf" ]] && ! grep -Fq "$cf" "$cfg" 2>/dev/null; then
                nx_remove "$cf" 2>/dev/null || true
            fi
        done
        nx_trim "$port_cert_dir" 2>/dev/null || true
    fi
    return 0
}

build_mixed_inbound_json() {
    local tag="$1" port="$2" username="$3" password="$4"
    [[ -n "$tag" && "$port" =~ ^[1-9][0-9]{0,4}$ && -n "$username" && -n "$password" ]] || return 1
    jq -n --arg tag "$tag" --argjson port "$((10#$port))" --arg u "$username" --arg p "$password" \
        '{type:"mixed",tag:$tag,listen:"::",listen_port:$port,users:[{username:$u,password:$p}]}'
}

# Removing the last inbound may have trimmed both directories in this session.
nx_prepare_singbox_deploy() {
    nx_guard_service nexus-singbox new && nx_available "$NEXUS_DIR/sing-box/config.json" &&
        nx_directory "$NEXUS_DIR/sing-box" && nx_directory "$NEXUS_DIR/sing-box/certs" &&
        ensure_singbox_binary
}

# Usage: deploy_singbox_node [reality|hy2|tuic|anytls|ss2022|mixed] [port] [hop_range] [sni]
deploy_singbox_node() (
    # Scope signal/EOF handling to this deployment, never the parent menu.
    local stage_cert="" NX_INPUT_EOF_STATUS=1
    trap 'if [[ -n $stage_cert ]]; then rm -rf -- "$stage_cert"; fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    local mode="${1:-hy2}"
    local port="${2:-}"
    local hop_range="${3:-}"
    local sni="${4:-}"

    local auto_port=0 def_port='' deploy_snapshot='' hop_snapshot='' policy=${5:-replace}
    nx_with_lock nx_prepare_singbox_deploy || return 1

    local pub_ip url_ip
    pub_ip=$(get_public_ip)
    if [[ -z "$pub_ip" ]]; then
        ui_err "无法获取服务器公网 IP。"
        return 1
    fi
    url_ip=$(format_ip_for_url "$pub_ip")

    if [[ -z "$port" ]]; then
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

    if [[ -n $def_port && $port == "$def_port" ]]; then
        auto_port=1
    else
        nx_confirm_port "$NEXUS_DIR/sing-box/config.json" listen_port "$port" "$mode" "$policy" || return 1
    fi
    hop_snapshot=$(nx_deploy_snapshot "$NX_STATE/hop-$port") || { ui_err "端口 $port 的跳跃记录异常，已取消部署。"; return 1; }
    local cert_dir="${NEXUS_DIR}/sing-box/certs/${port}"
    local tx_cert_dir="" proto_csv="tcp" eff_hop=""
    local tag="sb-${mode}-${port}"
    local inbound_json="" share_link="" title="" extra=""

    case "$mode" in
        reality)
            if [[ -z "$sni" ]]; then
                prompt_camouflage_sni sni 1
            else
                sni="$(validate_sni "$sni")" || return 1
                if ! is_allowed_reality_sni "$sni"; then
                    ui_err "手动指定的域名不符合 Reality 伪装规范（禁止 Apple/CDN/动态域名）: ${sni}"
                    return 1
                fi
            fi

            local uuid short_id key_pair priv_key pub_key
            uuid=$(cat /proc/sys/kernel/random/uuid)
            short_id=$(openssl rand -hex 4)
            key_pair=$("${NEXUS_BIN}/sing-box" generate reality-keypair 2>/dev/null) || {
                ui_err "生成 sing-box Reality 密钥对失败。"
                return 1
            }
            priv_key=$(echo "$key_pair" | awk -F': ' '/PrivateKey/ {print $2}' | tr -d ' "\r\n')
            pub_key=$(echo "$key_pair" | awk -F': ' '/PublicKey/ {print $2}' | tr -d ' "\r\n')
            if [[ -z "$priv_key" || -z "$pub_key" ]]; then
                ui_err "解析 sing-box Reality 密钥失败。"
                return 1
            fi

            inbound_json=$(cat <<EOF
{
  "type": "vless",
  "tag": "${tag}",
  "listen": "::",
  "listen_port": ${port},
  "users": [
    { "name": "nexus", "uuid": "${uuid}", "flow": "xtls-rprx-vision" }
  ],
  "tls": {
    "enabled": true,
    "server_name": "${sni}",
    "reality": {
      "enabled": true,
      "handshake": { "server": "${sni}", "server_port": 443 },
      "private_key": "${priv_key}",
      "short_id": [ "${short_id}" ]
    }
  }
}
EOF
)
            proto_csv="tcp"
            title="sing-box VLESS-TCP+Reality (Vision)"
            extra="SNI: ${sni} | ShortID: ${short_id}"
            share_link="vless://${uuid}@${url_ip}:${port}?encryption=none&security=reality&sni=${sni}&fp=chrome&pbk=${pub_key}&sid=${short_id}&type=tcp&flow=xtls-rprx-vision#Nexus-SB-Reality-${pub_ip}"
            ;;
        hy2)
            local hop_default=30000:40000 backend start end
            if [[ $hop_snapshot != absent ]]; then
                read -r backend start end < "$NX_STATE/hop-$port" &&
                    [[ $backend =~ ^(nft|iptables)$ && $start =~ ^[1-9][0-9]{0,4}$ && $end =~ ^[1-9][0-9]{0,4}$ ]] || {
                    ui_err "无法读取端口 $port 的原跳跃范围。"; return 1
                }
                hop_default="$start:$end"
                if [[ -z $hop_range ]]; then
                    hop_range=$hop_default
                    ui_info "当前端口跳跃范围 $hop_default，未指定新范围时保留。"
                elif [[ $hop_range != "$hop_default" ]]; then
                    ui_info "端口跳跃设置将从 $hop_default 改为 $hop_range。"
                fi
            elif [[ $NON_INTERACTIVE != true ]]; then
                if [[ -n $deploy_snapshot && $deploy_snapshot != absent ]] &&
                   jq -e --argjson p "$port" 'any(.inbounds[]; .listen_port == $p and .type == "hysteria2")' "$NEXUS_DIR/sing-box/config.json" >/dev/null; then
                    hop_default=off
                elif ! nx_check_hop_overlap "$port" 30000 40000 >/dev/null; then
                    hop_default=off
                    ui_info '默认跳跃范围已被其他节点使用，本次默认关闭，可另填不重叠的范围。'
                fi
            fi
            stage_cert=$(umask 077 && mktemp -d "${NX_STATE}/sbcert.XXXXXX") || return 1
            stage_self_signed_tls "$stage_cert" "$cert_dir" "$sni" "$pub_ip" || return 1
            tx_cert_dir="$cert_dir"

            local use_obfs="N" obfs_block="" obfs_query="" obfs_info="关闭"
            if [[ "$NON_INTERACTIVE" != "true" ]]; then
                ui_ask "是否开启 Salamander 混淆 (仅在 UDP 被限速时开启, y/N)" "N" use_obfs
                while true; do
                    ui_ask 'UDP 端口跳跃 (起始:结束，off 关闭)' "$hop_default" hop_range
                    case ${hop_range,,} in off|none|disable|0) break ;; esac
                    if [[ $hop_range =~ ^([1-9][0-9]{0,4}):([1-9][0-9]{0,4})$ ]] &&
                       (( BASH_REMATCH[1] <= BASH_REMATCH[2] && BASH_REMATCH[2] <= 65535 )); then
                        if nx_check_hop_overlap "$port" "${hop_range%:*}" "${hop_range#*:}"; then break; fi
                    else
                        ui_warn '请输入有效端口范围，如 30000:40000，或输入 off。'
                    fi
                done
            fi
            case "${hop_range,,}" in
                off|none|disable|0) eff_hop="" ;;
                "") eff_hop="" ;;
                *) eff_hop="$hop_range" ;;
            esac

            local password
            password=$(openssl rand -hex 12)
            if [[ "$use_obfs" =~ ^[Yy]$ ]]; then
                local obfs_pass
                obfs_pass=$(openssl rand -hex 8)
                obfs_block="  \"obfs\": { \"type\": \"salamander\", \"password\": \"${obfs_pass}\" },"
                obfs_query="&obfs=salamander&obfs-password=${obfs_pass}"
                obfs_info="salamander"
            fi

            inbound_json=$(cat <<EOF
{
  "type": "hysteria2",
  "tag": "${tag}",
  "listen": "::",
  "listen_port": ${port},
  "users": [ { "name": "nexus", "password": "${password}" } ],
${obfs_block}
  "tls": {
    "enabled": true,
    "alpn": [ "h3" ],
    "certificate_path": "${TLS_CERT_FILE}",
    "key_path": "${TLS_KEY_FILE}"
  }
}
EOF
)
            proto_csv="udp"
            local mport_query="" mport_extra=""
            if [[ -n "$eff_hop" ]]; then
                local mport_str="${eff_hop/:/-}"
                mport_query="&mport=${mport_str}"
                mport_extra=" | 跳跃: ${mport_str}"
            fi
            title="sing-box Hysteria 2"
            extra="SNI: ${TLS_DOMAIN} | 混淆: ${obfs_info}${mport_extra}"
            share_link="hysteria2://${password}@${url_ip}:${port}/?sni=${TLS_DOMAIN}&insecure=1&pinSHA256=${TLS_CERT_SHA256}${obfs_query}${mport_query}#Nexus-Hy2-${pub_ip}"
            ;;
        tuic)
            stage_cert=$(umask 077 && mktemp -d "${NX_STATE}/sbcert.XXXXXX") || return 1
            stage_self_signed_tls "$stage_cert" "$cert_dir" "$sni" "$pub_ip" || return 1
            tx_cert_dir="$cert_dir"
            local uuid password
            uuid=$(cat /proc/sys/kernel/random/uuid)
            password=$(openssl rand -hex 12)

            inbound_json=$(cat <<EOF
{
  "type": "tuic",
  "tag": "${tag}",
  "listen": "::",
  "listen_port": ${port},
  "users": [ { "name": "nexus", "uuid": "${uuid}", "password": "${password}" } ],
  "congestion_control": "bbr",
  "auth_timeout": "3s",
  "zero_rtt_handshake": false,
  "heartbeat": "10s",
  "tls": {
    "enabled": true,
    "alpn": [ "h3" ],
    "certificate_path": "${TLS_CERT_FILE}",
    "key_path": "${TLS_KEY_FILE}"
  }
}
EOF
)
            proto_csv="udp"
            title="sing-box TUIC v5"
            extra="SNI: ${TLS_DOMAIN} | CC: bbr"
            share_link="tuic://${uuid}:${password}@${url_ip}:${port}?congestion_control=bbr&alpn=h3&sni=${TLS_DOMAIN}&allow_insecure=1#Nexus-TUIC-${pub_ip}"
            ;;
        anytls)
            stage_cert=$(umask 077 && mktemp -d "${NX_STATE}/sbcert.XXXXXX") || return 1
            stage_self_signed_tls "$stage_cert" "$cert_dir" "$sni" "$pub_ip" || return 1
            tx_cert_dir="$cert_dir"
            local password
            password=$(openssl rand -hex 12)

            inbound_json=$(cat <<EOF
{
  "type": "anytls",
  "tag": "${tag}",
  "listen": "::",
  "listen_port": ${port},
  "users": [ { "name": "nexus", "password": "${password}" } ],
  "tls": {
    "enabled": true,
    "certificate_path": "${TLS_CERT_FILE}",
    "key_path": "${TLS_KEY_FILE}"
  }
}
EOF
)
            proto_csv="tcp"
            title="sing-box AnyTLS"
            extra="SNI: ${TLS_DOMAIN}"
            share_link="anytls://${password}@${url_ip}:${port}/?sni=${TLS_DOMAIN}&insecure=1#Nexus-AnyTLS-${pub_ip}"
            ;;
        ss2022)
            local method="2022-blake3-aes-128-gcm" password creds_b64
            password=$(openssl rand -base64 16)

            inbound_json=$(cat <<EOF
{
  "type": "shadowsocks",
  "tag": "${tag}",
  "listen": "::",
  "listen_port": ${port},
  "method": "${method}",
  "password": "${password}"
}
EOF
)
            proto_csv="tcp,udp"
            creds_b64=$(base64_encode_oneline "${method}:${password}")
            title="sing-box Shadowsocks-2022"
            extra="加密: ${method}"
            share_link="ss://${creds_b64}@${url_ip}:${port}#Nexus-SS2022-${pub_ip}"
            ;;
        mixed)
            local username password enc_u enc_p
            username="nexus_$(openssl rand -hex 3)"
            password=$(openssl rand -hex 8)
            if [[ "$NON_INTERACTIVE" != "true" ]]; then
                ui_ask "SOCKS5/HTTP 用户名" "$username" username "随机"
                ui_ask "SOCKS5/HTTP 密码" "$password" password "随机"
            fi

            inbound_json=$(build_mixed_inbound_json "$tag" "$port" "$username" "$password") || return 1
            proto_csv="tcp"
            enc_u=$(nx_url_encode "$username")
            enc_p=$(nx_url_encode "$password")
            title="sing-box SOCKS5 / HTTP"
            extra="账号: ${username} | 密码: ${password}"
            share_link="socks://${enc_u}:${enc_p}@${url_ip}:${port}#Nexus-Mixed-${pub_ip}"
            ;;
        *)
            ui_err "未知 sing-box 协议模式: ${mode}"
            return 1
            ;;
    esac

    # Finish the short locked commit or rollback before accepting cancellation.
    trap ':' INT TERM HUP
    local tx_rc=0
    nx_with_lock deploy_singbox_transaction "$inbound_json" "$port" "$mode" "$share_link" "$proto_csv" "$tx_cert_dir" "$stage_cert" "$eff_hop" "$auto_port" "$deploy_snapshot" "$hop_snapshot" || tx_rc=$?
    (( tx_rc == 0 )) || return "$tx_rc"
    ui_node_card "$title" "$pub_ip" "$port" "$extra" "$share_link"
)
