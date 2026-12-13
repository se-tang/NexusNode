#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

setup_env() {
    local d="$1"
    mkdir -p "$d"/{opt,public,etc/nexusnode/links,etc/nexusnode/xray/certs,etc/nexusnode/sing-box/certs,systemd,openrc,run,acme}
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
}

# ============================================================
# P0-01: Uninstall failure must NOT destroy management entrypoints
# ============================================================
test_01_uninstall_preserves_entry() {
    echo "--- Test 01: uninstall_all with leftover upgrade.*/geodata.*/unknown/orphan receipt ---"
    local d="$root/t01"
    (
        source_libs
        setup_env "$d"
        mkdir -p "$d/src"
        cp -a "$repo"/{nexus.sh,install.sh,lib,core,modules} "$d/src/"
        printf '71\n' > "$d/src/.version"
        nx_install_app "$d/src"
        nx_register_commands "$NX_APP"

        # 01a: leftover upgrade.* backup in NX_STATE
        mkdir -p "$NX_STATE/upgrade.ABCDEF/old"
        printf 'old-xray\n' > "$NX_STATE/upgrade.ABCDEF/old/xray"
        if uninstall_all >/dev/null 2>&1; then
            fail "01a: uninstall_all should fail when upgrade.* exists"
        fi
        [[ -f "$NX_STATE/upgrade.ABCDEF/old/xray" ]] || fail "01a: upgrade backup was deleted!"
        [[ -f "$NX_STATE/owner" ]] || fail "01a: owner was deleted on failed uninstall!"
        [[ -d "$NX_STATE/receipts" ]] || fail "01a: receipts dir was deleted on failed uninstall!"
        [[ -L "$NX_COMMANDS/nx" ]] || fail "01a: nx command was deleted on failed uninstall!"
        [[ -f "$NX_APP/nexus.sh" ]] || fail "01a: nexus.sh was deleted on failed uninstall!"
        nx_init >/dev/null 2>&1 || fail "01a: nx_init failed after failed uninstall!"

        # 01b: leftover geodata.* and unknown file
        rm -rf "$NX_STATE/upgrade.ABCDEF"
        mkdir -p "$NX_STATE/geodata.123456"
        printf 'keep-me\n' > "$NX_STATE/unknown.txt"
        if uninstall_all >/dev/null 2>&1; then
            fail "01b: uninstall_all should fail when geodata.* / unknown file exist"
        fi
        [[ $(<"$NX_STATE/unknown.txt") == "keep-me" ]] || fail "01b: unknown file modified!"
        [[ -L "$NX_COMMANDS/nx" && -f "$NX_APP/nexus.sh" && -f "$NX_STATE/owner" ]] || fail "01b: entrypoints lost!"

        # 01c: orphaned receipt in NX_STATE/receipts
        rm -rf "$NX_STATE/geodata.123456" "$NX_STATE/unknown.txt"
        printf '%s file 1:1 abc\n' "$NX_ID" > "$NX_STATE/receipts/0000000000000000000000000000000000000000000000000000000000000000"
        if uninstall_all >/dev/null 2>&1; then
            fail "01c: uninstall_all should fail when orphaned receipt exists"
        fi
        [[ -L "$NX_COMMANDS/nx" && -f "$NX_APP/nexus.sh" && -f "$NX_STATE/owner" ]] || fail "01c: entrypoints lost on orphan receipt!"

        # Clean up orphan receipt and verify full retry succeeds
        rm -f "$NX_STATE/receipts/0000000000000000000000000000000000000000000000000000000000000000"
        uninstall_all >/dev/null 2>&1 || fail "01d: retry uninstall_all should succeed after manual cleanup"
        [[ ! -e "$NX_STATE" ]] || fail "01d: NX_STATE should be completely removed after clean uninstall"

        # Verify reinstall works cleanly afterwards
        nx_install_app "$d/src" >/dev/null 2>&1 || fail "01e: reinstall after clean uninstall failed"
        nx_register_commands "$NX_APP" >/dev/null 2>&1 || fail "01e: register commands failed"
    )
    echo "PASS: 01"
}

# ============================================================
# P0-02: Stale link must NOT delete same-port node of another protocol
# ============================================================
test_02_stale_link_cannot_delete_other_protocol() {
    echo "--- Test 02: stale link vs same-port new protocol (xray & sing-box) ---"
    local d="$root/t02"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/links"
        nx_directory "$NEXUS_DIR/xray"
        nx_directory "$NEXUS_DIR/sing-box"

        # 02a: Xray has xray-xhttp-12345 and xray-vision-22222; stale link xray_vision_12345.txt
        cat > "$XRAY_CFG" <<'EOF'
{
  "inbounds": [
    {"tag": "xray-xhttp-12345", "port": 12345, "protocol": "vless"},
    {"tag": "xray-vision-22222", "port": 22222, "protocol": "vless"}
  ],
  "outbounds": [{"tag": "direct", "protocol": "freedom"}]
}
EOF
        nx_record "$XRAY_CFG"
        printf 'vless://stale\n' > "$NEXUS_DIR/links/xray_vision_12345.txt"
        nx_record "$NEXUS_DIR/links/xray_vision_12345.txt"
        printf 'vless://xhttp\n' > "$NEXUS_DIR/links/xray_xhttp_12345.txt"
        nx_record "$NEXUS_DIR/links/xray_xhttp_12345.txt"

        nx_guard_service() { return 0; }
        service_ctl() { echo "service_ctl:$*" >> "$d/svc.log"; }
        uninstall_core() { echo "UNINSTALL:$*" >> "$d/svc.log"; return 0; }

        # Confirm with 'y' -> on r71 this deletes xray-xhttp-12345! After fix, only stale link cleanup is offered and config/services stay untouched
        if printf 'y\n' | nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" >/dev/null 2>&1; then
            :
        fi
        jq -e '.inbounds | map(select(.tag == "xray-xhttp-12345")) | length == 1' "$XRAY_CFG" >/dev/null || \
            fail "02a: stale xray_vision_12345.txt deleted xray-xhttp-12345!"
        [[ ! -f "$d/svc.log" ]] || fail "02a: service_ctl or uninstall_core was called on stale link!"

        # 02b: Last-node edge case: single inbound xray-xhttp-12345 + stale xray_vision_12345.txt must NOT enter uninstall_core!
        printf 'vless://stale\n' > "$NEXUS_DIR/links/xray_vision_12345.txt"
        nx_record "$NEXUS_DIR/links/xray_vision_12345.txt"
        cat > "$XRAY_CFG" <<'EOF'
{
  "inbounds": [
    {"tag": "xray-xhttp-12345", "port": 12345, "protocol": "vless"}
  ],
  "outbounds": [{"tag": "direct", "protocol": "freedom"}]
}
EOF
        nx_record "$XRAY_CFG"
        if printf 'y\n' | nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" >/dev/null 2>&1; then
            :
        fi
        [[ ! -f "$d/svc.log" ]] || fail "02b: stale link triggered uninstall_core on last-node!"
        jq -e '.inbounds | length == 1' "$XRAY_CFG" >/dev/null || fail "02b: config modified on stale link!"

        # 02c: sing-box same-port mismatch: sb-mixed-12345 + stale singbox_hy2_12345.txt
        cat > "$SINGBOX_CFG" <<'EOF'
{
  "inbounds": [
    {"tag": "sb-mixed-12345", "listen_port": 12345, "type": "mixed"},
    {"tag": "sb-hy2-22222", "listen_port": 22222, "type": "hysteria2"}
  ],
  "outbounds": [{"tag": "direct", "type": "direct"}]
}
EOF
        nx_record "$SINGBOX_CFG"
        printf 'hysteria2://stale\n' > "$NEXUS_DIR/links/singbox_hy2_12345.txt"
        nx_record "$NEXUS_DIR/links/singbox_hy2_12345.txt"
        if printf 'y\n' | nx_delete_node "$NEXUS_DIR/links/singbox_hy2_12345.txt" >/dev/null 2>&1; then
            :
        fi
        jq -e '.inbounds | map(select(.tag == "sb-mixed-12345")) | length == 1' "$SINGBOX_CFG" >/dev/null || \
            fail "02c: stale singbox_hy2_12345.txt deleted sb-mixed-12345!"
    )
    echo "PASS: 02"
}

# ============================================================
# P0-03: Cert renewal validation & restart error propagation
# ============================================================
make_ca_and_cert() {
    local outdir="$1" domain="$2" days="${3:-30}"
    mkdir -p "$outdir"
    if [[ ! -f "$root/ca.key" ]]; then
        openssl ecparam -name prime256v1 -genkey -noout -out "$root/ca.key" 2>/dev/null
        openssl req -x509 -new -key "$root/ca.key" -days 365 -subj "/CN=Test CA" -out "$root/ca.crt" 2>/dev/null
    fi
    openssl ecparam -name prime256v1 -genkey -noout -out "$outdir/key.pem" 2>/dev/null
    openssl req -new -key "$outdir/key.pem" -subj "/CN=$domain" \
        -addext "subjectAltName=DNS:$domain" -out "$outdir/req.csr" 2>/dev/null
    printf 'subjectAltName=DNS:%s\n' "$domain" > "$outdir/ext.cnf"
    openssl x509 -req -in "$outdir/req.csr" -CA "$root/ca.crt" -CAkey "$root/ca.key" -CAcreateserial \
        -days "$days" -extfile "$outdir/ext.cnf" -out "$outdir/cert.pem" 2>/dev/null
}

test_03_cert_renewal_strict() {
    echo "--- Test 03: nx_reload_certs rejects invalid/external certs & propagates restart errors ---"
    local d="$root/t03"
    (
        source_libs
        setup_env "$d"
        nx_init >/dev/null
        nx_directory "$NEXUS_DIR"
        nx_directory "$NEXUS_DIR/xray"
        nx_directory "$NEXUS_DIR/xray/certs"
        local dom="node.example.com"
        local cdir="$NEXUS_DIR/xray/certs/$dom"
        nx_directory "$cdir"

        # Seed valid initial cert + receipts
        make_ca_and_cert "$d/init_cert" "$dom" 30
        cp "$d/init_cert/cert.pem" "$cdir/cert.pem"
        cp "$d/init_cert/key.pem" "$cdir/key.pem"
        chmod 644 "$cdir/cert.pem"; chmod 600 "$cdir/key.pem"
        nx_record "$cdir/cert.pem"
        nx_record "$cdir/key.pem"

        # Config referencing this cert
        cat > "$XRAY_CFG" <<EOF
{"inbounds":[{"tag":"xray-ws-443","port":443,"streamSettings":{"tlsSettings":{"certificates":[{"certificateFile":"$cdir/cert.pem","keyFile":"$cdir/key.pem"}]}}}]}
EOF
        nx_record "$XRAY_CFG"

        # 03a: Replace with invalid plain text, no ACME source -> MUST FAIL, MUST NOT re-record or chmod
        printf 'not-a-cert\n' > "$cdir/cert.pem"
        printf 'not-a-key\n' > "$cdir/key.pem"
        chmod 644 "$cdir/key.pem"
        if nx_reload_certs "$dom" >/dev/null 2>&1; then
            fail "03a: nx_reload_certs succeeded on invalid plain text!"
        fi
        ! nx_owned "$cdir/cert.pem" || fail "03a: invalid text was re-recorded as owned!"
        ! nx_owned "$cdir/key.pem" || fail "03a: invalid key was re-recorded as owned!"
        [[ $(stat -c %a "$cdir/key.pem") == "644" ]] || fail "03a: invalid external key permissions were modified!"

        # 03b: Invalid domain -> MUST return non-zero
        if nx_reload_certs "../evil" >/dev/null 2>&1; then
            fail "03b: invalid domain returned 0!"
        fi

        # 03c: Valid renewed cert + matching ACME ecc conf & source -> MUST succeed
        make_ca_and_cert "$d/renew_cert" "$dom" 60
        mkdir -p "$ACME_HOME/${dom}_ecc"
        cp "$d/renew_cert/cert.pem" "$ACME_HOME/${dom}_ecc/fullchain.cer"
        cp "$d/renew_cert/key.pem" "$ACME_HOME/${dom}_ecc/${dom}.key"
        cp "$d/renew_cert/cert.pem" "$cdir/cert.pem"
        cp "$d/renew_cert/key.pem" "$cdir/key.pem"
        chmod 644 "$cdir/key.pem"
        local rcmd="bash ${NX_APP}/nexus.sh _reload-certs ${dom}"
        local enc="__ACME_BASE64__START_$(base64_encode_oneline "$rcmd")__ACME_BASE64__END_"
        cat > "$ACME_HOME/${dom}_ecc/${dom}.conf" <<EOF
Le_RealFullChainPath='$cdir/cert.pem'
Le_RealKeyPath='$cdir/key.pem'
Le_ReloadCmd='$enc'
EOF
        (
            nx_check_service() { return 0; }
            ui_service_active() { [[ $1 == nexus-xray || $1 == nexus-singbox ]]; }
            service_ctl() { echo "svc:$*" >> "$d/reload.log"; return 0; }
            nx_reload_certs "$dom"
        ) || fail "03c: valid ACME renewal failed!"
        nx_owned "$cdir/cert.pem" && nx_owned "$cdir/key.pem" || fail "03c: valid renewal not recorded!"
        [[ $(stat -c %a "$cdir/key.pem") == "600" ]] || fail "03c: key mode not fixed to 600!"
        grep -Fxq "svc:restart nexus-xray" "$d/reload.log" || fail "03c: nexus-xray was not reloaded!"
        ! grep -Fxq "svc:restart nexus-singbox" "$d/reload.log" || fail "03c: unrelated nexus-singbox should not be reloaded!"

        # 03d: Restart failure MUST NOT be swallowed!
        if (
            nx_check_service() { return 0; }
            ui_service_active() { [[ $1 == nexus-xray ]]; }
            service_ctl() { return 1; }
            nx_reload_certs "$dom"
        ) >/dev/null 2>&1; then
            fail "03d: nx_reload_certs swallowed service restart failure!"
        fi

        # 03e: ECC/RSA split (conf in _ecc, source in RSA dir) -> MUST fail
        make_ca_and_cert "$d/split_cert" "$dom" 60
        mkdir -p "$ACME_HOME/${dom}"
        cp "$d/split_cert/cert.pem" "$ACME_HOME/${dom}/fullchain.cer"
        cp "$d/split_cert/key.pem" "$ACME_HOME/${dom}/${dom}.key"
        cp "$d/split_cert/cert.pem" "$cdir/cert.pem"
        cp "$d/split_cert/key.pem" "$cdir/key.pem"
        chmod 644 "$cdir/key.pem"
        if nx_reload_certs "$dom" >/dev/null 2>&1; then
            fail "03e: ECC/RSA split proof was accepted!"
        fi
        ! nx_owned "$cdir/cert.pem" || fail "03e: split cert was wrongly recorded!"
    )
    echo "PASS: 03"
}

case "${1:-all}" in
    01) test_01_uninstall_preserves_entry ;;
    02) test_02_stale_link_cannot_delete_other_protocol ;;
    03) test_03_cert_renewal_strict ;;
    all)
        test_01_uninstall_preserves_entry
        test_02_stale_link_cannot_delete_other_protocol
        test_03_cert_renewal_strict
        echo "All P0 (01-03) regression tests passed."
        ;;
esac
