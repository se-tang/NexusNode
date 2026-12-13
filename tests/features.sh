#!/usr/bin/env bash
# Offline tests for Hy2 hop persistence, per-node SOCKS5 routing, ACME reload,
# legacy reconciliation, atomic 600 configs, real-process core upgrade/rollback,
# independent Geo data refresh, and OpenRC log viewing.
set -euo pipefail
cd "$(dirname "$0")/.."

source lib/ui.sh
source lib/ownership.sh
source lib/env.sh
source lib/cleanup.sh
source lib/net.sh
source modules/warp.sh
source modules/socks_out.sh
source core/xray.sh
source core/singbox.sh
source <(sed -n '/^show_service_logs() {/,/^}/p; /^upgrade_cores() {/,/^}/p' nexus.sh)

root=$(mktemp -d)
cleanup_all() {
    local pf pid
    for pf in "$root/run/"*.pid; do
        [[ -f $pf ]] || continue
        read -r pid < "$pf" || true
        [[ ${pid:-} =~ ^[1-9][0-9]+$ ]] && kill -TERM "$pid" 2>/dev/null || true
    done
    rm -rf -- "$root"
}
trap cleanup_all EXIT

NEXUS_USER=$(id -un)
NX_STATE=$root/state
NX_APP=$root/opt/managed
NX_COMMANDS=$root/public
NEXUS_BIN=$NX_STATE/bin
NEXUS_LOG=$NX_STATE/log/install.log
NX_SYSTEMD=$root/systemd
NX_OPENRC=$root/init
NX_RUN=$root/run
NX_SYSCTL=$root/99-nexusnode.conf
NEXUS_DIR=$root/etc
SOCKS_CONF=$NEXUS_DIR/socks_outbound.conf
SCRIPT_DIR=$NX_APP
ACME_HOME=$root/acme
mkdir -p "$NX_SYSTEMD" "$NX_OPENRC" "$NX_RUN" "$NX_COMMANDS" "$ACME_HOME"
nx_init
nx_prepare_dirs

ensure_nexus_user() { :; }
is_warp_active() { return 1; }
reject() { if "$@"; then echo "Expected failure: $*" >&2; exit 1; fi; }

# 1. Firewall range conversion & Hy2 hop persistence (nft + failure return + unit hooks)
ufw() {
    case "$1" in
        status) echo "Status: active" ;;
        allow)  echo "ufw:$2" >> "$root/fw.log" ;;
    esac
}
firewall-cmd() { echo "fwcmd:$*" >> "$root/fw.log"; }
systemctl() {
    case "$1" in
        is-active) return 0 ;;
        show) case "$4" in
            LoadState) echo not-found ;;
            FragmentPath) echo "$NX_SYSTEMD/$2" ;;
            DropInPaths) echo "" ;;
            NeedDaemonReload) echo no ;;
            MainPID) echo 0 ;;
            *) exit 1 ;;
        esac ;;
        daemon-reload|enable|restart|stop|start|disable) echo "systemctl:$*" >> "$root/svc.log" ;;
        *) exit 1 ;;
    esac
}

open_firewall_port "30000:40000" "udp"
grep -Fxq "ufw:30000:40000/udp" "$root/fw.log"
grep -Fxq "fwcmd:--permanent --add-port=30000-40000/udp" "$root/fw.log"

nft_fail=0
nft_tables=""
nft() {
    echo "nft:$*" >> "$root/hop.log"
    (( nft_fail )) && return 1
    case "$1 $2" in
        "list tables") printf '%s\n' "$nft_tables" ;;
        "create table") nft_tables+=$'\n'"table $3 $4" ;;
        "delete table") nft_tables=$(printf '%s\n' "$nft_tables" | grep -vxF "table $3 $4" || true) ;;
    esac
}
setup_hy2_port_hopping 2345 "30000:40000" >/dev/null
nx_owned "$NX_STATE/hop-2345"
[[ $(<"$NX_STATE/hop-2345") == "nft 30000 40000" ]]

# Failure must return non-zero so caller omits &mport= from share link
nft_fail=1
reject setup_hy2_port_hopping 2346 "30000:40000" >/dev/null
[[ ! -e "$NX_STATE/hop-2346" ]]
nft_fail=0

# Simulate reboot (empty nft table list) and restore
nft_tables=""
: > "$root/hop.log"
nx_restore_hops
grep -q "nft:add rule inet nx_${NX_ID}_2345 prerouting udp dport 30000-40000 redirect to :2345" "$root/hop.log"

# Tampered hop file must be ignored by nx_restore_hops
echo "nft 1000 2000" > "$NX_STATE/hop-9999"
: > "$root/hop.log"
nx_restore_hops
! grep -q "9999" "$root/hop.log"
rm -f "$NX_STATE/hop-9999"

# Check systemd and OpenRC unit files include hop restoration hook
run_step() { :; }
INIT_SYSTEM=systemd
create_service nexus-singbox "$(nx_service_cmd nexus-singbox)" demo
grep -q "ExecStartPre=+-/usr/bin/env bash .*nexus.sh _restore-hops" "$NX_SYSTEMD/nexus-singbox.service"

rm -f "$NX_SYSTEMD/nexus-singbox.service" "$(nx_receipt "$NX_SYSTEMD/nexus-singbox.service")"
INIT_SYSTEM=openrc
mkdir -p "$NX_RUN/openrc"
create_service nexus-singbox "$(nx_service_cmd nexus-singbox)" demo
grep -q 'start_pre()' "$NX_OPENRC/nexus-singbox"
grep -q '_restore-hops' "$NX_OPENRC/nexus-singbox"
rm -f "$NX_OPENRC/nexus-singbox" "$(nx_receipt "$NX_OPENRC/nexus-singbox")"
rmdir "$NX_RUN/openrc"

# 2. Legacy reconciliation (chown before chmod 600, sing-box unit hook without restart,
#    already-renewed ACME cert migration, and preserving custom user Le_ReloadCmd)
INIT_SYSTEM=systemd
: > "$root/svc.log"
legacy_unit="$NX_SYSTEMD/nexus-singbox.service"
cat > "$legacy_unit" <<EOF
# NexusNode $NX_ID
[Unit]
Description=Legacy sing-box
[Service]
ExecStart=$(nx_service_cmd nexus-singbox)
EOF
nx_record "$legacy_unit"
echo '{"inbounds":[]}' > "$NEXUS_DIR/xray/config.json"
chmod 644 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"
legacy_cert_dir="$NEXUS_DIR/xray/certs/legacy.example.com"
nx_directory "$legacy_cert_dir"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -keyout "$legacy_cert_dir/key.pem" -out "$legacy_cert_dir/cert.pem" -subj "/CN=legacy.example.com" 2>/dev/null
chmod 644 "$legacy_cert_dir/cert.pem" "$legacy_cert_dir/key.pem"
nx_record "$legacy_cert_dir/cert.pem"
nx_record "$legacy_cert_dir/key.pem"
# Simulate cert already auto-renewed by legacy acme.sh (new valid X.509 cert & key, matching acme.sh source!)
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 \
    -keyout "$legacy_cert_dir/key.pem" -out "$legacy_cert_dir/cert.pem" -subj "/CN=legacy.example.com" 2>/dev/null
chmod 644 "$legacy_cert_dir/cert.pem" "$legacy_cert_dir/key.pem"
mkdir -p "$ACME_HOME/legacy.example.com_ecc"
cp "$legacy_cert_dir/cert.pem" "$ACME_HOME/legacy.example.com_ecc/fullchain.cer"
cp "$legacy_cert_dir/key.pem" "$ACME_HOME/legacy.example.com_ecc/legacy.example.com.key"
old_b64=$(base64_encode_oneline "systemctl restart nexus-xray nexus-singbox 2>/dev/null || rc-service nexus-xray restart 2>/dev/null || true")
cat > "$ACME_HOME/legacy.example.com_ecc/legacy.example.com.conf" <<EOF
Le_Domain='legacy.example.com'
Le_ReloadCmd='__ACME_BASE64__START_${old_b64}__ACME_BASE64__END_'
EOF

# Second cert with user-customized Le_ReloadCmd must NOT be overwritten
custom_cert_dir="$NEXUS_DIR/xray/certs/custom.example.com"
nx_directory "$custom_cert_dir"
printf 'cert2\n' > "$custom_cert_dir/cert.pem"
printf 'key2\n' > "$custom_cert_dir/key.pem"
nx_record "$custom_cert_dir/cert.pem"
nx_record "$custom_cert_dir/key.pem"
mkdir -p "$ACME_HOME/custom.example.com_ecc"
custom_b64=$(base64_encode_oneline "systemctl restart nexus-xray && systemctl reload nginx")
cat > "$ACME_HOME/custom.example.com_ecc/custom.example.com.conf" <<EOF
Le_Domain='custom.example.com'
Le_ReloadCmd='__ACME_BASE64__START_${custom_b64}__ACME_BASE64__END_'
EOF

# Third cert simulating r67 user: callback ALREADY migrated to _reload-certs, but receipts still stale!
r67_cert_dir="$NEXUS_DIR/xray/certs/r67.example.com"
nx_directory "$r67_cert_dir"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -keyout "$r67_cert_dir/key.pem" -out "$r67_cert_dir/cert.pem" -subj "/CN=r67.example.com" 2>/dev/null
nx_record "$r67_cert_dir/cert.pem"
nx_record "$r67_cert_dir/key.pem"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 \
    -keyout "$r67_cert_dir/key.pem" -out "$r67_cert_dir/cert.pem" -subj "/CN=r67.example.com" 2>/dev/null
chmod 644 "$r67_cert_dir/cert.pem" "$r67_cert_dir/key.pem"
mkdir -p "$ACME_HOME/r67.example.com_ecc"
cp "$r67_cert_dir/cert.pem" "$ACME_HOME/r67.example.com_ecc/fullchain.cer"
cp "$r67_cert_dir/key.pem" "$ACME_HOME/r67.example.com_ecc/r67.example.com.key"
r67_b64=$(base64_encode_oneline "bash ${NX_APP}/nexus.sh _reload-certs r67.example.com")
cat > "$ACME_HOME/r67.example.com_ecc/r67.example.com.conf" <<EOF
Le_Domain='r67.example.com'
Le_ReloadCmd='__ACME_BASE64__START_${r67_b64}__ACME_BASE64__END_'
EOF

# Fifth cert: matching external same-domain cert+key WITHOUT matching acme.sh source files must NEVER be adopted!
ext_cert_dir="$NEXUS_DIR/xray/certs/ext.example.com"
nx_directory "$ext_cert_dir"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -keyout "$ext_cert_dir/key.pem" -out "$ext_cert_dir/cert.pem" -subj "/CN=ext.example.com" 2>/dev/null
nx_record "$ext_cert_dir/cert.pem"
nx_record "$ext_cert_dir/key.pem"
# Replace BOTH cert.pem and key.pem with a fresh same-domain external pair, while ACME dir only has .conf
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 \
    -keyout "$ext_cert_dir/key.pem" -out "$ext_cert_dir/cert.pem" -subj "/CN=ext.example.com" 2>/dev/null
mkdir -p "$ACME_HOME/ext.example.com_ecc"
ext_b64=$(base64_encode_oneline "bash ${NX_APP}/nexus.sh _reload-certs ext.example.com")
cat > "$ACME_HOME/ext.example.com_ecc/ext.example.com.conf" <<EOF
Le_Domain='ext.example.com'
Le_ReloadCmd='__ACME_BASE64__START_${ext_b64}__ACME_BASE64__END_'
EOF

# Fourth cert: valid external private key that does NOT match cert.pem must NEVER be adopted!
mismatch_cert_dir="$NEXUS_DIR/xray/certs/mismatch.example.com"
nx_directory "$mismatch_cert_dir"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -keyout "$mismatch_cert_dir/key.pem" -out "$mismatch_cert_dir/cert.pem" -subj "/CN=mismatch.example.com" 2>/dev/null
nx_record "$mismatch_cert_dir/cert.pem"
nx_record "$mismatch_cert_dir/key.pem"
# Replace key.pem with an independent, mismatched private key
openssl ecparam -name prime256v1 -genkey -noout -out "$mismatch_cert_dir/key.pem" 2>/dev/null
mkdir -p "$ACME_HOME/mismatch.example.com_ecc"
mm_b64=$(base64_encode_oneline "bash ${NX_APP}/nexus.sh _reload-certs mismatch.example.com")
cat > "$ACME_HOME/mismatch.example.com_ecc/mismatch.example.com.conf" <<EOF
Le_Domain='mismatch.example.com'
Le_ReloadCmd='__ACME_BASE64__START_${mm_b64}__ACME_BASE64__END_'
EOF

# Verify chown runs BEFORE chmod 600 on legacy root-owned files, and failed chown skips chmod 600
(
    NEXUS_USER="nexus_mock"
    chown() { echo "chown:$*" >> "$root/chown.log"; return 1; }
    nx_reconcile_legacy
)
grep -q "chown:nexus_mock $NEXUS_DIR/xray/config.json" "$root/chown.log"
[[ $(stat -c %a "$NEXUS_DIR/xray/config.json") == "644" ]]

: > "$root/chown.log"
(
    NEXUS_USER="nexus_mock"
    chown() { echo "chown:$*" >> "$root/chown.log"; return 0; }
    nx_reconcile_legacy
)
grep -q "chown:nexus_mock $NEXUS_DIR/xray/config.json" "$root/chown.log"
[[ $(stat -c %a "$NEXUS_DIR/xray/config.json") == "600" ]]
nx_owned "$NEXUS_DIR/xray/config.json"
# Already-renewed legacy cert must now have refreshed receipts and 600 key so uninstall succeeds!
[[ $(stat -c %a "$legacy_cert_dir/key.pem") == "600" ]]
nx_owned "$legacy_cert_dir/cert.pem"
nx_owned "$legacy_cert_dir/key.pem"
grep -q "_restore-hops" "$legacy_unit"
nx_owned "$legacy_unit"
grep -Fxq "systemctl:daemon-reload" "$root/svc.log"
! grep -q "systemctl:restart" "$root/svc.log"
migrated_line=$(grep '^Le_ReloadCmd=' "$ACME_HOME/legacy.example.com_ecc/legacy.example.com.conf")
migrated_b64=${migrated_line#Le_ReloadCmd=\'__ACME_BASE64__START_}
migrated_b64=${migrated_b64%__ACME_BASE64__END_\'}
[[ $(printf '%s' "$migrated_b64" | base64 -d) == *"nexus.sh _reload-certs legacy.example.com" ]]
# Custom reloadcmd must remain untouched
grep -Fq "$custom_b64" "$ACME_HOME/custom.example.com_ecc/custom.example.com.conf"
# r67 cert (already-migrated callback, stale receipts) must now be owned & 600 key so uninstall succeeds
[[ $(stat -c %a "$r67_cert_dir/key.pem") == "600" ]]
nx_owned "$r67_cert_dir/cert.pem"
nx_owned "$r67_cert_dir/key.pem"
# Mismatched external private key AND external same-domain cert+key without ACME source must stay unowned!
reject nx_owned "$mismatch_cert_dir/key.pem"
reject nx_owned "$ext_cert_dir/cert.pem"
reject nx_owned "$ext_cert_dir/key.pem"
rm -f "$legacy_unit" "$(nx_receipt "$legacy_unit")"

# 3. Atomic 600 config writes under umask 022 + STRICT .json extension check (matching real Xray!)
make_script_xray() {
    local dest=$1 ver=$2 test_rc=${3:-0}
    cat > "$dest" <<EOF
#!/usr/bin/env bash
if [[ \$1 == version ]]; then echo "Xray ${ver} (test)"; exit 0; fi
if [[ \$1 == run && \$2 == -test ]]; then
    cfg_arg=""
    for ((i=1; i<=\$#; i++)); do
        if [[ \${!i} == -c ]]; then j=\$((i+1)); cfg_arg=\${!j}; fi
    done
    if [[ "\$cfg_arg" != *.json ]]; then
        echo "Failed to get format of \$cfg_arg" >&2
        exit 1
    fi
    exit ${test_rc}
fi
EOF
    chmod +x "$dest"
}
make_script_sb() {
    local dest=$1 ver=$2 check_rc=${3:-0}
    cat > "$dest" <<EOF
#!/usr/bin/env bash
if [[ \$1 == version ]]; then echo "sing-box version ${ver}"; exit 0; fi
if [[ \$1 == check ]]; then exit ${check_rc}; fi
EOF
    chmod +x "$dest"
}
umask 022
rm -f "$NEXUS_DIR/xray/config.json" "$(nx_receipt "$NEXUS_DIR/xray/config.json")"
rm -f "$NEXUS_DIR/sing-box/config.json" "$(nx_receipt "$NEXUS_DIR/sing-box/config.json")"
make_script_xray "$NEXUS_BIN/xray" "1.8.0" 1
reject upsert_xray_inbound '{"port":1234}' 1234 >/dev/null
[[ ! -e "$NEXUS_DIR/xray/config.json" ]]
make_script_xray "$NEXUS_BIN/xray" "1.8.0" 0
upsert_xray_inbound '{"port":1234}' 1234
[[ $(stat -c %a "$NEXUS_DIR/xray/config.json") == "600" ]]

make_script_sb "$NEXUS_BIN/sing-box" "1.12.0" 1
reject upsert_singbox_inbound '{"listen_port":2345}' 2345 >/dev/null
[[ ! -e "$NEXUS_DIR/sing-box/config.json" ]]
make_script_sb "$NEXUS_BIN/sing-box" "1.12.0" 0
upsert_singbox_inbound '{"listen_port":2345}' 2345
[[ $(stat -c %a "$NEXUS_DIR/sing-box/config.json") == "600" ]]
nx_record "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/sing-box/config.json"

# 3b. jq merge failure must NEVER overwrite existing inbounds!
cat > "$NEXUS_DIR/xray/config.json" <<'EOF'
{"inbounds":[{"port":1001},{"port":1002}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
chmod 600 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"
reject upsert_xray_inbound '{bad-json' 1003 >/dev/null
jq -e '(.inbounds | map(.port)) == [1001, 1002]' "$NEXUS_DIR/xray/config.json" >/dev/null

cat > "$NEXUS_DIR/sing-box/config.json" <<'EOF'
{"inbounds":[{"listen_port":1001},{"listen_port":1002}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}
EOF
chmod 600 "$NEXUS_DIR/sing-box/config.json"
nx_record "$NEXUS_DIR/sing-box/config.json"
reject upsert_singbox_inbound '{bad-json' 1003 >/dev/null
jq -e '(.inbounds | map(.listen_port)) == [1001, 1002]' "$NEXUS_DIR/sing-box/config.json" >/dev/null

# 4. Per-node SOCKS5 routing + WARP coexistence + private IP bypass + apply_all_routing .json & failure checks
cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=198.51.100.10
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=alice
SOCKS_OUT_PASS=s3cr3t
SOCKS_OUT_SCOPE=xray-vision-12345
EOF
nx_record "$SOCKS_CONF"
(
    service_ctl() { return 0; }
    ui_service_active() { return 0; }
    apply_all_routing >/dev/null
)
[[ $(stat -c %a "$NEXUS_DIR/xray/config.json") == "600" ]]
nx_owned "$NEXUS_DIR/xray/config.json"
jq -e '.routing.rules[] | select(.inboundTag == ["xray-vision-12345"] and .outboundTag == "socks-out")' "$NEXUS_DIR/xray/config.json" >/dev/null

# Restart failure in apply_all_routing (when routing changes and service is active) must fail, roll back, and NOT claim success
(
    orig_x=$(sha256sum < "$NEXUS_DIR/xray/config.json")
    service_ctl() { return 1; }
    ui_service_active() { return 0; }
    WARP_OVERRIDE=enable reject apply_all_routing > "$root/route_fail.out"
    ! grep -q "已同步更新" "$root/route_fail.out"
    grep -q "服务重启失败" "$root/route_fail.out"
    [[ $(sha256sum < "$NEXUS_DIR/xray/config.json") == "$orig_x" ]]
    nx_owned "$NEXUS_DIR/xray/config.json"
)

xjson=$(build_xray_routing_json)
echo "$xjson" | jq -e '.routing.rules[] | select(.ip == ["geoip:private"] and .outboundTag == "direct")' >/dev/null
echo "$xjson" | jq -e '.routing.rules[] | select(.inboundTag == ["xray-vision-12345"] and .outboundTag == "socks-out")' >/dev/null
echo "$xjson" | jq -e '.routing.rules[-1].outboundTag == "direct"' >/dev/null
sbjson=$(build_singbox_routing_json)
echo "$sbjson" | jq -e '(.outbounds | map(select(.tag == "socks-out")) | length) == 0' >/dev/null

sed -i 's/^SOCKS_OUT_SCOPE=.*/SOCKS_OUT_SCOPE=sb-hy2-23456/' "$SOCKS_CONF"
nx_record "$SOCKS_CONF"
sbjson=$(build_singbox_routing_json)
echo "$sbjson" | jq -e '.route.rules[] | select(.ip_is_private == true and .outbound == "direct")' >/dev/null
echo "$sbjson" | jq -e '.route.rules[] | select(.inbound == ["sb-hy2-23456"] and .outbound == "socks-out")' >/dev/null
echo "$sbjson" | jq -e '.route.final == "direct"' >/dev/null

sed -i 's/^SOCKS_OUT_SCOPE=.*/SOCKS_OUT_SCOPE=all/' "$SOCKS_CONF"
nx_record "$SOCKS_CONF"
xjson_both=$(WARP_OVERRIDE=enable build_xray_routing_json)
echo "$xjson_both" | jq -e '.routing.rules[0].ip == ["geoip:private"] and .routing.rules[0].outboundTag == "direct"' >/dev/null
echo "$xjson_both" | jq -e '.routing.rules[-1].outboundTag == "socks-out"' >/dev/null
sbjson_both=$(WARP_OVERRIDE=enable build_singbox_routing_json)
echo "$sbjson_both" | jq -e '.route.rules[0].ip_is_private == true and .route.rules[0].outbound == "direct"' >/dev/null
echo "$sbjson_both" | jq -e '.route.final == "socks-out"' >/dev/null

# 5. ACME renewal permission fix + receipt refresh + service reload (real OpenSSL test CA + ACME proof)
cert_dir="$NEXUS_DIR/xray/certs/node.example.com"
nx_directory "$cert_dir"
openssl ecparam -name prime256v1 -genkey -noout -out "$root/f5_ca.key" 2>/dev/null
openssl req -x509 -new -key "$root/f5_ca.key" -days 365 -subj "/CN=Feature5 Test CA" -out "$root/f5_ca.crt" 2>/dev/null
_f5_make_cert() {
    local out_c="$1" out_k="$2" dom="$3"
    openssl ecparam -name prime256v1 -genkey -noout -out "$out_k" 2>/dev/null
    openssl req -new -key "$out_k" -subj "/CN=$dom" -addext "subjectAltName=DNS:$dom" -out "$root/f5.csr" 2>/dev/null
    printf 'subjectAltName=DNS:%s\n' "$dom" > "$root/f5.ext"
    openssl x509 -req -in "$root/f5.csr" -CA "$root/f5_ca.crt" -CAkey "$root/f5_ca.key" -CAcreateserial \
        -days 60 -extfile "$root/f5.ext" -out "$out_c" 2>/dev/null
}
_f5_make_cert "$cert_dir/cert.pem" "$cert_dir/key.pem" "node.example.com"
chmod 644 "$cert_dir/cert.pem"; chmod 600 "$cert_dir/key.pem"
nx_record "$cert_dir/cert.pem"
nx_record "$cert_dir/key.pem"
cat > "$NEXUS_DIR/xray/config.json" <<EOF
{"inbounds":[{"tag":"xray-ws-443","port":443,"streamSettings":{"tlsSettings":{"certificates":[{"certificateFile":"$cert_dir/cert.pem","keyFile":"$cert_dir/key.pem"}]}}}]}
EOF
nx_record "$NEXUS_DIR/xray/config.json"

export ACME_HOME="$root/f5_acme"
mkdir -p "$ACME_HOME/node.example.com_ecc"
_f5_make_cert "$ACME_HOME/node.example.com_ecc/fullchain.cer" "$ACME_HOME/node.example.com_ecc/node.example.com.key" "node.example.com"
cp "$ACME_HOME/node.example.com_ecc/fullchain.cer" "$cert_dir/cert.pem"
cp "$ACME_HOME/node.example.com_ecc/node.example.com.key" "$cert_dir/key.pem"
chmod 644 "$cert_dir/key.pem"
f5_rcmd="bash ${NX_APP}/nexus.sh _reload-certs node.example.com"
f5_enc="__ACME_BASE64__START_$(base64_encode_oneline "$f5_rcmd")__ACME_BASE64__END_"
cat > "$ACME_HOME/node.example.com_ecc/node.example.com.conf" <<EOF
Le_RealFullChainPath='$cert_dir/cert.pem'
Le_RealKeyPath='$cert_dir/key.pem'
Le_ReloadCmd='$f5_enc'
EOF
(
    nx_check_service() { return 0; }
    ui_service_active() { [[ $1 == nexus-xray ]]; }
    service_ctl() { echo "service_ctl:$*" >> "$root/reload.log"; }
    nx_reload_certs "node.example.com"
)
[[ $(stat -c %a "$cert_dir/key.pem") == "600" ]]
[[ $(stat -c %a "$cert_dir/cert.pem") == "644" ]]
nx_owned "$cert_dir/cert.pem"
nx_owned "$cert_dir/key.pem"
grep -Fxq "service_ctl:restart nexus-xray" "$root/reload.log"

# 6. REAL-PROCESS core binary upgrade & rollback using UNMOCKED nx_guard_service / nx_pid_matches!
# Build tiny ELF binaries when cc is available so /proc/<pid>/exe matches $NEXUS_BIN/{xray,sing-box}
build_elf_stub() {
    local dest=$1 ver_line=$2 check_rc=${3:-0} run_fail=${4:-0} delay_ms=${5:-0}
    if command -v cc >/dev/null 2>&1; then
        cat > "$root/stub.c" <<EOF
#include <stdio.h>
#include <string.h>
#include <unistd.h>
static int ends_with_json(const char *s) {
    size_t n = strlen(s);
    return n >= 5 && strcmp(s + n - 5, ".json") == 0;
}
int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "version") == 0) { puts("${ver_line}"); return 0; }
    if (argc >= 3 && strcmp(argv[1], "run") == 0 && strcmp(argv[2], "-test") == 0) {
        for (int i = 1; i + 1 < argc; i++) {
            if (strcmp(argv[i], "-c") == 0 && !ends_with_json(argv[i + 1])) return 2;
        }
        return ${check_rc};
    }
    if (argc >= 2 && strcmp(argv[1], "check") == 0) return ${check_rc};
    if (${delay_ms} > 0) { usleep(${delay_ms} * 1000); return 1; }
    if (${run_fail}) return 1;
    for (;;) pause();
}
EOF
        cc -O2 -o "$dest" "$root/stub.c"
        rm -f "$root/stub.c"
    else
        cat > "$dest" <<EOF
#!/usr/bin/env bash
if [[ \$1 == version ]]; then echo "${ver_line}"; exit 0; fi
if [[ \$1 == run && \$2 == -test ]]; then exit ${check_rc}; fi
if [[ \$1 == check ]]; then exit ${check_rc}; fi
if (( ${run_fail} )); then exit 1; fi
exec sleep 60
EOF
    fi
    chmod +x "$dest"
}

INIT_SYSTEM=openrc
# No $NX_RUN/openrc -> service_ctl uses real nx_background + real nx_guard_service + real nx_pid_matches!
build_elf_stub "$NEXUS_BIN/xray" "Xray 1.8.0 (test)" 0 0
echo "geo1" > "$NEXUS_BIN/geoip.dat"
echo "site1" > "$NEXUS_BIN/geosite.dat"
nx_record "$NEXUS_BIN/xray"
nx_record "$NEXUS_BIN/geoip.dat"
nx_record "$NEXUS_BIN/geosite.dat"
echo '{"inbounds":[]}' > "$NEXUS_DIR/xray/config.json"
chmod 600 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"
create_service nexus-xray "$(nx_service_cmd nexus-xray)" "Test Xray"
if command -v cc >/dev/null 2>&1; then
    ui_service_active nexus-xray
    nx_guard_service nexus-xray
fi

mkdir -p "$root/dl/x190" "$root/dl/x200" "$root/dl/xbadstart" "$root/dl/xdelay"
build_elf_stub "$root/dl/x190/xray" "Xray 1.9.0 (test)" 0 0
echo "geo2" > "$root/dl/x190/geoip.dat"
echo "site2" > "$root/dl/x190/geosite.dat"
(cd "$root/dl/x190" && zip -q "$root/dl/xray-ok.zip" xray geoip.dat geosite.dat)

build_elf_stub "$root/dl/x200/xray" "Xray 2.0.0 (test)" 1 0
echo "geo3" > "$root/dl/x200/geoip.dat"
echo "site3" > "$root/dl/x200/geosite.dat"
(cd "$root/dl/x200" && zip -q "$root/dl/xray-badcfg.zip" xray geoip.dat geosite.dat)

build_elf_stub "$root/dl/xbadstart/xray" "Xray 1.9.1 (test)" 0 1
echo "geo4" > "$root/dl/xbadstart/geoip.dat"
echo "site4" > "$root/dl/xbadstart/geosite.dat"
(cd "$root/dl/xbadstart" && zip -q "$root/dl/xray-badstart.zip" xray geoip.dat geosite.dat)

# Delayed-exit binary: survives nx_background's first 1s check, then exits at 1.4s!
build_elf_stub "$root/dl/xdelay/xray" "Xray 1.9.2 (test)" 0 0 1400
echo "geo5" > "$root/dl/xdelay/geoip.dat"
echo "site5" > "$root/dl/xdelay/geosite.dat"
(cd "$root/dl/xdelay" && zip -q "$root/dl/xray-delay.zip" xray geoip.dat geosite.dat)

echo "geo-fresh" > "$root/dl/geoip.dat"
echo "site-fresh" > "$root/dl/dlc.dat"

mock_xray_latest="1.8.0"
mock_xray_zip="$root/dl/xray-ok.zip"
curl() {
    local args="$*"
    if [[ "$args" == *Xray-core/releases/latest* && "$args" == *url_effective* ]]; then
        echo "https://github.com/XTLS/Xray-core/releases/tag/v${mock_xray_latest}"
        return 0
    fi
    if [[ "$args" == *geoip.dat* ]]; then
        while (( $# )); do [[ $1 == -o ]] && { cp "$root/dl/geoip.dat" "$2"; return 0; }; shift; done
    fi
    if [[ "$args" == *dlc.dat* ]]; then
        while (( $# )); do [[ $1 == -o ]] && { cp "$root/dl/dlc.dat" "$2"; return 0; }; shift; done
    fi
    while (( $# )); do
        if [[ $1 == -o ]]; then cp "$mock_xray_zip" "$2"; return 0; fi
        shift
    done
    return 1
}
run_step() { eval "$2"; }

if command -v cc >/dev/null 2>&1; then
    # 6a. Up-to-date skips binary download
    upgrade_xray_binary > "$root/upg_skip.out"
    grep -q "已是最新版本 (v1.8.0)" "$root/upg_skip.out"

    # 6b. Incompatible new binary rejected without stopping running v1.8.0
    old_pid=$(<"$NX_RUN/nexus-xray-$NX_ID.pid")
    mock_xray_latest="2.0.0"
    mock_xray_zip="$root/dl/xray-badcfg.zip"
    reject upgrade_xray_binary >/dev/null
    [[ $(<"$NX_RUN/nexus-xray-$NX_ID.pid") == "$old_pid" ]]
    nx_guard_service nexus-xray

    # 6c. Crash-on-start AND delayed-exit (~1.4s) binaries BOTH roll back & restart v1.8.0 cleanly!
    mock_xray_latest="1.9.1"
    mock_xray_zip="$root/dl/xray-badstart.zip"
    reject upgrade_xray_binary >/dev/null
    [[ $("$NEXUS_BIN/xray" version) == *"1.8.0"* ]]
    ui_service_active nexus-xray
    nx_guard_service nexus-xray

    mock_xray_latest="1.9.2"
    mock_xray_zip="$root/dl/xray-delay.zip"
    reject upgrade_xray_binary > "$root/upg_delay.out"
    grep -q "已自动回退到原版本" "$root/upg_delay.out"
    [[ $("$NEXUS_BIN/xray" version) == *"1.8.0"* ]]
    ui_service_active nexus-xray
    nx_guard_service nexus-xray

    # 6d. Live running Xray upgrades 1.8.0 -> 1.9.0 with ZERO (deleted) ownership conflict!
    mock_xray_latest="1.9.0"
    mock_xray_zip="$root/dl/xray-ok.zip"
    upgrade_xray_binary > "$root/upg_ok.out"
    grep -q "v1.8.0 -> v1.9.0" "$root/upg_ok.out"
    [[ $("$NEXUS_BIN/xray" version) == *"1.9.0"* ]]
    ui_service_active nexus-xray
    nx_guard_service nexus-xray
    nx_owned "$NEXUS_BIN/xray"
    nx_owned "$NEXUS_BIN/geoip.dat"
    nx_owned "$NEXUS_BIN/geosite.dat"

    # 6e. Independent Geo data refresh while Xray is already latest
    upgrade_xray_geodata > "$root/geo_ok.out"
    grep -q "GeoIP / GeoSite 规则库已更新" "$root/geo_ok.out"
    [[ $(<"$NEXUS_BIN/geoip.dat") == "geo-fresh" ]]
    [[ $(<"$NEXUS_BIN/geosite.dat") == "site-fresh" ]]
    nx_owned "$NEXUS_BIN/geoip.dat"
    nx_owned "$NEXUS_BIN/geosite.dat"
    ui_service_active nexus-xray
    nx_guard_service nexus-xray

    # 6f. Live running sing-box upgrades 1.12.0 -> 1.12.5 + rollback with real PIDs!
    build_elf_stub "$NEXUS_BIN/sing-box" "sing-box version 1.12.0" 0 0
    nx_record "$NEXUS_BIN/sing-box"
    echo '{"inbounds":[]}' > "$NEXUS_DIR/sing-box/config.json"
    chmod 600 "$NEXUS_DIR/sing-box/config.json"
    nx_record "$NEXUS_DIR/sing-box/config.json"
    create_service nexus-singbox "$(nx_service_cmd nexus-singbox)" "Test sing-box"
    ui_service_active nexus-singbox
    nx_guard_service nexus-singbox

    sb_arch="amd64"
    [[ $(uname -m) == aarch64 || $(uname -m) == arm64 ]] && sb_arch="arm64"
    mkdir -p "$root/dl/sing-box-1.12.5-linux-${sb_arch}" "$root/dl/sing-box-1.12.6-linux-${sb_arch}"
    build_elf_stub "$root/dl/sing-box-1.12.5-linux-${sb_arch}/sing-box" "sing-box version 1.12.5" 0 0
    build_elf_stub "$root/dl/sing-box-1.12.6-linux-${sb_arch}/sing-box" "sing-box version 1.12.6" 0 1
    tar -czf "$root/dl/sb-ok.tar.gz" -C "$root/dl" "sing-box-1.12.5-linux-${sb_arch}"
    tar -czf "$root/dl/sb-badstart.tar.gz" -C "$root/dl" "sing-box-1.12.6-linux-${sb_arch}"

    mock_sb_latest="1.12.6"
    mock_sb_tar="$root/dl/sb-badstart.tar.gz"
    curl() {
        local args="$*"
        if [[ "$args" == *sing-box/releases/latest* && "$args" == *url_effective* ]]; then
            echo "https://github.com/SagerNet/sing-box/releases/tag/v${mock_sb_latest}"
            return 0
        fi
        while (( $# )); do [[ $1 == -o ]] && { cp "$mock_sb_tar" "$2"; return 0; }; shift; done
        return 1
    }
    reject upgrade_singbox_binary >/dev/null
    [[ $("$NEXUS_BIN/sing-box" version) == *"1.12.0"* ]]
    ui_service_active nexus-singbox
    nx_guard_service nexus-singbox

    mock_sb_latest="1.12.5"
    mock_sb_tar="$root/dl/sb-ok.tar.gz"
    upgrade_singbox_binary > "$root/sb_ok.out"
    grep -q "v1.12.0 -> v1.12.5" "$root/sb_ok.out"
    [[ $("$NEXUS_BIN/sing-box" version) == *"1.12.5"* ]]
    ui_service_active nexus-singbox
    nx_guard_service nexus-singbox

    # Cleanly stop background test processes
    service_ctl stop nexus-xray
    service_ctl stop nexus-singbox
fi

# 6g. systemd Type=simple post-start liveness check triggers rollback when start returns 0 but service dies
(
    INIT_SYSTEM=systemd
    make_script_xray "$NEXUS_BIN/xray" "1.8.0" 0
    nx_record "$NEXUS_BIN/xray"
    mock_xray_latest="1.9.0"
    mock_xray_zip="$root/dl/xray-ok.zip"
    curl() {
        local args="$*"
        if [[ "$args" == *Xray-core/releases/latest* && "$args" == *url_effective* ]]; then
            echo "https://github.com/XTLS/Xray-core/releases/tag/v${mock_xray_latest}"
            return 0
        fi
        while (( $# )); do [[ $1 == -o ]] && { cp "$mock_xray_zip" "$2"; return 0; }; shift; done
        return 1
    }
    start_calls=0
    nx_guard_service() { return 0; }
    nx_check_service() { return 0; }
    service_ctl() {
        [[ $1 == start ]] && start_calls=$((start_calls + 1))
        return 0
    }
    # Active before upgrade; crashes after first start (post-upgrade); alive after rollback start
    ui_service_active() { [[ $start_calls != 1 ]]; }
    reject upgrade_xray_binary >/dev/null
    [[ $start_calls == 2 ]]
    [[ $("$NEXUS_BIN/xray" version) == *"1.8.0"* ]]
    nx_owned "$NEXUS_BIN/xray"

    # 6h. Rollback nx_record failure after file copy must STILL keep backup files intact in .../old!
    start_calls=0
    rec_calls=0
    real_nx_record=$(declare -f nx_record)
    eval "${real_nx_record/nx_record ()/_orig_nx_record ()}"
    nx_record() {
        if [[ $1 == "$NEXUS_BIN/xray" ]]; then
            rec_calls=$((rec_calls + 1))
            # 1st call = swap to new xray; 2nd call = rollback restore -> simulate failure
            (( rec_calls == 2 )) && return 1
        fi
        _orig_nx_record "$@"
    }
    reject upgrade_xray_binary > "$root/rb_fail.out"
    ! grep -q "已自动回退到原版本" "$root/rb_fail.out"
    grep -q "备份已保留在" "$root/rb_fail.out"
    backup_left=$(find "$NX_STATE" -maxdepth 3 -path '*/old/xray' | head -n 1)
    [[ -f "$backup_left" && -f "${backup_left%/xray}/geoip.dat" && -f "${backup_left%/xray}/geosite.dat" ]]
    rm -rf "${backup_left%/old/xray}"
)

# 7. Deleting a SOCKS5-scoped node clears its dangling SOCKS5 config & propagates routing failure
cat > "$NEXUS_DIR/xray/config.json" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345},{"tag":"xray-xhttp-23456","port":23456}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
chmod 600 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"
nx_save_link xray vision 12345 demo1
nx_save_link xray xhttp 23456 demo2
sed -i 's/^SOCKS_OUT_SCOPE=.*/SOCKS_OUT_SCOPE=xray-vision-12345/' "$SOCKS_CONF"
nx_record "$SOCKS_CONF"
(
    service_ctl() { return 0; }
    ui_service_active() { return 0; }
    nx_guard_service() { return 0; }
    nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" <<< y >/dev/null
)
[[ ! -e "$SOCKS_CONF" ]]
[[ $(stat -c %a "$NEXUS_DIR/xray/config.json") == "600" ]]
jq -e '(.inbounds | length) == 1 and .inbounds[0].port == 23456' "$NEXUS_DIR/xray/config.json" >/dev/null

# 7b. Routing failure propagation in disable_warp_outbound & nx_delete_node
(
    make_script_xray "$NEXUS_BIN/xray" "1.8.0" 0
    nx_record "$NEXUS_BIN/xray"
    nx_guard_service() { return 0; }
    # Seed xray config with warp-out so disable_warp_outbound triggers a real routing change
    service_ctl() { return 0; }
    ui_service_active() { return 1; }
    WARP_OVERRIDE=enable apply_all_routing >/dev/null
    service_ctl() { [[ $1 == stop && $2 == nexus-warp ]] && return 0; return 1; }
    ui_service_active() { return 0; }
    reject disable_warp_outbound > "$root/warp_fail.out"
    ! grep -q "已停用 WARP 分流服务" "$root/warp_fail.out"
)
cat > "$NEXUS_DIR/xray/config.json" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345},{"tag":"xray-xhttp-23456","port":23456}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
chmod 600 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"
nx_save_link xray vision 12345 demo1
cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=198.51.100.10
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=alice
SOCKS_OUT_PASS=s3cr3t
SOCKS_OUT_SCOPE=xray-vision-12345
EOF
nx_record "$SOCKS_CONF"
(
    make_script_xray "$NEXUS_BIN/xray" "1.8.0" 0
    nx_record "$NEXUS_BIN/xray"
    orig_del_x=$(sha256sum < "$NEXUS_DIR/xray/config.json")
    service_ctl() { return 1; }
    ui_service_active() { return 0; }
    nx_guard_service() { return 0; }
    reject nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" <<< y > "$root/del_fail.out"
    ! grep -q "已删除节点 xray_vision_12345 并清理其专属 SOCKS5 出口规则" "$root/del_fail.out"
    [[ $(sha256sum < "$NEXUS_DIR/xray/config.json") == "$orig_del_x" ]]
    [[ -f "$NEXUS_DIR/links/xray_vision_12345.txt" ]]
)

# 7c. Externally modified config must fail apply_all_routing & disable_socks_outbound (never false-ok)
cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=198.51.100.10
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=alice
SOCKS_OUT_PASS=s3cr3t
SOCKS_OUT_SCOPE=all
EOF
nx_record "$SOCKS_CONF"
echo " " >> "$NEXUS_DIR/xray/config.json"
(
    service_ctl() { return 0; }
    ui_service_active() { return 0; }
    reject disable_socks_outbound > "$root/unowned_socks.out"
    grep -q "归属校验失败" "$root/unowned_socks.out"
    ! grep -q "已清除 SOCKS5 出口配置。" "$root/unowned_socks.out"
)

# 7c-2. Missing jq when configs exist must fail disable_socks_outbound & apply_all_routing
cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=198.51.100.10
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=alice
SOCKS_OUT_PASS=s3cr3t
SOCKS_OUT_SCOPE=all
EOF
nx_record "$SOCKS_CONF"
(
    command() {
        [[ $1 == -v && $2 == jq ]] && return 1
        builtin command "$@"
    }
    reject disable_socks_outbound > "$root/nojq_socks.out"
    grep -q "未检测到 jq" "$root/nojq_socks.out"
    ! grep -q "已清除 SOCKS5 出口配置。" "$root/nojq_socks.out"
)

# 7d. Deleting the LAST node of a core (via uninstall_core) must also clean its exclusive SOCKS5 config,
#     and return non-zero if that exclusive SOCKS5 config was externally modified!
rm -rf "$NEXUS_DIR/xray/certs" "$NEXUS_DIR/links/"*
nx_directory "$NEXUS_DIR/xray/certs"
cat > "$NEXUS_DIR/xray/config.json" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
chmod 600 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"
nx_save_link xray vision 12345 demo_last
cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=198.51.100.10
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=alice
SOCKS_OUT_PASS=s3cr3t
SOCKS_OUT_SCOPE=xray-vision-12345
EOF
nx_record "$SOCKS_CONF"
(
    nx_remove_service() { return 0; }
    nx_guard_service() { return 0; }
    nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" <<< y >/dev/null
)
[[ ! -e "$SOCKS_CONF" ]]

# Tampered exclusive SOCKS5 config during last-node deletion must fail honestly and retain the file
nx_directory "$NEXUS_DIR/xray"
nx_directory "$NEXUS_DIR/xray/certs"
make_script_xray "$NEXUS_BIN/xray" "1.8.0" 0
echo "geo" > "$NEXUS_BIN/geoip.dat"
echo "site" > "$NEXUS_BIN/geosite.dat"
nx_record "$NEXUS_BIN/xray"
nx_record "$NEXUS_BIN/geoip.dat"
nx_record "$NEXUS_BIN/geosite.dat"
cat > "$NEXUS_DIR/xray/config.json" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
chmod 600 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"
nx_save_link xray vision 12345 demo_last2
cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=198.51.100.10
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=alice
SOCKS_OUT_PASS=s3cr3t
SOCKS_OUT_SCOPE=xray-vision-12345
EOF
nx_record "$SOCKS_CONF"
echo "# user edited" >> "$SOCKS_CONF"
(
    nx_remove_service() { return 0; }
    nx_guard_service() { return 0; }
    reject nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" <<< y > "$root/last_tampered_socks.out"
    grep -q "专属 SOCKS5 配置未通过归属校验已保留" "$root/last_tampered_socks.out"
)
[[ -f "$SOCKS_CONF" ]]

# 8. OpenRC log viewer reads managed log file
INIT_SYSTEM=openrc
printf 'xray-openrc-log-line-42\n' > "$NX_STATE/log/nexus-xray.log"
show_service_logs <<< 'xray' > "$root/openrc_logs.out"
grep -q "xray-openrc-log-line-42" "$root/openrc_logs.out"

# 9. Reality SNI selector wiring check
grep -q 'prompt_camouflage_sni sni 1' core/xray.sh
grep -q 'prompt_camouflage_sni sni 1' core/singbox.sh

echo "Feature fix tests passed."
