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
    nx_remove_service "nexus-$key" || { ui_warn "未清理组件  $key"; return 1; }
    if [[ $key == singbox ]]; then nx_clear_hops || failed=1; fi
    if [[ $key == xray ]] && declare -F nx_acme_detach_domain >/dev/null 2>&1; then
        local csub cdom
        for csub in "$dir"/certs/*; do
            [[ -d $csub && ! -L $csub ]] || continue
            cdom=${csub##*/}
            nx_acme_detach_domain "$cdom" "$csub/cert.pem" "$csub/key.pem" 2>/dev/null || true
        done
    fi
    for f in "${files[@]}"; do nx_remove "$f" || failed=1; done
    nx_remove "$NX_STATE/log/nexus-$key.log" inode || failed=1
    if [[ $key == singbox ]]; then nx_remove "$NX_STATE/log/hops_restore.status" inode || failed=1; fi
    for sub in "$dir"/certs/* "$dir/certs" "$dir"; do nx_trim "$sub" || failed=1; done
    return "$failed"
}

_nx_extract_raw_socks_scope() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    if command -v jq >/dev/null 2>&1 && grep -q '^[[:space:]]*{' "$file" 2>/dev/null; then
        jq -r '.scope // empty' "$file" 2>/dev/null | head -n 1 || true
    else
        awk -F= '/^SOCKS_OUT_SCOPE=/{print $2; exit}' "$file" 2>/dev/null | tr -d "\"'\r\n"
    fi
}

uninstall_core() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock uninstall_core "$@"; return $?; fi
    case $1 in xray|singbox) ;; *) ui_err '请选择 xray 或 singbox'; return 1 ;; esac
    nx_load_id || { ui_warn '未找到可信安装标识，未执行卸载。'; return 1; }
    if nx_remove_component "$1"; then
        local socks_failed=0
        if declare -F load_socks_outbound >/dev/null 2>&1; then
            load_socks_outbound
            local check_scope="$SOCKS_OUT_SCOPE"
            if [[ "$SOCKS_OUT_STATE" == "untrusted" && -f "$SOCKS_CONF" ]]; then
                check_scope=$(_nx_extract_raw_socks_scope "$SOCKS_CONF")
            fi
            if [[ ( $1 == xray && ( $check_scope == xray || $check_scope == xray-* ) ) ||
                  ( $1 == singbox && ( $check_scope == singbox || $check_scope == sb-* ) ) ]]; then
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

# Check even hidden entries before removing anything the user needs for a retry.
nx_panel_preflight() {
    local dir f rel parent=${NX_APP%/*}
    local -A files=()
    for rel in "${nx_app_files[@]}" .version modules/migrate.sh; do files["$NX_APP/$rel"]=1; done
    for dir in "$parent" "$NX_APP" "$NX_APP"/{core,lib,modules}; do
        [[ -e $dir || -L $dir ]] || continue
        nx_plain_path "$dir" && [[ -d $dir && -r $dir && -x $dir ]] || return 1
        if [[ -e $(nx_receipt "$dir") ]]; then nx_owned "$dir" dir || return 1; fi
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
    local f base rec expected_list="" blocked=0
    local -A known_receipts=()
    nx_panel_preflight || return 1

    # 1. Check unknown entries in $NX_STATE before touching any service or command
    for f in "$NX_STATE"/* "$NX_STATE"/.*; do
        [[ -e $f || -L $f ]] || continue
        base=${f##*/}
        case "$base" in
            .|..|owner|receipts|bin|log|.tx.lock|.tx.lock.d|.tune.lock|.update.lock|hop-*|".panel-$NX_ID")
                continue
                ;;
            upgrade.*|geodata.*|.previous.*)
                ui_warn "发现未清理的升级/更新留存备份，请人工确认后处理  $f"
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
        "$NX_OPENRC/nexus-xray" "$NX_OPENRC/nexus-singbox" "$NX_OPENRC/nexus-warp"
        "$NX_SYSCTL" "${NX_SYSCTL%.conf}-tuning.conf" "$NEXUS_DIR/socks_outbound.conf"
        "$NEXUS_DIR" "$NEXUS_DIR/links" "$NEXUS_DIR/backup"
        "$NEXUS_DIR/xray" "$NEXUS_DIR/xray/certs" "$NEXUS_DIR/xray/config.json"
        "$NEXUS_DIR/sing-box" "$NEXUS_DIR/sing-box/certs" "$NEXUS_DIR/sing-box/config.json"
        "$NEXUS_DIR/warp" "$NEXUS_DIR/warp/wgcf-account.toml" "$NEXUS_DIR/warp/wgcf-profile.conf" "$NEXUS_DIR/warp/wireproxy.conf"
        "$NEXUS_BIN" "$NEXUS_BIN/xray" "$NEXUS_BIN/geoip.dat" "$NEXUS_BIN/geosite.dat"
        "$NEXUS_BIN/sing-box" "$NEXUS_BIN/wgcf" "$NEXUS_BIN/wireproxy"
        "$NX_STATE/log" "$NEXUS_LOG" "$NX_STATE/log/hops_restore.status"
        "$NX_STATE/log/nexus-xray.log" "$NX_STATE/log/nexus-singbox.log" "$NX_STATE/log/nexus-warp.log"
        "${NX_APP%/*}" "$NX_APP" "$NX_APP/core" "$NX_APP/lib" "$NX_APP/modules"
        "$NX_APP/modules/migrate.sh" "$NX_APP/.version"
    )
    for f in "${nx_app_files[@]}"; do
        known_paths+=("$NX_APP/$f")
    done
    for f in "$NEXUS_DIR"/links/*.txt \
             "$NEXUS_DIR"/xray/certs/* "$NEXUS_DIR"/xray/certs/*/{cert,key}.pem \
             "$NEXUS_DIR"/sing-box/certs/* "$NEXUS_DIR"/sing-box/certs/*/{cert,key}.pem \
             "$NX_STATE"/hop-*; do
        [[ -e $f || -L $f ]] && known_paths+=("$f")
    done
    for f in "${known_paths[@]}"; do
        rec=$(nx_receipt "$f" 2>/dev/null || true)
        [[ -n $rec ]] && known_receipts["${rec##*/}"]=1
    done
    for f in "$NX_STATE/receipts"/* "$NX_STATE/receipts"/.[!.]* "$NX_STATE/receipts"/..?*; do
        [[ -e $f || -L $f ]] || continue
        base=${f##*/}
        if [[ -z ${known_receipts[$base]+x} ]]; then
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
    for key in xray singbox warp; do nx_remove_component "$key" || failed=1; done
    if (( failed )); then ui_warn '部分资源已保留，管理命令和安装记录仍可用于重试。'; return 1; fi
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
    nx_verify_node_link "$link" || vrc=$?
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
        nx_confirm "仅清理失效旧链接 ${name}？（不修改任何节点配置或服务）" || return 1
    else
        nx_guard_service "nexus-$key" || return 1
        if [[ $count == 1 ]]; then
            nx_confirm '这是最后一个节点，将同时卸载对应内核。' || return 0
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
    if [[ -f "$socks_file" ]]; then
        local raw_scope=""
        if declare -F load_socks_outbound >/dev/null 2>&1; then
            load_socks_outbound
            raw_scope="$SOCKS_OUT_SCOPE"
        fi
        [[ -z "$raw_scope" ]] && raw_scope=$(_nx_extract_raw_socks_scope "$socks_file")
        if [[ "$raw_scope" == "$node_tag" ]]; then
            per_node_socks=1
            if ! nx_available "$socks_file"; then
                ui_warn "该节点的专属 SOCKS5 配置归属异常，已取消删除，请先处理 ${socks_file}。"
                return 1
            fi
        fi
    fi
    if [[ $key == singbox ]]; then
        for tmp in "$NEXUS_DIR/$dir/certs/$port"/{cert,key}.pem; do
            if [[ -e $tmp || -L $tmp ]]; then nx_available "$tmp" || return 1; fi
        done
    fi

    _nx_delete_node_commit "$link" "$name" "$key" "$dir" "$field" "$port" "$node_tag" "$NX_LINK_CFG" "$per_node_socks" "$socks_file" "$NX_LINK_MATCH_LEGACY"
}

_nx_delete_node_commit() {
    local link="$1" name="$2" key="$3" dir="$4" field="$5" port="$6" node_tag="$7" cfg="$8" per_node_socks="$9" socks_file="${10}" is_legacy="${11}"
    local work was_active=0 tmp cfg_rec
    cfg_rec=$(nx_receipt "$cfg") || return 1
    work=$(umask 077 && mktemp -d "${NEXUS_DIR}/${dir}/.del.XXXXXX") || return 1
    cp -a "$cfg" "$work/old_config.json" || { rm -rf -- "$work"; return 1; }
    ln "$cfg" "$work/old_config.hl" 2>/dev/null || true
    [[ -f "$cfg_rec" ]] && ln "$cfg_rec" "$work/old_rec.hl" 2>/dev/null || true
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

    # If deleting a node that had an exclusive per-node SOCKS5 rule, bake the cleaned routing
    # directly into the candidate config BEFORE validation & service switch so partial state is impossible!
    if (( per_node_socks )); then
        local patch rtmp="$work/routed_config.json"
        if [[ $key == xray ]] && declare -F build_xray_routing_json >/dev/null 2>&1; then
            patch=$(SOCKS_IGNORE=1 build_xray_routing_json)
            if echo "$patch" | jq -e '.routing' >/dev/null 2>&1; then
                jq --argjson r "$patch" '.outbounds = $r.outbounds | .routing = $r.routing' "$tmp" > "$rtmp" 2>/dev/null
            else
                jq --argjson r "$patch" 'del(.routing) | .outbounds = $r.outbounds' "$tmp" > "$rtmp" 2>/dev/null
            fi
        elif [[ $key == singbox ]] && declare -F build_singbox_routing_json >/dev/null 2>&1; then
            patch=$(SOCKS_IGNORE=1 build_singbox_routing_json)
            jq --argjson r "$patch" '.outbounds = $r.outbounds | .route = $r.route' "$tmp" > "$rtmp" 2>/dev/null
        fi
        if [[ ! -s "$rtmp" ]]; then
            rm -rf -- "$work"; ui_err '清理专属出口路由失败，已保留原节点与链接。'; return 1
        fi
        mv -f "$rtmp" "$tmp"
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

    local commit_ok=1
    if ! chown "$NEXUS_USER" "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$cfg" || ! nx_record "$cfg"; then
        commit_ok=0
    elif (( was_active )) && ! service_ctl restart "nexus-$key"; then
        commit_ok=0
    fi

    if (( ! commit_ok )); then
        if [[ -f "$work/old_config.hl" && -f "$work/old_rec.hl" ]]; then
            mv -f "$work/old_config.hl" "$cfg" && mv -f "$work/old_rec.hl" "$cfg_rec" || true
        else
            local rb_tmp="$cfg.rb.$$"
            cp -a "$work/old_config.json" "$rb_tmp" && chown "$NEXUS_USER" "$rb_tmp" && chmod 600 "$rb_tmp" && mv -f "$rb_tmp" "$cfg" && nx_record "$cfg" || rm -f "$rb_tmp"
        fi
        if (( was_active )); then service_ctl restart "nexus-$key" >/dev/null 2>&1 || true; fi
        rm -rf -- "$work"
        ui_err '配置更新或服务重启失败，已回退配置并保留原节点、链接与出口设置。'
        return 1
    fi
    rm -rf -- "$work"

    # Now perform post-commit cleanup (config & service are already cleanly switched!)
    nx_remove "$link" || return 1
    if [[ $key == singbox ]]; then
        for tmp in "$NEXUS_DIR/$dir/certs/$port"/{cert,key}.pem; do
            if [[ -e $tmp || -L $tmp ]] && ! grep -Fq "$tmp" "$cfg" 2>/dev/null; then
                nx_remove "$tmp" || return 1
            fi
        done
        nx_trim "$NEXUS_DIR/$dir/certs/$port" || true
        nx_clear_hops "$port" || return 1
    fi
    if (( per_node_socks )); then
        if ! nx_remove "$socks_file"; then
            ui_err "节点 ${name%.txt} 已移除，但清理专属 SOCKS5 配置文件失败。"
            return 1
        fi
        ui_ok "已删除节点 ${name%.txt} 并清理其专属 SOCKS5 出口规则"
        return 0
    fi
    ui_ok "已删除节点 ${name%.txt}"
}

# Only remove rules with this install's unique name/tag, never a shared table.
nx_clear_hops() {
    local f port backend start end
    for f in "$NX_STATE"/hop-*; do
        [[ -e $f || -L $f ]] || continue
        port=${f##*-}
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
