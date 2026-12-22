#!/usr/bin/env bash
# ==============================================================================
# NexusNode Environment & Service Abstraction (systemd + Alpine OpenRC)
# ==============================================================================

export NEXUS_DIR="/etc/nexusnode"
export NEXUS_USER="nexus"
export INIT_SYSTEM="systemd"
export PKG_MGR="apt"
export BASE_DEPS_DONE="false"

detect_init_system() {
    local sd_dir="${NX_SYSTEMD_RUN_DIR:-/run/systemd/system}"
    local rc_dir="${NX_OPENRC_RUN_DIR:-/run/openrc}"
    if [[ -d "$sd_dir" ]] && command -v systemctl >/dev/null 2>&1; then
        export INIT_SYSTEM="systemd"
    elif [[ -d "$rc_dir" ]] && command -v rc-service >/dev/null 2>&1; then
        export INIT_SYSTEM="openrc"
    elif [[ -f /etc/alpine-release ]] && command -v rc-service >/dev/null 2>&1; then
        export INIT_SYSTEM="openrc"
    else
        export INIT_SYSTEM="background"
    fi
}

detect_environment() {
    if [[ $EUID -ne 0 ]]; then
        ui_err "请使用 root 权限运行此脚本 (sudo -i)"
        exit 1
    fi

    if [[ -f /etc/alpine-release ]]; then
        export PKG_MGR="apk"
    elif command -v apt-get >/dev/null 2>&1; then
        export PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then
        export PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        export PKG_MGR="yum"
    fi

    detect_init_system
}

nx_prepare_dirs() {
    local dir
    for dir in "$NEXUS_DIR" "$NEXUS_DIR"/{xray,xray/certs,sing-box,sing-box/certs,warp,links}; do
        nx_directory "$dir" || return 1
    done
}

install_base_deps() {
    [[ "$BASE_DEPS_DONE" == "true" ]] && return 0

    local missing=0 cmd
    for cmd in curl jq unzip openssl ss ip tar; do
        command -v "$cmd" >/dev/null 2>&1 || { missing=1; break; }
    done
    if [[ $missing -eq 0 ]]; then
        export BASE_DEPS_DONE="true"
        return 0
    fi

    cmd=""
    case "$PKG_MGR" in
        apt)
            cmd="export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a && apt-get update -qq && apt-get install -y -qq curl wget jq tar unzip openssl ca-certificates iproute2 iptables chrony"
            ;;
        dnf|yum)
            cmd="$PKG_MGR install -y -q curl wget jq tar unzip openssl ca-certificates iproute iptables chrony"
            ;;
        apk)
            cmd="apk update -q && apk add --no-cache curl wget jq tar unzip openssl ca-certificates iproute2 iptables chrony bash tzdata"
            ;;
    esac
    run_step "同步系统基础组件与安全依赖库" "$cmd" && export BASE_DEPS_DONE="true"
}

ensure_nexus_user() {
    if ! id "$NEXUS_USER" >/dev/null 2>&1; then
        if [[ "$PKG_MGR" == "apk" ]]; then
            adduser -S -D -H -s /sbin/nologin "$NEXUS_USER" 2>/dev/null || true
        else
            useradd -r -M -s /usr/sbin/nologin "$NEXUS_USER" 2>/dev/null || true
        fi
    fi
}

open_firewall_port() {
    local port="$1"
    local proto="${2:-tcp}"
    NX_FW_LAST_STATUS="inactive"
    local rc=0

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        local ufw_rule="${port/-/:}/${proto}"
        if ufw status 2>/dev/null | grep -Fq "$ufw_rule"; then
            NX_FW_LAST_STATUS="exists"
        elif ufw allow "$ufw_rule" >/dev/null 2>&1; then
            NX_FW_LAST_STATUS="added"
        else
            NX_FW_LAST_STATUS="failed"
            ui_warn "UFW 放行端口 ${ufw_rule} 失败，请手动检查防火墙规则。" >&2
            rc=1
        fi
    fi

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        local fw_rule="${port/:/-}/${proto}"
        if [[ $(firewall-cmd --permanent --query-port="$fw_rule" 2>/dev/null || true) == "yes" ]]; then
            [[ "$NX_FW_LAST_STATUS" == "inactive" ]] && NX_FW_LAST_STATUS="exists"
        elif firewall-cmd --permanent --add-port="$fw_rule" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1; then
            [[ "$NX_FW_LAST_STATUS" != "failed" ]] && NX_FW_LAST_STATUS="added"
        else
            NX_FW_LAST_STATUS="failed"
            ui_warn "firewalld 放行端口 ${fw_rule} 失败，请手动检查防火墙规则。" >&2
            rc=1
        fi
    fi
    return "$rc"
}

# Render and record a managed service definition (systemd or OpenRC)
nx_write_service_unit() {
    local svc_name="$1"
    local exec_cmd="$2"
    local desc="$3"
    local unit tmp perm=644

    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        unit="$NX_SYSTEMD/$svc_name.service"
        local pre_line=""
        if [[ "$svc_name" == "nexus-singbox" ]]; then
            pre_line="ExecStartPre=+-/usr/bin/env bash ${SCRIPT_DIR:-$NX_APP}/nexus.sh _restore-hops"$'\n'
        fi
        tmp=$(mktemp "$unit.tmp.XXXXXX") || return 1
        cat > "$tmp" <<EOF || { rm -f -- "$tmp"; return 1; }
# NexusNode $NX_ID
[Unit]
Description=${desc}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${NEXUS_USER}
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=true
${pre_line}ExecStart=${exec_cmd}
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    else
        local log_dir="$NX_STATE/log" log="$NX_STATE/log/$svc_name.log"
        nx_available "$log" inode || return 1
        if [[ ! -e $log ]]; then
            (umask 077; set -C; : > "$log") || return 1
            nx_record "$log" inode || { rm -f -- "$log"; return 1; }
        fi
        unit="$NX_OPENRC/$svc_name"
        local pre_hook=""
        if [[ "$svc_name" == "nexus-singbox" ]]; then
            pre_hook="start_pre() { bash \"${SCRIPT_DIR:-$NX_APP}/nexus.sh\" _restore-hops 2>/dev/null || true; }"$'\n\n'
        fi
        tmp=$(mktemp "$unit.tmp.XXXXXX") || return 1
        cat > "$tmp" <<EOF || { rm -f -- "$tmp"; return 1; }
#!/sbin/openrc-run
# NexusNode $NX_ID
name="${desc}"
command="${exec_cmd%% *}"
command_args="${exec_cmd#* }"
command_background=true
pidfile="$NX_RUN/$svc_name-$NX_ID.pid"
output_log="${log_dir}/${svc_name}.log"
error_log="${log_dir}/${svc_name}.log"

${pre_hook}depend() {
    need net
    after firewall
}
EOF
        perm=755
    fi
    chmod "$perm" "$tmp" && mv -f -- "$tmp" "$unit" || {
        rm -f -- "$tmp"
        return 1
    }
    if [[ ${tx_service:-} == "$svc_name" ]]; then tx_unit_written=1; fi
    nx_record "$unit"
}

# Create Hardened Service (systemd or OpenRC)
create_service() {
    local svc_name="$1"
    local exec_cmd="$2"
    local desc="$3"

    nx_guard_service "$svc_name" new || return 1
    [[ $exec_cmd == "$(nx_service_cmd "$svc_name")" ]] || return 1
    ensure_nexus_user
    nx_write_service_unit "$svc_name" "$exec_cmd" "$desc" || return 1
    if [[ ${tx_service:-} == "$svc_name" ]]; then tx_start_attempted=1; fi

    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        run_step "注册并启动 ${svc_name} 沙盒守护进程" "systemctl daemon-reload && systemctl enable ${svc_name} && systemctl restart ${svc_name} && sleep 1 && systemctl is-active --quiet ${svc_name}"
    else
        if [[ -d $NX_RUN/openrc ]]; then
            local enable=""
            if [[ ! -L /etc/runlevels/default/$svc_name ]]; then enable="rc-update add ${svc_name} default && "; fi
            run_step "注册并启动 ${svc_name} (OpenRC) 服务" "${enable}rc-service ${svc_name} restart && sleep 1 && rc-service ${svc_name} status"
        else
            nx_background restart "$svc_name"
        fi
    fi
}

# Compute the route used by the candidate before validating it. Only a rule
# exclusive to the replaced tag is retired. Shared and other-node rules stay.
nx_plan_node_routes() {
    local cfg=$1 field=$2 port=$3 tag=$4 previous
    [[ -s $cfg ]] || return 0
    previous=$(jq -r --arg k "$field" --argjson p "$port" '
        [.inbounds[] | select(.[$k] == $p)] |
        if length > 1 then error("duplicate port") else .[0].tag // "" end' "$cfg") || return 1
    [[ -n $previous && $previous != "$tag" ]] || return 0
    load_socks_outbound || return 1
    if [[ $SOCKS_OUT_STATE == untrusted ]]; then
        ui_err '无法确认现有 SOCKS5 出口归属，已取消协议切换。'
        return 1
    fi
    if [[ $SOCKS_OUT_STATE == valid && $SOCKS_OUT_SCOPE == "$previous" ]]; then
        SOCKS_IGNORE=1
    fi
}

# Both cores publish validated candidates through this one commit boundary.
# The caller owns the private work directory. File snapshots survive failed recovery.
nx_commit_node() {
    local work=$1 key=$2 port=$3 mode=$4 link=$5 protos=$6 cert_dir=${7:-} hops=${8:-}
    local tx_service="nexus-$key" tx_start_attempted=0 tx_unit_written=0 unit cfg desc cmd file i p
    local was_active=0 was_enabled=0 had_dir=0 failed=0 ok=1 keep_unit=0
    local -a paths=() protocols=()
    local target="$NEXUS_DIR/links/${key}_${mode}_${port}.txt"
    case $key in
        xray) cfg="$NEXUS_DIR/xray/config.json"; desc='NexusNode Xray-core Service' ;;
        singbox) cfg="$NEXUS_DIR/sing-box/config.json"; desc='NexusNode sing-box Service' ;;
        *) return 1 ;;
    esac
    nx_guard_service "$tx_service" new || return 1
    cmd=$(nx_service_cmd "$tx_service") || return 1
    unit="$NX_OPENRC/$tx_service"
    [[ $INIT_SYSTEM != systemd ]] || unit="$NX_SYSTEMD/$tx_service.service"
    if [[ -f $unit ]]; then
        ui_service_active "$tx_service" && was_active=1
        if [[ $INIT_SYSTEM == systemd ]]; then
            case $(systemctl is-enabled "$tx_service.service" 2>/dev/null) in
                enabled) was_enabled=1 ;; disabled) ;; *) ui_err '无法确认原服务自启状态。'; return 1 ;;
            esac
        elif [[ -L /etc/runlevels/default/$tx_service ]]; then was_enabled=1; fi
    fi
    paths=("$cfg" "$target")
    for file in "$NEXUS_DIR/links/${key}_"*"_${port}.txt"; do
        [[ $file != "$target" && ( -e $file || -L $file ) ]] || continue
        paths+=("$file")
    done
    if (( SOCKS_IGNORE )); then paths+=("$SOCKS_CONF"); fi
    if [[ -n $cert_dir ]]; then
        [[ -d $cert_dir ]] && had_dir=1
        paths+=("$cert_dir/cert.pem" "$cert_dir/key.pem")
        chown "$NEXUS_USER" "$work/staged_cert/"{cert,key}.pem &&
            chmod 644 "$work/staged_cert/cert.pem" && chmod 600 "$work/staged_cert/key.pem" || return 1
    fi
    chown "$NEXUS_USER" "$work/cand_config.json" && chmod 600 "$work/cand_config.json" || return 1
    nx_snapshot_file "$unit" "$work/unit" || return 1
    for i in "${!paths[@]}"; do nx_snapshot_file "${paths[i]}" "$work/file-$i" || return 1; done

    if [[ -n $cert_dir ]]; then
        nx_directory "$cert_dir" && mv -f "$work/staged_cert/cert.pem" "$cert_dir/cert.pem" &&
            mv -f "$work/staged_cert/key.pem" "$cert_dir/key.pem" &&
            nx_record "$cert_dir/cert.pem" && nx_record "$cert_dir/key.pem" || ok=0
    fi
    if (( ok )); then
        mv -f "$work/cand_config.json" "$cfg" && nx_record "$cfg" &&
            nx_save_link "$key" "$mode" "$port" "$link" || ok=0
    fi
    if (( ok && SOCKS_IGNORE )); then nx_remove "$SOCKS_CONF" || ok=0; fi
    if (( ok )); then
        create_service "$tx_service" "$cmd" "$desc" || ok=0
    fi
    if (( ok )) && [[ $key == singbox ]]; then
        if [[ $mode == hy2 && -n $hops ]]; then
            setup_hy2_port_hopping "$port" "$hops" || ok=0
        elif [[ -e $NX_STATE/hop-$port || -L $NX_STATE/hop-$port ]]; then
            nx_clear_hops "$port" || ok=0
        fi
    fi
    if (( ok )); then
        IFS=',' read -ra protocols <<< "$protos"
        for p in "${protocols[@]}"; do open_firewall_port "$port" "$p" || ui_warn "请检查主端口 $port/$p 放行状态。"; done
        return 0
    fi

    # Stop a newly started service only while its own unit is still installed.
    if (( tx_start_attempted )); then
        if [[ $INIT_SYSTEM == systemd ]]; then systemctl daemon-reload || failed=1; fi
        if nx_guard_service "$tx_service"; then
            # A systemd restart job can be pending even when is-active is false.
            if (( ! was_active )) && { [[ $INIT_SYSTEM == systemd ]] || ui_service_active "$tx_service"; }; then
                service_ctl stop "$tx_service" || failed=1
            fi
            # A start that crashed leaves a dead pidfile (and OpenRC "crashed" state) that
            # would block every later deploy. If it cannot be reset, keep the unit so
            # nx rm / uninstall can retry instead of orphaning the pidfile.
            if (( ! was_active )) && [[ $INIT_SYSTEM != systemd ]] && ! nx_clear_crashed_service "$tx_service"; then
                failed=1; keep_unit=1
            fi
            if (( ! was_enabled )); then
                if [[ $INIT_SYSTEM == systemd ]]; then
                    systemctl disable "$tx_service.service" || failed=1
                elif [[ -d $NX_RUN/openrc && -L /etc/runlevels/default/$tx_service ]]; then
                    rc-update del "$tx_service" default || failed=1
                fi
            fi
        else failed=1; fi
    fi
    for i in "${!paths[@]}"; do nx_restore_file "${paths[i]}" "$work/file-$i" || failed=1; done
    if [[ -n $cert_dir && $had_dir == 0 ]]; then nx_trim "$cert_dir" || failed=1; fi
    if (( tx_unit_written && ! keep_unit )); then
        nx_restore_file "$unit" "$work/unit" || failed=1
        if [[ $INIT_SYSTEM == systemd ]]; then systemctl daemon-reload || failed=1; fi
        if (( was_active && tx_start_attempted )); then nx_restart_verified "$tx_service" || failed=1; fi
    fi
    if (( failed )); then
        ui_err "部署失败，部分资源未能恢复，已保留恢复记录  $work"
        return 2
    fi
    ui_err '部署失败，已撤销本次节点变更。'
    return 1
}

# Idempotently reconcile legacy installs without restarting running proxy services:
# 1) Sync owner ($NEXUS_USER) and tighten owned config/key permissions to 600
# 2) Backfill _restore-hops hook into owned legacy nexus-singbox unit files
# 3) Migrate legacy acme.sh Le_ReloadCmd callbacks to _reload-certs (including renewed certs)
nx_reconcile_legacy() {
    nx_load_id || return 0
    local f cur_owner cur_mode user_ready=0

    # Root-only config file
    f="$NEXUS_DIR/socks_outbound.conf"
    if [[ -f $f && ! -L $f ]] && nx_owned "$f"; then
        if [[ $(stat -c %a "$f" 2>/dev/null || true) != 600 ]]; then
            chmod 600 "$f" 2>/dev/null || true
        fi
    fi

    # Service-readable configs and private keys: always chown BEFORE chmod 600
    for f in \
        "$NEXUS_DIR/xray/config.json" \
        "$NEXUS_DIR/sing-box/config.json" \
        "$NEXUS_DIR/warp/wireproxy.conf" \
        "$NEXUS_DIR/warp/wgcf-account.toml" \
        "$NEXUS_DIR/warp/wgcf-profile.conf" \
        "$NEXUS_DIR"/xray/certs/*/key.pem \
        "$NEXUS_DIR"/sing-box/certs/*/key.pem; do
        if [[ -f $f && ! -L $f ]] && nx_owned "$f"; then
            cur_owner=$(stat -c %U "$f" 2>/dev/null || true)
            cur_mode=$(stat -c %a "$f" 2>/dev/null || true)
            if [[ "$cur_owner" != "$NEXUS_USER" || "$cur_mode" != 600 ]]; then
                if (( ! user_ready )); then
                    ensure_nexus_user
                    user_ready=1
                fi
                chown "$NEXUS_USER" "$f" 2>/dev/null && chmod 600 "$f" 2>/dev/null || true
            fi
        fi
    done

    local unit="$NX_SYSTEMD/nexus-singbox.service"
    [[ "$INIT_SYSTEM" != "systemd" ]] && unit="$NX_OPENRC/nexus-singbox"
    if [[ -f $unit && ! -L $unit ]] && ! grep -q '_restore-hops' "$unit" 2>/dev/null; then
        if nx_check_service nexus-singbox 2>/dev/null; then
            local sb_cmd
            sb_cmd=$(nx_service_cmd nexus-singbox) &&
                nx_write_service_unit "nexus-singbox" "$sb_cmd" "NexusNode sing-box Service" 2>/dev/null && {
                    [[ "$INIT_SYSTEM" == "systemd" ]] && systemctl daemon-reload 2>/dev/null || true
                } || true
        fi
    fi

    if declare -F nx_migrate_acme_reloadcmd >/dev/null 2>&1 && declare -F nx_cert_validate_pair >/dev/null 2>&1; then
        local cert_sub domain mig_rc
        for cert_sub in "$NEXUS_DIR"/xray/certs/*; do
            [[ -d $cert_sub && ! -L $cert_sub ]] || continue
            domain=${cert_sub##*/}
            if [[ -f "$cert_sub/cert.pem" && ! -L "$cert_sub/cert.pem" ]] &&
               [[ -f "$cert_sub/key.pem" && ! -L "$cert_sub/key.pem" ]] &&
               [[ -e $(nx_receipt "$cert_sub/cert.pem") && -e $(nx_receipt "$cert_sub/key.pem") ]]; then
                if nx_cert_validate_pair "$cert_sub/cert.pem" "$cert_sub/key.pem" "$domain" 0 &&
                   nx_acme_find_verified_conf "$domain" "$cert_sub/cert.pem" "$cert_sub/key.pem" 1 >/dev/null; then
                    mig_rc=0
                    nx_migrate_acme_reloadcmd "$domain" 2>/dev/null || mig_rc=$?
                    if (( mig_rc == 0 || mig_rc == 3 )) &&
                       { ! nx_owned "$cert_sub/cert.pem" || ! nx_owned "$cert_sub/key.pem"; }; then
                        if (( ! user_ready )); then
                            ensure_nexus_user
                            user_ready=1
                        fi
                        if chown "$NEXUS_USER" "$cert_sub/cert.pem" "$cert_sub/key.pem" 2>/dev/null; then
                            chmod 644 "$cert_sub/cert.pem" 2>/dev/null || true
                            chmod 600 "$cert_sub/key.pem" 2>/dev/null || true
                        fi
                        nx_record "$cert_sub/cert.pem" 2>/dev/null || true
                        nx_record "$cert_sub/key.pem" 2>/dev/null || true
                    fi
                fi
            fi
        done
    fi
}

service_ctl() {
    local action=$1 svc_name=$2
    nx_guard_service "$svc_name" || return 1
    if [[ $INIT_SYSTEM == systemd ]]; then
        systemctl "$action" "$svc_name.service"
    elif [[ -d $NX_RUN/openrc ]]; then
        rc-service "$svc_name" "$action" && return 0
        # A crashed service keeps a dead pidfile and may refuse a normal start.
        [[ $action == start || $action == restart ]] &&
            nx_pidfile_stale "$NX_RUN/$svc_name-$NX_ID.pid" || return 1
        rc-service "$svc_name" zap >/dev/null 2>&1 && rc-service "$svc_name" start
    else
        nx_background "$action" "$svc_name"
    fi
}

# A restart command can succeed while the process exits a moment later.
nx_restart_verified() {
    service_ctl restart "$1" && sleep 1 && ui_service_active "$1"
}

get_public_ip() {
    local ip=""
    ip=$(curl -fsSL4 -m 3 https://ipv4.ip.sb 2>/dev/null \
        || curl -fsSL4 -m 3 https://api.ipify.org 2>/dev/null \
        || curl -fsSL4 -m 3 https://icanhazip.com 2>/dev/null \
        || true)
    if [[ -z "$ip" ]]; then
        ip=$(curl -fsSL6 -m 3 https://ipv6.ip.sb 2>/dev/null \
            || curl -fsSL6 -m 3 https://api64.ipify.org 2>/dev/null \
            || true)
    fi
    if [[ -z "$ip" ]]; then
        ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    fi
    echo "$ip"
}

format_ip_for_url() {
    local ip="$1"
    if [[ "$ip" == *:* ]]; then
        echo "[$ip]"
    else
        echo "$ip"
    fi
}

base64_encode_oneline() {
    printf '%s' "$1" | base64 | tr -d '\r\n'
}
