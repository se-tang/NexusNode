#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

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
}

source_libs() {
    source "$repo/lib/ui.sh"
    source "$repo/lib/env.sh"
    source "$repo/lib/ownership.sh"
    source "$repo/lib/cleanup.sh"
    source "$repo/lib/net.sh"
    source "$repo/modules/tune.sh"
    source "$repo/modules/socks_out.sh"
    source "$repo/modules/warp.sh"
    source "$repo/core/xray.sh"
    source "$repo/core/singbox.sh"
}

# E2E Round 1: Multi-node add -> overwrite fail -> retry -> delete -> rebuild
e2e_round_1() {
    echo "=== E2E Round 1: multi-node add, overwrite failure, retry, delete, rebuild ==="
    local d="$root/e2e1"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"; nx_directory "$NEXUS_DIR/links"; nx_directory "$NEXUS_DIR/xray"
        printf '#!/usr/bin/env bash\nexit 0\n' > "$XRAY_BIN"; chmod +x "$XRAY_BIN"; nx_record "$XRAY_BIN"
        open_firewall_port() { return 0; }
        nx_guard_service() { return 0; }
        ui_service_active() { return 0; }
        service_ctl() { return 0; }
        create_service() { return 0; }

        # 1. Add node 1 (12345) and node 2 (22222)
        deploy_xray_transaction '{"tag":"xray-vision-12345","port":12345,"protocol":"vless"}' 12345 "vision" "vless://1" >/dev/null || fail "E2E1: add 12345 failed"
        deploy_xray_transaction '{"tag":"xray-vision-22222","port":22222,"protocol":"vless"}' 22222 "vision" "vless://2" >/dev/null || fail "E2E1: add 22222 failed"
        jq -e '.inbounds | length == 2' "$XRAY_CFG" >/dev/null || fail "E2E1: expected 2 inbounds"

        # 2. Overwrite 12345 with xhttp, simulate create_service failure -> must roll back to vision-12345!
        create_service() { return 1; }
        if deploy_xray_transaction '{"tag":"xray-xhttp-12345","port":12345,"protocol":"vless"}' 12345 "xhttp" "vless://xhttp" >/dev/null 2>&1; then
            fail "E2E1: overwrite should fail"
        fi
        jq -e '.inbounds | map(select(.tag == "xray-vision-12345")) | length == 1' "$XRAY_CFG" >/dev/null || fail "E2E1: vision-12345 lost after failed overwrite"
        [[ -f "$NEXUS_DIR/links/xray_vision_12345.txt" && ! -e "$NEXUS_DIR/links/xray_xhttp_12345.txt" ]] || fail "E2E1: link mismatch after rollback"

        # 3. Retry overwrite succeeds -> old vision link removed, xhttp link saved
        create_service() { return 0; }
        deploy_xray_transaction '{"tag":"xray-xhttp-12345","port":12345,"protocol":"vless"}' 12345 "xhttp" "vless://xhttp" >/dev/null || fail "E2E1: retry overwrite failed"
        [[ -f "$NEXUS_DIR/links/xray_xhttp_12345.txt" && ! -e "$NEXUS_DIR/links/xray_vision_12345.txt" ]] || fail "E2E1: retry link replacement failed"

        # 4. Delete 12345 -> only 22222 remains
        printf 'y\n' | nx_delete_node "$NEXUS_DIR/links/xray_xhttp_12345.txt" >/dev/null || fail "E2E1: delete 12345 failed"
        jq -e '.inbounds | length == 1 and .[0].tag == "xray-vision-22222"' "$XRAY_CFG" >/dev/null || fail "E2E1: wrong inbound remaining"

        # 5. Rebuild 12345 cleanly
        deploy_xray_transaction '{"tag":"xray-vision-12345","port":12345,"protocol":"vless"}' 12345 "vision" "vless://1-rebuilt" >/dev/null || fail "E2E1: rebuild 12345 failed"
        jq -e '.inbounds | length == 2' "$XRAY_CFG" >/dev/null || fail "E2E1: rebuild count mismatch"
    )
    echo "PASS: E2E Round 1"
}

# E2E Round 2: Dual core (one running, one stopped), outbound switch fails on 2nd core -> rollback -> retry
e2e_round_2() {
    echo "=== E2E Round 2: dual-core one running/one stopped, 2nd core fail rollback, retry ==="
    local d="$root/e2e2"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"; nx_directory "$NEXUS_DIR/xray"; nx_directory "$NEXUS_DIR/sing-box"
        printf '#!/usr/bin/env bash\nexit 0\n' > "$XRAY_BIN"; chmod +x "$XRAY_BIN"; nx_record "$XRAY_BIN"
        printf '#!/usr/bin/env bash\n[[ $1 == check ]] && exit 1\nexit 0\n' > "$SINGBOX_BIN"; chmod +x "$SINGBOX_BIN"; nx_record "$SINGBOX_BIN"

        cat > "$XRAY_CFG" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345,"protocol":"vless"}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
        nx_record "$XRAY_CFG"
        cat > "$SINGBOX_CFG" <<'EOF'
{"inbounds":[{"tag":"sb-hy2-23456","listen_port":23456,"type":"hysteria2"}],"outbounds":[{"tag":"direct","type":"direct"}],"route":{"final":"direct"}}
EOF
        nx_record "$SINGBOX_CFG"

        local x0 sb0
        x0=$(sha256sum < "$XRAY_CFG"); sb0=$(sha256sum < "$SINGBOX_CFG")
        # Xray running, sing-box stopped
        ui_service_active() { [[ $1 == nexus-xray ]]; }
        service_ctl() { echo "svc:$*" >> "$d/svc.log"; return 0; }

        # Configure SOCKS5 all -> sing-box check fails -> both configs + SOCKS_CONF unchanged, 0 restarts!
        if configure_socks_outbound "1.2.3.4:1080" "all" >/dev/null 2>&1; then
            fail "E2E2: configure_socks_outbound should fail when sing-box check fails"
        fi
        [[ $(sha256sum < "$XRAY_CFG") == "$x0" && $(sha256sum < "$SINGBOX_CFG") == "$sb0" ]] || fail "E2E2: configs mutated on failure"
        [[ ! -e "$SOCKS_CONF" ]] || fail "E2E2: SOCKS_CONF not rolled back"
        [[ ! -f "$d/svc.log" ]] || fail "E2E2: services restarted on failed validation"

        # Fix sing-box check -> retry succeeds; ONLY nexus-xray (running) is restarted, nexus-singbox (stopped) stays untouched!
        printf '#!/usr/bin/env bash\nexit 0\n' > "$SINGBOX_BIN"; chmod +x "$SINGBOX_BIN"; nx_record "$SINGBOX_BIN"
        configure_socks_outbound "1.2.3.4:1080" "all" >/dev/null || fail "E2E2: retry configure_socks_outbound failed"
        grep -Fxq "svc:restart nexus-xray" "$d/svc.log" || fail "E2E2: running nexus-xray was not restarted"
        ! grep -Fxq "svc:restart nexus-singbox" "$d/svc.log" || fail "E2E2: stopped nexus-singbox was wrongly restarted!"
    )
    echo "PASS: E2E Round 2"
}

# E2E Round 3: Upgrade failure leaves backup -> uninstall blocks preserving entry -> cleanup -> uninstall -> reinstall
e2e_round_3() {
    echo "=== E2E Round 3: leftover backup blocks uninstall, retry after cleanup, clean reinstall ==="
    local d="$root/e2e3"
    (
        source_libs
        setup_env "$d"
        mkdir -p "$d/src"
        cp -a "$repo"/{nexus.sh,install.sh,lib,core,modules} "$d/src/"
        printf '72\n' > "$d/src/.version"
        nx_install_app "$d/src" >/dev/null
        nx_register_commands "$NX_APP" >/dev/null

        # Simulate leftover upgrade backup
        mkdir -p "$NX_STATE/upgrade.E2E/old"
        printf 'old-bin\n' > "$NX_STATE/upgrade.E2E/old/xray"

        if uninstall_all >/dev/null 2>&1; then
            fail "E2E3: uninstall_all should block on upgrade backup"
        fi
        [[ -f "$NX_STATE/owner" && -L "$NX_COMMANDS/nx" && -f "$NX_APP/nexus.sh" && -f "$NX_STATE/upgrade.E2E/old/xray" ]] || \
            fail "E2E3: entrypoints or backup lost on blocked uninstall!"

        # Manual cleanup of backup -> retry uninstall -> succeeds cleanly
        rm -rf "$NX_STATE/upgrade.E2E"
        uninstall_all >/dev/null || fail "E2E3: retry uninstall_all failed"
        [[ ! -e "$NX_STATE" ]] || fail "E2E3: NX_STATE still exists after clean uninstall"

        # Reinstall cleanly
        nx_install_app "$d/src" >/dev/null || fail "E2E3: reinstall failed"
        nx_register_commands "$NX_APP" >/dev/null || fail "E2E3: re-register commands failed"
        nx_load_id || fail "E2E3: nx_load_id failed after reinstall"
    )
    echo "PASS: E2E Round 3"
}

e2e_round_1
e2e_round_2
e2e_round_3
echo "All 3 E2E regression rounds passed."
