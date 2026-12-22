#!/usr/bin/env bash
# ==============================================================================
# NexusNode UI & Silent Task Engine (Zero-Noise TUI)
# ==============================================================================

# Keep the user's terminal background and font. Color is optional.
C_RESET='' C_BOLD='' C_DIM='' C_CYAN='' C_GREEN='' C_YELLOW='' C_RED=''
C_GRAY='' C_PURPLE='' C_RULE='' C_CLEAR_LINE=''
if [[ -t 1 && ${TERM:-} != dumb ]]; then
    C_CLEAR_LINE=$'\r\033[K'
    if [[ -z ${NO_COLOR:-} ]]; then
        C_RESET=$'\033[0m' C_BOLD=$'\033[1m' C_DIM=$'\033[2m'
        case "${TERM:-}:${COLORTERM:-}" in
            *256color*|*:truecolor|*:24bit)
                C_PURPLE=$'\033[38;5;141m' C_CYAN=$'\033[38;5;80m'
                C_GREEN=$'\033[38;5;121m' C_YELLOW=$'\033[38;5;221m' C_RED=$'\033[38;5;203m'
                C_GRAY=$'\033[38;5;110m' C_RULE=$'\033[38;5;61m' ;;
            *)
                C_PURPLE=$'\033[35m' C_CYAN=$'\033[36m' C_GREEN=$'\033[32m'
                C_YELLOW=$'\033[33m' C_RED=$'\033[31m' C_GRAY=$C_DIM C_RULE=$C_DIM ;;
        esac
    fi
fi

ui_info()  { printf '  %s›%s %s\n' "$C_CYAN" "$C_RESET" "$1"; }
ui_ok()    { printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$1"; }
ui_warn()  { printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$1"; }
ui_err()   { printf '  %s✗%s %s\n' "$C_RED" "$C_RESET" "$1"; }

# Silent Task Runner with Braille Spinner
# Usage: run_step "Installing dependencies..." "apt-get update && apt-get install -y curl jq"
run_step() {
    local msg="$1"
    local cmd="$2"
    local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local pid i=0

    echo -e "\n--- [$(date '+%F %T')] EXEC: $cmd ---" >> "$NEXUS_LOG"
    bash -c "$cmd" >> "$NEXUS_LOG" 2>&1 &
    pid=$!

    if [[ -n $C_CLEAR_LINE ]]; then
        while kill -0 "$pid" 2>/dev/null; do
            printf '%s  %s%s%s %s' "$C_CLEAR_LINE" "$C_CYAN" "${frames[i]}" "$C_RESET" "$msg"
            i=$(( (i + 1) % ${#frames[@]} ))
            sleep 0.08
        done
        printf '%s' "$C_CLEAR_LINE"
    fi
    local exit_code=0
    wait "$pid" || exit_code=$?
    if (( exit_code == 0 )); then
        ui_ok "$msg"
    else
        ui_err "$msg  ·  退出码 $exit_code"
        ui_layout
        ui_rule
        printf '  %s错误日志%s  %s\n\n' "$C_YELLOW" "$C_RESET" "$NEXUS_LOG"
        tail -n 12 "$NEXUS_LOG" | sed 's/^/  /'
        ui_rule
        return "$exit_code"
    fi
}

# Leave wrapped prompts in place. Do not repeat sensitive input or defaults.
# Usage: ui_ask "监听端口" "443" PORT_VAR [默认|随机]
ui_ask() {
    local prompt_text=$1 default_val=$2 __resultvar=$3 tag=${4:-默认}
    local input_val='' hidden=0
    case "$__resultvar" in password|raw_input) hidden=1 ;; esac
    printf '  %s❯%s %s  ' "$C_CYAN" "$C_RESET" "$prompt_text"
    if (( hidden )); then
        if [[ -n $default_val ]]; then
            printf '%s回车使用%s值 · %s' "$C_GRAY" "$tag" "$C_RESET"
        fi
        printf '%s输入隐藏%s  ' "$C_GRAY" "$C_RESET"
        read -rs input_val || exit "${NX_INPUT_EOF_STATUS:-0}"
        printf '\n'
    else
        if [[ -n $default_val ]]; then
            printf '%s%s %s%s  ' "$C_GRAY" "$tag" "$default_val" "$C_RESET"
        fi
        read -r input_val || exit "${NX_INPUT_EOF_STATUS:-0}"
        if [[ ! -t 0 || ! -t 1 ]]; then printf '\n'; fi
    fi
    printf -v "$__resultvar" '%s' "${input_val:-$default_val}"
}

# Shared grid. All left labels are ASCII or full-width Chinese characters.
ui_layout() {
    local rows cols=''
    if [[ -t 1 ]]; then
        read -r rows cols < <(stty size 2>/dev/null </dev/tty) || cols=''
    fi
    [[ $cols =~ ^[1-9][0-9]*$ ]] || cols=${COLUMNS:-80}
    [[ $cols =~ ^[1-9][0-9]*$ ]] || cols=80
    UI_WIDTH=$((cols - 4))
    (( UI_WIDTH > 70 )) && UI_WIDTH=70
    (( UI_WIDTH < 1 )) && UI_WIDTH=1
    UI_COL=$((UI_WIDTH / 2))
    UI_WIDE=$((UI_WIDTH >= 60))
}

ui_rule() {
    local bar
    printf -v bar '%*s' "${UI_WIDTH:-68}" ''
    printf '  %s%s%s\n' "$C_RULE" "${bar// /─}" "$C_RESET"
}

ui_title() {
    ui_layout
    [[ -n $C_CLEAR_LINE ]] && clear 2>/dev/null || true
    printf '\n  %s%sNexus%sNode%s' "$C_BOLD" "$C_PURPLE" "$C_CYAN" "$C_RESET"
    if [[ -n ${1:-} ]]; then
        printf '  %s┄┄%s  %s%s%s\n' "$C_RULE" "$C_RESET" "$C_BOLD" "$1" "$C_RESET"
        printf '  %s━━━━━%s━━━━%s\n\n' "$C_PURPLE" "$C_CYAN" "$C_RESET"
    fi
}

ui_key() {
    local color=$C_CYAN
    case ${2:-} in
        default) color=$C_PURPLE ;;
        danger)  color=$C_RED ;;
    esac
    printf '%s[%s]%s' "$color" "$1" "$C_RESET"
}

# One keyboard shortcut per line, optional wide-screen annotation.
ui_option() {
    local key=$1 label=$2 hint=${3:-}
    printf '  '
    ui_key "$key" "${4:-}"
    printf '  %s' "$label"
    if (( UI_WIDE )) && [[ -n $hint ]]; then
        # Replace the single-cell separator before counting CJK bytes.
        label=${label//·/.}
        local LC_ALL=C ascii width
        ascii=${label//[! -~]/}
        width=$((5 + ${#ascii} + (${#label} - ${#ascii}) * 2 / 3))
        if (( width < UI_COL )); then
            printf '%*s%s%s%s' "$((UI_COL - width))" '' "$C_GRAY" "$hint" "$C_RESET"
        fi
    fi
    printf '\n'
}

ui_menu_prompt() {
    local hint="回车选 $1    0 ${2:-返回}"
    [[ $1 == 0 ]] && hint='回车或 0 返回'
    printf '\n  %s%s%s\n  %s%snx %s›%s ' "$C_GRAY" "$hint" "$C_RESET" "$C_BOLD" "$C_PURPLE" "$C_CYAN" "$C_RESET"
}

ui_menu_read() {
    local reply
    ui_menu_prompt "$1" "${3:-返回}"
    read -r reply || exit 0
    printf -v "$2" '%s' "${reply:-$1}"
}

ui_pause() {
    printf '\n  %s❯%s 按回车返回  ' "$C_CYAN" "$C_RESET"
    read -r _ || exit 0
}

ui_service_active() {
    local svc=$1 pidfile="${NX_RUN:-/run}/$1-${NX_ID:-}.pid" pid=''
    if [[ ${INIT_SYSTEM:-} == systemd ]]; then
        command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$svc.service" 2>/dev/null
    elif [[ -n ${INIT_SYSTEM:-} ]]; then
        if [[ -d ${NX_RUN:-/run}/openrc ]]; then
            command -v rc-service >/dev/null 2>&1 && rc-service "$svc" status >/dev/null 2>&1
        else
            [[ -f $pidfile ]] && { read -r pid < "$pidfile" || [[ -n $pid ]]; } 2>/dev/null && nx_pid_matches "$pid" "$svc"
        fi
    else
        (command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$svc.service" 2>/dev/null) ||
        (command -v rc-service >/dev/null 2>&1 && rc-service "$svc" status >/dev/null 2>&1) ||
        { [[ -f $pidfile ]] && { read -r pid < "$pidfile" || [[ -n $pid ]]; } 2>/dev/null && nx_pid_matches "$pid" "$svc"; }
    fi
}

# Accept padded decimal menu numbers without Bash octal parsing or overflow.
ui_menu_index() {
    local number=$1 limit=$2
    [[ $number =~ ^[0-9]{1,9}$ ]] && (( 10#$number >= 1 && 10#$number <= limit )) || return 1
    printf '%d' "$((10#$number - 1))"
}

ui_node_count() {
    local cfg=$1 count
    if [[ ! -e $cfg && ! -L $cfg ]]; then printf '0'; return; fi
    if count=$(nx_inbounds "$cfg" '.inbounds | select(type == "array") | length' 2>/dev/null) &&
       [[ $count =~ ^[0-9]+$ ]]; then
        printf '%s' "$count"
    else
        printf '?'
    fi
}

ui_header() {
    local x="${C_GRAY}○ 未运行${C_RESET}"
    local sb=$x
    local active=0 xn sn total='?' summary os arch kernel ts='' tsn=0
    local warp=$x socks="${C_GRAY}○ 未配置${C_RESET}"
    ui_title
    local col=$((UI_WIDE * UI_COL))
    local count_col=$col
    (( UI_WIDE )) || count_col=24
    if ui_service_active nexus-xray; then x="${C_GREEN}● 运行中${C_RESET}"; active=1; fi
    if ui_service_active nexus-singbox; then sb="${C_GREEN}● 运行中${C_RESET}"; active=$((active+1)); fi
    xn=$(ui_node_count "$NEXUS_DIR/xray/config.json")
    sn=$(ui_node_count "$NEXUS_DIR/sing-box/config.json")
    if [[ $xn != '?' && $sn != '?' ]]; then total=$((xn+sn)); fi
    # tsubasa nodes are clients, not inbounds. The row appears once it is deployed.
    if declare -F nx_tsubasa_deployed >/dev/null && nx_tsubasa_deployed; then
        tsn=$(nx_tsubasa_clients 2>/dev/null | wc -l)
        ts="${C_GRAY}○ 未运行${C_RESET}"
        if ui_service_active nexus-tsubasa; then ts="${C_GREEN}● 运行中${C_RESET}"; active=$((active+1)); fi
        if [[ $xn != '?' && $sn != '?' ]]; then total=$((xn+sn+tsn)); fi
    elif declare -F nx_tsubasa_has_config >/dev/null && nx_tsubasa_has_config; then
        ts="${C_YELLOW}配置异常${C_RESET}"; tsn='?'; total='?'
    fi
    case $active in
        3) summary="${C_GREEN}● 三核运行" ;;
        2) summary="${C_GREEN}● 双核运行" ;;
        1) summary="${C_CYAN}● 单核运行" ;;
        0) summary="${C_YELLOW}○ 暂未运行" ;;
    esac
    local suffix=' 个节点'
    local total_suffix=' 节点'
    if (( UI_WIDTH < 34 )); then
        count_col=23; suffix=' 个'
        if (( ${#total} > 2 )); then total_suffix=' 个'; fi
    fi
    printf '   %s%s%*s%s%s%s%s\n' "$summary" "$C_RESET" "$((count_col - 22))" '' "$C_GRAY" "$total" "$total_suffix" "$C_RESET"
    if declare -F pu_line >/dev/null; then pu_line "$UI_WIDTH" "$col"; fi
    os=$(sed -nE 's/^PRETTY_NAME="?([^"]*)"?$/\1/p' /etc/os-release 2>/dev/null | sed -E 's/ GNU\/Linux//; s/^Alpine Linux /Alpine /; s/ \([^)]*\)$//; s/ LTS$//')
    arch=$(uname -m); kernel=$(uname -r | cut -d- -f1)
    os=${os:-Linux}; os=${os:0:16}
    if (( UI_WIDTH > 14 && UI_WIDTH < 30 )); then os=${os:0:UI_WIDTH-14}; fi
    printf '  %s系统          %s' "$C_GRAY" "$os"
    local used=$((14 + ${#os})) part
    for part in "$arch" "Linux ${kernel:0:10}" "${INIT_SYSTEM:-systemd}"; do
        (( used + 3 + ${#part} <= UI_WIDTH )) || break
        printf ' · %s' "$part"
        used=$((used + 3 + ${#part}))
        (( UI_WIDE )) || break
    done
    printf '%s\n' "$C_RESET"
    ui_rule
    if ui_service_active nexus-warp; then warp="${C_GREEN}● 运行中${C_RESET}"; fi
    if [[ -s $NEXUS_DIR/socks_outbound.conf ]]; then socks="${C_CYAN}● 已配置${C_RESET}"; fi
    printf '  %s%-12s%s%s%*s%s%s%s%s\n' "$C_PURPLE" Xray-core "$C_RESET" "$x" "$((count_col - 20))" '' "$C_GRAY" "$xn" "$suffix" "$C_RESET"
    printf '  %s%-12s%s%s%*s%s%s%s%s\n' "$C_CYAN" sing-box "$C_RESET" "$sb" "$((count_col - 20))" '' "$C_GRAY" "$sn" "$suffix" "$C_RESET"
    if [[ -n $ts ]]; then
        printf '  %s%-12s%s%s%*s%s%s%s%s\n' "$C_YELLOW" tsubasa "$C_RESET" "$ts" "$((count_col - 20))" '' "$C_GRAY" "$tsn" "$suffix" "$C_RESET"
    fi
    printf '  %-12s%s\n' WARP "$warp" SOCKS5 "$socks"
    ui_rule
    printf '\n'
}

ui_node_card() {
    local title=$1 addr=$2 port=$3 extra=$4 link=$5
    ui_layout
    printf '\n  %s✓ 部署完成%s  %s%s%s\n' "$C_GREEN" "$C_RESET" "$C_BOLD" "$title" "$C_RESET"
    ui_rule
    printf '  %s服务地址  %s%s\n  %s监听端口  %s%s\n' "$C_GRAY" "$C_RESET" "$addr" "$C_GRAY" "$C_RESET" "$port"
    [[ -z $extra ]] || printf '  %s附加信息  %s%s\n' "$C_GRAY" "$C_RESET" "$extra"
    printf '\n  %s节点链接%s\n%s%s%s\n\n' "$C_BOLD" "$C_RESET" "$C_CYAN" "$link" "$C_RESET"
}

ui_print_qr() {
    local art cols width correction data=$1
    # Encode the complete TOML without the optional comment, or the exact URI bytes.
    if [[ ${2:-} == toml ]]; then
        [[ $data != '# '* ]] || data=${data#*$'\n'}
        data+=$'\n'
    fi
    command -v qrencode >/dev/null || { ui_err '需要 qrencode，请在节点管理菜单选择二维码安装。'; return 1; }
    cols=${COLUMNS:-0}
    if [[ -t 1 && $cols == 0 ]]; then cols=$(stty size 2>/dev/null | awk '{print $2}') || cols=0; fi
    [[ $cols =~ ^[1-9][0-9]{0,4}$ ]] || cols=0
    # Prefer medium error correction. Try a smaller symbol before asking for a wider terminal.
    for correction in M L; do
        art=$(printf '%s' "$data" | qrencode -l "$correction" -m 4 -t ANSIUTF8) || { ui_err '生成二维码失败，请检查 qrencode。'; return 1; }
        # Two module rows per line, with an extra half line for odd sizes.
        width=$(printf '%s\n' "$art" | awk 'END{print NR*2-1}')
        if (( cols == 0 || cols >= width )); then break; fi
    done
    if (( cols && cols < width )); then
        ui_warn "终端过窄，请横屏或缩小字号至至少 ${width} 列后重试。"; return 1
    fi
    ui_warn '二维码含连接凭据，请勿转发。'
    [[ ${2:-} != toml ]] || ui_info 'Yamabiko → 配置 → 扫码，也可从相册选图。'
    printf '%s\n' "$art"
}

ui_qr_dependency() {
    command -v qrencode >/dev/null && return 0
    local cmd
    case "$PKG_MGR" in
        apt) cmd='apt-get install -y -qq qrencode' ;;
        apk) cmd='apk add --no-cache cmd:qrencode' ;;
        yum|dnf) cmd="$PKG_MGR install -y -q qrencode" ;;
        *) ui_warn '请先安装 qrencode。'; return 1 ;;
    esac
    nx_confirm '首次显示二维码需要安装 qrencode，是否继续？' || return 1
    run_step '安装离线二维码工具' "$cmd" && command -v qrencode >/dev/null
}

# OSC 52 is opt-in; a terminal may ignore it. Never emit it to a file or pipe.
ui_node_text() {
    local content=$1 action encoded
    ui_warn '内容含连接凭据，请勿转发。'
    printf '\n%s\n\n' "$content"
    ui_option 1 '复制到剪贴板' '需终端支持 OSC 52，也可手动选中上文'
    ui_menu_read 0 action
    case $action in
        0) return 0 ;;
        1)
            if [[ -t 1 && ${TERM:-} != dumb ]] && command -v base64 >/dev/null &&
                encoded=$(printf '%s' "$content" | base64 | tr -d '\r\n') && [[ -n $encoded ]]; then
                printf '\033]52;c;%s\007' "$encoded"
                ui_info '已发送复制请求。如未生效，请手动选中上方内容。'
            else
                ui_info '当前终端不支持直接复制，请手动选中上方内容。'
            fi ;;
        *) ui_warn '无效选项，未复制。' ;;
    esac
    ui_pause
}
