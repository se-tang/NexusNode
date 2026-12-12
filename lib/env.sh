#!/usr/bin/env bash
# ==============================================================================
# NexusNode Environment & Service Abstraction (systemd + Alpine OpenRC)
# ==============================================================================

export NEXUS_DIR="/etc/nexusnode"
export NEXUS_USER="nexus"
export INIT_SYSTEM="systemd"
export PKG_MGR="apt"
export BASE_DEPS_DONE="false"

detect_environment() {
    if [[ $EUID -ne 0 ]]; then
        ui_err "请使用 root 权限运行此脚本 (sudo -i)"
        exit 1
    fi

    if [[ -f /etc/alpine-release ]]; then
        export PKG_MGR="apk"
        export INIT_SYSTEM="openrc"
    elif command -v apt-get >/dev/null 2>&1; then
        export PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then
        export PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        export PKG_MGR="yum"
    fi

    if ! command -v systemctl >/dev/null 2>&1 && command -v rc-service >/dev/null 2>&1; then
        export INIT_SYSTEM="openrc"
    fi
}

nx_prepare_dirs() {
    local dir
    for dir in "$NEXUS_DIR" "$NEXUS_DIR"/{xray,xray/certs,sing-box,sing-box/certs,warp,links}; do
        nx_directory "$dir" || return 1
    done
}

install_base_deps() {
    [[ "$BASE_DEPS_DONE" == "true" ]] && return 0

    local missing=0
    for cmd in curl jq unzip openssl ss; do
        command -v "$cmd" >/dev/null 2>&1 || { missing=1; break; }
    done
    if [[ $missing -eq 0 ]]; then
        export BASE_DEPS_DONE="true"
        return 0
    fi

    local cmd=""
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

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${port/-/:}/${proto}" >/dev/null 2>&1 || true
    fi

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --permanent --add-port="${port/:/-}/${proto}" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
}

# Render and record a managed service definition (systemd or OpenRC)
nx_write_service_unit() {
    local svc_name="$1"
    local exec_cmd="$2"
    local desc="$3"
    local unit

    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        unit="$NX_SYSTEMD/$svc_name.service"
        local pre_line=""
        if [[ "$svc_name" == "nexus-singbox" ]]; then
            pre_line="ExecStartPre=+-/usr/bin/env bash ${SCRIPT_DIR:-$NX_APP}/nexus.sh _restore-hops"$'\n'
        fi
        cat > "$unit" <<EOF || return 1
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
        nx_record "$unit" || return 1
    else
        local log_dir="$NX_STATE/log" log="$NX_STATE/log/$svc_name.log"
        nx_available "$log" inode && touch "$log" && nx_record "$log" inode || return 1
        unit="$NX_OPENRC/$svc_name"
        local pre_hook=""
        if [[ "$svc_name" == "nexus-singbox" ]]; then
            pre_hook="start_pre() { bash \"${SCRIPT_DIR:-$NX_APP}/nexus.sh\" _restore-hops 2>/dev/null || true; }"$'\n\n'
        fi
        cat > "$unit" <<EOF || return 1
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
        chmod +x "$unit" && nx_record "$unit" || return 1
    fi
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

    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        run_step "注册并启动 ${svc_name} 沙盒守护进程" "systemctl daemon-reload && systemctl enable ${svc_name} && systemctl restart ${svc_name} && sleep 1 && systemctl is-active --quiet ${svc_name}"
    else
        if [[ -d $NX_RUN/openrc ]]; then
            run_step "注册并启动 ${svc_name} (OpenRC) 服务" "rc-update add ${svc_name} default 2>/dev/null || true; rc-service ${svc_name} restart && sleep 1 && rc-service ${svc_name} status"
        else
            nx_background restart "$svc_name"
        fi
    fi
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

    if declare -F nx_migrate_acme_reloadcmd >/dev/null 2>&1; then
        local cert_sub domain mig_rc
        for cert_sub in "$NEXUS_DIR"/xray/certs/*; do
            [[ -d $cert_sub && ! -L $cert_sub ]] || continue
            domain=${cert_sub##*/}
            # Check receipt existence (not only pre-renewal digest) so certs already renewed
            # by legacy acme.sh callbacks (including r67 installs where callback was migrated
            # before receipts were refreshed) reconcile cleanly for uninstall.
            if [[ -f "$cert_sub/cert.pem" && ! -L "$cert_sub/cert.pem" ]] &&
               [[ -f "$cert_sub/key.pem" && ! -L "$cert_sub/key.pem" ]] &&
               [[ -e $(nx_receipt "$cert_sub/cert.pem") && -e $(nx_receipt "$cert_sub/key.pem") ]]; then
                mig_rc=0
                nx_migrate_acme_reloadcmd "$domain" 2>/dev/null || mig_rc=$?
                if (( mig_rc == 0 || mig_rc == 3 )) &&
                   { ! nx_owned "$cert_sub/cert.pem" || ! nx_owned "$cert_sub/key.pem"; }; then
                    if command -v openssl >/dev/null 2>&1 &&
                       openssl x509 -in "$cert_sub/cert.pem" -noout -checkhost "$domain" >/dev/null 2>&1; then
                        local cert_pub key_pub acme_match=0 acme_home="${ACME_HOME:-/root/.acme.sh}" acme_dir=""
                        cert_pub=$(openssl x509 -in "$cert_sub/cert.pem" -pubkey -noout 2>/dev/null || true)
                        key_pub=$(openssl pkey -in "$cert_sub/key.pem" -pubout 2>/dev/null || true)
                        if [[ -d "${acme_home}/${domain}_ecc" && ! -L "${acme_home}/${domain}_ecc" ]]; then
                            acme_dir="${acme_home}/${domain}_ecc"
                        elif [[ -d "${acme_home}/${domain}" && ! -L "${acme_home}/${domain}" ]]; then
                            acme_dir="${acme_home}/${domain}"
                        fi
                        if [[ -n "$acme_dir" ]] &&
                           [[ -f "${acme_dir}/fullchain.cer" && ! -L "${acme_dir}/fullchain.cer" ]] &&
                           [[ -f "${acme_dir}/${domain}.key" && ! -L "${acme_dir}/${domain}.key" ]] &&
                           cmp -s "$cert_sub/cert.pem" "${acme_dir}/fullchain.cer" &&
                           cmp -s "$cert_sub/key.pem" "${acme_dir}/${domain}.key"; then
                            acme_match=1
                        fi
                        if [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" && "$acme_match" -eq 1 ]]; then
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
        rc-service "$svc_name" "$action"
    else
        nx_background "$action" "$svc_name"
    fi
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
