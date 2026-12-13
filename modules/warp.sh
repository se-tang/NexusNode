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
    local f was_enabled=0 rc=0
    nx_guard_service nexus-warp new || return 1
    # A running WARP is never replaced or restarted. Re-enabling only re-syncs node routes.
    if is_warp_active; then
        sync_warp_routing "enable" || rc=$?
        if (( rc )); then
            ui_err "节点路由同步失败，WARP 出口服务保持原状态运行。"
            return "$rc"
        fi
        ui_ok "WARP 本地分流出口已就绪 (127.0.0.1:40000)"
        return 0
    fi
    if [[ $INIT_SYSTEM == systemd && -f $NX_SYSTEMD/nexus-warp.service ]]; then
        [[ $(systemctl is-enabled nexus-warp.service 2>/dev/null) == enabled ]] && was_enabled=1
    elif [[ -L /etc/runlevels/default/nexus-warp ]]; then
        was_enabled=1
    fi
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

    cat > "${NEXUS_DIR}/warp/wireproxy.conf" <<EOF || return 1
WGConfig = ${NEXUS_DIR}/warp/wgcf-profile.conf

[Socks5]
BindAddress = 127.0.0.1:40000
EOF

    ensure_nexus_user
    for f in "$NEXUS_DIR/warp"/{wireproxy.conf,wgcf-account.toml,wgcf-profile.conf}; do
        chown "$NEXUS_USER" "$f" && chmod 600 "$f" && nx_record "$f" || return 1
    done
    if ! create_service "nexus-warp" "${NEXUS_BIN}/wireproxy -c ${NEXUS_DIR}/warp/wireproxy.conf" "NexusNode Cloudflare WARP Local Outbound"; then
        if ! _nx_warp_stand_down "$was_enabled"; then
            ui_err "WARP 出口服务启动失败，且未能恢复原有启停状态，请检查 nexus-warp 服务。"
            return 2
        fi
        ui_err "WARP 出口服务启动失败，已恢复原有启停状态（账户与配置已保留以便重试）。"
        return 1
    fi
    sync_warp_routing "enable" || rc=$?
    if (( rc )); then
        # An incomplete rollback can leave a config that still routes to WARP: keep WARP up for it.
        if (( rc == 2 )) && _nx_routing_uses_warp; then
            ui_err "节点路由回退未完成，仍有节点配置使用 WARP，已保持 WARP 出口运行，请检查节点出口设置。"
            return 2
        fi
        if ! _nx_warp_stand_down "$was_enabled"; then
            ui_err "节点路由同步失败，且未能停用本次启动的 WARP 出口服务，请检查 nexus-warp 服务。"
            return 2
        fi
        if (( rc == 2 )); then
            ui_err "节点路由回退未完成，已停用本次启动的 WARP 出口服务，请检查节点出口设置。"
            return 2
        fi
        ui_err "节点路由同步失败，已停用本次启动的 WARP 出口服务（账户与配置已保留以便重试）。"
        return 1
    fi
    ui_ok "WARP 本地分流出口已就绪 (127.0.0.1:40000)"
}

# WARP was not running before this attempt: stop it again and keep the original autostart.
# Every step is verified; a failure is reported so the caller never claims a clean undo.
_nx_warp_stand_down() {
    local was_enabled=${1:-0} unit="$NX_OPENRC/nexus-warp" failed=0
    [[ $INIT_SYSTEM != systemd ]] || unit="$NX_SYSTEMD/nexus-warp.service"
    # Nothing was registered, so nothing was started.
    [[ -e $unit || -L $unit ]] || return 0
    # A systemd restart job can be pending even when is-active is false.
    if [[ $INIT_SYSTEM == systemd ]] || ui_service_active nexus-warp; then
        service_ctl stop nexus-warp >/dev/null 2>&1 || failed=1
    fi
    ui_service_active nexus-warp && failed=1
    if [[ $INIT_SYSTEM != systemd ]]; then nx_clear_crashed_service nexus-warp || failed=1; fi
    (( was_enabled )) && return "$failed"
    if [[ $INIT_SYSTEM == systemd ]]; then
        systemctl disable nexus-warp.service >/dev/null 2>&1 || failed=1
        [[ $(systemctl is-enabled nexus-warp.service 2>/dev/null) != enabled ]] || failed=1
    elif [[ -d $NX_RUN/openrc ]]; then
        if [[ -e /etc/runlevels/default/nexus-warp || -L /etc/runlevels/default/nexus-warp ]]; then
            rc-update del nexus-warp default >/dev/null 2>&1 || failed=1
        fi
        [[ ! -e /etc/runlevels/default/nexus-warp && ! -L /etc/runlevels/default/nexus-warp ]] || failed=1
    fi
    return "$failed"
}

# True when any owned core config currently routes through the WARP outbound.
_nx_routing_uses_warp() {
    local cfg
    for cfg in "$NEXUS_DIR/xray/config.json" "$NEXUS_DIR/sing-box/config.json"; do
        [[ -f $cfg ]] || continue
        jq -e 'any(.outbounds[]?; .tag == "warp-out")' "$cfg" >/dev/null 2>&1 && return 0
    done
    return 1
}

disable_warp_outbound() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock disable_warp_outbound "$@"; return $?; fi
    local had_warp=0 rc=0
    nx_guard_service nexus-warp || return 1
    # Remember the original routing: a failed stop must restore it, never invent warp-out.
    _nx_routing_uses_warp && had_warp=1
    # Switch routing away from WARP FIRST so a routing failure never leaves WARP stopped while configs still use warp-out
    sync_warp_routing "disable" || rc=$?
    if (( rc )); then
        ui_err "节点路由回退失败，已保持 WARP 服务原状态未停用。"
        return "$rc"
    fi
    if ! service_ctl stop "nexus-warp" || ui_service_active "nexus-warp"; then
        if ! ui_service_active "nexus-warp"; then
            # WARP is down anyway: routing to it would break the split domains.
            ui_err "停用 WARP 服务时出错，服务已不在运行，节点路由保持不经过 WARP。"
            return 1
        fi
        if (( ! had_warp )); then
            ui_err "停用 WARP 服务失败，节点路由原本未经过 WARP，已保持原样。"
            return 1
        fi
        if sync_warp_routing "enable" >/dev/null 2>&1; then
            ui_err "停用 WARP 服务失败，已恢复原路由配置。"
            return 1
        fi
        ui_err "停用 WARP 服务失败，且恢复原路由配置失败，请检查节点出口设置。"
        return 2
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
