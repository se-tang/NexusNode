#!/usr/bin/env bash
# Diagnostics do not change networking. Repair is an explicit action.
run_doctor() {
    local fix=${1:-false} core svc failed=0
    ui_title '系统诊断'
    ui_info "系统时间  $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    if [[ $fix == true ]]; then
        nx_reconcile_legacy 2>/dev/null || true
        if (systemctl restart chrony || systemctl restart systemd-timesyncd || rc-service chronyd restart) >/dev/null 2>&1; then
            ui_ok '已重启时间同步服务'
        else
            ui_warn '未能重启时间同步服务'; failed=1
        fi
    fi
    for core in xray sing-box; do
        [[ -f $NEXUS_DIR/$core/config.json ]] || continue
        svc=nexus-${core/-/}
        if [[ $fix == true ]]; then
            if ! service_ctl restart "$svc"; then
                ui_warn "$core 重启失败"; failed=1; continue
            fi
            sleep 1
        fi
        if ui_service_active "$svc"; then ui_ok "$core 运行中"
        else ui_warn "$core 未运行"; failed=1; fi
    done
    if declare -F ts_doctor >/dev/null; then ts_doctor "$fix" || failed=1; fi
    ui_rule
    nx_tune_status
    return "$failed"
}
