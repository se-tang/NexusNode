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
source "${SCRIPT_DIR}/core/tsubasa.sh" || exit 1

source "${SCRIPT_DIR}/lib/update.sh"

if [[ ${1:-} == --panel-probe ]]; then
    declare -F pu_start pu_menu pu_line >/dev/null || exit 1
    printf '%s %s %s %s\n' "$PU_PROJECT" "$PANEL_VERSION" "$PANEL_REV" "$PANEL_KEY"
    exit 0
fi

export NON_INTERACTIVE="false"

show_all_links() {
    ui_title '节点链接'
    nx_print_nodes
    ui_rule
}

show_service_logs() {
    ui_title '服务状态与日志'
    local svc
    for svc in nexus-xray nexus-singbox nexus-tsubasa nexus-warp; do
        if ui_service_active "$svc"; then
            ui_ok "${svc}: 运行中"
        else
            ui_warn "${svc}: 未运行"
        fi
    done
    echo ""
    local svc_pick
    ui_ask "查看日志的服务 (xray / singbox / tsubasa / warp / 回车跳过)" "" svc_pick
    case "$svc_pick" in
        xray|singbox|tsubasa|warp)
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
        tsubasa)
            if declare -F upgrade_tsubasa_binary >/dev/null; then
                upgrade_tsubasa_binary || rc=1
            else
                ui_warn "tsubasa 组件缺失，请重新安装面板。"
                rc=1
            fi
            ;;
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
            ui_err "未知目标: ${target} (可选: xray | singbox | geo | tsubasa | all)"
            return 1
            ;;
    esac
    return "$rc"
}

# Verify the selected file against the same inventory snapshot before export.
# Only the payload goes to stdout on success; no lock is held during user input.
node_export() {
    local key=$1 file=$2 expected=$3 pref=$4
    nx_verify_node_link "$file" && [[ $NX_LINK_KEY == "$key" && $(nx_signature "$NX_LINK_CFG") == "$expected" ]] || {
        ui_warn '节点已变化或无法核实，请刷新后重试。'; return 1
    }
    if [[ $key == tsubasa ]]; then
        ts_show_client "$NX_LINK_TAG" "$pref"
    else
        cat -- "$file"
    fi
}

manage_core_nodes() {
    local key=$1 title=$2 act count index num file expected pref payload kind dual hint prompt default
    kind=链接; [[ $key != tsubasa ]] || kind=配置
    while true; do
        ui_title "节点管理 · $title"
        nx_print_nodes "$key"
        count=${#NX_NAMES[@]}; dual=0
        if [[ $key == tsubasa && $count -gt 0 && $(nx_tsubasa_meta "$(nx_tsubasa_exit)" mode 2>/dev/null || true) == dual ]]; then dual=1; fi
        ui_rule
        if (( count )); then
            hint='分享链接'; [[ $key != tsubasa ]] || hint='yamabiko.toml'
            if (( count > 1 )); then ui_info '先选操作，再选节点编号。'; fi
            ui_option 1 "查看 / 复制${kind}" "$hint"
            ui_option 2 "显示${kind}二维码" "$hint"
            if (( dual )); then
                ui_option 3 '查看 / 复制 TCP 优先配置' 'yamabiko.toml'
                ui_option 4 '显示 TCP 优先二维码' '公网 UDP 不通时使用'
            fi
            ui_option d '删除指定节点' '' danger
        fi
        if (( ${#NX_STALE[@]} )); then ui_option c '清理失效链接'; fi
        ui_option u "升级 $title"
        ui_option x "卸载 $title" '包括该内核的全部节点' danger
        ui_menu_read 0 act
        act=${act,,}
        case $act in
            0) return 0 ;;
            u) install_base_deps && upgrade_cores "$key" || :; ui_pause; continue ;;
            x)
                if nx_confirm "卸载 $title 和所属节点？"; then
                    uninstall_core "$key" || :; ui_pause
                fi
                continue ;;
            c)
                count=${#NX_STALE[@]}
                for index in "${!NX_STALE[@]}"; do printf '  %d. %s\n' "$((index+1))" "${NX_STALE[index]##*/}"; done ;;
            1|2|d) ;;
            3|4) if (( ! dual )); then ui_warn '当前没有 TCP 回退入口。'; ui_pause; continue; fi ;;
            *) ui_warn '无效选项'; ui_pause; continue ;;
        esac
        if (( ! count )); then ui_warn '没有可操作的记录。'; ui_pause; continue; fi
        index=0
        if (( count > 1 )) || [[ $act == d || $act == c ]]; then
            prompt='节点编号'; default=1
            if [[ $act == d ]]; then prompt='要删除的节点编号'; default=0; fi
            if [[ $act == c ]]; then prompt='失效链接编号'; default=0; fi
            while true; do
                ui_ask "$prompt [1-$count，0 返回]" "$default" num
                [[ $num != 0 ]] || continue 2
                if index=$(ui_menu_index "$num" "$count"); then break; fi
                ui_warn "编号无效，请输入 1 到 $count 之间的数字。"
            done
        fi
        if [[ $act == c ]]; then
            nx_delete_node "${NX_STALE[index]}" '' c || ui_pause
            continue
        fi
        file=${NX_LINKS[index]}; expected=${NX_SIGS[index]}
        if [[ -z $file ]]; then ui_warn '无法核实此节点，请先检查配置。'; ui_pause; continue; fi
        if [[ $act == d ]]; then
            nx_delete_node "$file" "$expected" d || ui_pause
            continue
        fi
        pref=''; [[ $act != 3 && $act != 4 ]] || pref=--tcp
        if [[ $act == 2 || $act == 4 ]]; then ui_qr_dependency || { ui_pause; continue; }; fi
        if ! payload=$(nx_with_lock node_export "$key" "$file" "$expected" "$pref"); then
            ui_warn '无法读取节点，请检查配置后重试。'; ui_pause; continue
        fi
        ui_title "$title · ${NX_NAMES[index]#"${key}_"}${pref:+ · TCP 优先}"
        if [[ $act == 2 || $act == 4 ]]; then
            if [[ $key == tsubasa ]]; then
                ui_print_qr "$payload" toml || :
            else
                ui_print_qr "$payload" || :
            fi
            ui_pause
        else
            ui_node_text "$payload"
        fi
        payload=''
    done
}

manage_nodes_menu() {
    local choice
    while true; do
        ui_title '节点管理'
        ui_option 1 'Xray-core' '分享链接 · 二维码'
        ui_option 2 'sing-box' '分享链接 · 二维码'
        ui_option 3 'tsubasa' 'yamabiko.toml · 二维码'
        ui_menu_read 0 choice
        case $choice in
            1) manage_core_nodes xray Xray-core ;;
            2) manage_core_nodes singbox sing-box ;;
            3) manage_core_nodes tsubasa tsubasa ;;
            0) return 0 ;;
            *) ui_warn '无效选项'; ui_pause ;;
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
  nexus add tsubasa [模式] --port <端口>  部署 tsubasa 隧道出口 (udp | dual | quic | faketcp)
  nexus add tsubasa-client <名称>     为已部署的 tsubasa 新增一个客户端
  nexus warp [enable|disable]        一键开启或关闭 Cloudflare WARP AI/流媒体自动分流
  nexus socks [set <链接>|off]       设置或清除自定义 SOCKS5 落地出口 (默认全部节点)
  nexus doctor [--fix]               检查系统状态，--fix 尝试校时和重启节点
  nexus tune [status|restore]        查看网络调优菜单、状态或恢复原值
  nexus tune bbr|mild|fast|udp       预览调优方案并确认
  nexus upgrade [xray|singbox|geo|tsubasa]  默认不升级 tsubasa；需单独指定并确认
  nexus links                        输出 Xray / sing-box 链接及 tsubasa 配置导出提示
  nexus links tsubasa [名称] [--tcp] [--qr]  查看配置或二维码（单客户端免填名称）
  nexus rm [xray|singbox|tsubasa]    单独卸载指定内核的服务与配置
  nexus uninstall                    卸载本机已登记的 NexusNode 资源

可选参数 (配合 nexus add 使用):
  --port <端口>                      指定监听端口 (tsubasa 必填，其他协议可自动选择)
  --sni <域名>                       指定伪装 SNI 或自有域名
  --sni-mode <auto|edu|neighbor>     SNI 优选策略: auto(同段+机构) | edu(仅扫高校/科研/公共机构)
  --sni-region <地区>                机构优选地区: auto|hk|jp|sg|tw|kr|us|eu|au|global|all
  --replace                          覆盖指定端口节点；tsubasa 会另行确认并重建全部客户端
  --hop <起始:结束|off>              Hy2 新建默认关闭，重装默认保留原设置
  --subnet <网段>                    tsubasa 隧道网段 (默认 10.9.0.1/24，冲突时自动换)
  --client <名称>                    tsubasa 首个客户端名称 (默认 node1)
  --tcp-port <端口>                  tsubasa dual 模式的 TCP 回退端口 (必填)
  --look-site <域名[:端口]>          tsubasa quic 模式的伪装站点 (默认 www.kernel.org:443)
  --max-rate <速率>                  tsubasa 出口限速 (如 100M、1G)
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
            local mode="" port="" sni="" hop="" sni_mode="" sni_region="" policy=create
            local tcp_port="" look_site="" subnet="" client="" max_rate=""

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
            elif [[ "$core" == "tsubasa" ]]; then
                mode="udp"
                if [[ -n "${1:-}" && "${1:-}" != --* ]]; then
                    if [[ "$1" =~ ^(udp|dual|quic|faketcp)$ ]]; then
                        mode="$1"
                        shift
                    else
                        ui_err "未知 tsubasa 模式: ${1} (可选: udp | dual | quic | faketcp)"
                        return 1
                    fi
                fi
            elif [[ "$core" == "tsubasa-client" ]]; then
                # This subcommand has no deployment flags, including --client.
                if [[ $# != 1 || -z ${1:-} || $1 == -* ]]; then
                    ui_err '用法  nx add tsubasa-client <名称>（只接受一个名称，不支持其他选项）'
                    return 1
                fi
                ts_valid_client_name "$1" || return 1
                install_base_deps || return 1
                add_tsubasa_client "$1"
                return $?
            else
                ui_err "未知核心或协议: ${core} (可选: xray | singbox | hy2 | tsubasa | tsubasa-client)"
                return 1
            fi

            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --replace) policy=replace; shift ;;
                    --port|--sni|--sni-mode|--sni-region|--hop|--tcp-port|--look-site|--subnet|--client|--max-rate)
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
                            --tcp-port)   tcp_port="$2" ;;
                            --look-site)  look_site="$2" ;;
                            --subnet)     subnet="$2" ;;
                            --client)     client="$2" ;;
                            --max-rate)   max_rate="$2" ;;
                        esac
                        shift 2
                        ;;
                    *)
                        ui_err "未知或多余参数: $1"
                        return 1
                        ;;
                esac
            done

            if [[ $core != tsubasa && -n $subnet$client$tcp_port$look_site$max_rate ]]; then
                ui_err '选项 --subnet / --client / --tcp-port / --look-site / --max-rate 仅适用于 tsubasa。'; return 1
            fi
            if [[ $policy == replace && -z $port && $core != tsubasa ]]; then
                ui_err '请用 --port 指定要覆盖的节点端口。'; return 1
            fi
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
            if [[ $core == tsubasa && -n $sni_mode$sni_region ]]; then
                ui_err '选项 --sni-mode / --sni-region 不适用于 tsubasa。'; return 1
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

            if [[ $core == tsubasa ]]; then
                [[ -n $port ]] || { ui_err '请用 --port 指定 UDP 端口。'; return 1; }
                [[ $mode != dual || -n $tcp_port ]] || { ui_err '双入口请用 --tcp-port 指定 TCP 端口。'; return 1; }
                [[ $mode == dual || ( -z $sni && -z $tcp_port ) ]] || { ui_err "选项 --sni / --tcp-port 仅适用于 dual 模式。"; return 1; }
                [[ $mode == quic || -z $look_site ]] || { ui_err "选项 --look-site 仅适用于 quic 模式。"; return 1; }
                ts_require_root && ts_gateway_preflight || return 1
            fi
            install_base_deps || return 1
            if [[ "$core" == "xray" ]]; then
                deploy_xray_node "$mode" "$port" "$sni" "$policy"
            elif [[ "$core" == "tsubasa" ]]; then
                deploy_tsubasa_node "$mode" "$port" "$subnet" "$client" "$sni" "$look_site" "$max_rate" "$tcp_port" "$policy"
            else
                deploy_singbox_node "$mode" "$port" "$hop" "$sni" "$policy"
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
            if (( $# == 0 )); then show_all_links
            elif [[ $1 == tsubasa ]]; then shift; ts_links_cli "$@"
            else ui_err '用法  nx links [tsubasa [名称] [--tcp] [--qr]]'; return 1; fi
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
        ui_option 3 '部署 tsubasa' '高丢包 / UDP 受限链路的隧道出口'
        ui_option 4 '进阶工具箱' '分流、诊断、日志与调优'
        ui_option 5 '节点管理' '查看、复制、扫码与删除'
        ui_option 6 '卸载 NexusNode' '仅清理本机登记的资源' danger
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
            3) if declare -F tui_tsubasa_menu >/dev/null; then tui_tsubasa_menu
               else ui_warn 'tsubasa 组件缺失，请重新安装面板。'; ui_pause; fi ;;
            4) tui_ops_menu ;;
            5) manage_nodes_menu ;;
            6) pu_finish
               if nx_confirm '卸载本次安装的服务、节点和配置？'; then
                   if uninstall_all; then exit 0; else ui_pause; fi
               fi ;;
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
