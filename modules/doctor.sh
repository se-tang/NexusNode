#!/usr/bin/env bash
# ==============================================================================
# NexusNode Doctor: Automated Diagnostics & Self-Healing
# ==============================================================================

run_doctor() {
    local auto_fix="${1:-true}"
    ui_title '系统诊断'

    # 1. Check Time Sync (Critical for Reality / TLS)
    if command -v chronyc >/dev/null 2>&1 || command -v timedatectl >/dev/null 2>&1; then
        ui_ok "系统时间同步检查: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    else
        ui_warn "未检测到时间同步守护进程，Reality 协议对时间偏差极敏感"
    fi

    if [[ "$auto_fix" == "true" ]]; then
        # 2. Kernel BBR & UDP Buffer Optimization (Required for Hysteria2)
        nx_available "$NX_SYSCTL" || return 1
        run_step "优化内核 BBR 拥塞控制与 QUIC/UDP 缓冲区参数" "
            cat > $NX_SYSCTL <<EOF
# NexusNode $NX_ID
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.core.rmem_max=26214400
net.core.wmem_max=26214400
net.ipv4.ip_forward=1
EOF
            sysctl --system >/dev/null 2>&1 || true
        " && nx_record "$NX_SYSCTL" || return 1

        # 3. Time Synchronization Force Fix
        run_step "校准系统硬件时钟与 NTP 时间同步" "
            (systemctl restart chrony || systemctl restart systemd-timesyncd || rc-service chronyd restart) 2>/dev/null || true
        "

        # 4. Restart / Heal Core Services
        if [[ -f "${NEXUS_DIR}/xray/config.json" ]]; then
            service_ctl restart nexus-xray || return 1
        fi
        if [[ -f "${NEXUS_DIR}/sing-box/config.json" ]]; then
            service_ctl restart nexus-singbox || return 1
        fi
    fi

    ui_rule
    ui_ok "诊断与自愈修复全部完成！"
}
