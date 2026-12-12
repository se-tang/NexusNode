#!/usr/bin/env bash
# ==============================================================================
# NexusNode Lightweight WARP Socks5 Split-Routing Engine
# ==============================================================================

sync_warp_routing() {
    local mode="${1:-auto}" # enable | disable | auto
    WARP_OVERRIDE="$mode" apply_all_routing
}

install_warp_outbound() {
    local f
    nx_guard_service nexus-warp new || return 1
    for f in "$NEXUS_BIN"/{wgcf,wireproxy} "$NEXUS_DIR/warp"/{wireproxy.conf,wgcf-account.toml,wgcf-profile.conf}; do
        nx_available "$f" || return 1
    done
    local arch
    arch=$(uname -m)
    local wp_arch="amd64"
    [[ "$arch" == "aarch64" ]] && wp_arch="arm64"

    run_step "下载 wgcf 与 wireproxy 轻量级 WARP 组件" "
        curl -fsSL https://github.com/ViRb3/wgcf/releases/download/v2.2.22/wgcf_2.2.22_linux_${wp_arch} -o ${NEXUS_BIN}/wgcf &&
        chmod +x ${NEXUS_BIN}/wgcf &&
        curl -fsSL https://github.com/pufferffish/wireproxy/releases/download/v1.0.9/wireproxy_linux_${wp_arch}.tar.gz -o ${NX_STATE}/wp.tar.gz &&
        tar -xzf ${NX_STATE}/wp.tar.gz -C ${NEXUS_BIN} wireproxy &&
        chmod +x ${NEXUS_BIN}/wireproxy &&
        rm -f ${NX_STATE}/wp.tar.gz
    " || return 1

    nx_record "$NEXUS_BIN/wgcf" && nx_record "$NEXUS_BIN/wireproxy" || return 1
    if [[ ! -f "${NEXUS_DIR}/warp/wgcf-profile.conf" ]]; then
        run_step "向 Cloudflare 注册免费 WARP 密钥对" "
            cd ${NEXUS_DIR}/warp &&
            rm -f wgcf-account.toml wgcf-profile.conf &&
            ${NEXUS_BIN}/wgcf register --accept-tos &&
            ${NEXUS_BIN}/wgcf generate
        " || return 1
    fi

    cat > "${NEXUS_DIR}/warp/wireproxy.conf" <<EOF
WGConfig = ${NEXUS_DIR}/warp/wgcf-profile.conf

[Socks5]
BindAddress = 127.0.0.1:40000
EOF

    ensure_nexus_user
    for f in "$NEXUS_DIR/warp"/{wireproxy.conf,wgcf-account.toml,wgcf-profile.conf}; do
        chown "$NEXUS_USER" "$f" && chmod 600 "$f" && nx_record "$f" || return 1
    done
    create_service "nexus-warp" "${NEXUS_BIN}/wireproxy -c ${NEXUS_DIR}/warp/wireproxy.conf" "NexusNode Cloudflare WARP Local Outbound" || return 1
    if ! sync_warp_routing "enable"; then
        ui_err "WARP 出口已启动，但部分节点路由同步失败，请检查日志。"
        return 1
    fi
    ui_ok "WARP 本地分流出口已就绪 (127.0.0.1:40000)"
}

disable_warp_outbound() {
    service_ctl stop "nexus-warp" || return 1
    if ! sync_warp_routing "disable"; then
        ui_err "WARP 服务已停用，但部分节点路由回退失败，请检查日志。"
        return 1
    fi
    ui_ok "已停用 WARP 分流服务"
}

is_warp_active() {
    ss -tlpn 2>/dev/null | grep -q '127.0.0.1:40000'
}
