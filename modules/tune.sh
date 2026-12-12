#!/usr/bin/env bash
# Only these keys may be written. One receipted sysctl drop-in also holds the
# original values as comments, so snapshots and boot settings change together.
nx_tune_keys=(net.ipv4.tcp_congestion_control net.core.default_qdisc
    net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.core.rmem_max net.core.wmem_max)
nx_tune_labels=('拥塞控制' '默认队列' 'TCP 接收' 'TCP 发送' '收包上限' '发包上限')

nx_tune_get() {
    local value
    value=$(sysctl -n "$1" 2>/dev/null) && [[ -n $value ]] || return 1
    awk '{$1=$1; print}' <<< "$value"
}

nx_tune_memory() {
    local mem limit path
    mem=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
    [[ $mem =~ ^[0-9]+$ ]] || return 1
    for path in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
        [[ -r $path ]] || continue
        read -r limit < "$path" || continue
        if [[ $limit =~ ^[0-9]{1,16}$ ]] && (( limit / 1048576 < mem )); then mem=$((limit / 1048576)); fi
    done
    printf '%d\n' "$mem"
}

nx_tune_egress() {
    local dev queues
    dev=$(ip route show default 2>/dev/null | awk '/^default/ {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
    [[ -n $dev ]] || dev=$(ip -6 route show default 2>/dev/null | awk '/^default/ {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
    [[ -n $dev ]] || return 1
    queues=$(tc qdisc show dev "$dev" 2>/dev/null | awk '$1=="qdisc" && $2!="clsact" && $2!="ingress" && !seen[$2]++ {printf "%s%s",sep,$2;sep="/"}')
    printf '%s  %s' "${queues:-未知}" "$dev"
}

nx_tune_status() {
    local cc queue rx tx alg mem
    cc=$(nx_tune_get net.ipv4.tcp_congestion_control) || cc=未知
    queue=$(nx_tune_get net.core.default_qdisc) || queue=未知
    alg=$(nx_tune_get net.ipv4.tcp_available_congestion_control) || alg=未知
    rx=$(nx_tune_get net.ipv4.tcp_rmem) || rx='?'
    tx=$(nx_tune_get net.ipv4.tcp_wmem) || tx='?'
    mem=$(nx_tune_memory) || mem='?'
    printf '  %s拥塞控制%s    %s    %s%s MiB 内存%s\n' "$C_GRAY" "$C_RESET" "$cc" "$C_GRAY" "$mem" "$C_RESET"
    printf '  %s默认队列%s    %s\n  %s出口队列%s    %s\n' "$C_GRAY" "$C_RESET" "$queue" "$C_GRAY" "$C_RESET" "$(nx_tune_egress || echo 未知)"
    printf '  %s可用算法%s    %s\n' "$C_GRAY" "$C_RESET" "$alg"
    printf '  %sTCP 上限%s    %s / %s MiB\n' "$C_GRAY" "$C_RESET" "$(nx_tune_mib "${rx##* }")" "$(nx_tune_mib "${tx##* }")"
    printf '  %s收发上限%s    %s / %s MiB\n' "$C_GRAY" "$C_RESET" "$(nx_tune_mib "$(nx_tune_get net.core.rmem_max)")" "$(nx_tune_mib "$(nx_tune_get net.core.wmem_max)")"
}

nx_tune_mib() {
    if [[ $1 =~ ^[0-9]+$ ]]; then awk -v n="$1" 'BEGIN{printf "%.4g",n/1048576}'; else printf '?'; fi
}

nx_tune_preview() {
    local label=${nx_tune_labels[$1]} old=$2 new=$3
    if (( $1 >= 2 )); then
        old="$(nx_tune_mib "${old##* }") MiB"
        new="$(nx_tune_mib "${new##* }") MiB"
    fi
    printf '  %s%s%s    %s → %s%s%s\n' "$C_GRAY" "$label" "$C_RESET" "$old" "$C_CYAN" "$new" "$C_RESET"
}

nx_tune_valid() {
    case $1 in
        0|1) [[ $2 =~ ^[a-zA-Z0-9_-]+$ ]] ;;
        2|3) [[ $2 =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] ;;
        4|5) [[ $2 =~ ^[0-9]+$ ]] ;;
        *) return 1 ;;
    esac
}

# Read only our own snapshot, never evaluate configuration as shell input.
nx_tune_load() {
    local i key old val
    if [[ ! -e $conf && ! -L $conf ]]; then
        [[ ! -e $(nx_receipt "$conf") ]] || { ui_err '调优文件缺失，已保留安装记录'; return 1; }
        return 0
    fi
    nx_owned "$conf" || { ui_err '调优文件归属不明或已修改'; return 1; }
    for i in "${!nx_tune_keys[@]}"; do
        key=${nx_tune_keys[i]}
        old=$(awk -v k="$key" '$1=="#" && $2=="original" && $3==k {sub(/^# original [^ ]+ /,"");print}' "$conf")
        val=$(awk -v k="$key" '$1==k && $2=="=" {sub(/^[^ ]+ = /,"");print}' "$conf")
        [[ -n $old || -n $val ]] || continue
        nx_tune_valid "$i" "$old" && nx_tune_valid "$i" "$val" || return 1
        original[i]=$old applied[i]=$val
    done
}

nx_tune_write() {
    sysctl -w "$1=$2" >/dev/null 2>&1 && [[ $(nx_tune_get "$1") == "$2" ]]
}

nx_tune_rollback() {
    local i key failed=0
    for i in "${changed[@]}"; do
        key=${nx_tune_keys[i]}
        [[ $(nx_tune_get "$key") == "${before[i]}" ]] && continue
        nx_tune_write "$key" "${before[i]}" || { ui_err "请手动检查 $key"; failed=1; }
    done
    if (( ! failed )); then ui_warn '已恢复本次操作前的参数'; fi
}

nx_tune_save() {
    local i key
    printf '# NexusNode %s\n' "$NX_ID" || return 1
    for i in "${!applied[@]}"; do
        key=${nx_tune_keys[i]}
        printf '# original %s %s\n%s = %s\n' "$key" "${original[i]}" "$key" "${applied[i]}" || return 1
    done
}

nx_tune_change() (
    local mode=$1 conf=${NX_SYSCTL%.conf}-tuning.conf i key value mem cap alg tmp='' previous='' answer
    local -a original=() applied=() before=() wanted=() changed=() selected=()
    nx_load_id || { ui_err '未找到可信安装标识'; exit 1; }
    exec 8< "$NX_STATE" || exit 1
    flock -n 8 || { ui_err '无法锁定调优操作，请检查 flock 或稍后重试'; exit 1; }
    nx_tune_load || exit 1
    case $mode in
        restore|cleanup) selected=("${!applied[@]}") ;;
        bbr|fq_codel|fq_pie) selected=(0 1) ;;
        mild|fast) selected=(0 1 2 3) ;;
        udp) selected=(4 5) ;;
        *) ui_err '未知调优方案'; exit 1 ;;
    esac
    if [[ $mode == mild || $mode == fast || $mode == udp ]]; then
        mem=$(nx_tune_memory) || { ui_warn '无法读取内存，已取消'; exit 1; }
        if (( mem <= 128 )); then ui_warn '小内存环境建议只开启 BBR + FQ'; exit 1; fi
        if (( mem < 384 )); then cap=4
        elif (( mem < 768 )); then cap=8
        elif (( mem < 1536 )); then cap=16
        else cap=32; fi
        if [[ $mode == fast ]]; then cap=$((cap*2)); fi
        cap=$((cap*1048576))
    fi
    # Do not persist stale values for a different profile after external changes.
    if [[ $mode != cleanup && $mode != restore ]]; then
        for i in "${!applied[@]}"; do
            if [[ $(nx_tune_get "${nx_tune_keys[i]}") != "${applied[i]}" ]]; then
                ui_warn "${nx_tune_labels[i]} 已被修改，请先恢复调优配置"; exit 1
            fi
        done
    fi
    for i in "${selected[@]}"; do
        key=${nx_tune_keys[i]}
        value=$(nx_tune_get "$key") && nx_tune_valid "$i" "$value" || { ui_err "无法读取 $key"; exit 1; }
        before[i]=$value
        if [[ -n ${applied[i]:-} && $value != "${applied[i]}" ]]; then
            ui_warn "保留外部变更  ${nx_tune_labels[i]}"
            case $mode in restore|cleanup) continue ;; *) exit 1 ;; esac
        fi
        original[i]=${original[i]:-$value}
        if [[ $mode == restore || $mode == cleanup ]]; then wanted[i]=${original[i]}
        else
            case $i in
                0) wanted[i]=bbr ;;
                1) case $mode in fq_codel|fq_pie) wanted[i]=$mode ;; *) wanted[i]=fq ;; esac ;;
                2|3|4|5)
                    value=${original[i]}
                    if (( ${value##* } < cap )); then
                        if (( i < 4 )); then value="${value% *} $cap"; else value=$cap; fi
                    fi
                    wanted[i]=$value ;;
            esac
        fi
        [[ ${wanted[i]} != "${before[i]}" ]] || continue
        if [[ $mode != cleanup ]]; then nx_tune_preview "$i" "${before[i]}" "${wanted[i]}"; fi
    done
    if [[ $mode == cleanup || $mode == restore ]]; then
        if (( ! ${#applied[@]} )); then ui_info '没有可恢复的调优记录'; exit 0; fi
    else
        local pending=0
        for i in "${!wanted[@]}"; do if [[ ${wanted[i]} != "${before[i]}" ]]; then pending=1; fi; done
        if (( ! pending )); then ui_info '当前参数已满足要求'; exit 0; fi
    fi
    if [[ $mode != cleanup ]]; then
        ui_rule
        ui_warn '影响整机网络，保留已有网卡队列。'
        if [[ $mode == fast ]]; then ui_warn '高吞吐模式可能增加内存压力。'; fi
        printf '  %s❯%s 确认应用？[y/N]  ' "$C_CYAN" "$C_RESET"
        read -r answer && [[ $answer == [yY] || $answer == yes ]] || { ui_info '已取消'; exit 0; }
    fi
    if [[ ${wanted[0]:-} == bbr && ${before[0]:-} != bbr ]]; then
        alg=$(nx_tune_get net.ipv4.tcp_available_congestion_control) || alg=''
        if [[ " $alg " != *' bbr '* ]]; then
            modprobe tcp_bbr >/dev/null 2>&1 || { ui_err '当前内核无法加载 BBR'; exit 1; }
        fi
    fi
    if [[ -f $conf ]]; then
        (( ${#applied[@]} > 0 )) && nx_owned "$conf" || exit 1
        previous=$(mktemp "${conf}.old.XXXXXX") || exit 1
        rm -f "$previous" && ln "$conf" "$previous" || exit 1
    else (( ${#applied[@]} == 0 )) && nx_available "$conf" || exit 1; fi
    trap '[[ -z $tmp ]] || rm -f "$tmp"; [[ -z $previous ]] || rm -f "$previous"' EXIT
    trap '' INT HUP TERM
    for i in "${!wanted[@]}"; do
        key=${nx_tune_keys[i]}
        [[ ${before[i]} != "${wanted[i]}" ]] || continue
        if [[ $(nx_tune_get "$key") != "${before[i]}" ]]; then
            ui_err '系统参数已变化，操作中止'; nx_tune_rollback; exit 1
        fi
        changed+=("$i")
        if ! nx_tune_write "$key" "${wanted[i]}"; then
            ui_err "未能设置 $key"; nx_tune_rollback; exit 1
        fi
        applied[i]=${wanted[i]}
    done
    if [[ $mode == restore || $mode == cleanup ]]; then
        nx_remove "$conf" || { nx_tune_rollback; exit 1; }
        ui_ok '已撤销本项目的网络调优'
    else
        if ! tmp=$(mktemp "${conf}.new.XXXXXX") || ! nx_tune_save > "$tmp" || ! mv -f "$tmp" "$conf"; then
            nx_tune_rollback; exit 1
        fi
        if ! nx_record "$conf"; then
            if [[ -n $previous ]]; then mv -f "$previous" "$conf"; else rm -f "$conf"; fi
            nx_tune_rollback; exit 1
        fi
        ui_ok '已写入并校验网络参数'
        ui_info '已有连接及网卡队列可能保持原值。'
    fi
)

nx_tune_cleanup() {
    local conf=${NX_SYSCTL%.conf}-tuning.conf
    if [[ -e $conf || -L $conf || -e $(nx_receipt "$conf") ]]; then nx_tune_change cleanup; fi
}

nx_tune_menu() {
    ui_title '网络性能调优'
    nx_tune_status
    ui_rule
    printf '\n'
    ui_option 1 'BBR + FQ' '仅调整拥塞控制与默认队列' default
    ui_option 2 '温和调优' 'BBR + FQ · 按内存调节 TCP'
    ui_option 3 '高吞吐调优' '提高 TCP 上限 · 慎用'
    ui_option 4 'UDP / QUIC 调优' 'Hy2 · TUIC'
    ui_option 5 '切换 BBR 队列' 'FQ_CODEL · FQ_PIE'
    printf '\n'
    ui_option 6 '恢复调优前配置' '保留外部改动' danger
}

nx_tune() {
    local choice mode=${1:-}
    case $mode in
        status) ui_title '网络性能调优'; nx_tune_status; return ;;
        bbr|mild|fast|udp|restore) ui_title '网络性能调优'; nx_tune_change "$mode"; return ;;
        '') ;;
        *) ui_err '用法  nx tune [status|bbr|mild|fast|udp|restore]'; return 1 ;;
    esac
    while true; do
        nx_tune_menu
        ui_menu_read 0 choice
        case $choice in
            1) mode=bbr ;; 2) mode=mild ;; 3) mode=fast ;; 4) mode=udp ;;
            5) ui_title '切换 BBR 队列'
               ui_option 1 'BBR + FQ_CODEL'; ui_option 2 'BBR + FQ_PIE'
               ui_menu_read 0 choice
               case $choice in 1) mode=fq_codel ;; 2) mode=fq_pie ;; *) continue ;; esac ;;
            6) mode=restore ;; 0) return 0 ;; *) ui_warn '无效选项'; ui_pause; continue ;;
        esac
        ui_title '网络性能调优'
        nx_tune_change "$mode"
        ui_pause
    done
}
