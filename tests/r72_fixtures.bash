# Offline fixtures shared by the r72 business-entrypoint tests.
setup_env() {
    local d="$1"
    mkdir -p "$d"/{opt,public,etc/nexusnode/links,etc/nexusnode/xray/certs,etc/nexusnode/sing-box/certs,etc/nexusnode/warp,systemd,openrc,run,acme}
    export NX_STATE="$d/state"
    export NX_APP="$d/opt/managed"
    export NX_COMMANDS="$d/public"
    export NX_SYSTEMD="$d/systemd"
    export NX_OPENRC="$d/openrc"
    export NX_RUN="$d/run"
    export NX_SYSCTL="$d/99-nexusnode.conf"
    export NEXUS_DIR="$d/etc/nexusnode"
    export NEXUS_USER=$(id -un)
    export ACME_HOME="$d/acme"
    export INIT_SYSTEM="openrc"
    export SCRIPT_DIR="$NX_APP"
    export SOCKS_CONF="$NEXUS_DIR/socks_outbound.conf"
    export WARP_DIR="$NEXUS_DIR/warp"
    export WARP_CONF="$WARP_DIR/wireproxy.conf"
    export NEXUS_BIN="$NX_STATE/bin"
    export NEXUS_LOG="$NX_STATE/log/install.log"
    export XRAY_BIN="$NEXUS_BIN/xray"
    export XRAY_CFG="$NEXUS_DIR/xray/config.json"
    export SINGBOX_BIN="$NEXUS_BIN/sing-box"
    export SINGBOX_CFG="$NEXUS_DIR/sing-box/config.json"
    export NON_INTERACTIVE="true"
}

source_all() {
    source "$repo/lib/ui.sh"
    source "$repo/lib/ownership.sh"
    source "$repo/lib/env.sh"
    source "$repo/lib/cleanup.sh"
    source "$repo/lib/net.sh"
    source "$repo/modules/warp.sh"
    source "$repo/modules/socks_out.sh"
    source "$repo/modules/doctor.sh"
    source "$repo/modules/tune.sh"
    source "$repo/core/xray.sh"
    source "$repo/core/singbox.sh"
    source "$repo/core/tsubasa.sh"
}

make_mock_xray() {
    cat > "$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    version) echo "Xray 1.8.24"; exit 0 ;;
    uuid) echo "11111111-1111-1111-1111-111111111111"; exit 0 ;;
    x25519) printf "Private key: privkey123\nPublic key: pubkey123\n"; exit 0 ;;
    run) exit 0 ;;
esac
exit 0
EOF
    chmod +x "$XRAY_BIN"
    printf 'geoip\n' > "$NEXUS_BIN/geoip.dat"
    printf 'geosite\n' > "$NEXUS_BIN/geosite.dat"
    nx_record "$XRAY_BIN"
    nx_record "$NEXUS_BIN/geoip.dat"
    nx_record "$NEXUS_BIN/geosite.dat"
}

make_mock_singbox() {
    local check_rc="${1:-0}"
    cat > "$SINGBOX_BIN" <<EOF
#!/usr/bin/env bash
case "\$1" in
    version) echo "sing-box version 1.12.12"; exit 0 ;;
    generate) printf "PrivateKey: sbpriv123\nPublicKey: sbpub123\n"; exit 0 ;;
    check) exit ${check_rc} ;;
esac
exit 0
EOF
    chmod +x "$SINGBOX_BIN"
    nx_record "$SINGBOX_BIN"
}

# Managed directories are created by the product so last-node cleanup can trim them.
setup_managed_case() {
    source_all
    setup_env "$root/$1"
    NEXUS_DIR="$root/$1/etc/managed"
    SOCKS_CONF="$NEXUS_DIR/socks_outbound.conf"
    XRAY_CFG="$NEXUS_DIR/xray/config.json"
    SINGBOX_CFG="$NEXUS_DIR/sing-box/config.json"
    nx_init; nx_prepare_dirs
    if [[ ${2:-} != empty ]]; then make_mock_xray; make_mock_singbox; fi
    get_public_ip() { echo 192.0.2.1; }
    curl() { return 97; }; wget() { return 97; }
    is_warp_active() { return 1; }; ss() { :; }; nft() { :; }
    open_firewall_port() { :; }; ensure_nexus_user() { :; }
    nx_background() { echo "$*" >> "$NX_RUN/actions"; }
    run_step() { return 97; }; nx_confirm() { :; }
    ui_service_active() { return 1; }
    ui_node_card() { echo "$2 $3" >> "$NX_RUN/cards"; }
    check_domain_direct_status() { return 1; }
    prompt_cert_for_domain() { TLS_CERT_FILE="$1/$2/cert.pem"; TLS_KEY_FILE="$1/$2/key.pem"; TLS_INSECURE=0; }
    slink="$NEXUS_DIR/links/singbox_hy2_12345.txt"
    certdir="$NEXUS_DIR/sing-box/certs/12345"
}
