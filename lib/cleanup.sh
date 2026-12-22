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
    # A receipt for the other init system would otherwise survive removal.
    if [[ ! -e $unit && -e $(nx_receipt "$unit") ]] || [[ ! -e $init && -e $(nx_receipt "$init") ]]; then
        ui_warn "服务文件丢失，保留相关资源  $svc"
        return 1
    fi
    nx_guard_service "$svc" "${2:-existing}" || return 1
    [[ ${2:-} != check ]] || return 0
    if [[ $INIT_SYSTEM == systemd ]]; then
        systemctl stop "$svc.service" && systemctl disable "$svc.service" || return 1
    else
        file="$NX_RUN/$svc-$NX_ID.pid"
        if [[ -d $NX_RUN/openrc ]]; then
            if [[ -f $file ]] && ! rc-service "$svc" stop; then
                # A crashed service may refuse a normal stop. Only a dead pid is cleared.
                nx_pidfile_stale "$file" || return 1
                # Keep the service definition for a retry if OpenRC cannot reset its state.
                rc-service "$svc" zap >/dev/null 2>&1 || return 1
            fi
            if [[ -L /etc/runlevels/default/$svc ]]; then rc-update del "$svc" default || return 1; fi
            if [[ -e $file ]] && nx_pidfile_stale "$file"; then rm -f "$file" || return 1; fi
            [[ ! -e $file ]] || return 1
        else
            nx_background stop "$svc" || return 1
        fi
    fi
    # Retain the service definition for a retry until dependency cleanup succeeds.
    if [[ ${2:-} == stop ]]; then return 0; fi
    nx_finish_service_removal "$svc"
}

nx_finish_service_removal() {
    local svc=$1 unit="$NX_SYSTEMD/$1.service" init="$NX_OPENRC/$1"
    if [[ $INIT_SYSTEM == systemd ]]; then
        [[ -e $unit || -L $unit ]] || return 0
        nx_remove "$unit" && systemctl daemon-reload || return 1
    else
        [[ -e $init || -L $init ]] || return 0
        nx_remove "$init" || return 1
    fi
    ui_ok "已停止并移除  $svc"
}

nx_trim() {
    if [[ ! -e $1 && ! -L $1 ]] || nx_owned "$1" dir; then nx_remove "$1" dir; fi
}

nx_remove_component() {
    local key=$1 dir f sub failed=0 action=${2:-remove} exclusive=${3:-}
    local -a files=()
    case $key in
        xray) dir=$NEXUS_DIR/xray; files=("$NEXUS_BIN"/{xray,geoip.dat,geosite.dat}) ;;
        singbox) dir=$NEXUS_DIR/sing-box; files=("$NEXUS_BIN/sing-box") ;;
        warp) dir=$NEXUS_DIR/warp; files=("$NEXUS_BIN"/{wgcf,wireproxy} "$dir"/{wgcf-account.toml,wgcf-profile.conf,wireproxy.conf}) ;;
        tsubasa)
            dir=$NEXUS_DIR/tsubasa
            files=("$NEXUS_BIN/tsubasa-tun" "$dir/exit.toml" "$dir/peers.toml" "$dir/certs/cert.pem" "$dir/certs/key.pem"
                   "$dir/licenses/LICENSE" "$dir/licenses/NOTICE" "$dir/licenses/THIRD-PARTY-LICENSES.txt")
            ;;
        *) return 1 ;;
    esac
    if [[ $key == tsubasa ]]; then
        for f in "$NEXUS_DIR/links/tsubasa_"*.txt; do
            if [[ -e $f || -L $f ]]; then files+=("$f"); fi
        done
    elif [[ $key != warp ]]; then
        files+=("$dir/config.json")
        # Reconcile legitimately renewed legacy ACME certs before availability check so direct CLI uninstall matches panel uninstall
        if [[ $key == xray ]] && declare -F nx_cert_validate_pair >/dev/null 2>&1 && declare -F nx_acme_find_verified_conf >/dev/null 2>&1; then
            local csub cdom
            for csub in "$dir"/certs/*; do
                [[ -d $csub && ! -L $csub ]] || continue
                cdom=${csub##*/}
                if [[ -f "$csub/cert.pem" && -f "$csub/key.pem" && -e $(nx_receipt "$csub/cert.pem") && -e $(nx_receipt "$csub/key.pem") ]] &&
                   { ! nx_owned "$csub/cert.pem" || ! nx_owned "$csub/key.pem"; }; then
                    if nx_cert_validate_pair "$csub/cert.pem" "$csub/key.pem" "$cdom" 0 &&
                       nx_acme_find_verified_conf "$cdom" "$csub/cert.pem" "$csub/key.pem" 1 >/dev/null; then
                        nx_record "$csub/cert.pem" 2>/dev/null || true
                        nx_record "$csub/key.pem" 2>/dev/null || true
                    fi
                fi
            done
        fi
        for f in "$NEXUS_DIR/links/${key}_"*.txt "$dir"/certs/*/{cert,key}.pem; do
            if [[ -e $f || -L $f ]]; then files+=("$f"); fi
        done
    fi
    # A replaced binary or config invalidates the component before any stop.
    for f in "${files[@]}"; do nx_available "$f" || return 1; done
    nx_available "$NX_STATE/log/nexus-$key.log" inode || return 1
    if [[ $key == singbox ]]; then
        nx_available "$NX_STATE/log/hops_restore.status" inode && nx_check_hops_for_removal || return 1
    fi
    if [[ -n $exclusive ]]; then nx_available "$exclusive" || return 1; fi
    if [[ $action == check ]]; then
        nx_remove_service "nexus-$key" check
        return $?
    fi
    nx_remove_service "nexus-$key" stop || { ui_warn "无法停止或禁用服务，请检查 nexus-$key"; return 1; }
    # SIGTERM lets the daemon release its rules. Generic names/comments cannot
    # distinguish our network objects from those of an independent installation.
    if [[ $key == tsubasa && -f $dir/exit.toml && -n $(nx_tsubasa_residue) ]]; then
        ui_warn '检测到同名网卡或网络规则，无法确认归属，已保留。请核对 tsub0 和 tsubasa 网关规则。'
    fi
    # Keep the config and link available for a retry if a dependency cannot be removed.
    if [[ $key == singbox ]] && ! nx_clear_hops; then
        ui_warn '清理端口跳跃失败，sing-box 已停止。检查规则后可重新删除节点或卸载内核。'
        return 1
    fi
    if [[ -n $exclusive ]] && ! nx_remove "$exclusive"; then
        ui_warn "服务已停止，专属出口清理失败，请检查后重试  $exclusive"
        return 1
    fi
    if [[ $key == xray ]] && declare -F nx_acme_detach_domain >/dev/null 2>&1; then
        local csub cdom
        for csub in "$dir"/certs/*; do
            [[ -d $csub && ! -L $csub ]] || continue
            cdom=${csub##*/}
            nx_acme_detach_domain "$cdom" "$csub/cert.pem" "$csub/key.pem" || {
                ui_warn "服务已停止，证书续期关联清理失败，请检查后重试  $csub"; return 1
            }
        done
    fi
    nx_finish_service_removal "nexus-$key" || { ui_warn "移除服务定义失败，请重试卸载  nexus-$key"; return 1; }
    for f in "${files[@]}"; do nx_remove "$f" || { ui_warn "文件未移除，请检查后重试  $f"; failed=1; }; done
    nx_remove "$NX_STATE/log/nexus-$key.log" inode || failed=1
    if [[ $key == singbox ]]; then nx_remove "$NX_STATE/log/hops_restore.status" inode || failed=1; fi
    # Backups kept by failed deploys or deletions of this core would keep its directory alive.
    if [[ $key != warp ]]; then nx_clear_recovery "$key" || failed=1; fi
    if [[ $key == tsubasa ]]; then
        for sub in "$dir/certs" "$dir/licenses" "$dir"; do nx_trim "$sub" || failed=1; done
    else
        for sub in "$dir"/certs/* "$dir/certs" "$dir"; do nx_trim "$sub" || failed=1; done
    fi
    return "$failed"
}

_nx_extract_raw_socks_scope() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    if grep -q '^[[:space:]]*{' "$file" 2>/dev/null; then
        jq -r '.scope // empty' "$file" 2>/dev/null || { ui_warn '无法读取 SOCKS5 作用范围。' >&2; return 1; }
    else
        awk -F= '/^SOCKS_OUT_SCOPE=/{print $2; exit}' "$file" 2>/dev/null | tr -d "\"'\r\n"
    fi
}

uninstall_core() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock uninstall_core "$@"; return $?; fi
    case $1 in xray|singbox|tsubasa) ;; *) ui_err '请选择 xray、singbox 或 tsubasa'; return 1 ;; esac
    nx_load_id || { ui_warn '未找到可信安装标识，未执行卸载。'; return 1; }
    local socks=${SOCKS_CONF:-$NEXUS_DIR/socks_outbound.conf} scope='' exclusive=''
    if [[ -e $socks || -L $socks ]]; then
        [[ -f $socks && ! -L $socks ]] || { ui_warn "出口配置类型异常，请核对路径  $socks"; return 1; }
        scope=$(_nx_extract_raw_socks_scope "$socks") || return 1
        if [[ ( $1 == xray && ( $scope == xray || $scope == xray-* ) ) ||
              ( $1 == singbox && ( $scope == singbox || $scope == sb-* ) ) ]]; then
            if ! nx_owned "$socks"; then
                ui_warn "专属 SOCKS5 配置未通过归属校验已保留，已取消卸载  $socks"
                return 1
            fi
            exclusive=$socks
        elif [[ -z $scope ]] && ! nx_owned "$socks"; then
            ui_warn "无法确认 SOCKS5 配置归属，已取消卸载  $socks"
            return 1
        fi
    fi
    if nx_remove_component "$1" remove "$exclusive"; then
        ui_ok "$1 的已登记资源已清理"
    else
        ui_warn "部分资源已保留，处理后可用 nx rm $1 重试。"
        return 1
    fi
}

# Check even hidden entries before removing anything the user needs for a retry.
nx_panel_preflight() {
    local dir f rel parent=${NX_APP%/*}
    local -A files=()
    for rel in "${nx_app_files[@]}" .version modules/migrate.sh; do files["$NX_APP/$rel"]=1; done
    for dir in "$parent" "$NX_APP" "$NX_APP"/{core,lib,modules}; do
        [[ -e $dir || -L $dir ]] || continue
        nx_plain_path "$dir" && [[ -d $dir && -r $dir && -x $dir ]] || { ui_warn "面板路径或权限异常，请核对  $dir"; return 1; }
        if [[ -e $(nx_receipt "$dir") ]]; then nx_owned "$dir" dir || { ui_warn "面板目录归属异常，请核对  $dir"; return 1; }; fi
        # A pre-existing /opt/NexusNode can be shared. We never trim it.
        if [[ $dir == "$parent" ]] && ! nx_owned "$parent" dir; then continue; fi
        for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
            [[ -e $f || -L $f ]] || continue
            case "$f" in
                "$NX_APP"|"$NX_APP/core"|"$NX_APP/lib"|"$NX_APP/modules") continue ;;
            esac
            if [[ -z ${files[$f]+x} ]] || ! nx_owned "$f"; then
                ui_warn "面板目录有未登记或已变更的文件，已保留  $f"
                return 1
            fi
        done
    done
}

# Preflight check before stopping services or deleting entrypoints in uninstall_all.
# Detects leftover upgrade/geodata backups, unknown files in NX_STATE, and orphaned receipts.
nx_uninstall_preflight() {
    local f base rec key dir entry blocked=0
    local -A known_receipts=()
    nx_panel_preflight || return 1
    for key in xray singbox tsubasa warp; do nx_remove_component "$key" check || return 1; done
    for f in "$NX_SYSCTL" "${NX_SYSCTL%.conf}-tuning.conf" "$NEXUS_DIR/socks_outbound.conf"; do
        nx_available "$f" || return 1
    done
    nx_available "$NEXUS_LOG" inode || return 1
    dir="$NX_STATE/.panel-$NX_ID"
    if [[ -e $dir || -L $dir ]]; then
        [[ -d $dir && ! -L $dir && -O $dir && $(stat -c %a "$dir") == 700 ]] || { ui_warn "请核对更新目录的归属和权限（应为 700）  $dir"; return 1; }
        for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
            [[ -e $f || -L $f ]] || continue
            [[ ( $f == "$dir/mode" || $f == "$dir/stable" ) && -f $f && ! -L $f ]] || {
                ui_warn "更新目录中有未识别的文件，请等待更新结束或人工核对后重试  $f"; return 1
            }
        done
    fi

    # Recovery directories this install registered are removed with it; anything else stops uninstall.
    local -A recovery=()
    while IFS= read -r f; do [[ -n $f ]] && recovery["$f"]=1; done < <(nx_recovery_dirs all)

    # 1. Check unknown entries in $NX_STATE before touching any service or command
    for f in "$NX_STATE"/* "$NX_STATE"/.*; do
        [[ -e $f || -L $f ]] || continue
        [[ -z ${recovery[$f]+x} ]] || continue
        base=${f##*/}
        case "$base" in
            .|..|owner|receipts|bin|log|.tx.lock|.tx.lock.d|.tune.lock|.update.lock|hop-*|".panel-$NX_ID")
                continue
                ;;
            upgrade.*|geodata.*|.previous.*|delete.*|download.*)
                ui_warn "发现未清理的恢复文件，请人工确认后处理  $f"
                blocked=1
                ;;
            *)
                ui_warn "发现未知状态文件或目录，已保留并中止卸载  $f"
                blocked=1
                ;;
        esac
    done

    # 2. Check for orphaned receipts in $NX_STATE/receipts not belonging to any known managed path
    local -a known_paths=(
        "$NX_COMMANDS/nexus" "$NX_COMMANDS/nx"
        "$NX_SYSTEMD/nexus-xray.service" "$NX_SYSTEMD/nexus-singbox.service" "$NX_SYSTEMD/nexus-warp.service"
        "$NX_SYSTEMD/nexus-tsubasa.service"
        "$NX_OPENRC/nexus-xray" "$NX_OPENRC/nexus-singbox" "$NX_OPENRC/nexus-warp"
        "$NX_OPENRC/nexus-tsubasa"
        "$NX_SYSCTL" "${NX_SYSCTL%.conf}-tuning.conf" "$NEXUS_DIR/socks_outbound.conf"
        "$NEXUS_DIR" "$NEXUS_DIR/links" "$NEXUS_DIR/backup"
        "$NEXUS_DIR/xray" "$NEXUS_DIR/xray/certs" "$NEXUS_DIR/xray/config.json"
        "$NEXUS_DIR/sing-box" "$NEXUS_DIR/sing-box/certs" "$NEXUS_DIR/sing-box/config.json"
        "$NEXUS_DIR/warp" "$NEXUS_DIR/warp/wgcf-account.toml" "$NEXUS_DIR/warp/wgcf-profile.conf" "$NEXUS_DIR/warp/wireproxy.conf"
        "$NEXUS_DIR/tsubasa" "$NEXUS_DIR/tsubasa/certs" "$NEXUS_DIR/tsubasa/licenses"
        "$NEXUS_DIR/tsubasa/exit.toml" "$NEXUS_DIR/tsubasa/peers.toml"
        "$NEXUS_DIR/tsubasa/certs/cert.pem" "$NEXUS_DIR/tsubasa/certs/key.pem"
        "$NEXUS_DIR/tsubasa/licenses/LICENSE" "$NEXUS_DIR/tsubasa/licenses/NOTICE" "$NEXUS_DIR/tsubasa/licenses/THIRD-PARTY-LICENSES.txt"
        "$NEXUS_BIN" "$NEXUS_BIN/xray" "$NEXUS_BIN/geoip.dat" "$NEXUS_BIN/geosite.dat"
        "$NEXUS_BIN/sing-box" "$NEXUS_BIN/wgcf" "$NEXUS_BIN/wireproxy" "$NEXUS_BIN/tsubasa-tun"
        "$NX_STATE/log" "$NEXUS_LOG" "$NX_STATE/log/hops_restore.status"
        "$NX_STATE/log/nexus-xray.log" "$NX_STATE/log/nexus-singbox.log" "$NX_STATE/log/nexus-warp.log"
        "$NX_STATE/log/nexus-tsubasa.log"
        "${NX_APP%/*}" "$NX_APP" "$NX_APP/core" "$NX_APP/lib" "$NX_APP/modules"
        "$NX_APP/modules/migrate.sh" "$NX_APP/.version"
        "${!recovery[@]}"
    )
    for f in "${nx_app_files[@]}"; do
        known_paths+=("$NX_APP/$f")
    done
    for f in "$NEXUS_DIR"/links/{xray,singbox,tsubasa}_*.txt \
             "$NEXUS_DIR"/xray/certs/* "$NEXUS_DIR"/xray/certs/*/{cert,key}.pem \
             "$NEXUS_DIR"/sing-box/certs/* "$NEXUS_DIR"/sing-box/certs/*/{cert,key}.pem \
             "$NX_STATE"/hop-*; do
        [[ -e $f || -L $f ]] && known_paths+=("$f")
    done
    # Only directories we created are trimmed. Shared parents may contain unrelated data.
    local -A allowed=()
    for f in "${known_paths[@]}"; do
        allowed["$f"]=1
        rec=$(nx_receipt "$f" 2>/dev/null || true)
        [[ -n $rec ]] && known_receipts["${rec##*/}"]=1
    done
    for dir in "$NEXUS_DIR" "$NEXUS_DIR"/{links,backup,xray,sing-box,warp} \
               "$NEXUS_DIR/tsubasa" "$NEXUS_DIR/tsubasa/certs" "$NEXUS_DIR/tsubasa/licenses" \
               "$NEXUS_DIR"/{xray,sing-box}/certs{,/*} "$NEXUS_BIN" "$NX_STATE/log"; do
        [[ -e $dir || -L $dir ]] || continue
        [[ -d $dir && ! -L $dir ]] || { ui_warn "目录类型异常，请核对路径  $dir"; return 1; }
        if [[ ! -e $(nx_receipt "$dir") ]]; then
            [[ $dir != "$NEXUS_BIN" && $dir != "$NX_STATE/log" ]] || { ui_warn "缺少目录归属记录，请核对  $dir"; return 1; }
            continue
        fi
        nx_owned "$dir" dir || { ui_warn "目录归属已变化，请核对  $dir"; return 1; }
        for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
            [[ -e $entry || -L $entry ]] || continue
            if [[ -z ${allowed[$entry]+x} ]] || { [[ -d $entry ]] && ! nx_owned "$entry" dir; }; then
                ui_warn "受管目录有未登记的内容，已取消卸载  $entry"
                return 1
            fi
        done
    done
    for f in "$NX_STATE/receipts"/* "$NX_STATE/receipts"/.[!.]* "$NX_STATE/receipts"/..?*; do
        [[ -e $f || -L $f ]] || continue
        base=${f##*/}
        if [[ ! -f $f || -L $f || -z ${known_receipts[$base]+x} ]]; then
            ui_warn "发现孤立归属记录，已保留管理入口并中止卸载  $f"
            blocked=1
        fi
    done

    (( blocked == 0 ))
}

uninstall_all() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock uninstall_all "$@"; return $?; fi
    local key f failed=0
    nx_load_id || { ui_warn '未找到可信安装标识，未执行卸载。'; return 1; }
    ui_title '卸载清理'
    # Keep a usable entry point for retries if the installation was changed or has leftovers.
    for f in "$NX_COMMANDS/nexus" "$NX_COMMANDS/nx"; do
        if [[ -e $(nx_receipt "$f") ]]; then nx_available "$f" link || return 1; fi
    done
    for f in "${nx_app_files[@]}" .version; do
        if [[ -e $(nx_receipt "$NX_APP/$f") ]]; then nx_available "$NX_APP/$f" || return 1; fi
    done
    nx_uninstall_preflight || { ui_warn '卸载预检未通过，管理命令和安装记录均已保留，处理后可重试。'; return 1; }
    nx_retire_old_module || return 1
    nx_tune_cleanup || return 1
    for key in xray singbox tsubasa warp; do nx_remove_component "$key" || { failed=1; break; }; done
    if (( failed )); then ui_warn '部分资源已保留，管理命令和安装记录仍可用于重试。'; return 1; fi
    nx_clear_recovery all || { ui_warn '恢复记录未能清理，管理命令和安装记录仍可用于重试。'; return 1; }
    for f in "$NX_SYSCTL" "${NX_SYSCTL%.conf}-tuning.conf" "$NEXUS_DIR/socks_outbound.conf"; do nx_remove "$f" || failed=1; done
    # Older installs registered an empty backup directory. Only trim it if still empty.
    for f in "$NEXUS_DIR"/{links,backup} "$NEXUS_DIR" "$NEXUS_BIN"; do nx_trim "$f" || failed=1; done
    if (( failed )); then ui_warn '部分文件已保留，管理命令和安装记录未删除。'; return 1; fi
    local update_dir="$NX_STATE/.panel-$NX_ID"
    if [[ -d $update_dir && ! -L $update_dir && -O $update_dir && $(stat -c %a "$update_dir") == 700 ]]; then
        rm -f "$update_dir"/{mode,stable}
        rmdir "$update_dir" 2>/dev/null || failed=1
    fi
    nx_remove "$NX_STATE/log/hops_restore.status" inode || failed=1
    nx_remove "$NEXUS_LOG" inode || failed=1
    nx_trim "$NX_STATE/log" || failed=1
    if (( failed )); then ui_warn '状态或日志目录未清空，管理命令和安装记录已保留，可重试卸载。'; return 1; fi
    # Verify NX_STATE only contains owner, receipts, and lock before removing commands/scripts.
    for f in "$NX_STATE"/* "$NX_STATE"/.*; do
        [[ -e $f || -L $f ]] || continue
        case "${f##*/}" in
            .|..|owner|receipts|.tx.lock|.tx.lock.d|.tune.lock|.update.lock) ;;
            *) ui_warn "发现未预期的残留项，已保留管理入口  $f"; return 1 ;;
        esac
    done
    nx_panel_preflight || return 1
    for f in "$NX_COMMANDS/nexus" "$NX_COMMANDS/nx"; do
        if [[ -e $(nx_receipt "$f") ]]; then nx_remove "$f" link || failed=1; fi
    done
    if (( failed )); then ui_warn '部分命令未清理，安装记录未删除。'; return 1; fi
    for f in "${nx_app_files[@]}" .version; do
        if [[ -e $(nx_receipt "$NX_APP/$f") ]]; then nx_remove "$NX_APP/$f" || failed=1; fi
    done
    for f in "$NX_APP"/{core,lib,modules} "$NX_APP" "${NX_APP%/*}"; do nx_trim "$f" || failed=1; done
    if (( failed )) || ! rmdir "$NX_STATE/receipts" 2>/dev/null; then
        ui_warn "有未清理的资源，已保留安装标识  $NX_STATE"
        return 1
    fi
    rm -f "$NX_STATE"/.tx.lock "$NX_STATE"/.tune.lock "$NX_STATE"/.update.lock
    rmdir "$NX_STATE/.tx.lock.d" 2>/dev/null || true
    rm -f "$NX_STATE/owner"
    if ! rmdir "$NX_STATE" 2>/dev/null; then
        # Restore owner + receipts dir so nx_load_id / nx_init remains recoverable for retry
        printf '%s\n' "$NX_ID" > "$NX_STATE/owner" 2>/dev/null || true
        mkdir -m 700 "$NX_STATE/receipts" 2>/dev/null || true
        ui_warn "状态目录无法移除，已恢复安装标识以便排查后重试  $NX_STATE"
        return 1
    fi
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
    local link=$1 expected_sig=${2:-} name=${1##*/} key port cfg count node_tag vrc=0
    if [[ $name =~ ^tsubasa_[a-z0-9][a-z0-9-]{0,31}\.txt$ ]]; then
        nx_delete_tsubasa_client "$link" "$expected_sig" "${3:-}"
        return $?
    fi
    nx_verify_node_link "$link" || vrc=$?
    if [[ ( ${3:-} == c && $vrc != 2 ) || ( ${3:-} == d && $vrc == 2 ) ]]; then
        ui_warn '链接状态已变化，请刷新列表后再选择。'; return 1
    fi
    if (( vrc != 0 && vrc != 2 )); then
        ui_warn '节点归属不明、配置重复或链接冲突，已取消删除。'
        return 1
    fi
    key=$NX_LINK_KEY; port=$NX_LINK_PORT; node_tag=$NX_LINK_TAG; cfg=$NX_LINK_CFG; count=$NX_LINK_TOTAL
    local sig link_sig legacy=$NX_LINK_MATCH_LEGACY
    sig=$(nx_signature "$cfg") && link_sig=$(nx_signature "$link") || return 1
    if [[ -n $expected_sig && $sig != "$expected_sig" ]]; then
        ui_warn '配置在选择后已发生变化，已取消删除，请刷新列表后重试。'
        return 1
    fi
    if (( vrc == 2 )); then
        ui_warn "链接 ${name} 与当前配置中的节点不匹配，未改动任何运行中配置。"
        nx_confirm "仅清理失效旧链接 ${name}？（不修改任何节点配置或服务）" || return 0
    else
        nx_guard_service "nexus-$key" || return 1
        if [[ $count == 1 ]]; then
            nx_confirm "这是该内核的最后一个节点 ${name%.txt}，将同时卸载对应内核。" || return 0
        else
            nx_confirm "删除节点 ${name%.txt}？" || return 0
        fi
    fi
    nx_with_lock _nx_delete_confirmed "$link" "$sig" "$link_sig" "$vrc" "$node_tag" "$count" "$legacy"
}

_nx_delete_confirmed() {
    local link=$1 name=${1##*/} vrc=0 key port node_tag dir field tmp
    nx_verify_node_link "$link" || vrc=$?
    if [[ $vrc != "$4" || $NX_LINK_TAG != "$5" || $NX_LINK_TOTAL != "$6" || $NX_LINK_MATCH_LEGACY != "$7" ||
          $(nx_signature "$NX_LINK_CFG") != "$2" || $(nx_signature "$link") != "$3" ]]; then
        ui_warn '确认期间节点已变化，已取消删除，请刷新列表后重试。'
        return 1
    fi
    if (( vrc == 2 )); then
        nx_remove "$link" && ui_ok "已清理失效旧链接 ${name}"
        return $?
    fi
    key=$NX_LINK_KEY; port=$NX_LINK_PORT; node_tag=$NX_LINK_TAG
    nx_guard_service "nexus-$key" || return 1
    if [[ $NX_LINK_TOTAL == 1 ]]; then uninstall_core "$key"; return $?; fi
    if [[ $key == xray ]]; then dir=xray; field=port; else dir=sing-box; field=listen_port; fi

    # Preflight: check per-node SOCKS5 ownership & sing-box certs/hops BEFORE mutating config or links!
    local per_node_socks=0 socks_file="${SOCKS_CONF:-$NEXUS_DIR/socks_outbound.conf}"
    if [[ -L $socks_file ]]; then ui_warn "无法确认出口配置归属，已取消删除。"; return 1; fi
    if [[ -f "$socks_file" ]]; then
        local raw_scope=""
        if declare -F load_socks_outbound >/dev/null 2>&1; then
            load_socks_outbound
            raw_scope="$SOCKS_OUT_SCOPE"
        fi
        if [[ -z $raw_scope ]]; then raw_scope=$(_nx_extract_raw_socks_scope "$socks_file") || return 1; fi
        if [[ -z $raw_scope ]] && ! nx_owned "$socks_file"; then
            ui_warn '无法确认出口配置归属，已取消删除。'; return 1
        fi
        if [[ "$raw_scope" == "$node_tag" ]]; then
            per_node_socks=1
            if ! nx_available "$socks_file"; then
                ui_warn "该节点的专属 SOCKS5 配置归属异常，已取消删除，请先处理 ${socks_file}。"
                return 1
            fi
        fi
    fi
    if [[ $key == singbox ]]; then
        nx_check_hops_for_removal "$port" || return 1
        for tmp in "$NEXUS_DIR/$dir/certs/$port"/{cert,key}.pem; do
            if [[ -e $tmp || -L $tmp ]]; then nx_available "$tmp" || return 1; fi
        done
    fi

    _nx_delete_node_commit "$link" "$name" "$key" "$dir" "$field" "$port" "$node_tag" "$NX_LINK_CFG" "$per_node_socks" "$socks_file" "$NX_LINK_MATCH_LEGACY"
}

_nx_delete_node_commit() {
    local link="$1" name="$2" key="$3" dir="$4" field="$5" port="$6" node_tag="$7" cfg="$8" per_node_socks="$9" socks_file="${10}" is_legacy="${11}"
    local work was_active=0 tmp
    work=$(umask 077 && mktemp -d "${NEXUS_DIR}/${dir}/.del.XXXXXX") || return 1
    cp -p "$cfg" "$work/old_config.json" || { rm -rf -- "$work"; return 1; }
    ui_service_active "nexus-$key" && was_active=1

    tmp="$work/new_config.json"
    local jq_expr
    if (( is_legacy )); then
        jq_expr='.inbounds |= map(select(.[$k] != $p))'
    else
        jq_expr='.inbounds |= map(select(.tag != $tag or .[$k] != $p))'
    fi
    if ! jq --arg k "$field" --argjson p "$port" --arg tag "$node_tag" "$jq_expr" "$cfg" > "$tmp" || [[ ! -s "$tmp" ]]; then
        rm -rf -- "$work"; ui_err '构造新配置失败。'; return 1
    fi

    # Validate the replacement routing together with the remaining inbounds.
    if (( per_node_socks )); then
        local patch rtmp="$work/routed_config.json"
        if [[ $key == xray ]] && declare -F build_xray_routing_json >/dev/null 2>&1; then
            patch=$(SOCKS_IGNORE=1 build_xray_routing_json) || { rm -rf -- "$work"; return 1; }
            if echo "$patch" | jq -e '.routing' >/dev/null 2>&1; then
                jq --argjson r "$patch" '.outbounds = $r.outbounds | .routing = $r.routing' "$tmp" > "$rtmp" 2>/dev/null
            else
                jq --argjson r "$patch" 'del(.routing) | .outbounds = $r.outbounds' "$tmp" > "$rtmp" 2>/dev/null
            fi
        elif [[ $key == singbox ]] && declare -F build_singbox_routing_json >/dev/null 2>&1; then
            patch=$(SOCKS_IGNORE=1 build_singbox_routing_json) || { rm -rf -- "$work"; return 1; }
            jq --argjson r "$patch" '.outbounds = $r.outbounds | .route = $r.route' "$tmp" > "$rtmp" 2>/dev/null
        fi
        if [[ ! -s "$rtmp" ]]; then
            rm -rf -- "$work"; ui_err '清理专属出口路由失败，已保留原节点与链接。'; return 1
        fi
        mv -f "$rtmp" "$tmp" || { rm -rf -- "$work"; return 1; }
    fi

    # Validate candidate config with core binary before replacing live config
    if [[ $key == xray && -x "${NEXUS_BIN}/xray" ]]; then
        if ! "${NEXUS_BIN}/xray" run -test -c "$tmp" >/dev/null 2>&1; then
            rm -rf -- "$work"; ui_err '移除节点后的 Xray 配置校验失败，已保留原状态。'; return 1
        fi
    elif [[ $key == singbox && -x "${NEXUS_BIN}/sing-box" ]]; then
        if ! "${NEXUS_BIN}/sing-box" check -c "$tmp" >/dev/null 2>&1; then
            rm -rf -- "$work"; ui_err '移除节点后的 sing-box 配置校验失败，已保留原状态。'; return 1
        fi
    fi

    # Retain the original inodes and receipts until the last cleanup succeeds.
    local -a paths=("$cfg" "$link")
    local i f hop="$NX_STATE/hop-$port" backend='' start end cert_dir="$NEXUS_DIR/$dir/certs/$port"
    local ok=1 changed=0 restarted=0 hop_attempted=0 recovery=0
    if (( per_node_socks )); then paths+=("$socks_file"); fi
    if [[ $key == singbox ]]; then
        for f in "$cert_dir"/{cert,key}.pem; do
            if [[ -f $f ]] && ! grep -Fq "$f" "$tmp"; then paths+=("$f"); fi
        done
        if [[ -f $hop ]]; then
            read -r backend start end < "$hop" || { rm -rf -- "$work"; return 1; }
            paths+=("$hop")
        fi
    fi
    for i in "${!paths[@]}"; do
        nx_snapshot_file "${paths[i]}" "$work/file-$i" || { rm -rf -- "$work"; return 1; }
    done
    if ! chown "$NEXUS_USER" "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$cfg"; then
        rm -rf -- "$work"; ui_err '配置写入失败，已保留原节点。'; return 1
    fi
    nx_record "$cfg" || ok=0
    if (( ok && was_active )); then
        restarted=1
        nx_restart_verified "nexus-$key" || ok=0
    fi
    if (( ok )); then
        for (( i=1; i<${#paths[@]}; i++ )); do
            f=${paths[i]}
            changed=$i
            if [[ $f == "$hop" ]]; then
                hop_attempted=1
                nx_clear_hops "$port" || { ok=0; break; }
            else
                nx_remove "$f" || { ok=0; break; }
            fi
        done
    fi
    if (( ! ok )); then
        for (( i=changed; i>=0; i-- )); do
            f=${paths[i]}
            # An external replacement that caused cleanup to fail must survive rollback.
            if (( i > 0 )) && [[ -e $f || -L $f ]]; then
                nx_owned "$f" || recovery=1
                continue
            fi
            nx_restore_file "$f" "$work/file-$i" || recovery=1
        done
        if (( hop_attempted )); then
            nx_apply_hop_rule "$port" "$backend" "$start" "$end" || recovery=1
        fi
        local problem='' archive
        if (( recovery )); then
            problem='配置或关联资源未完全恢复，请检查服务。'
        elif (( restarted )) && ! nx_restart_verified "nexus-$key"; then
            problem="原配置和关联文件已恢复，但服务恢复失败，请检查 nexus-$key。"
        fi
        if [[ -n $problem ]]; then
            # Keep diagnostics separate from the live core directory. Full uninstall
            # already refuses unknown state entries until the operator reviews them.
            if archive=$(mktemp -d "$NX_STATE/delete.XXXXXX"); then
                if mv -- "$work" "$archive/recovery"; then work="$archive/recovery"; else rmdir "$archive" 2>/dev/null || true; fi
            fi
            ui_err "删除失败，${problem}恢复目录  $work"
        else
            rm -rf -- "$work"
            ui_err '删除失败，已回退配置并保留原节点、链接与出口设置。'
        fi
        return 1
    fi
    rm -rf -- "$work"
    if [[ $key == singbox && ! -f $cert_dir/cert.pem && ! -f $cert_dir/key.pem ]]; then
        nx_trim "$cert_dir" || ui_warn "节点已删除，证书目录仍有内容或无法移除  $cert_dir"
    fi
    if (( per_node_socks )); then
        ui_ok "已删除节点 ${name%.txt} 并清理其专属 SOCKS5 出口规则"
    else
        ui_ok "已删除节点 ${name%.txt}"
    fi
}

nx_check_hops_for_removal() {
    local f port backend start end extra
    for f in "$NX_STATE"/hop-*; do
        [[ -e $f || -L $f ]] || continue
        port=${f##*/hop-}
        [[ -z ${1:-} || $port == "$1" ]] || continue
        [[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] && nx_owned "$f" &&
            read -r backend start end extra < "$f" && [[ -z $extra && $backend =~ ^(nft|iptables)$ &&
            $start =~ ^[1-9][0-9]{0,4}$ && $end =~ ^[1-9][0-9]{0,4}$ ]] &&
            (( start <= end && end <= 65535 )) && command -v "$backend" >/dev/null || {
                ui_warn "无法验证端口跳跃记录或管理工具  $f"; return 1
            }
    done
}

# Only remove rules with this install's unique name/tag, never a shared table.
nx_clear_hops() {
    local f port backend start end
    for f in "$NX_STATE"/hop-*; do
        [[ -e $f || -L $f ]] || continue
        port=${f##*/hop-}
        [[ -z ${1:-} || $port == "$1" ]] || continue
        [[ $port =~ ^[0-9]+$ ]] && nx_owned "$f" && read -r backend start end < "$f" || return 1
        nx_drop_hop_rule "$port" "$backend" "$start" "$end" || return 1
        nx_remove "$f" || return 1
    done
}

nx_drop_hop_rule() {
    local port=$1 backend=$2 start=$3 end=$4 table tool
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
}

# ------------------------------------------------------------------------------
# tsubasa clients: peers.toml is one section per client and must keep at least
# one section, so removing the last client removes the whole service.
# ------------------------------------------------------------------------------
_nx_tsubasa_save_link() {
    local file=$1 content=$2 tmp
    nx_available "$file" || return 1
    tmp=$(mktemp "$file.tmp.XXXXXX") || return 1
    printf '%s\n' "$content" > "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$file" && nx_record "$file" || {
        rm -f -- "$tmp"; return 1
    }
}

# add: name password ip link-content | remove: name link-file
_nx_tsubasa_peers_commit() {
    local action=$1 name=$2 a3=${3:-} a4=${4:-} a5=${5:-}
    local peers work tmp was_active=0 ok=1 failed=0 restarted=0 i subnet
    local -a paths
    peers=$(nx_tsubasa_peers)
    [[ -f $peers && ! -L $peers ]] && nx_owned "$peers" || { ui_warn "无法确认客户端配置归属  $peers"; return 1; }
    nx_guard_service nexus-tsubasa && ts_check_runtime_files || return 1
    work=$(umask 077 && mktemp -d "$NEXUS_DIR/tsubasa/.tx.XXXXXX") || return 1
    tmp="$work/peers.new"
    if [[ $action == add ]]; then
        cp -p "$peers" "$tmp" || { rm -rf -- "$work"; return 1; }
        printf '\n[%s]\npassword = "%s"\nips = ["%s"]\n' "$name" "$a3" "$a4" >> "$tmp" || { rm -rf -- "$work"; return 1; }
        paths=("$peers" "$NEXUS_DIR/links/tsubasa_${name}.txt")
    else
        awk -v sec="[$name]" '
            { l=$0; sub(/^[[:space:]]+/, "", l); sub(/[[:space:]]+$/, "", l) }
            l ~ /^\[/ { if (l == sec) { skip=1; next } skip=0 }
            !skip { print }' "$peers" > "$tmp" || { rm -rf -- "$work"; return 1; }
        paths=("$peers" "$a3")
    fi
    subnet=$(nx_tsubasa_field "$(nx_tsubasa_exit)" tun-addr || true)
    if ! ts_validate_peers "$tmp" "$subnet"; then
        rm -rf -- "$work"; return 1
    fi
    chmod 600 "$tmp" || { rm -rf -- "$work"; return 1; }
    ui_service_active nexus-tsubasa && was_active=1
    for i in "${!paths[@]}"; do
        nx_snapshot_file "${paths[i]}" "$work/file-$i" || { rm -rf -- "$work"; return 1; }
    done
    mv -f "$tmp" "$peers" && nx_record "$peers" || ok=0
    if (( ok && was_active )); then
        restarted=1
        nx_restart_verified nexus-tsubasa || ok=0
        if (( ok )) && declare -F ts_service_healthy >/dev/null; then ts_service_healthy || ok=0; fi
    fi
    if (( ok )); then
        if [[ $action == add ]]; then _nx_tsubasa_save_link "${paths[1]}" "$a5" || ok=0
        else nx_remove "$a3" || ok=0; fi
    fi
    if (( ok )); then rm -rf -- "$work"; return 0; fi
    for i in "${!paths[@]}"; do nx_restore_file "${paths[i]}" "$work/file-$i" || failed=1; done
    if (( restarted )) && ! nx_restart_verified nexus-tsubasa; then failed=1; fi
    if (( failed )); then
        nx_keep_recovery "$work"
        ui_err "操作失败，部分资源未能恢复，已保留恢复记录  $work"
        return 2
    fi
    rm -rf -- "$work"
    ui_err '操作失败，已撤销本次客户端变更。'
    return 1
}

_nx_tsubasa_delete_confirmed() {
    local link=$1 expected=$2 name=$3 vrc=0 peers
    nx_verify_node_link "$link" || vrc=$?
    peers=$(nx_tsubasa_peers)
    if [[ $vrc != 0 || $NX_LINK_TAG != "$name" ]] ||
       { [[ -n $expected ]] && [[ $(nx_signature "$peers" 2>/dev/null) != "$expected" ]]; }; then
        ui_warn '确认期间节点已变化，已取消删除，请刷新列表后重试。'
        return 1
    fi
    if [[ $NX_LINK_TOTAL == 1 ]]; then uninstall_core tsubasa; return $?; fi
    _nx_tsubasa_peers_commit remove "$name" "$link"
}

nx_delete_tsubasa_client() {
    local link=$1 expected=${2:-} act=${3:-} vrc=0 name
    nx_verify_node_link "$link" || vrc=$?
    if [[ ( $act == c && $vrc != 2 ) || ( $act == d && $vrc == 2 ) ]]; then
        ui_warn '链接状态已变化，请刷新列表后再选择。'; return 1
    fi
    if (( vrc != 0 && vrc != 2 )); then
        ui_warn '节点归属不明或链接无法核实，已取消删除。'
        return 1
    fi
    name=$NX_LINK_TAG
    if (( vrc == 2 )); then
        ui_warn "链接 ${link##*/} 与当前客户端配置不匹配，未改动任何运行中配置。"
        nx_confirm "仅清理失效旧链接 ${link##*/}？（不修改任何客户端配置或服务）" || return 0
        nx_with_lock _nx_tsubasa_unlink "$link"
        return $?
    fi
    if [[ -z $expected ]]; then expected=$(nx_signature "$(nx_tsubasa_peers)") || return 1; fi
    if [[ $NX_LINK_TOTAL == 1 ]]; then
        nx_confirm "这是 tsubasa 的最后一个客户端 ${name}，将同时卸载 tsubasa 服务。" || return 0
    else
        nx_confirm "删除 tsubasa 客户端 ${name}？（服务会重启，其余客户端短暂断开）" || return 0
    fi
    nx_with_lock _nx_tsubasa_delete_confirmed "$link" "$expected" "$name"
}

_nx_tsubasa_unlink() {
    local link=$1 base=${1##*/} name
    [[ $base =~ ^tsubasa_([a-z0-9][a-z0-9-]{0,31})\.txt$ ]] || return 1
    name=${BASH_REMATCH[1]}
    nx_verify_node_link "$link"; local vrc=$?
    [[ $vrc == 2 ]] || { ui_warn '链接状态已变化，已取消清理。'; return 1; }
    if nx_tsubasa_clients | grep -Fxq "$name"; then
        ui_warn '该客户端仍在配置中，已取消清理。'; return 1
    fi
    nx_remove "$link" && ui_ok "已清理失效旧链接 ${base}"
}

# List the gateway / fake-TCP rules and the TUN device tsubasa leaves behind.
# One line per leftover: "iptables <table> <rule>", "nft <family> <table>", "link tsub0".
nx_tsubasa_residue() {
    local rule family table
    if command -v iptables >/dev/null 2>&1; then
        while IFS= read -r rule; do
            [[ -n $rule ]] && printf 'iptables nat %s\n' "$rule"
        done < <(iptables -t nat -S 2>/dev/null | grep -E -- '--comment "?tsubasa-gw"?( |$)' || true)
        while IFS= read -r rule; do
            [[ -n $rule ]] && printf 'iptables filter %s\n' "$rule"
        done < <(iptables -S 2>/dev/null | grep -E -- '--comment "?tsubasa-gw"?( |$)' || true)
        while IFS= read -r rule; do
            [[ -n $rule ]] && printf 'iptables filter %s\n' "$rule"
        done < <(iptables -S 2>/dev/null | grep -E -- '--comment "?tsubasa-faketcp-rst-drop"?( |$)' || true)
    fi
    if command -v nft >/dev/null 2>&1; then
        while read -r family table; do
            case "$table" in
                tsubasa_gw|tsubasa_gw_*|tsubasa_faketcp_*) printf 'nft %s %s\n' "$family" "$table" ;;
            esac
        done < <(nft list tables 2>/dev/null | awk '{print $2, $3}' || true)
    fi
    [[ ! -e /sys/class/net/tsub0 ]] || printf 'link %s\n' tsub0
}
