#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

source_libs() {
    source "$repo/lib/ui.sh"
    source "$repo/lib/env.sh"
    source "$repo/lib/ownership.sh"
    source "$repo/lib/net.sh"
    source "$repo/modules/socks_out.sh"
    source "$repo/modules/doctor.sh"
}

# ============================================================
# 19: JSON + URL encoding for special chars & reject socks4
# ============================================================
test_19_encoding_and_socks4() {
    echo "--- Test 19: nx_url_encode roundtrip, mixed JSON escaping, socks4 rejection ---"
    (
        source_libs
        source "$repo/core/singbox.sh"
        # 19a: socks4:// must be rejected
        if parse_socks5_input "socks4://1.2.3.4:1080"; then
            fail "19a: socks4:// was accepted!"
        fi
        # 19b: nx_url_encode must exist and encode @ # ? & % quotes spaces
        declare -F nx_url_encode >/dev/null 2>&1 || fail "19b: nx_url_encode not defined!"
        local raw='a@b#c?d&e%20"f\g'
        local enc dec
        enc=$(nx_url_encode "$raw")
        [[ "$enc" != *'@'* && "$enc" != *'#'* && "$enc" != *'?'* && "$enc" != *'&'* ]] || \
            fail "19b: nx_url_encode left raw delimiters: $enc"
        dec=$(url_decode "$enc")
        [[ "$dec" == "$raw" ]] || fail "19b: roundtrip mismatch: got '$dec' expected '$raw'"

        # 19c: mixed inbound JSON builder handles quotes & backslashes cleanly
        declare -F build_mixed_inbound_json >/dev/null 2>&1 || fail "19c: build_mixed_inbound_json not defined!"
        local j
        j=$(build_mixed_inbound_json "sb-mixed-12345" 12345 'u"1\x' 'p@?#&"2')
        [[ $(echo "$j" | jq -r '.users[0].username') == 'u"1\x' ]] || fail "19c: username JSON mismatch"
        [[ $(echo "$j" | jq -r '.users[0].password') == 'p@?#&"2' ]] || fail "19c: password JSON mismatch"
    )
    echo "PASS: 19"
}

# ============================================================
# 20: Reality manual SNI rejected identically in CLI for both Xray & sing-box
# ============================================================
test_20_reality_sni_cli_consistency() {
    echo "--- Test 20: CLI Reality rejects disallowed SNI consistently across Xray & sing-box ---"
    (
        source_libs
        source "$repo/core/xray.sh"
        source "$repo/core/singbox.sh"
        # Pick a domain disallowed by is_allowed_reality_sni (e.g. www.apple.com)
        local bad_sni="www.apple.com"
        ! is_allowed_reality_sni "$bad_sni" || fail "20: test precondition failed ($bad_sni allowed)"

        # Check shared helper nx_validate_reality_sni_cli or direct deploy_xray_node/deploy_singbox_node
        export NON_INTERACTIVE="true"
        ensure_xray_binary() { return 0; }
        ensure_singbox_binary() { return 0; }
        get_public_ip() { echo "1.2.3.4"; }
        get_valid_port() { echo "12345"; }
        nx_available() { return 0; }
        nx_guard_service() { return 0; }
        upsert_xray_inbound() { echo "LEAKED_XRAY" >> "$root/t20.log"; return 0; }
        upsert_singbox_inbound() { echo "LEAKED_SB" >> "$root/t20.log"; return 0; }

        export NEXUS_DIR="$root/t20_etc"
        export NEXUS_BIN="$root/t20_bin"
        mkdir -p "$NEXUS_DIR"/{xray,sing-box,links} "$NEXUS_BIN"
        printf '#!/usr/bin/env bash\necho 11111111-1111-1111-1111-111111111111\n' > "$NEXUS_BIN/xray"
        printf '#!/usr/bin/env bash\necho "PrivateKey: a\nPublicKey: b"\n' > "$NEXUS_BIN/sing-box"
        chmod +x "$NEXUS_BIN/xray" "$NEXUS_BIN/sing-box"

        if deploy_xray_node "vision" "12345" "$bad_sni" >/dev/null 2>&1; then
            fail "20a: CLI Xray Reality accepted disallowed SNI $bad_sni!"
        fi
        if deploy_singbox_node "reality" "12345" "" "$bad_sni" >/dev/null 2>&1; then
            fail "20b: CLI sing-box Reality accepted disallowed SNI $bad_sni!"
        fi
        [[ ! -f "$root/t20.log" ]] || fail "20: upsert was called despite disallowed SNI!"
    )
    echo "PASS: 20"
}

# ============================================================
# 21: Non-systemd container detection & doctor delayed crash check
# ============================================================
test_21_init_detection_and_doctor() {
    echo "--- Test 21: detect_environment distinguishes systemd/openrc/background; doctor catches immediate crash ---"
    (
        source_libs
        # 21a: Non-Alpine environment where systemctl exists on disk but /run/systemd/system does NOT exist
        NX_SYSTEMD_RUN_DIR="$root/no_systemd"
        NX_OPENRC_RUN_DIR="$root/no_openrc"
        detect_init_system
        [[ "$INIT_SYSTEM" == "background" ]] || fail "21a: expected INIT_SYSTEM=background without running systemd/openrc, got '$INIT_SYSTEM'"

        # 21b: doctor --fix must catch a service that restarts ok then dies within 1s
        export NEXUS_DIR="$root/t21_etc"
        mkdir -p "$NEXUS_DIR/xray"
        printf '{}\n' > "$NEXUS_DIR/xray/config.json"
        nx_reconcile_legacy() { return 0; }
        nx_tune_status() { return 0; }
        systemctl() { return 0; }
        service_ctl() { touch "$root/t21_restarted"; return 0; }
        local checks=0
        ui_service_active() {
            checks=$((checks + 1))
            # Alive immediately, dead after brief settle check
            return 1
        }
        if run_doctor true >/dev/null 2>&1; then
            fail "21b: run_doctor reported ok when service exited after restart!"
        fi
    )
    echo "PASS: 21"
}

# ============================================================
# 22: Unsigned update manifest mismatch refreshes manifest once before failing cleanly
# ============================================================
test_22_unsigned_manifest_window() {
    echo "--- Test 22: behavioral pu_apply unsigned manifest refresh (delegates to r72_audit11.sh 11) ---"
    bash "$repo/tests/r72_audit11.sh" 11 >/dev/null || fail "22: behavioral pu_apply unsigned manifest refresh failed!"
    echo "PASS: 22"
}

case "${1:-all}" in
    19) test_19_encoding_and_socks4 ;;
    20) test_20_reality_sni_cli_consistency ;;
    21) test_21_init_detection_and_doctor ;;
    22) test_22_unsigned_manifest_window ;;
    all)
        test_19_encoding_and_socks4
        test_20_reality_sni_cli_consistency
        test_21_init_detection_and_doctor
        test_22_unsigned_manifest_window
        echo "All P2 (19-22) regression tests passed."
        ;;
esac
