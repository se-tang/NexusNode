#!/usr/bin/env bash
# ==============================================================================
# NexusNode v2.0 - Main CLI & TUI Entrypoint
# Supports both Non-Interactive CLI (`nexus add ...`) & Clean Dual-Layer TUI
# ==============================================================================

set -o pipefail

SOURCE_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || realpath "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
[[ ! -d "${SCRIPT_DIR}/lib" && -d "/opt/NexusNode/managed/lib" ]] && SCRIPT_DIR="/opt/NexusNode/managed"
source "${SCRIPT_DIR}/lib/ui.sh"
source "${SCRIPT_DIR}/lib/ownership.sh"
source "${SCRIPT_DIR}/lib/env.sh"
source "${SCRIPT_DIR}/lib/cleanup.sh"
source "${SCRIPT_DIR}/lib/net.sh"
source "${SCRIPT_DIR}/modules/warp.sh"
source "${SCRIPT_DIR}/modules/socks_out.sh"
source "${SCRIPT_DIR}/modules/doctor.sh"
source "${SCRIPT_DIR}/modules/tune.sh"
source "${SCRIPT_DIR}/core/xray.sh"
source "${SCRIPT_DIR}/core/singbox.sh"

source "${SCRIPT_DIR}/lib/update.sh"

if [[ ${1:-} == --panel-probe ]]; then
    declare -F pu_start pu_menu pu_line >/dev/null || exit 1
    printf '%s %s %s %s\n' "$PU_PROJECT" "$PANEL_VERSION" "$PANEL_REV" "$PANEL_KEY"
    exit 0
fi

export NON_INTERACTIVE="false"

show_all_links() {
    ui_title '节点链接'
    if ls "${NEXUS_DIR}/links/"*.txt >/dev/null 2>&1; then
        for f in "${NEXUS_DIR}/links/"*.txt; do
            printf "${C_GREEN}• (%s):${C_RESET}\n%s\n\n" "$(basename "$f" .txt)" "$(cat "$f")"
        done
    else
        ui_warn "当前尚未部署任何节点。"
    fi
    ui_rule
}

show_service_logs() {
    ui_title '服务状态与日志'
    local svc
    for svc in nexus-xray nexus-singbox nexus-warp; do
        if ui_service_active "$svc"; then
            ui_ok "${svc}: 运行中"
        else
            ui_warn "${svc}: 未运行"
        fi
    done
    echo ""
    local svc_pick
    ui_ask "查看日志的服务 (xray / singbox / warp / 回车跳过)" "" svc_pick
    case "$svc_pick" in
        xray|singbox|warp)
            local target="nexus-${svc_pick}"
            if [[ "$INIT_SYSTEM" == "systemd" ]]; then
                journalctl -u "$target" -n 40 --no-pager 2>/dev/null || true
            else
                local log_file="${NX_STATE}/log/${target}.log"
                if [[ -f "$log_file" ]]; then
                    tail -n 40 "$log_file" 2>/dev/null || true
                else
                    ui_warn "暂无日志文件: ${log_file}"
                fi
            fi
            ;;
    esac
}

upgrade_cores() {
    local target="${1:-all}" rc=0
    ui_title '更新代理内核'
    case "$target" in
        xray)    upgrade_xray_binary || rc=1 ;;
        singbox) upgrade_singbox_binary || rc=1 ;;
        geo)     upgrade_xray_geodata || rc=1 ;;
        all|'')
            if [[ ! -x "${NEXUS_BIN}/xray" && ! -x "${NEXUS_BIN}/sing-box" ]]; then
                ui_warn "当前尚未安装 Xray-core 或 sing-box 内核。"
                return 0
            fi
            if [[ -x "${NEXUS_BIN}/xray" ]]; then
                local before_ver after_ver
                before_ver=$("${NEXUS_BIN}/xray" version 2>/dev/null | awk 'NR==1{print $2}' || true)
                if upgrade_xray_binary; then
                    after_ver=$("${NEXUS_BIN}/xray" version 2>/dev/null | awk 'NR==1{print $2}' || true)
                    if [[ -n "$before_ver" && "$before_ver" == "$after_ver" ]]; then
                        upgrade_xray_geodata || rc=1
                    fi
                else
                    rc=1
                fi
            fi
            upgrade_singbox_binary || rc=1
            ;;
        *)
            ui_err "未知目标: ${target} (可选: xray | singbox | geo | all)"
            return 1
            ;;
    esac
    return "$rc"
}

manage_nodes_menu() {
    while true; do
        ui_title '节点管理'
        local files=() file_sigs=()
        if ls "${NEXUS_DIR}/links/"*.txt >/dev/null 2>&1; then
            local idx=1 cpath csig
            for f in "${NEXUS_DIR}/links/"*.txt; do
                files+=("$f")
                csig=""
                if nx_parse_link_file "$f" 2>/dev/null; then
                    [[ "$NX_LINK_KEY" == "xray" ]] && cpath="$NEXUS_DIR/xray/config.json" || cpath="$NEXUS_DIR/sing-box/config.json"
                    csig=$(nx_signature "$cpath" 2>/dev/null || true)
                fi
                file_sigs+=("$csig")
                printf "  ${C_GREEN}%d.${C_RESET} ${C_BOLD}%s${C_RESET}\n     ${C_CYAN}%s${C_RESET}\n\n" "$idx" "$(basename "$f" .txt)" "$(cat "$f")"
                ((idx++))
            done
        else
            ui_warn "当前尚未部署任何节点。"
            echo ""
        fi

        ui_rule
        ui_option u '更新代理内核' 'Xray-core / sing-box'
        ui_option d '删除指定节点' '' danger
        ui_option x '卸载 Xray-core' '' danger
        ui_option s '卸载 sing-box' '' danger
        ui_info '仅清理本机已登记的资源。'
        local act
        ui_menu_read 0 act
        case "$act" in
            u|U)
                install_base_deps && upgrade_cores all
                ui_pause
                ;;
            d|D)
                if [[ ${#files[@]} -eq 0 ]]; then
                    ui_warn "没有可删除的节点。"
                    sleep 1
                    continue
                fi
                local del_idx
                ui_ask "输入要删除的节点编号 [1-${#files[@]}]" "1" del_idx
                if [[ "$del_idx" =~ ^[0-9]+$ ]] && (( del_idx >= 1 && del_idx <= ${#files[@]} )); then
                    local target_file="${files[$((del_idx - 1))]}"
                    nx_delete_node "$target_file" "${file_sigs[$((del_idx - 1))]}"
                else
                    ui_warn "编号无效。"
                fi
                sleep 1
                ;;
            x|X)
                nx_confirm '卸载 Xray-core 和所属节点？' && uninstall_core xray
                sleep 1
                ;;
            s|S)
                nx_confirm '卸载 sing-box 和所属节点？' && uninstall_core singbox
                sleep 1
                ;;
            0)
                return
                ;;
            *)
                ui_warn "无效选项"
                sleep 1
                ;;
        esac
    done
}

print_cli_help() {
    cat <<EOF
NexusNode v2.0 - 极简零噪多内核代理部署与运维工具

用法:
  nexus / nx                         进入清爽交互式双层 TUI 菜单
  nexus add xray [模式]              部署 Xray (vision | xhttp | tcp-tls | ws-tls | grpc-tls | trojan)
  nexus add singbox [模式]           部署 sing-box (reality | hy2 | tuic | anytls | ss2022 | mixed)
  nexus add hy2                      快捷部署 sing-box Hysteria 2 (支持端口跳跃)
  nexus warp [enable|disable]        一键开启或关闭 Cloudflare WARP AI/流媒体自动分流
  nexus socks [set <链接>|off]       设置或清除自定义 SOCKS5 落地出口 (默认全部节点)
  nexus doctor [--fix]               检查系统状态，--fix 尝试校时和重启节点
  nexus tune [status|restore]        查看网络调优菜单、状态或恢复原值
  nexus tune bbr|mild|fast|udp       预览调优方案并确认
  nexus upgrade [xray|singbox|geo]   平滑升级内核或独立刷新 Xray Geo 规则库
  nexus links                        输出当前所有节点分享链接
  nexus rm [xray|singbox]            单独卸载指定内核的服务与配置
  nexus uninstall                    卸载本机已登记的 NexusNode 资源

可选参数 (配合 nexus add 使用):
  --port <端口>                      指定监听端口 (默认自动生成或匹配 CF HTTPS 端口)
  --sni <域名>                       指定伪装 SNI 或自有域名
  --sni-mode <auto|edu|neighbor>     SNI 优选策略: auto(同段+机构) | edu(仅扫高校/科研/公共机构)
  --sni-region <地区>                机构优选地区: auto|hk|jp|sg|tw|kr|us|eu|au|global|all
  --hop <起始:结束>                  指定 Hysteria 2 UDP 端口跳跃范围 (如 30000:40000)
EOF
}

# Parse Non-Interactive CLI Subcommands
handle_cli_args() {
    local subcmd="$1"
    shift || true

    case "$subcmd" in
        add)
            export NON_INTERACTIVE="true"
            local core="${1:-}"
            shift || true
            local mode="" port="" sni="" hop="" sni_mode="" sni_region=""

            if [[ "$core" == "xray" ]]; then
                mode="vision"
                if [[ -n "${1:-}" && "${1:-}" != --* ]]; then
                    if [[ "$1" =~ ^(vision|xhttp|tcp-tls|ws-tls|grpc-tls|trojan)$ ]]; then
                        mode="$1"
                        shift
                    else
                        ui_err "未知 Xray 协议: ${1} (可选: vision | xhttp | tcp-tls | ws-tls | grpc-tls | trojan)"
                        return 1
                    fi
                fi
            elif [[ "$core" == "singbox" ]]; then
                mode="hy2"
                if [[ -n "${1:-}" && "${1:-}" != --* ]]; then
                    if [[ "$1" =~ ^(reality|hy2|tuic|anytls|ss2022|mixed)$ ]]; then
                        mode="$1"
                        shift
                    else
                        ui_err "未知 sing-box 协议: ${1} (可选: reality | hy2 | tuic | anytls | ss2022 | mixed)"
                        return 1
                    fi
                fi
            elif [[ "$core" == "hy2" || "$core" == "hysteria2" ]]; then
                core="singbox"
                mode="hy2"
                hop="30000:40000"
            else
                ui_err "未知核心或协议: ${core} (可选: xray | singbox | hy2)"
                return 1
            fi

            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --port|--sni|--sni-mode|--sni-region|--hop)
                        if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
                            ui_err "选项 ${1} 缺少有效参数值。"
                            return 1
                        fi
                        case "$1" in
                            --port)       port="$2" ;;
                            --sni)        sni="$2" ;;
                            --sni-mode)   sni_mode="$2" ;;
                            --sni-region) sni_region="$2" ;;
                            --hop)        hop="$2" ;;
                        esac
                        shift 2
                        ;;
                    *)
                        ui_err "未知或多余参数: $1"
                        return 1
                        ;;
                esac
            done

            if [[ -n "$port" ]]; then
                if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
                    ui_err "无效 --port: ${port} (须为 1-65535 十进制整数)"
                    return 1
                fi
            fi
            if [[ -n "$hop" && "$mode" != "hy2" ]]; then
                ui_err "选项 --hop 仅适用于 Hysteria 2 (hy2) 协议。"
                return 1
            fi
            if [[ "$core" == "xray" && "$mode" =~ ^(tcp-tls|ws-tls|grpc-tls|trojan)$ && -z "$sni" ]]; then
                ui_err "非交互部署 ${mode} 必须通过 --sni 指定自有域名。"
                return 1
            fi

            if [[ -n "$sni_mode" ]]; then
                if ! valid_sni_mode "$sni_mode"; then
                    ui_err "无效 --sni-mode: ${sni_mode} (可选: auto | edu | neighbor)"
                    return 1
                fi
                export NEXUS_SNI_MODE="$sni_mode"
            fi
            if [[ -n "$sni_region" ]]; then
                if ! valid_sni_region "$sni_region"; then
                    ui_err "无效 --sni-region: ${sni_region} (可选: auto | hk | jp | sg | tw | kr | us | eu | au | global | all)"
                    return 1
                fi
                export NEXUS_SNI_REGION="$sni_region"
            fi

            install_base_deps || return 1
            if [[ "$core" == "xray" ]]; then
                deploy_xray_node "$mode" "$port" "$sni"
            else
                deploy_singbox_node "$mode" "$port" "$hop" "$sni"
            fi
            ;;
        warp)
            case "${1:-}" in
                ""|enable|on|start)
                    install_base_deps || return 1
                    install_warp_outbound
                    ;;
                disable|off|stop)
                    install_base_deps || return 1
                    disable_warp_outbound
                    ;;
                *)
                    ui_err "未知 warp 动作: ${1} (可选: enable | disable)"
                    return 1
                    ;;
            esac
            ;;
        socks)
            install_base_deps || return 1
            if [[ "${1:-}" == "off" || "${1:-}" == "disable" ]]; then
                disable_socks_outbound
            elif [[ "${1:-}" == "set" ]]; then
                shift || true
                configure_socks_outbound "${1:-}" "${2:-all}"
            else
                configure_socks_outbound "${1:-}" "${2:-}"
            fi
            ;;
        doctor)
            case ${1:-} in
                '') run_doctor false ;;
                --fix) run_doctor true ;;
                *) ui_err '用法  nx doctor [--fix]'; return 1 ;;
            esac
            ;;
        tune) nx_tune "${1:-}" ;;
        upgrade)
            install_base_deps || return 1
            upgrade_cores "${1:-all}"
            ;;
        links)
            show_all_links
            ;;
        rm)
            uninstall_core "${1:-}"
            ;;
        uninstall)
            uninstall_all
            ;;
        help|--help|-h)
            print_cli_help
            ;;
        *)
            ui_err "未知子命令: $subcmd"
            print_cli_help
            return 1
            ;;
    esac
}

# Interactive Dual-Layer TUI Menus
tui_xray_menu() {
    local choice
    ui_title 'Xray-core'
    ui_option 1 'VLESS · TCP + Reality' 'Vision' default
    ui_option 2 'VLESS · XHTTP + Reality' 'XHTTP'
    ui_option 3 'VLESS · TCP + TLS' 'Vision · 自有域名'
    ui_option 4 'VLESS · WS + TLS' 'WebSocket · 自有域名'
    ui_option 5 'VLESS · gRPC + TLS' 'gRPC · 自有域名'
    ui_option 6 'Trojan · gRPC / TLS' '自有域名'
    ui_menu_read 1 choice
    case "$choice" in
        1) install_base_deps && deploy_xray_node "vision" ;;
        2) install_base_deps && deploy_xray_node "xhttp" ;;
        3) install_base_deps && deploy_xray_node "tcp-tls" ;;
        4) install_base_deps && deploy_xray_node "ws-tls" ;;
        5) install_base_deps && deploy_xray_node "grpc-tls" ;;
        6) install_base_deps && deploy_xray_node "trojan" ;;
        0) return ;;
        *) ui_warn "无效选项" ;;
    esac
    ui_pause
}

tui_singbox_menu() {
    local choice
    ui_title 'sing-box'
    ui_option 1 'VLESS · TCP + Reality' 'Vision'
    ui_option 2 'Hysteria 2' 'Hy2 · QUIC' default
    ui_option 3 'TUIC v5' 'QUIC'
    ui_option 4 'AnyTLS' 'TLS'
    ui_option 5 'Shadowsocks-2022' 'SS2022'
    ui_option 6 'SOCKS5 / HTTP' '单端口双协议'
    ui_menu_read 2 choice
    case "$choice" in
        1) install_base_deps && deploy_singbox_node "reality" ;;
        2) install_base_deps && deploy_singbox_node "hy2" ;;
        3) install_base_deps && deploy_singbox_node "tuic" ;;
        4) install_base_deps && deploy_singbox_node "anytls" ;;
        5) install_base_deps && deploy_singbox_node "ss2022" ;;
        6) install_base_deps && deploy_singbox_node "mixed" ;;
        0) return ;;
        *) ui_warn "无效选项" ;;
    esac
    ui_pause
}

tui_ops_menu() {
    local choice
    ui_title '进阶工具箱'
    ui_option 1 '开启 WARP 分流' 'Cloudflare WARP'
    ui_option 2 '关闭 WARP 分流'
    printf '\n'
    ui_option 3 '系统诊断与修复' '先检查，再选择修复' default
    ui_option 4 '服务状态与日志'
    ui_option 5 '网络性能调优' 'BBR · FQ · TCP · UDP'
    printf '\n'
    ui_option 6 '设置 SOCKS5 出口'
    ui_option 7 '清除 SOCKS5 出口' '' danger
    ui_menu_read 3 choice
    case "$choice" in
        1) install_base_deps && install_warp_outbound ;;
        2) disable_warp_outbound ;;
        3) run_doctor false
           if nx_confirm '尝试校时并重启已部署的节点？'; then run_doctor true; fi ;;
        4) show_service_logs ;;
        5) nx_tune; return ;;
        6) install_base_deps && configure_socks_outbound ;;
        7) if nx_confirm '清除当前 SOCKS5 出口配置？'; then disable_socks_outbound; fi ;;
        0) return ;;
        *) ui_warn "无效选项" ;;
    esac
    ui_pause
}

main_tui() {
    local choice
    while true; do
        ui_header
        ui_option 1 '部署 Xray-core' 'VLESS、XHTTP、Trojan' default
        ui_option 2 '部署 sing-box' 'Hy2、TUIC、AnyTLS、SS2022'
        ui_option 3 '进阶工具箱' '分流、诊断、日志与调优'
        ui_option 4 '节点管理' '查看链接、删除节点与内核'
        ui_option 5 '卸载 NexusNode' '仅清理本机登记的资源' danger
        if [[ -n ${PU_PID:-} ]]; then
            ui_menu_prompt 1 退出
            if pu_refresh; then continue; fi
            read -r choice || exit 0
            choice=${choice:-1}
        else
            ui_menu_read 1 choice 退出
        fi
        case "$choice" in
            u|U) pu_menu ;;
            1) tui_xray_menu ;;
            2) tui_singbox_menu ;;
            3) tui_ops_menu ;;
            4) manage_nodes_menu ;;
            5) pu_finish; if nx_confirm '卸载本次安装的服务、节点和配置？'; then uninstall_all; exit $?; fi ;;
            0) exit 0 ;;
            *) ui_warn "无效选项" ; sleep 1 ;;
        esac
    done
}

if [[ "${1:-}" =~ ^(help|--help|-h)$ ]]; then
    print_cli_help
    exit 0
fi

# An uninstall must never bootstrap a new identity, account, directory or link.
detect_environment
case ${1:-} in
    _restore-hops) nx_restore_hops; exit $? ;;
    _reload-certs) nx_reload_certs "${2:-}"; exit $? ;;
    doctor) if [[ -z ${2:-} ]]; then nx_load_id || true; run_doctor false; exit $?; fi ;;
    tune) if [[ ${2:-} == status ]]; then nx_tune status; exit $?; fi ;;
    rm|uninstall) handle_cli_args "$@"; exit $? ;;
esac
nx_init && nx_prepare_dirs && nx_register_commands "$SCRIPT_DIR" || { ui_err '初始化失败，请检查安装目录及归属标识。'; exit 1; }
nx_reconcile_legacy 2>/dev/null || true
if [[ $# -gt 0 ]]; then
    handle_cli_args "$@"
else
    pu_start
    main_tui
fi
