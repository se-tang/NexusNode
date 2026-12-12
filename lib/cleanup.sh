#!/usr/bin/env bash
# All candidates come from fixed paths. Missing or mismatched receipts never
# authorize stopping a service, following a symlink or removing a directory tree.

nx_remove_service() {
    local svc=$1 unit="$NX_SYSTEMD/$1.service" init="$NX_OPENRC/$1" file
    if [[ ! -e $unit && ! -L $unit && ! -e $init && ! -L $init ]]; then
        if [[ -e $(nx_receipt "$unit") || -e $(nx_receipt "$init") || -e $NX_RUN/$svc-$NX_ID.pid ]]; then
            ui_warn "服务文件丢失，保留相关资源  $svc"
            return 1
        fi
        return 0
    fi
    nx_guard_service "$svc" || return 1
    if [[ $INIT_SYSTEM == systemd ]]; then
        systemctl stop "$svc.service" && systemctl disable "$svc.service" &&
            nx_remove "$unit" && systemctl daemon-reload || return 1
    else
        file="$NX_RUN/$svc-$NX_ID.pid"
        if [[ -d $NX_RUN/openrc ]]; then
            if [[ -f $file ]]; then rc-service "$svc" stop || return 1; fi
            if [[ -L /etc/runlevels/default/$svc ]]; then rc-update del "$svc" default || return 1; fi
            [[ ! -e $file ]] || return 1
        else
            nx_background stop "$svc" || return 1
        fi
        nx_remove "$init" || return 1
    fi
    ui_ok "已停止并移除  $svc"
}

nx_trim() {
    if nx_owned "$1" dir; then nx_remove "$1" dir; fi
}

nx_remove_component() {
    local key=$1 dir f sub failed=0
    local -a files=()
    case $key in
        xray) dir=$NEXUS_DIR/xray; files=("$NEXUS_BIN"/{xray,geoip.dat,geosite.dat}) ;;
        singbox) dir=$NEXUS_DIR/sing-box; files=("$NEXUS_BIN/sing-box") ;;
        warp) dir=$NEXUS_DIR/warp; files=("$NEXUS_BIN"/{wgcf,wireproxy} "$dir"/{wgcf-account.toml,wgcf-profile.conf,wireproxy.conf}) ;;
        *) return 1 ;;
    esac
    if [[ $key != warp ]]; then
        files+=("$dir/config.json")
        for f in "$NEXUS_DIR/links/${key}_"*.txt "$dir"/certs/*/{cert,key}.pem; do
            if [[ -e $f || -L $f ]]; then files+=("$f"); fi
        done
    fi
    # A replaced binary or config invalidates the component before any stop.
    for f in "${files[@]}"; do nx_available "$f" || return 1; done
    nx_remove_service "nexus-$key" || { ui_warn "未清理组件  $key"; return 1; }
    if [[ $key == singbox ]]; then nx_clear_hops || failed=1; fi
    for f in "${files[@]}"; do nx_remove "$f" || failed=1; done
    nx_remove "$NX_STATE/log/nexus-$key.log" inode || failed=1
    for sub in "$dir"/certs/* "$dir/certs" "$dir"; do nx_trim "$sub" || failed=1; done
    return "$failed"
}

uninstall_core() {
    case $1 in xray|singbox) ;; *) ui_err '请选择 xray 或 singbox'; return 1 ;; esac
    nx_load_id || { ui_warn '未找到可信安装标识，未执行卸载。'; return 1; }
    if nx_remove_component "$1"; then
        local socks_failed=0
        if declare -F load_socks_outbound >/dev/null 2>&1; then
            load_socks_outbound
            if [[ ( $1 == xray && ( $SOCKS_OUT_SCOPE == xray || $SOCKS_OUT_SCOPE == xray-* ) ) ||
                  ( $1 == singbox && ( $SOCKS_OUT_SCOPE == singbox || $SOCKS_OUT_SCOPE == sb-* ) ) ]]; then
                nx_remove "$SOCKS_CONF" || socks_failed=1
            fi
        fi
        if (( socks_failed )); then
            ui_warn "$1 已卸载，但专属 SOCKS5 配置未通过归属校验已保留，请手动检查 ${SOCKS_CONF}"
            return 1
        fi
        ui_ok "$1 的已登记资源已清理"
    else
        ui_warn '部分资源已保留。'
        return 1
    fi
}

uninstall_all() {
    local key f failed=0
    nx_load_id || { ui_warn '未找到可信安装标识，未执行卸载。'; return 1; }
    ui_title '卸载清理'
    # Keep a usable entry point for retries if the installation was changed.
    for f in "$NX_COMMANDS/nexus" "$NX_COMMANDS/nx"; do
        if [[ -e $(nx_receipt "$f") ]]; then nx_available "$f" link || return 1; fi
    done
    for f in "${nx_app_files[@]}" .version; do
        if [[ -e $(nx_receipt "$NX_APP/$f") ]]; then nx_available "$NX_APP/$f" || return 1; fi
    done
    nx_retire_old_module || return 1
    nx_tune_cleanup || return 1
    for key in xray singbox warp; do nx_remove_component "$key" || failed=1; done
    if (( failed )); then ui_warn '部分资源已保留，管理命令和安装记录仍可用于重试。'; return 1; fi
    for f in "$NX_SYSCTL" "$NEXUS_DIR/socks_outbound.conf"; do nx_remove "$f" || failed=1; done
    # Older installs registered an empty backup directory. Only trim it if still empty.
    for f in "$NEXUS_DIR"/{links,backup} "$NEXUS_DIR" "$NEXUS_BIN"; do nx_trim "$f" || failed=1; done
    if (( failed )); then ui_warn '部分文件已保留，安装记录未删除。'; return 1; fi
    for f in "$NX_COMMANDS/nexus" "$NX_COMMANDS/nx"; do
        if [[ -e $(nx_receipt "$f") ]]; then nx_remove "$f" link || failed=1; fi
    done
    if (( failed )); then ui_warn '部分文件已保留，安装记录未删除。'; return 1; fi
    for f in "${nx_app_files[@]}" .version; do
        if [[ -e $(nx_receipt "$NX_APP/$f") ]]; then nx_remove "$NX_APP/$f" || failed=1; fi
    done
    for f in "$NX_APP"/{core,lib,modules} "$NX_APP" "${NX_APP%/*}"; do nx_trim "$f" || failed=1; done
    local update_dir="$NX_STATE/.panel-$NX_ID"
    if [[ -d $update_dir && ! -L $update_dir && -O $update_dir && $(stat -c %a "$update_dir") == 700 ]]; then
        rm -f "$update_dir"/{mode,stable}
        rmdir "$update_dir" 2>/dev/null || failed=1
    fi
    nx_remove "$NEXUS_LOG" inode || failed=1
    nx_trim "$NX_STATE/log" || failed=1
    if (( failed )) || ! rmdir "$NX_STATE/receipts" 2>/dev/null; then
        ui_warn "有未清理的资源，已保留安装标识  $NX_STATE"
        return 1
    fi
    rm -f "$NX_STATE/owner" && rmdir "$NX_STATE" || return 1
    ui_ok '已清理本次安装登记的服务和文件。'
    ui_info '共享程序、系统账户和未登记资源已保留。'
}

nx_confirm() {
    local answer
    ui_warn "$1"
    printf '  %s确认执行？ [y/N]%s ' "$C_RED" "$C_RESET"
    read -r answer && [[ $answer == [yY] || $answer == yes ]]
}

nx_delete_node() {
    local link=$1 name=${1##*/} key mode port dir field cfg tmp count node_tag=""
    [[ $name =~ ^(xray|singbox)_([a-z0-9-]+)_([1-9][0-9]{0,4})\.txt$ ]] || { ui_warn '无法识别节点，已保留。'; return 1; }
    key=${BASH_REMATCH[1]}; mode=${BASH_REMATCH[2]}; port=${BASH_REMATCH[3]}
    if [[ $key == xray ]]; then dir=xray; field=port; node_tag="xray-${mode}-${port}"
    else dir=sing-box; field=listen_port; node_tag="sb-${mode}-${port}"; fi
    cfg="$NEXUS_DIR/$dir/config.json"
    if ! nx_owned "$link" || ! nx_owned "$cfg" || ! nx_guard_service "nexus-$key"; then
        ui_warn '节点或服务归属不明，已取消删除。'; return 1
    fi
    count=$(jq -er --arg k "$field" --argjson p "$port" '
        .inbounds | select(type == "array" and (map(select(.[$k] == $p)) | length) == 1) | length' "$cfg") || {
        ui_warn '配置无法读取或端口不唯一，已取消删除。'; return 1;
    }
    if [[ $count == 1 ]]; then
        if nx_confirm '这是最后一个节点，将同时卸载对应内核。'; then uninstall_core "$key"; fi
        return
    fi
    nx_confirm "删除节点 ${name%.txt}？" || return 0
    tmp=$(mktemp "$cfg.XXXXXX") || return 1
    if ! jq --arg k "$field" --argjson p "$port" '.inbounds |= map(select(.[$k] != $p))' "$cfg" > "$tmp" ||
       ! chown "$NEXUS_USER" "$tmp" || ! chmod 600 "$tmp" || ! mv "$tmp" "$cfg"; then
        rm -f "$tmp"; ui_err '更新配置失败。'; return 1
    fi
    nx_record "$cfg" && nx_remove "$link" || return 1
    if [[ $key == singbox ]]; then
        for tmp in "$NEXUS_DIR/$dir/certs/$port"/{cert,key}.pem; do nx_remove "$tmp" || return 1; done
        nx_trim "$NEXUS_DIR/$dir/certs/$port" || return 1
        nx_clear_hops "$port" || return 1
    fi
    if declare -F load_socks_outbound >/dev/null 2>&1; then
        load_socks_outbound
        if [[ "$SOCKS_OUT_SCOPE" == "$node_tag" ]]; then
            if ! nx_remove "$SOCKS_CONF"; then
                ui_err "节点 ${name%.txt} 已移除，但清理专属 SOCKS5 配置失败。"
                return 1
            fi
            if apply_all_routing; then
                ui_ok "已删除节点 ${name%.txt} 并清理其专属 SOCKS5 出口规则"
                return 0
            else
                ui_err "节点 ${name%.txt} 已移除，但路由同步或服务重启失败，请检查日志。"
                return 1
            fi
        fi
    fi
    service_ctl restart "nexus-$key" && ui_ok "已删除节点 ${name%.txt}" || { ui_err '配置已更新，服务重启失败。'; return 1; }
}

# Only remove rules with this install's unique name/tag, never a shared table.
nx_clear_hops() {
    local f port backend start end table tool
    for f in "$NX_STATE"/hop-*; do
        [[ -e $f || -L $f ]] || continue
        port=${f##*-}
        [[ -z ${1:-} || $port == "$1" ]] || continue
        [[ $port =~ ^[0-9]+$ ]] && nx_owned "$f" && read -r backend start end < "$f" || return 1
        table="nx_${NX_ID}_${port}"
        case $backend in
            nft)
                local tables
                tables=$(nft list tables) || return 1
                if grep -Fxq "table inet $table" <<< "$tables"; then nft delete table inet "$table" || return 1; fi ;;
            iptables)
                local -a args=(-p udp --dport "$start:$end" -m comment --comment "$table" -j REDIRECT --to-ports "$port")
                command -v iptables >/dev/null || return 1
                for tool in iptables ip6tables; do
                    command -v "$tool" >/dev/null || continue
                    if "$tool" -t nat -C PREROUTING "${args[@]}" 2>/dev/null; then
                        "$tool" -t nat -D PREROUTING "${args[@]}" || return 1
                    fi
                done ;;
            *) return 1 ;;
        esac
        nx_remove "$f" || return 1
    done
}
