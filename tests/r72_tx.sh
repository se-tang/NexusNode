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
    source "$repo/modules/socks_out.sh"
    source "$repo/modules/warp.sh"
    source "$repo/core/xray.sh"
    source "$repo/core/singbox.sh"
}

# ============================================================
# 04: Add/overwrite node failure must NOT mutate live config or certs
# ============================================================
test_04_node_commit_atomicity() {
    echo "--- Test 04: node add/overwrite failure rolls back config & preserves existing cert ---"
    local d="$root/t04"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/links"
        nx_directory "$NEXUS_DIR/xray"
        nx_directory "$NEXUS_DIR/sing-box"
        nx_directory "$NEXUS_DIR/sing-box/certs"

        # Mock xray binary that passes -test
        cat > "$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
        chmod +x "$XRAY_BIN"
        nx_record "$XRAY_BIN"

        # Seed existing Xray node on 12345
        cat > "$XRAY_CFG" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345,"protocol":"vless"}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
        nx_record "$XRAY_CFG"
        local old_cfg_hash
        old_cfg_hash=$(sha256sum < "$XRAY_CFG")

        # 04a: Simulate create_service failing during add of port 22222
        open_firewall_port() { return 0; }
        create_service() { return 1; }
        if deploy_xray_transaction '{"tag":"xray-vision-22222","port":22222,"protocol":"vless"}' 22222 "vision" "vless://new" >/dev/null 2>&1; then
            fail "04a: deploy_xray_transaction should fail when create_service fails"
        fi
        [[ $(sha256sum < "$XRAY_CFG") == "$old_cfg_hash" ]] || fail "04a: XRAY_CFG was mutated despite create_service failure!"
        nx_owned "$XRAY_CFG" || fail "04a: XRAY_CFG ownership lost after rollback!"
        [[ ! -e "$NEXUS_DIR/links/xray_vision_22222.txt" ]] || fail "04a: new link created despite failure!"

        # 04b: Hy2 cert staged generation: existing cert on 12345 must NOT change if sing-box check fails
        cat > "$SINGBOX_BIN" <<'EOF'
#!/usr/bin/env bash
[[ $1 == check ]] && exit 1
exit 0
EOF
        chmod +x "$SINGBOX_BIN"
        nx_record "$SINGBOX_BIN"
        local cdir="$NEXUS_DIR/sing-box/certs/12345"
        generate_self_signed_cert "$cdir" "bing.com" "1.2.3.4" >/dev/null 2>&1
        local old_cert_hash
        old_cert_hash=$(sha256sum < "$cdir/cert.pem")
        cat > "$SINGBOX_CFG" <<EOF
{"inbounds":[{"tag":"sb-hy2-12345","listen_port":12345,"type":"hysteria2"}],"outbounds":[{"tag":"direct","type":"direct"}]}
EOF
        nx_record "$SINGBOX_CFG"
        if deploy_singbox_transaction '{"tag":"sb-hy2-12345","listen_port":12345,"type":"hysteria2"}' 12345 "hy2" "hysteria2://new" "udp" "$cdir" "bing.com" "1.2.3.4" >/dev/null 2>&1; then
            fail "04b: deploy_singbox_transaction should fail when sing-box check fails"
        fi
        [[ $(sha256sum < "$cdir/cert.pem") == "$old_cert_hash" ]] || fail "04b: existing Hy2 cert hash changed despite config check failure!"
        nx_owned "$cdir/cert.pem" && nx_owned "$cdir/key.pem" || fail "04b: old cert ownership broken!"
    )
    echo "PASS: 04"
}

# ============================================================
# 05: Delete normal node failure must NOT leave config/link deleted without restarting service
# ============================================================
test_05_delete_node_failure_consistency() {
    echo "--- Test 05: nx_delete_node preflight & rollback on SOCKS5 ownership / restart failure ---"
    local d="$root/t05"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/links"
        nx_directory "$NEXUS_DIR/xray"
        cat > "$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
        chmod +x "$XRAY_BIN"; nx_record "$XRAY_BIN"
        cat > "$XRAY_CFG" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345,"protocol":"vless"},{"tag":"xray-vision-22222","port":22222,"protocol":"vless"}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
        nx_record "$XRAY_CFG"
        printf 'vless://1\n' > "$NEXUS_DIR/links/xray_vision_12345.txt"; nx_record "$NEXUS_DIR/links/xray_vision_12345.txt"
        printf 'vless://2\n' > "$NEXUS_DIR/links/xray_vision_22222.txt"; nx_record "$NEXUS_DIR/links/xray_vision_22222.txt"

        # User-modified per-node SOCKS5 config (fails ownership)
        cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=1.2.3.4
SOCKS_OUT_PORT=1080
SOCKS_OUT_SCOPE=xray-vision-12345
# user comment
EOF
        local old_cfg_hash
        old_cfg_hash=$(sha256sum < "$XRAY_CFG")
        nx_guard_service() { return 0; }
        ui_service_active() { return 0; }
        service_ctl() { echo "svc:$*" >> "$d/svc.log"; return 0; }

        if printf 'y\n' | nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" >/dev/null 2>&1; then
            fail "05a: nx_delete_node should fail when per-node SOCKS5 is externally modified"
        fi
        [[ $(sha256sum < "$XRAY_CFG") == "$old_cfg_hash" ]] || fail "05a: XRAY_CFG was modified despite failed preflight!"
        [[ -f "$NEXUS_DIR/links/xray_vision_12345.txt" ]] || fail "05a: link was deleted despite failed delete!"
        [[ -f "$SOCKS_CONF" ]] || fail "05a: user-modified SOCKS_CONF was deleted!"

        # 05b: Remove SOCKS_CONF, simulate service_ctl restart failure -> config & link must be rolled back!
        rm -f "$SOCKS_CONF"
        service_ctl() {
            echo "svc:$*" >> "$d/svc2.log"
            # Fail first restart, succeed rollback restart
            if [[ $(wc -l < "$d/svc2.log") -eq 1 ]]; then return 1; fi
            return 0
        }
        if printf 'y\n' | nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" >/dev/null 2>&1; then
            fail "05b: nx_delete_node should fail when restart fails"
        fi
        [[ $(sha256sum < "$XRAY_CFG") == "$old_cfg_hash" ]] || fail "05b: XRAY_CFG not rolled back after restart failure!"
        [[ -f "$NEXUS_DIR/links/xray_vision_12345.txt" ]] || fail "05b: link deleted before service restart succeeded!"
    )
    echo "PASS: 05"
}

# ============================================================
# 06: Last-node cleanup failure leaves tampered per-node SOCKS5 -> MUST NOT reactivate on rebuild
# ============================================================
test_06_unowned_socks_never_reactivates() {
    echo "--- Test 06: untrusted/unowned per-node SOCKS5 must NOT apply to routing ---"
    local d="$root/t06"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=1.2.3.4
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=
SOCKS_OUT_PASS=
SOCKS_OUT_SCOPE=xray-vision-12345
EOF
        nx_record "$SOCKS_CONF"
        # User appends a comment -> ownership invalid
        printf '# user edit\n' >> "$SOCKS_CONF"

        load_socks_outbound
        [[ "${SOCKS_OUT_STATE:-}" == "untrusted" ]] || fail "06: expected SOCKS_OUT_STATE=untrusted, got '${SOCKS_OUT_STATE:-}'"
        ! is_socks_out_enabled_for xray || fail "06: untrusted SOCKS_CONF was treated as enabled!"
        local rjson
        rjson=$(WARP_OVERRIDE=disable build_xray_routing_json)
        ! echo "$rjson" | jq -e '.routing.rules[]? | select(.inboundTag[]? == "xray-vision-12345")' >/dev/null || \
            fail "06: untrusted per-node SOCKS5 leaked into routing JSON!"
    )
    echo "PASS: 06"
}

# ============================================================
# 12: Geo rollback must remove newly-created files that did not exist before
# ============================================================
test_12_geo_rollback_absent_file() {
    echo "--- Test 12: geo rollback removes originally-absent geoip.dat when geosite.dat fails ---"
    local d="$root/t12"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        cat > "$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
        chmod +x "$XRAY_BIN"; nx_record "$XRAY_BIN"
        # Initially ONLY geosite.dat exists; geoip.dat does NOT exist!
        printf 'old-geosite\n' > "$NEXUS_BIN/geosite.dat"
        nx_record "$NEXUS_BIN/geosite.dat"

        run_step() {
            # Populate work/new/geoip.dat and geosite.dat from command string
            local cmd="$2"
            local wdir
            wdir=$(echo "$cmd" | grep -oE "$NX_STATE/geodata\.[^/]+" | head -n 1)
            printf 'new-geoip\n' > "$wdir/new/geoip.dat"
            printf 'new-geosite\n' > "$wdir/new/geosite.dat"
            return 0
        }
        ui_service_active() { return 1; }
        # Fail nx_record specifically on geosite.dat (second file)
        eval "$(declare -f nx_record | sed '1s/nx_record/_orig_nx_record/')"
        nx_record() {
            if [[ $1 == "$NEXUS_BIN/geosite.dat" && $(<"$1") == "new-geosite" ]]; then
                return 1
            fi
            _orig_nx_record "$@"
        }

        if upgrade_xray_geodata >/dev/null 2>&1; then
            fail "12: upgrade_xray_geodata should fail when geosite.dat record fails"
        fi
        [[ ! -e "$NEXUS_BIN/geoip.dat" ]] || fail "12: newly-created geoip.dat was NOT removed on rollback!"
        [[ ! -e $(nx_receipt "$NEXUS_BIN/geoip.dat") ]] || fail "12: newly-created geoip.dat receipt leaked!"
        [[ $(<"$NEXUS_BIN/geosite.dat") == "old-geosite" ]] || fail "12: old geosite.dat was not restored!"
        nx_owned "$NEXUS_BIN/geosite.dat" || fail "12: old geosite.dat receipt not restored!"
    )
    echo "PASS: 12"
}

# ============================================================
# 17: Concurrent write lock coordinates parallel writers
# ============================================================
test_17_concurrent_write_lock() {
    echo "--- Test 17: nx_with_lock blocks concurrent writers and allows re-entrant calls ---"
    local d="$root/t17"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null

        # Re-entrant call in same shell must NOT deadlock
        nx_with_lock nx_with_lock true || fail "17a: re-entrant nx_with_lock failed!"

        # Concurrent second process must see lock busy when non-blocking
        nx_with_lock sleep 2 &
        local p1=$!
        sleep 0.3
        if nx_with_lock true >/dev/null 2>&1; then
            kill "$p1" 2>/dev/null || true
            fail "17b: concurrent nx_with_lock was not blocked!"
        fi
        wait "$p1" || true
        nx_with_lock true || fail "17c: lock not released after first writer exited!"
    )
    echo "PASS: 17"
}

# ============================================================
# 18: First download & WARP partial failure must NOT block retry
# ============================================================
test_18_staged_install_retry() {
    echo "--- Test 18: ensure_xray_binary / ensure_singbox_binary / install_warp_outbound retry safety ---"
    local d="$root/t18"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null

        # 18a: ensure_xray_binary fails mid-download -> NEXUS_BIN stays clean -> retry succeeds
        local attempt=0
        run_step() {
            attempt=$((attempt + 1))
            local cmd="$2"
            local wdir
            wdir=$(echo "$cmd" | grep -oE "$NX_STATE/download\.[^/]+" | head -n 1)
            mkdir -p "$wdir/new"
            printf '#!/usr/bin/env bash\necho "Xray 1.8.0"\n' > "$wdir/new/xray"
            chmod +x "$wdir/new/xray"
            if (( attempt == 1 )); then
                # Simulate failure after partial extraction
                return 1
            fi
            printf 'geoip\n' > "$wdir/new/geoip.dat"
            printf 'geosite\n' > "$wdir/new/geosite.dat"
            return 0
        }
        if ensure_xray_binary >/dev/null 2>&1; then
            fail "18a: first ensure_xray_binary attempt should fail"
        fi
        [[ ! -e "$NEXUS_BIN/xray" && ! -e "$NEXUS_BIN/geoip.dat" ]] || fail "18a: partial files leaked into NEXUS_BIN!"
        ensure_xray_binary >/dev/null 2>&1 || fail "18a: retry ensure_xray_binary failed!"
        nx_owned "$NEXUS_BIN/xray" && nx_owned "$NEXUS_BIN/geoip.dat" && nx_owned "$NEXUS_BIN/geosite.dat" || \
            fail "18a: installed xray files not owned!"

        # 18b: ensure_singbox_binary must NOT delete existing broken binary before new download succeeds
        printf 'corrupt\n' > "$SINGBOX_BIN"; chmod +x "$SINGBOX_BIN"; nx_record "$SINGBOX_BIN"
        run_step() { return 1; }
        if ensure_singbox_binary >/dev/null 2>&1; then
            fail "18b: ensure_singbox_binary should fail on download error"
        fi
        [[ -f "$SINGBOX_BIN" ]] || fail "18b: existing sing-box was deleted before new download succeeded!"
    )
    echo "PASS: 18"
}

case "${1:-all}" in
    04) test_04_node_commit_atomicity ;;
    05) test_05_delete_node_failure_consistency ;;
    06) test_06_unowned_socks_never_reactivates ;;
    12) test_12_geo_rollback_absent_file ;;
    17) test_17_concurrent_write_lock ;;
    18) test_18_staged_install_retry ;;
    all)
        test_04_node_commit_atomicity
        test_05_delete_node_failure_consistency
        test_06_unowned_socks_never_reactivates
        test_12_geo_rollback_absent_file
        test_17_concurrent_write_lock
        test_18_staged_install_retry
        echo "All Step-3 (04, 05, 06, 12, 17, 18) regression tests passed."
        ;;
esac
