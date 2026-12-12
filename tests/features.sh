#!/usr/bin/env bash
# Offline tests for Hy2 hop persistence, per-node SOCKS5 routing, ACME reload,
# core binary upgrade/rollback, config permissions, and OpenRC log viewing.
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
trap 'rm -rf -- "$root"' EXIT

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
mkdir -p "$NX_SYSTEMD" "$NX_OPENRC" "$NX_RUN" "$NX_COMMANDS"
nx_init
nx_prepare_dirs

ensure_nexus_user() { :; }
is_warp_active() { return 1; }
reject() { if "$@"; then echo "Expected failure: $*" >&2; exit 1; fi; }

# 1. Firewall range conversion & Hy2 hop persistence (nft + iptables + unit hooks)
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
        daemon-reload|enable|restart|stop|disable) echo "systemctl:$*" >> "$root/svc.log" ;;
        *) exit 1 ;;
    esac
}

open_firewall_port "30000:40000" "udp"
grep -Fxq "ufw:30000:40000/udp" "$root/fw.log"
grep -Fxq "fwcmd:--permanent --add-port=30000-40000/udp" "$root/fw.log"

nft_tables=""
nft() {
    echo "nft:$*" >> "$root/hop.log"
    case "$1 $2" in
        "list tables") printf '%s\n' "$nft_tables" ;;
        "create table") nft_tables+=$'\n'"table $3 $4" ;;
        "delete table") nft_tables=$(printf '%s\n' "$nft_tables" | grep -vxF "table $3 $4" || true) ;;
    esac
}
setup_hy2_port_hopping 2345 "30000:40000" >/dev/null
nx_owned "$NX_STATE/hop-2345"
[[ $(<"$NX_STATE/hop-2345") == "nft 30000 40000" ]]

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

# 2. Per-node SOCKS5 routing + WARP coexistence + private IP bypass + delete cleanup
cat > "$SOCKS_CONF" <<'EOF'
SOCKS_OUT_HOST=198.51.100.10
SOCKS_OUT_PORT=1080
SOCKS_OUT_USER=alice
SOCKS_OUT_PASS=s3cr3t
SOCKS_OUT_SCOPE=xray-vision-12345
EOF
nx_record "$SOCKS_CONF"

xjson=$(build_xray_routing_json)
echo "$xjson" | jq -e '.routing.rules[] | select(.ip == ["geoip:private"] and .outboundTag == "direct")' >/dev/null
echo "$xjson" | jq -e '.routing.rules[] | select(.inboundTag == ["xray-vision-12345"] and .outboundTag == "socks-out")' >/dev/null
echo "$xjson" | jq -e '.routing.rules[-1].outboundTag == "direct"' >/dev/null
# sing-box should NOT receive xray-scoped SOCKS5 outbound
sbjson=$(build_singbox_routing_json)
echo "$sbjson" | jq -e '(.outbounds | map(select(.tag == "socks-out")) | length) == 0' >/dev/null

# sing-box single-node scope
sed -i 's/^SOCKS_OUT_SCOPE=.*/SOCKS_OUT_SCOPE=sb-hy2-23456/' "$SOCKS_CONF"
nx_record "$SOCKS_CONF"
sbjson=$(build_singbox_routing_json)
echo "$sbjson" | jq -e '.route.rules[] | select(.ip_is_private == true and .outbound == "direct")' >/dev/null
echo "$sbjson" | jq -e '.route.rules[] | select(.inbound == ["sb-hy2-23456"] and .outbound == "socks-out")' >/dev/null
echo "$sbjson" | jq -e '.route.final == "direct"' >/dev/null

# Both WARP + SOCKS5 all must still bypass private IPs
sed -i 's/^SOCKS_OUT_SCOPE=.*/SOCKS_OUT_SCOPE=all/' "$SOCKS_CONF"
nx_record "$SOCKS_CONF"
xjson_both=$(WARP_OVERRIDE=enable build_xray_routing_json)
echo "$xjson_both" | jq -e '.routing.rules[0].ip == ["geoip:private"] and .routing.rules[0].outboundTag == "direct"' >/dev/null
echo "$xjson_both" | jq -e '.routing.rules[-1].outboundTag == "socks-out"' >/dev/null
sbjson_both=$(WARP_OVERRIDE=enable build_singbox_routing_json)
echo "$sbjson_both" | jq -e '.route.rules[0].ip_is_private == true and .route.rules[0].outbound == "direct"' >/dev/null
echo "$sbjson_both" | jq -e '.route.final == "socks-out"' >/dev/null

# 3. ACME renewal permission fix + receipt refresh + service reload
cert_dir="$NEXUS_DIR/xray/certs/node.example.com"
nx_directory "$cert_dir"
printf 'old-cert\n' > "$cert_dir/cert.pem"
printf 'old-key\n' > "$cert_dir/key.pem"
chmod 644 "$cert_dir/cert.pem" "$cert_dir/key.pem"
nx_record "$cert_dir/cert.pem"
nx_record "$cert_dir/key.pem"

# Simulate acme.sh renewal overwriting files with world-readable key
printf 'renewed-cert\n' > "$cert_dir/cert.pem"
printf 'renewed-key\n' > "$cert_dir/key.pem"
chmod 644 "$cert_dir/key.pem"
ui_service_active() { [[ $1 == nexus-xray ]]; }
service_ctl() { echo "service_ctl:$*" >> "$root/reload.log"; }
nx_reload_certs "node.example.com"
[[ $(stat -c %a "$cert_dir/key.pem") == "600" ]]
[[ $(stat -c %a "$cert_dir/cert.pem") == "644" ]]
nx_owned "$cert_dir/cert.pem"
nx_owned "$cert_dir/key.pem"
grep -Fxq "service_ctl:restart nexus-xray" "$root/reload.log"

# 4. Core binary upgrade: up-to-date skip, success, config-check rejection, restart rollback
make_fake_xray() {
    local dest=$1 ver=$2 test_rc=${3:-0}
    cat > "$dest" <<EOF
#!/usr/bin/env bash
if [[ \$1 == version ]]; then echo "Xray ${ver} (test)"; exit 0; fi
if [[ \$1 == run && \$2 == -test ]]; then exit ${test_rc}; fi
EOF
    chmod +x "$dest"
}
make_fake_sb() {
    local dest=$1 ver=$2 check_rc=${3:-0}
    cat > "$dest" <<EOF
#!/usr/bin/env bash
if [[ \$1 == version ]]; then echo "sing-box version ${ver}"; exit 0; fi
if [[ \$1 == check ]]; then exit ${check_rc}; fi
EOF
    chmod +x "$dest"
}

make_fake_xray "$NEXUS_BIN/xray" "1.8.0" 0
echo "geo1" > "$NEXUS_BIN/geoip.dat"
echo "site1" > "$NEXUS_BIN/geosite.dat"
nx_record "$NEXUS_BIN/xray"
nx_record "$NEXUS_BIN/geoip.dat"
nx_record "$NEXUS_BIN/geosite.dat"
echo '{"inbounds":[]}' > "$NEXUS_DIR/xray/config.json"
chmod 600 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"

# Prepare fake release zip for Xray 1.9.0
mkdir -p "$root/dl/x190"
make_fake_xray "$root/dl/x190/xray" "1.9.0" 0
echo "geo2" > "$root/dl/x190/geoip.dat"
echo "site2" > "$root/dl/x190/geosite.dat"
(cd "$root/dl/x190" && zip -q "$root/dl/xray-ok.zip" xray geoip.dat geosite.dat)

# Prepare incompatible Xray 2.0.0 zip (fails -test)
mkdir -p "$root/dl/x200"
make_fake_xray "$root/dl/x200/xray" "2.0.0" 1
echo "geo3" > "$root/dl/x200/geoip.dat"
echo "site3" > "$root/dl/x200/geosite.dat"
(cd "$root/dl/x200" && zip -q "$root/dl/xray-bad.zip" xray geoip.dat geosite.dat)

mock_xray_latest="1.8.0"
mock_xray_zip="$root/dl/xray-ok.zip"
curl() {
    local args="$*"
    if [[ "$args" == *releases/latest* && "$args" == *url_effective* ]]; then
        echo "https://github.com/XTLS/Xray-core/releases/tag/v${mock_xray_latest}"
        return 0
    fi
    while (( $# )); do
        if [[ $1 == -o ]]; then cp "$mock_xray_zip" "$2"; return 0; fi
        shift
    done
    return 1
}
run_step() {
    # Execute the step body in current shell context for offline fixture mocking
    eval "$2"
}
nx_guard_service() { return 0; }
restart_rc=0
service_ctl() { echo "svc:$*" >> "$root/upg.log"; return "$restart_rc"; }

# 4a. Up-to-date skips download
upgrade_xray_binary > "$root/upg_skip.out"
grep -q "已是最新版本 (v1.8.0)" "$root/upg_skip.out"

# 4b. Incompatible new binary rejected before swap
mock_xray_latest="2.0.0"
mock_xray_zip="$root/dl/xray-bad.zip"
reject upgrade_xray_binary >/dev/null
[[ $("$NEXUS_BIN/xray" version) == *"1.8.0"* ]]
nx_owned "$NEXUS_BIN/xray"

# 4c. Restart failure rolls back to v1.8.0
mock_xray_latest="1.9.0"
mock_xray_zip="$root/dl/xray-ok.zip"
restart_rc=1
reject upgrade_xray_binary >/dev/null
[[ $("$NEXUS_BIN/xray" version) == *"1.8.0"* ]]
nx_owned "$NEXUS_BIN/xray"

# 4d. Successful upgrade to v1.9.0
restart_rc=0
upgrade_xray_binary > "$root/upg_ok.out"
grep -q "v1.8.0 -> v1.9.0" "$root/upg_ok.out"
[[ $("$NEXUS_BIN/xray" version) == *"1.9.0"* ]]
nx_owned "$NEXUS_BIN/xray"
nx_owned "$NEXUS_BIN/geoip.dat"
nx_owned "$NEXUS_BIN/geosite.dat"

# 4e. sing-box upgrade (skip, incompatible reject, restart rollback, success)
make_fake_sb "$NEXUS_BIN/sing-box" "1.12.0" 0
nx_record "$NEXUS_BIN/sing-box"
echo '{"inbounds":[]}' > "$NEXUS_DIR/sing-box/config.json"
chmod 600 "$NEXUS_DIR/sing-box/config.json"
nx_record "$NEXUS_DIR/sing-box/config.json"

sb_arch="amd64"
[[ $(uname -m) == aarch64 || $(uname -m) == arm64 ]] && sb_arch="arm64"
mkdir -p "$root/dl/sing-box-1.12.5-linux-${sb_arch}" "$root/dl/sing-box-2.0.0-linux-${sb_arch}"
make_fake_sb "$root/dl/sing-box-1.12.5-linux-${sb_arch}/sing-box" "1.12.5" 0
make_fake_sb "$root/dl/sing-box-2.0.0-linux-${sb_arch}/sing-box" "2.0.0" 1
tar -czf "$root/dl/sb-ok.tar.gz" -C "$root/dl" "sing-box-1.12.5-linux-${sb_arch}"
tar -czf "$root/dl/sb-bad.tar.gz" -C "$root/dl" "sing-box-2.0.0-linux-${sb_arch}"

mock_sb_latest="1.12.0"
mock_sb_tar="$root/dl/sb-ok.tar.gz"
curl() {
    local args="$*"
    if [[ "$args" == *sing-box/releases/latest* && "$args" == *url_effective* ]]; then
        echo "https://github.com/SagerNet/sing-box/releases/tag/v${mock_sb_latest}"
        return 0
    fi
    while (( $# )); do
        if [[ $1 == -o ]]; then cp "$mock_sb_tar" "$2"; return 0; fi
        shift
    done
    return 1
}
ui_service_active() { [[ $1 == nexus-singbox ]]; }
upgrade_singbox_binary > "$root/sb_skip.out"
grep -q "已是最新版本 (v1.12.0)" "$root/sb_skip.out"

mock_sb_latest="2.0.0"
mock_sb_tar="$root/dl/sb-bad.tar.gz"
reject upgrade_singbox_binary >/dev/null
[[ $("$NEXUS_BIN/sing-box" version) == *"1.12.0"* ]]

mock_sb_latest="1.12.5"
mock_sb_tar="$root/dl/sb-ok.tar.gz"
restart_rc=1
reject upgrade_singbox_binary >/dev/null
[[ $("$NEXUS_BIN/sing-box" version) == *"1.12.0"* ]]

restart_rc=0
upgrade_singbox_binary > "$root/sb_ok.out"
grep -q "v1.12.0 -> v1.12.5" "$root/sb_ok.out"
[[ $("$NEXUS_BIN/sing-box" version) == *"1.12.5"* ]]
nx_owned "$NEXUS_BIN/sing-box"

# 4f. Deleting a SOCKS5-scoped node clears its dangling SOCKS5 config & keeps chmod 600
cat > "$NEXUS_DIR/xray/config.json" <<'EOF'
{"inbounds":[{"tag":"xray-vision-12345","port":12345},{"tag":"xray-xhttp-23456","port":23456}],"outbounds":[{"tag":"direct","protocol":"freedom"}]}
EOF
chmod 600 "$NEXUS_DIR/xray/config.json"
nx_record "$NEXUS_DIR/xray/config.json"
nx_save_link xray vision 12345 demo1
nx_save_link xray xhttp 23456 demo2
sed -i 's/^SOCKS_OUT_SCOPE=.*/SOCKS_OUT_SCOPE=xray-vision-12345/' "$SOCKS_CONF"
nx_record "$SOCKS_CONF"
nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" <<< y >/dev/null
[[ ! -e "$SOCKS_CONF" ]]
[[ $(stat -c %a "$NEXUS_DIR/xray/config.json") == "600" ]]
jq -e '(.inbounds | length) == 1 and .inbounds[0].port == 23456' "$NEXUS_DIR/xray/config.json" >/dev/null

# 5. OpenRC log viewer reads managed log file
INIT_SYSTEM=openrc
printf 'xray-openrc-log-line-42\n' > "$NX_STATE/log/nexus-xray.log"
show_service_logs <<< 'xray' > "$root/openrc_logs.out"
grep -q "xray-openrc-log-line-42" "$root/openrc_logs.out"

# 6. Reality SNI selector wiring check
grep -q 'prompt_camouflage_sni sni 1' core/xray.sh
grep -q 'prompt_camouflage_sni sni 1' core/singbox.sh

echo "Feature fix tests passed."
