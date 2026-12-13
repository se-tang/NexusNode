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
}

# ============================================================
# 07: Routing apply/clear must be all-or-nothing across both cores & skip stopped/unchanged
# ============================================================
test_07_routing_atomicity() {
    echo "--- Test 07: apply_all_routing atomicity, stopped service skip, and disable rollback ---"
    local d="$root/t07"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/xray"
        nx_directory "$NEXUS_DIR/sing-box"

        cat > "$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
        chmod +x "$XRAY_BIN"; nx_record "$XRAY_BIN"
        # sing-box check FAILS!
        cat > "$SINGBOX_BIN" <<'EOF'
#!/usr/bin/env bash
[[ $1 == check ]] && exit 1
exit 0
EOF
        chmod +x "$SINGBOX_BIN"; nx_record "$SINGBOX_BIN"

        cat > "$XRAY_CFG" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345,"protocol":"vless"}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
        nx_record "$XRAY_CFG"
        cat > "$SINGBOX_CFG" <<'EOF'
{"inbounds":[{"tag":"sb-hy2-23456","listen_port":23456,"type":"hysteria2"}],"outbounds":[{"tag":"direct","type":"direct"}],"route":{"final":"direct"}}
EOF
        nx_record "$SINGBOX_CFG"

        local x_orig sb_orig
        x_orig=$(sha256sum < "$XRAY_CFG")
        sb_orig=$(sha256sum < "$SINGBOX_CFG")

        cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=1.2.3.4
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=
SOCKS_OUT_PASS=
SOCKS_OUT_SCOPE=all
EOF
        nx_record "$SOCKS_CONF"

        # 07a: Second core (sing-box) fails validation -> Xray MUST NOT be mutated!
        ui_service_active() { return 0; }
        service_ctl() { echo "svc:$*" >> "$d/svc.log"; return 0; }
        if apply_all_routing >/dev/null 2>&1; then
            fail "07a: apply_all_routing should fail when sing-box check fails"
        fi
        [[ $(sha256sum < "$XRAY_CFG") == "$x_orig" ]] || fail "07a: XRAY_CFG was mutated despite sing-box validation failure!"
        [[ $(sha256sum < "$SINGBOX_CFG") == "$sb_orig" ]] || fail "07a: SINGBOX_CFG was mutated!"
        [[ ! -f "$d/svc.log" ]] || fail "07a: service_ctl was called despite validation failure!"

        # 07b: Fix sing-box check; test both stopped -> 0 restarts!
        cat > "$SINGBOX_BIN" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
        chmod +x "$SINGBOX_BIN"; nx_record "$SINGBOX_BIN"
        ui_service_active() { return 1; }
        apply_all_routing >/dev/null 2>&1 || fail "07b: apply_all_routing failed when both cores stopped"
        [[ ! -f "$d/svc.log" ]] || fail "07b: stopped services received restart calls!"

        # 07c: Repeat identical routing while both running -> 0 restarts!
        ui_service_active() { return 0; }
        apply_all_routing >/dev/null 2>&1 || fail "07c: idempotent apply_all_routing failed"
        [[ ! -f "$d/svc.log" ]] || fail "07c: unchanged routing still restarted services!"

        # 07d: disable_socks_outbound when jq is missing -> SOCKS_CONF MUST be preserved!
        local old_socks_hash
        old_socks_hash=$(sha256sum < "$SOCKS_CONF")
        if (
            PATH="/usr/bin:/bin"
            command() { [[ $1 == -v && $2 == jq ]] && return 1; builtin command "$@"; }
            disable_socks_outbound
        ) >/dev/null 2>&1; then
            fail "07d: disable_socks_outbound should fail when jq is missing"
        fi
        [[ -f "$SOCKS_CONF" && $(sha256sum < "$SOCKS_CONF") == "$old_socks_hash" ]] || \
            fail "07d: SOCKS_CONF was deleted despite missing jq!"
    )
    echo "PASS: 07"
}

# ============================================================
# 08: Unknown link / nonexistent CLI tag must NOT silently widen to 'all'
# ============================================================
test_08_scope_rejects_unknown() {
    echo "--- Test 08: unknown link or nonexistent CLI tag rejected without widening to all ---"
    local d="$root/t08"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/links"
        printf 'garbage\n' > "$NEXUS_DIR/links/unknown.txt"
        nx_record "$NEXUS_DIR/links/unknown.txt"

        # 08a: Interactive pick=1 on unknown.txt -> must fail, SOCKS_CONF must NOT be created with all!
        if printf '1\n' | configure_socks_outbound "1.2.3.4:1080" "" >/dev/null 2>&1; then
            fail "08a: configure_socks_outbound accepted unknown.txt!"
        fi
        [[ ! -e "$SOCKS_CONF" ]] || fail "08a: SOCKS_CONF was created for unknown.txt!"

        # 08b: CLI single-node tag that does not exist in config -> must fail!
        if configure_socks_outbound "1.2.3.4:1080" "xray-vision-55555" >/dev/null 2>&1; then
            fail "08b: CLI accepted nonexistent node tag xray-vision-55555!"
        fi
        [[ ! -e "$SOCKS_CONF" ]] || fail "08b: SOCKS_CONF was created for nonexistent node!"
    )
    echo "PASS: 08"
}

# ============================================================
# 09: Unrelated process on port 40000 is NOT WARP; disable_warp_outbound disables autostart & rolls back
# ============================================================
test_09_warp_ownership_and_disable() {
    echo "--- Test 09: unrelated listener on 40000 not treated as WARP; disable switches routing first ---"
    local d="$root/t09"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        # 09a: Mock ss showing unrelated process on 127.0.0.1:40000, no managed nexus-warp service
        ss() { echo "LISTEN 0 128 127.0.0.1:40000 0.0.0.0:* users:((\"other\",pid=999,fd=3))"; }
        if is_warp_active; then
            fail "09a: unrelated listener on 127.0.0.1:40000 was treated as managed WARP!"
        fi
        local rjson
        rjson=$(build_xray_routing_json)
        ! echo "$rjson" | jq -e '.outbounds[] | select(.tag == "warp-out")' >/dev/null || \
            fail "09a: warp-out leaked into routing without managed WARP!"

        # 09b: disable_warp_outbound when routing update fails -> nexus-warp MUST NOT be stopped!
        nx_guard_service() { return 0; }
        apply_all_routing() { return 1; }
        service_ctl() { echo "svc:$*" >> "$d/warp_svc.log"; return 0; }
        if disable_warp_outbound >/dev/null 2>&1; then
            fail "09b: disable_warp_outbound should fail when routing update fails"
        fi
        [[ ! -f "$d/warp_svc.log" ]] || fail "09b: nexus-warp was stopped despite routing update failure!"
    )
    echo "PASS: 09"
}

# ============================================================
# 10: Self-signed cert MUST NOT be accepted as formal CA cert
# ============================================================
test_10_self_signed_not_formal() {
    echo "--- Test 10: self-signed cert rejected by formal cert reuse in both entrypoints ---"
    local d="$root/t10"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/xray"
        nx_directory "$NEXUS_DIR/xray/certs"
        local dom="direct.example.com"
        local cdir="$NEXUS_DIR/xray/certs/$dom"
        generate_self_signed_cert "$cdir" "$dom" "1.2.3.4" >/dev/null 2>&1

        # Direct mode (is_cf=0): prompt_cert_for_domain MUST NOT reuse self-signed cert as formal cert!
        issue_acme_cert() { echo "CALLED_ISSUE_ACME" >> "$d/acme_call.log"; return 1; }
        if prompt_cert_for_domain "$NEXUS_DIR/xray/certs" "$dom" 0 >/dev/null 2>&1; then
            fail "10a: prompt_cert_for_domain reused self-signed cert as formal cert!"
        fi

        # Also test issue_acme_cert directly: must NOT return 0 claiming "已有 Let's Encrypt 正式证书"
        unset -f issue_acme_cert
        is_port_in_use() { return 0; } # Block actual acme run at port 80 check
        if issue_acme_cert "$cdir" "$dom" >/dev/null 2>&1; then
            fail "10b: issue_acme_cert accepted self-signed cert as Let's Encrypt formal cert!"
        fi
    )
    echo "PASS: 10"
}

# ============================================================
# 11: Direct uninstall reconciles legacy renewed ACME cert & detaches NexusNode reloadcmd
# ============================================================
test_11_acme_uninstall_handoff() {
    echo "--- Test 11: ACME detach on uninstall clears only NexusNode-managed hooks ---"
    local d="$root/t11"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/xray"
        nx_directory "$NEXUS_DIR/xray/certs"
        local dom="handoff.example.com"
        local cdir="$NEXUS_DIR/xray/certs/$dom"
        nx_directory "$cdir"

        # Generate real CA-signed cert
        openssl ecparam -name prime256v1 -genkey -noout -out "$d/ca.key" 2>/dev/null
        openssl req -x509 -new -key "$d/ca.key" -days 365 -subj "/CN=Handoff CA" -out "$d/ca.crt" 2>/dev/null
        openssl ecparam -name prime256v1 -genkey -noout -out "$cdir/key.pem" 2>/dev/null
        openssl req -new -key "$cdir/key.pem" -subj "/CN=$dom" -addext "subjectAltName=DNS:$dom" -out "$d/r.csr" 2>/dev/null
        printf 'subjectAltName=DNS:%s\n' "$dom" > "$d/r.ext"
        openssl x509 -req -in "$d/r.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial -days 30 -extfile "$d/r.ext" -out "$cdir/cert.pem" 2>/dev/null
        chmod 644 "$cdir/cert.pem"; chmod 600 "$cdir/key.pem"
        nx_record "$cdir/cert.pem"; nx_record "$cdir/key.pem"

        mkdir -p "$ACME_HOME/${dom}_ecc"
        cp "$cdir/cert.pem" "$ACME_HOME/${dom}_ecc/fullchain.cer"
        cp "$cdir/key.pem" "$ACME_HOME/${dom}_ecc/${dom}.key"
        local rcmd="bash ${NX_APP}/nexus.sh _reload-certs ${dom}"
        local enc="__ACME_BASE64__START_$(base64_encode_oneline "$rcmd")__ACME_BASE64__END_"
        cat > "$ACME_HOME/${dom}_ecc/${dom}.conf" <<EOF
Le_Domain='$dom'
Le_RealFullChainPath='$cdir/cert.pem'
Le_RealKeyPath='$cdir/key.pem'
Le_ReloadCmd='$enc'
EOF
        # Also create an unrelated user domain in ACME_HOME
        mkdir -p "$ACME_HOME/other.example.com_ecc"
        printf "Le_ReloadCmd='systemctl reload nginx'\n" > "$ACME_HOME/other.example.com_ecc/other.example.com.conf"

        nx_acme_detach_domain "$dom" "$cdir/cert.pem" "$cdir/key.pem" >/dev/null 2>&1 || fail "11: nx_acme_detach_domain failed"
        ! grep -Fq "$NX_APP/nexus.sh" "$ACME_HOME/${dom}_ecc/${dom}.conf" || fail "11: Le_ReloadCmd still points to NexusNode!"
        grep -Fxq "Le_ReloadCmd=''" "$ACME_HOME/${dom}_ecc/${dom}.conf" || fail "11: Le_ReloadCmd not cleared!"
        grep -Fxq "Le_ReloadCmd='systemctl reload nginx'" "$ACME_HOME/other.example.com_ecc/other.example.com.conf" || \
            fail "11: unrelated ACME domain was modified!"
    )
    echo "PASS: 11"
}

case "${1:-all}" in
    07) test_07_routing_atomicity ;;
    08) test_08_scope_rejects_unknown ;;
    09) test_09_warp_ownership_and_disable ;;
    10) test_10_self_signed_not_formal ;;
    11) test_11_acme_uninstall_handoff ;;
    all)
        test_07_routing_atomicity
        test_08_scope_rejects_unknown
        test_09_warp_ownership_and_disable
        test_10_self_signed_not_formal
        test_11_acme_uninstall_handoff
        echo "All Step-4 (07-11) regression tests passed."
        ;;
esac
