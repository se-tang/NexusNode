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
}

# ============================================================
# 13: Hy2 hop overlap rejected, failed update restores old record, restore checks config
# ============================================================
test_13_hy2_hop_overlap_and_rollback() {
    echo "--- Test 13: Hy2 hop overlap, rollback on failure, and config check on restore ---"
    local d="$root/t13"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/sing-box"

        nft() { return 0; }
        open_firewall_port() { return 0; }

        # Register first hop on port 12345: 30000:40000
        setup_hy2_port_hopping 12345 "30000:40000" >/dev/null 2>&1 || fail "13a: initial hop setup failed"
        [[ -f "$NX_STATE/hop-12345" ]] || fail "13a: hop-12345 not recorded"

        # 13b: Partially overlapping range on port 22222 (35000:45000) MUST be rejected!
        if setup_hy2_port_hopping 22222 "35000:45000" >/dev/null 2>&1; then
            fail "13b: overlapping hop range 35000:45000 was accepted!"
        fi
        [[ ! -e "$NX_STATE/hop-22222" ]] || fail "13b: hop-22222 was created despite overlap!"

        # 13c: Shared boundary (40000:50000) MUST be rejected!
        if setup_hy2_port_hopping 22222 "40000:50000" >/dev/null 2>&1; then
            fail "13c: shared-boundary hop range 40000:50000 was accepted!"
        fi

        # 13d: Adjacent non-overlapping (40001:50000) MUST succeed!
        setup_hy2_port_hopping 22222 "40001:50000" >/dev/null 2>&1 || fail "13d: adjacent range 40001:50000 rejected!"

        # 13e: Modifying hop-12345 when nx_apply_hop_rule fails -> old record 30000:40000 MUST be preserved!
        eval "$(declare -f nx_apply_hop_rule | sed '1s/nx_apply_hop_rule/_orig_apply_hop/')"
        nx_apply_hop_rule() {
            if [[ $3 == 20000 ]]; then return 1; fi
            _orig_apply_hop "$@"
        }
        if setup_hy2_port_hopping 12345 "20000:25000" >/dev/null 2>&1; then
            fail "13e: setup_hy2_port_hopping should fail when apply fails"
        fi
        [[ -f "$NX_STATE/hop-12345" ]] && grep -q '30000 40000' "$NX_STATE/hop-12345" || \
            fail "13e: old hop-12345 record was lost after failed update!"

        # 13f: nx_restore_hops skips ports that are no longer hysteria2 in sing-box config
        cat > "$SINGBOX_CFG" <<'EOF'
{"inbounds":[{"tag":"sb-mixed-12345","listen_port":12345,"type":"mixed"},{"tag":"sb-hy2-22222","listen_port":22222,"type":"hysteria2"}]}
EOF
        nx_record "$SINGBOX_CFG"
        nx_apply_hop_rule() { echo "restore:$1" >> "$d/restore.log"; return 0; }
        nx_restore_hops >/dev/null 2>&1 || true
        ! grep -Fxq "restore:12345" "$d/restore.log" || fail "13f: nx_restore_hops restored hop for non-hy2 port 12345!"
        grep -Fxq "restore:22222" "$d/restore.log" || fail "13f: nx_restore_hops skipped valid hy2 port 22222!"
    )
    echo "PASS: 13"
}

# ============================================================
# 14: open_firewall_port tracks failure status instead of silently swallowing
# ============================================================
test_14_firewall_status_tracking() {
    echo "--- Test 14: open_firewall_port records failed/exists/added/inactive status ---"
    local d="$root/t14"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        # Simulate ufw active but ufw allow fails
        ufw() {
            if [[ $1 == status ]]; then echo "Status: active"; return 0; fi
            return 1
        }
        systemctl() { return 1; }
        open_firewall_port 12345 tcp >/dev/null 2>&1 || true
        [[ "${NX_FW_LAST_STATUS:-}" == "failed" ]] || fail "14: expected NX_FW_LAST_STATUS=failed, got '${NX_FW_LAST_STATUS:-}'"
    )
    echo "PASS: 14"
}

# ============================================================
# 15: CLI missing value must NOT hang; unknown flags/modes/warp actions/dep fail must abort
# ============================================================
test_15_cli_parsing_strict() {
    echo "--- Test 15: CLI missing value, unknown flags, dep failure, unknown warp action ---"
    local d="$root/t15"
    (
        source_libs
        setup_env "$d"
        # Extract handle_cli_args from nexus.sh without running main
        eval "$(awk '/^handle_cli_args\(\)/,/^}/' "$repo/nexus.sh")"
        install_base_deps() { echo "DEPS" >> "$d/call.log"; return 0; }
        deploy_xray_node() { echo "DEPLOY_XRAY:$*" >> "$d/call.log"; return 0; }
        deploy_singbox_node() { echo "DEPLOY_SB:$*" >> "$d/call.log"; return 0; }
        install_warp_outbound() { echo "WARP_ON" >> "$d/call.log"; return 0; }
        disable_warp_outbound() { echo "WARP_OFF" >> "$d/call.log"; return 0; }
        print_cli_help() { :; }

        # 15a: Missing value at end (--port) must exit fast non-zero (never hang!)
        local rc=0
        timeout 2 bash -c '
            source "'"$repo"'/lib/ui.sh"
            source "'"$repo"'/lib/net.sh"
            eval "$(awk '\''/^handle_cli_args\(\)/,/^}/'\'' "'"$repo"'/nexus.sh")"
            install_base_deps() { return 0; }
            deploy_xray_node() { echo DEPLOYED; return 0; }
            handle_cli_args add xray --port
        ' >/dev/null 2>&1 || rc=$?
        (( rc != 0 && rc != 124 )) || fail "15a: 'add xray --port' hung or returned 0 (rc=$rc)!"

        # 15b: Unknown option --bogus -> must fail before deploy!
        rm -f "$d/call.log"
        if (handle_cli_args add xray --bogus 123) >/dev/null 2>&1; then
            fail "15b: unknown flag --bogus returned 0!"
        fi
        [[ ! -f "$d/call.log" ]] || fail "15b: deploy/deps called despite unknown flag!"

        # 15c: Dependency failure -> deploy must NOT be called!
        install_base_deps() { return 1; }
        if (handle_cli_args add xray --port 12345) >/dev/null 2>&1; then
            fail "15c: dep failure still returned 0!"
        fi
        [[ ! -f "$d/call.log" ]] || fail "15c: deploy called despite install_base_deps failure!"

        # 15d: Unknown warp sub-action -> must NOT enable WARP!
        install_base_deps() { return 0; }
        if (handle_cli_args warp status-typo) >/dev/null 2>&1; then
            fail "15d: unknown warp action returned 0!"
        fi
        [[ ! -f "$d/call.log" ]] || fail "15d: unknown warp action triggered install_warp_outbound!"

        # 15e: Non-interactive tcp-tls missing --sni -> must fail before deploy!
        if (handle_cli_args add xray tcp-tls --port 12345 </dev/null) >/dev/null 2>&1; then
            fail "15e: non-interactive tcp-tls without --sni returned 0!"
        fi
        [[ ! -f "$d/call.log" ]] || fail "15e: deploy called for tcp-tls without --sni!"
    )
    echo "PASS: 15"
}

# ============================================================
# 16: Port validation: stdout pure integer, rejects 0/00080/65536/internal space/exhausted CF ports
# ============================================================
test_16_port_validation_clean() {
    echo "--- Test 16: get_valid_port & get_cf_https_port clean stdout, octal/range/exhaustion ---"
    local d="$root/t16"
    (
        source_libs
        setup_env "$d"

        # 16a: Occupied port -> stdout must contain ONLY '12345', no warning mixed into stdout!
        ss() { echo "LISTEN 0 128 0.0.0.0:12345 0.0.0.0:*"; }
        local out
        out=$(get_valid_port "12345" 2>/dev/null) || fail "16a: valid occupied port failed"
        [[ "$out" == "12345" ]] || fail "16a: stdout polluted with warning: '$out'"

        # 16b: Reject 0, 00080, 65536, internal whitespace, overly long number
        ss() { return 0; }
        for bad in "0" "00080" "65536" "999999999999" "12 34" "abc"; do
            if get_valid_port "$bad" >/dev/null 2>&1; then
                fail "16b: invalid port '$bad' was accepted!"
            fi
        done

        # 16c: All CF HTTPS ports occupied -> get_cf_https_port MUST return non-zero (NOT 443!)
        is_port_in_use() { return 0; }
        if out=$(get_cf_https_port 2>/dev/null); then
            fail "16c: get_cf_https_port returned '$out' when all candidate ports were occupied!"
        fi
    )
    echo "PASS: 16"
}

case "${1:-all}" in
    13) test_13_hy2_hop_overlap_and_rollback ;;
    14) test_14_firewall_status_tracking ;;
    15) test_15_cli_parsing_strict ;;
    16) test_16_port_validation_clean ;;
    all)
        test_13_hy2_hop_overlap_and_rollback
        test_14_firewall_status_tracking
        test_15_cli_parsing_strict
        test_16_port_validation_clean
        echo "All Step-5 (13-16) regression tests passed."
        ;;
esac
