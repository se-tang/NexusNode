#!/usr/bin/env bash
# ==============================================================================
# NexusNode Lightweight WARP Socks5 Split-Routing Engine
# ==============================================================================

sync_warp_routing() {
    local mode="${1:-auto}" # enable | disable | auto
    WARP_OVERRIDE="$mode" apply_all_routing
}

install_warp_outbound() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock install_warp_outbound "$@"; return $?; fi
    local f
    nx_guard_service nexus-warp new || return 1
    for f in "$NEXUS_BIN"/{wgcf,wireproxy} "$NEXUS_DIR/warp"/{wireproxy.conf,wgcf-account.toml,wgcf-profile.conf}; do
        nx_available "$f" || return 1
    done
    local arch
    arch=$(uname -m)
    local wp_arch="amd64"
    [[ "$arch" == "aarch64" ]] && wp_arch="arm64"

    local work
    work=$(mktemp -d "$NX_STATE/download.XXXXXX") || return 1
    mkdir -p "$work/new" || { rm -rf -- "$work"; return 1; }
    if ! run_step "下载 wgcf 与 wireproxy 轻量级 WARP 组件" "
        curl -fsSL https://github.com/ViRb3/wgcf/releases/download/v2.2.22/wgcf_2.2.22_linux_${wp_arch} -o ${work}/new/wgcf &&
        chmod +x ${work}/new/wgcf &&
        curl -fsSL https://github.com/pufferffish/wireproxy/releases/download/v1.0.9/wireproxy_linux_${wp_arch}.tar.gz -o ${work}/wp.tar.gz &&
        tar -xzf ${work}/wp.tar.gz -C ${work}/new wireproxy &&
        chmod +x ${work}/new/wireproxy
    "; then
        rm -rf -- "$work"
        return 1
    fi
    if [[ ! -x "${work}/new/wgcf" || ! -x "${work}/new/wireproxy" ]]; then
        rm -rf -- "$work"
        ui_err "WARP 组件下载不完整，已中止安装。"
        return 1
    fi
    if ! mv -f "${work}/new/wgcf" "${NEXUS_BIN}/wgcf" || ! nx_record "$NEXUS_BIN/wgcf" ||
       ! mv -f "${work}/new/wireproxy" "${NEXUS_BIN}/wireproxy" || ! nx_record "$NEXUS_BIN/wireproxy"; then
        rm -rf -- "$work"
        return 1
    fi
    rm -rf -- "$work"

    ensure_nexus_user
    if [[ ! -f "${NEXUS_DIR}/warp/wgcf-account.toml" ]]; then
        run_step "向 Cloudflare 注册免费 WARP 密钥对" "
            cd ${NEXUS_DIR}/warp &&
            ${NEXUS_BIN}/wgcf register --accept-tos
        " || return 1
        chown "$NEXUS_USER" "${NEXUS_DIR}/warp/wgcf-account.toml" &&
            chmod 600 "${NEXUS_DIR}/warp/wgcf-account.toml" &&
            nx_record "${NEXUS_DIR}/warp/wgcf-account.toml" || return 1
    fi
    if [[ ! -f "${NEXUS_DIR}/warp/wgcf-profile.conf" ]]; then
        run_step "生成 WARP WireGuard 配置文件" "
            cd ${NEXUS_DIR}/warp &&
            ${NEXUS_BIN}/wgcf generate
        " || return 1
        chown "$NEXUS_USER" "${NEXUS_DIR}/warp/wgcf-profile.conf" &&
            chmod 600 "${NEXUS_DIR}/warp/wgcf-profile.conf" &&
            nx_record "${NEXUS_DIR}/warp/wgcf-profile.conf" || return 1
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
        service_ctl stop "nexus-warp" >/dev/null 2>&1 || true
        if [[ "$INIT_SYSTEM" == "systemd" ]]; then
            systemctl disable "nexus-warp.service" >/dev/null 2>&1 || true
        elif [[ -d "$NX_RUN/openrc" ]]; then
            rc-update del "nexus-warp" default >/dev/null 2>&1 || true
        fi
        ui_err "节点路由同步失败，已停用 WARP 出口服务（账户与配置已保留以便重试）。"
        return 1
    fi
    ui_ok "WARP 本地分流出口已就绪 (127.0.0.1:40000)"
}

disable_warp_outbound() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock disable_warp_outbound "$@"; return $?; fi
    nx_guard_service nexus-warp || return 1
    # Switch routing away from WARP FIRST so a routing failure never leaves WARP stopped while configs still use warp-out
    if ! sync_warp_routing "disable"; then
        ui_err "节点路由回退失败，已保持 WARP 服务原状态未停用。"
        return 1
    fi
    if ! service_ctl stop "nexus-warp" || ui_service_active "nexus-warp"; then
        sync_warp_routing "enable" >/dev/null 2>&1 || true
        ui_err "停用 WARP 服务失败，已恢复原路由配置。"
        return 1
    fi
    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        local en_state=""
        en_state=$(systemctl is-enabled "nexus-warp.service" 2>/dev/null || true)
        if [[ "$en_state" == "enabled" || -e "$NX_SYSTEMD/nexus-warp.service" ]]; then
            if ! systemctl disable "nexus-warp.service" >/dev/null 2>&1; then
                ui_err "WARP 服务已停止，但关闭 systemd 开机自启失败，请手动检查。"
                return 1
            fi
            en_state=$(systemctl is-enabled "nexus-warp.service" 2>/dev/null || true)
            if [[ "$en_state" == "enabled" ]]; then
                ui_err "WARP 服务已停止，但开机自启仍处于启用状态，请手动检查。"
                return 1
            fi
        fi
    elif [[ -d "$NX_RUN/openrc" ]]; then
        if [[ -L /etc/runlevels/default/nexus-warp || -e /etc/runlevels/default/nexus-warp ]]; then
            if ! rc-update del "nexus-warp" default >/dev/null 2>&1 || [[ -e /etc/runlevels/default/nexus-warp || -L /etc/runlevels/default/nexus-warp ]]; then
                ui_err "WARP 服务已停止，但移除 OpenRC 开机自启失败，请手动检查。"
                return 1
            fi
        fi
    fi
    ui_ok "已停用 WARP 分流服务并关闭开机自启"
}

is_warp_active() {
    nx_check_service nexus-warp >/dev/null 2>&1 && ui_service_active nexus-warp
}
