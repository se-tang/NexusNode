#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

source "$repo/tests/r72_fixtures.bash"

# ============================================================
# Audit 1: Real deploy_xray_node rolls back config when create_service fails
# ============================================================
audit_01_xray_real_deploy_rollback() {
    echo "--- Audit 01: deploy_xray_node rollback on create_service failure ---"
    local d="$root/a01"
    (
        source_all
        setup_env "$d"
        nx_init >/dev/null
        nx_prepare_dirs
        make_mock_xray
        get_public_ip() { echo "203.0.113.10"; }
        is_port_in_use() { return 1; }
        open_firewall_port() { return 0; }
        nx_guard_service() { return 0; }
        ui_service_active() { return 0; }
        service_ctl() { echo "svc:$*" >> "$d/svc.log"; return 0; }

        # First deploy port 12345 succeeds
        create_service() { return 0; }
        deploy_xray_node "vision" "12345" "www.kernel.org" >/dev/null || fail "a01: initial deploy 12345 failed"
        jq -e '[.inbounds[].port] == [12345]' "$XRAY_CFG" >/dev/null || fail "a01: initial port not [12345]"

        # Second deploy port 22222 fails at create_service
        create_service() { return 1; }
        if deploy_xray_node "vision" "22222" "www.kernel.org" >/dev/null 2>&1; then
            fail "a01: deploy_xray_node should return non-zero when create_service fails"
        fi
        jq -e '[.inbounds[].port] == [12345]' "$XRAY_CFG" >/dev/null || \
            fail "a01: XRAY_CFG leaked port 22222 after failed deploy_xray_node: $(jq -c '[.inbounds[].port]' "$XRAY_CFG")"
        nx_owned "$XRAY_CFG" || fail "a01: XRAY_CFG lost ownership after rollback"
        [[ ! -e "$NEXUS_DIR/links/xray_vision_22222.txt" ]] || fail "a01: 22222 link should not exist"
        [[ -f "$NEXUS_DIR/links/xray_vision_12345.txt" ]] || fail "a01: 12345 link lost"

        # Retry succeeds cleanly without duplicate nodes
        create_service() { return 0; }
        deploy_xray_node "vision" "22222" "www.kernel.org" >/dev/null || fail "a01: retry deploy 22222 failed"
        jq -e '[.inbounds[].port] == [12345, 22222]' "$XRAY_CFG" >/dev/null || fail "a01: retry ports mismatch"
    )
    echo "PASS: Audit 01"
}

# ============================================================
# Audit 2: Real deploy_singbox_node preserves old Hy2 cert fingerprint when check fails
# ============================================================
audit_02_singbox_real_deploy_preserves_cert() {
    echo "--- Audit 02: deploy_singbox_node preserves old Hy2 cert on check failure ---"
    local d="$root/a02"
    (
        source_all
        setup_env "$d"
        nx_init >/dev/null
        nx_prepare_dirs
        make_mock_singbox 0
        get_public_ip() { echo "203.0.113.10"; }
        is_port_in_use() { return 1; }
        open_firewall_port() { return 0; }
        nx_guard_service() { return 0; }
        create_service() { return 0; }
        ui_service_active() { return 0; }
        service_ctl() { return 0; }
        nft() { return 0; }

        deploy_singbox_node "hy2" "12345" "30000:40000" "www.kernel.org" >/dev/null || fail "a02: initial hy2 deploy failed"
        local cert_file="$NEXUS_DIR/sing-box/certs/12345/cert.pem"
        local key_file="$NEXUS_DIR/sing-box/certs/12345/key.pem"
        local link_file="$NEXUS_DIR/links/singbox_hy2_12345.txt"
        local orig_cert_hash orig_key_hash orig_link orig_cfg_hash
        orig_cert_hash=$(sha256sum < "$cert_file")
        orig_key_hash=$(sha256sum < "$key_file")
        orig_link=$(<"$link_file")
        orig_cfg_hash=$(sha256sum < "$SINGBOX_CFG")

        # Now simulate candidate config check failure during same-port Hy2 redeploy!
        make_mock_singbox 1
        if deploy_singbox_node "hy2" "12345" "30000:40000" "www.kernel.org" >/dev/null 2>&1; then
            fail "a02: redeploy should fail when sing-box check fails"
        fi
        [[ $(sha256sum < "$cert_file") == "$orig_cert_hash" ]] || fail "a02: old Hy2 cert fingerprint changed despite check failure!"
        [[ $(sha256sum < "$key_file") == "$orig_key_hash" ]] || fail "a02: old Hy2 key changed despite check failure!"
        [[ $(<"$link_file") == "$orig_link" ]] || fail "a02: old share link changed despite failure!"
        [[ $(sha256sum < "$SINGBOX_CFG") == "$orig_cfg_hash" ]] || fail "a02: SINGBOX_CFG changed despite failure!"
        nx_owned "$cert_file" && nx_owned "$key_file" && nx_owned "$SINGBOX_CFG" || fail "a02: ownership broken after failed redeploy!"
    )
    echo "PASS: Audit 02"
}

# ============================================================
# Audit 3: Holding .tx.lock blocks real deploy_xray_node / deploy_singbox_node / configure_socks_outbound
# ============================================================
audit_03_lock_enforced_on_real_entrypoints() {
    echo "--- Audit 03: holding .tx.lock blocks real deploy & routing entrypoints ---"
    local d="$root/a03"
    (
        source_all
        setup_env "$d"
        nx_init >/dev/null
        nx_prepare_dirs
        make_mock_xray
        make_mock_singbox 0
        get_public_ip() { echo "203.0.113.10"; }
        is_port_in_use() { return 1; }
        open_firewall_port() { echo "FW" >> "$d/side_effects.log"; return 0; }
        create_service() { echo "CREATE_SVC:$*" >> "$d/side_effects.log"; return 0; }
        nx_guard_service() { return 0; }

        # Hold .tx.lock in background process
        (
            exec 9> "$NX_STATE/.tx.lock"
            flock -x 9
            touch "$d/locked"
            sleep 3
        ) &
        local holder=$!
        while [[ ! -f "$d/locked" ]]; do sleep 0.05; done

        if deploy_xray_node "vision" "12345" "www.kernel.org" >/dev/null 2>&1; then
            kill "$holder" 2>/dev/null || true
            fail "a03a: deploy_xray_node succeeded while .tx.lock was held!"
        fi
        if deploy_singbox_node "mixed" "23456" "" "" >/dev/null 2>&1; then
            kill "$holder" 2>/dev/null || true
            fail "a03b: deploy_singbox_node succeeded while .tx.lock was held!"
        fi
        if configure_socks_outbound "1.2.3.4:1080" "all" >/dev/null 2>&1; then
            kill "$holder" 2>/dev/null || true
            fail "a03c: configure_socks_outbound succeeded while .tx.lock was held!"
        fi
        kill "$holder" 2>/dev/null || true
        wait "$holder" 2>/dev/null || true

        [[ ! -f "$d/side_effects.log" ]] || fail "a03: side effects occurred while locked!"
        [[ ! -e "$XRAY_CFG" && ! -e "$SINGBOX_CFG" && ! -e "$SOCKS_CONF" ]] || fail "a03: config files written while locked!"
    )
    echo "PASS: Audit 03"
}

# ============================================================
# Audit 4 & 5: Uninstall succeeds cleanly after network tuning AND sing-box hop restore status
# ============================================================
audit_04_05_uninstall_after_tune_and_hops() {
    echo "--- Audit 04 & 05: uninstall_all succeeds after tuning and nx_restore_hops ---"
    local d="$root/a0405"
    (
        source_all
        setup_env "$d"
        mkdir -p "$d/src"
        cp -a "$repo"/{nexus.sh,install.sh,lib,core,modules} "$d/src/"
        printf '72\n' > "$d/src/.version"
        nx_install_app "$d/src" >/dev/null
        nx_register_commands "$NX_APP" >/dev/null

        # Simulate genuine network tuning (registers ${NX_SYSCTL%.conf}-tuning.conf)
        local tune_conf="${NX_SYSCTL%.conf}-tuning.conf"
        local -A fake_sys=(
            [net.ipv4.tcp_congestion_control]="cubic"
            [net.core.default_qdisc]="fq_codel"
            [net.ipv4.tcp_available_congestion_control]="cubic bbr"
        )
        nx_tune_writable() { [[ $1 == net.ipv4.tcp_congestion_control || $1 == net.core.default_qdisc ]]; }
        nx_tune_get() {
            if [[ -f "$d/sys_${1}" ]]; then cat "$d/sys_${1}"; return 0; fi
            [[ -n "${fake_sys[$1]:-}" ]] && { echo "${fake_sys[$1]}"; return 0; }
            return 1
        }
        sysctl() {
            if [[ $1 == -w ]]; then
                local kv="$2"
                printf '%s\n' "${kv#*=}" > "$d/sys_${kv%%=*}"
                return 0
            fi
            return 1
        }
        printf 'y\n' | nx_tune_change bbr >/dev/null || fail "a04: nx_tune_change bbr failed"
        [[ -f "$tune_conf" ]] && nx_owned "$tune_conf" || fail "a04: tuning conf not recorded"

        # Simulate sing-box startup calling nx_restore_hops (creates/updates hops_restore.status)
        nx_restore_hops >/dev/null 2>&1 || true

        # Now execute full uninstall_all -> MUST succeed cleanly (return 0, NX_STATE removed)!
        uninstall_all >/dev/null || fail "a04/05: uninstall_all failed after tuning + nx_restore_hops!"
        [[ ! -e "$NX_STATE" && ! -e "$tune_conf" ]] || fail "a04/05: NX_STATE or tune_conf left behind!"
    )
    echo "PASS: Audit 04 & 05"
}

# ============================================================
# Audit 6, 7, 8: SOCKS5 nx_record failure rollback, delete-node routing failure rollback, & space/special chars roundtrip
# ============================================================
audit_06_07_08_socks5_consistency() {
    echo "--- Audit 06, 07, 08: SOCKS5 record-fail rollback, delete-node routing-fail rollback, special chars ---"
    local d="$root/a060708"
    (
        source_all
        setup_env "$d"
        nx_init >/dev/null
        nx_prepare_dirs
        make_mock_xray
        nx_guard_service() { return 0; }
        ui_service_active() { return 0; }
        service_ctl() { return 0; }

        cat > "$XRAY_CFG" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345,"protocol":"vless"},{"tag":"xray-vision-22222","port":22222,"protocol":"vless"}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
        chmod 600 "$XRAY_CFG"
        nx_record "$XRAY_CFG"
        nx_save_link xray vision 12345 "vless://1"
        nx_save_link xray vision 22222 "vless://2"
        local orig_x_hash
        orig_x_hash=$(sha256sum < "$XRAY_CFG")

        # Audit 06: configure_socks_outbound succeeds mv on XRAY_CFG, then nx_record(XRAY_CFG) fails!
        eval "$(declare -f nx_record | sed '1s/nx_record/_real_nx_record/')"
        local fail_x_rec=1
        nx_record() {
            if (( fail_x_rec )) && [[ $1 == "$XRAY_CFG" ]]; then
                return 1
            fi
            _real_nx_record "$@"
        }
        if configure_socks_outbound "1.2.3.4:1080" "all" >/dev/null 2>&1; then
            fail "a06: configure_socks_outbound should fail when nx_record(XRAY_CFG) fails"
        fi
        fail_x_rec=0
        [[ ! -e "$SOCKS_CONF" ]] || fail "a06: SOCKS_CONF left behind!"
        [[ $(sha256sum < "$XRAY_CFG") == "$orig_x_hash" ]] || fail "a06: new SOCKS5 route leaked into XRAY_CFG!"
        nx_owned "$XRAY_CFG" || fail "a06: XRAY_CFG lost ownership after nx_record failure rollback!"

        # Audit 08: Special characters (spaces, quotes, backslashes, #, @, UTF-8) roundtrip identically!
        local tricky_user='user name "1"\x'
        local tricky_pass='p@ss word#2?&\end 中文'
        local enc_u enc_p
        enc_u=$(nx_url_encode "$tricky_user")
        enc_p=$(nx_url_encode "$tricky_pass")
        configure_socks_outbound "socks5://${enc_u}:${enc_p}@198.51.100.9:1080" "xray-vision-12345" >/dev/null || \
            fail "a08: configure_socks_outbound with special chars failed"
        load_socks_outbound
        [[ "$SOCKS_OUT_STATE" == "valid" ]] || fail "a08: SOCKS_OUT_STATE != valid ($SOCKS_OUT_STATE)"
        [[ "$SOCKS_OUT_USER" == "$tricky_user" ]] || fail "a08: user mismatch: got '$SOCKS_OUT_USER' expected '$tricky_user'"
        [[ "$SOCKS_OUT_PASS" == "$tricky_pass" ]] || fail "a08: pass mismatch: got '$SOCKS_OUT_PASS' expected '$tricky_pass'"
        [[ "$SOCKS_OUT_SCOPE" == "xray-vision-12345" ]] || fail "a08: scope mismatch"

        # Audit 07: Deleting xray-vision-12345 (which has exclusive SOCKS5) when routing/service validation fails
        # Simulate xray -test failing on candidate config (or service restart failing) -> node, link, SOCKS_CONF, and routing MUST all stay intact!
        local pre_del_x pre_del_s
        pre_del_x=$(sha256sum < "$XRAY_CFG")
        pre_del_s=$(sha256sum < "$SOCKS_CONF")
        service_ctl() { return 1; }
        if printf 'y\n' | nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" >/dev/null 2>&1; then
            fail "a07: nx_delete_node should fail when service restart fails"
        fi
        [[ -f "$NEXUS_DIR/links/xray_vision_12345.txt" ]] || fail "a07: link deleted despite failure!"
        [[ -f "$SOCKS_CONF" && $(sha256sum < "$SOCKS_CONF") == "$pre_del_s" ]] || fail "a07: SOCKS_CONF lost!"
        [[ $(sha256sum < "$XRAY_CFG") == "$pre_del_x" ]] || fail "a07: XRAY_CFG altered despite failure!"
        nx_owned "$XRAY_CFG" && nx_owned "$SOCKS_CONF" || fail "a07: ownership lost!"

        # When service_ctl succeeds, deleting xray-vision-12345 removes BOTH the inbound AND the exclusive socks-out route AND SOCKS_CONF!
        service_ctl() { return 0; }
        printf 'y\n' | nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" >/dev/null || fail "a07b: retry delete failed"
        [[ ! -e "$NEXUS_DIR/links/xray_vision_12345.txt" && ! -e "$SOCKS_CONF" ]] || fail "a07b: link or SOCKS_CONF not cleaned"
        ! jq -e '.outbounds[] | select(.tag == "socks-out")' "$XRAY_CFG" >/dev/null || fail "a07b: stale socks-out remained in XRAY_CFG!"
    )
    echo "PASS: Audit 06, 07, 08"
}

# ============================================================
# Audit 9: Switching Hy2 port 12345 to mixed removes hop-12345 & unused cert
# ============================================================
audit_09_hy2_switch_protocol_cleans_hop() {
    echo "--- Audit 09: switching Hy2 port to mixed cleans hop-12345 ---"
    local d="$root/a09"
    (
        source_all
        setup_env "$d"
        nx_init >/dev/null
        nx_prepare_dirs
        make_mock_singbox 0
        get_public_ip() { echo "203.0.113.10"; }
        is_port_in_use() { return 1; }
        open_firewall_port() { return 0; }
        nx_guard_service() { return 0; }
        create_service() { return 0; }
        ui_service_active() { return 0; }
        service_ctl() { return 0; }
        nft() { return 0; }

        deploy_singbox_node "hy2" "12345" "30000:40000" "www.kernel.org" >/dev/null || fail "a09: hy2 deploy failed"
        [[ -f "$NX_STATE/hop-12345" ]] || fail "a09: hop-12345 not created"

        # Redeploy port 12345 as mixed -> hop-12345 MUST be removed!
        deploy_singbox_node "mixed" "12345" "" "" >/dev/null || fail "a09: mixed redeploy failed"
        [[ ! -e "$NX_STATE/hop-12345" ]] || fail "a09: stale hop-12345 remained after switching to mixed!"
        [[ -f "$NEXUS_DIR/links/singbox_mixed_12345.txt" && ! -e "$NEXUS_DIR/links/singbox_hy2_12345.txt" ]] || fail "a09: links not updated"
    )
    echo "PASS: Audit 09"
}

# ============================================================
# Audit 10: disable_warp_outbound MUST fail when disabling autostart fails
# ============================================================
audit_10_warp_disable_autostart_error() {
    echo "--- Audit 10: disable_warp_outbound propagates autostart disable failure ---"
    local d="$root/a10"
    (
        source_all
        setup_env "$d"
        nx_init >/dev/null
        export INIT_SYSTEM="systemd"
        nx_guard_service() { return 0; }
        apply_all_routing() { return 0; }
        service_ctl() { return 0; }
        ui_service_active() { return 1; }
        systemctl() {
            if [[ $1 == disable ]]; then return 1; fi
            if [[ $1 == is-enabled ]]; then echo "enabled"; return 0; fi
            return 0
        }
        if disable_warp_outbound >/dev/null 2>&1; then
            fail "a10: disable_warp_outbound returned 0 despite systemctl disable failure!"
        fi
    )
    echo "PASS: Audit 10"
}

# ============================================================
# Audit 11: Real behavioral test for unsigned manifest refresh during publish window
# ============================================================
audit_11_update_publish_window_behavioral() {
    echo "--- Audit 11: real pu_apply unsigned manifest refresh succeeds when manifest catches up & fails when still skewed ---"
    local d="$root/a11"
    (
        mkdir -p "$d"/{opt/managed,remote,work71,work72}
        source "$repo/lib/ui.sh"
        source "$repo/lib/ownership.sh"
        export NX_STATE="$d/state"
        export NX_APP="$d/opt/managed"
        export NX_COMMANDS="$d/opt"
        export NEXUS_BIN="$NX_STATE/bin"
        export NEXUS_LOG="$NX_STATE/log/install.log"
        cp -a "$repo"/{nexus.sh,install.sh,lib,core,modules} "$d/work71/"
        printf '71\n' > "$d/work71/.version"
        nx_install_app "$d/work71" >/dev/null

        # Build r72 source with bumped comment so digest differs from r71
        cp -a "$d/work71"/. "$d/work72/"
        printf '\n# r72 release marker\n' >> "$d/work72/nexus.sh"

        source "$NX_APP/lib/update.sh"
        PU_ROOT="$NX_STATE"
        PU_HOME="$NX_APP"
        PU_EXE="$NX_APP/nexus.sh"
        PU_ENTRY="nexus.sh"
        PU_META="lib/update.sh"
        PU_FILES=("${nx_app_files[@]}")
        pu_identify() { nx_load_id && PU_ID="$NX_ID"; }
        pu_owned() {
            local rel
            for rel in "${PU_FILES[@]}"; do nx_owned "$NX_APP/$rel" || return 1; done
        }
        pu_digest() {
            local base="${1:-$NX_APP}" rel
            (cd "$base" && sha256sum "${PU_FILES[@]}") | sha256sum | awk '{print $1}'
        }
        pu_probe() { bash "$1" --panel-probe >/dev/null 2>&1; }
        pu_clear_stage() { rm -rf -- "$1"; }
        pu_replace() {
            printf '%s\n' "$PU_NEXT" > "$1/.version"
            nx_replace_app "$1" pu_probe
        }

        local sum71 sum72 z64="0000000000000000000000000000000000000000000000000000000000000000"
        local c71="1111111111111111111111111111111111111111"
        local c72="2222222222222222222222222222222222222222"
        sum71=$(pu_digest "$d/work71")
        sum72=$(pu_digest "$d/work72")

        pu_init || fail "a11: pu_init failed"
        PANEL_REV=70
        # Seed local cached manifest with r71 (stale cache!)
        cat > "$PU_DIR/stable" <<EOF
NexusNode stable 2.0 71 $c71 $z64 $sum71
r71 note
unsigned
EOF
        touch "$PU_DIR/stable"
        pu_verify "$PU_DIR/stable" || fail "a11: verify r71 failed"
        PU_AVAILABLE=1

        # Mock pu_stage_source to return r72 (main branch already advanced to r72)
        pu_stage_source() { cp -a "$d/work72"/. "$1/"; }

        # 11a: Remote manifest is STILL r71 (skew still unresolved) -> must exit 5 and NOT touch installed r71!
        cat > "$d/remote/version" <<EOF
NexusNode stable 2.0 71 $c71 $z64 $sum71
r71 note
unsigned
EOF
        curl() {
            local out=""
            while (( $# )); do
                if [[ $1 == -o ]]; then out="$2"; shift 2; continue; fi
                shift
            done
            cp "$d/remote/version" "$out"
        }
        local rc=0
        pu_apply manual || rc=$?
        [[ "$rc" -eq 5 ]] || fail "a11a: expected exit 5 when remote manifest still r71, got $rc"
        [[ $(pu_digest "$NX_APP") == "$sum71" ]] && pu_owned || fail "a11a: installed files modified on digest mismatch!"

        # 11b: Remote manifest now catches up to r72 while local cache is still r71 -> pu_apply refreshes manifest & upgrades cleanly!
        cat > "$d/remote/version" <<EOF
NexusNode stable 2.0 72 $c72 $z64 $sum72
r72 note
unsigned
EOF
        pu_verify "$PU_DIR/stable"
        PU_AVAILABLE=1
        pu_apply manual || fail "a11b: pu_apply failed to refresh manifest and upgrade from r71 cache to r72! (rc=$?)"
        [[ $(pu_digest "$NX_APP") != "$sum71" ]] || fail "a11b: NX_APP was not updated to r72!"
        grep -q '# r72 release marker' "$NX_APP/nexus.sh" || fail "a11b: r72 marker missing in installed nexus.sh!"
        pu_owned || fail "a11b: receipts broken after r72 upgrade!"
    )
    echo "PASS: Audit 11"
}

case "${1:-all}" in
    01) audit_01_xray_real_deploy_rollback ;;
    02) audit_02_singbox_real_deploy_preserves_cert ;;
    03) audit_03_lock_enforced_on_real_entrypoints ;;
    04|05) audit_04_05_uninstall_after_tune_and_hops ;;
    06|07|08) audit_06_07_08_socks5_consistency ;;
    09) audit_09_hy2_switch_protocol_cleans_hop ;;
    10) audit_10_warp_disable_autostart_error ;;
    11) audit_11_update_publish_window_behavioral ;;
    all)
        audit_01_xray_real_deploy_rollback
        audit_02_singbox_real_deploy_preserves_cert
        audit_03_lock_enforced_on_real_entrypoints
        audit_04_05_uninstall_after_tune_and_hops
        audit_06_07_08_socks5_consistency
        audit_09_hy2_switch_protocol_cleans_hop
        audit_10_warp_disable_autostart_error
        audit_11_update_publish_window_behavioral
        echo "All 11 audit regression tests passed via real business entrypoints."
        ;;
esac
