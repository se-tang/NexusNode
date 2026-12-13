#!/usr/bin/env bash
# Fault injection at business entrypoints. No host services or network access.
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$repo/tests/r72_fixtures.bash"
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
trap 'echo "Failure at line $LINENO" >&2' ERR
reject() { if "$@"; then echo "Unexpected success: $1" >&2; exit 1; fi; }
init_case() {
    source_all
    setup_env "$root/$1"
    nx_init; nx_prepare_dirs; make_mock_xray; make_mock_singbox
    get_public_ip() { echo 192.0.2.1; }
    ensure_nexus_user() { :; }
    is_port_in_use() { return 1; }
    is_warp_active() { return 1; }
    open_firewall_port() { :; }
    nft() { :; }
    run_step() { return 97; }
    ui_node_card() { echo card >> "$NX_RUN/cards"; }
    nx_background() { echo "$*" >> "$NX_RUN/actions"; }
    xlink="$NEXUS_DIR/links/xray_vision_12345.txt"
    slink="$NEXUS_DIR/links/singbox_hy2_12345.txt"
    certdir="$NEXUS_DIR/sing-box/certs/12345"
    eval "$(declare -f nx_record | sed '1s/nx_record/record_real/')"
    nx_record() {
        if [[ $1 == "${fail_path:-}" && ! -e $NX_RUN/injected ]]; then
            touch "$NX_RUN/injected"
            return 1
        fi
        record_real "$@"
    }
}
xnode() { deploy_xray_node "${1:-vision}" "${2:-12345}" www.kernel.org; }
snode() { deploy_singbox_node hy2 12345 "${1:-off}" www.kernel.org; }

(
    init_case confirm
    xnode
    nx_confirm() { ( xnode vision 23456 ); }
    reject nx_delete_node "$xlink"
    jq -e '.inbounds | length == 2' "$XRAY_CFG" >/dev/null
    nx_verify_node_link "$xlink"
    nx_confirm() { ( xnode xhttp ); }
    reject nx_delete_node "$xlink"
    nx_verify_node_link "$NEXUS_DIR/links/xray_xhttp_12345.txt"
    jq -e '.inbounds | length == 2' "$XRAY_CFG" >/dev/null
)
echo 'PASS 01: last and non-last node changed while awaiting confirmation'
for core in xray singbox; do (
    init_case "link-$core"
    if [[ $core == xray ]]; then deploy=xnode; link=$xlink; cfg=$XRAY_CFG; else deploy=snode; link=$slink; cfg=$SINGBOX_CFG; fi
    fail_path=$link
    reject "$deploy"
    [[ -e $NX_RUN/injected && ! -e $link && ! -e $cfg && ! -e $certdir && ! -e $NX_RUN/actions ]]
    [[ ! -e $(nx_receipt "$link") && ! -e $(nx_receipt "$cfg") && ! -e $NX_OPENRC/nexus-$core ]]
    "$deploy"
    nx_verify_node_link "$link"
    old_link=$(nx_signature "$link"); old_cfg=$(nx_signature "$cfg")
    if [[ $core == singbox ]]; then old_cert=$(nx_signature "$certdir/cert.pem"); fi
    rm -- "$NX_RUN/injected"
    reject "$deploy"
    [[ -e $NX_RUN/injected && $(nx_signature "$link") == "$old_link" && $(nx_signature "$cfg") == "$old_cfg" ]]
    nx_verify_node_link "$link"
    if [[ $core == singbox ]]; then [[ $(nx_signature "$certdir/cert.pem") == "$old_cert" ]]; nx_owned "$certdir/key.pem"; fi
    "$deploy"
    nx_verify_node_link "$link"
); done
(
    init_case service
    INIT_SYSTEM=systemd
    systemctl() {
        case $1 in
            show) case $4 in LoadState) echo not-found ;; FragmentPath) echo "$NX_SYSTEMD/$2" ;; NeedDaemonReload) echo no ;; MainPID) echo 0 ;; DropInPaths) : ;; esac ;;
            is-active) [[ -f $NX_RUN/active ]] ;;
            is-enabled) if [[ -f $NX_RUN/enabled ]]; then echo enabled; else echo disabled; return 1; fi ;;
            daemon-reload) : ;;
            disable) rm -f "$NX_RUN/enabled" ;;
            stop) rm -f "$NX_RUN/active" "$NX_RUN/pending" ;;
            restart) touch "$NX_RUN/restarted" ;;
            *) return 97 ;;
        esac
    }
    run_step() { touch "$NX_RUN/active" "$NX_RUN/enabled"; return 1; }
    unit=$NX_SYSTEMD/nexus-xray.service
    reject xnode
    [[ ! -e $unit && ! -e $NX_RUN/active && ! -e $NX_RUN/enabled && ! -e $xlink ]]
    run_step() { touch "$NX_RUN/pending"; return 1; }
    reject xnode
    [[ ! -e $NX_RUN/pending && ! -e $unit ]]
    run_step() { touch "$NX_RUN/active" "$NX_RUN/enabled"; return 1; }
    nx_write_service_unit nexus-xray "$(nx_service_cmd nexus-xray)" 'original'
    original=$(nx_signature "$unit")
    reject xnode
    [[ $(nx_signature "$unit") == "$original" && ! -e $NX_RUN/active && ! -e $NX_RUN/enabled ]]
    nx_owned "$unit"
    touch "$NX_RUN/active" "$NX_RUN/enabled"
    reject xnode
    [[ $(nx_signature "$unit") == "$original" && -e $NX_RUN/restarted && -e $NX_RUN/enabled ]]
    nx_owned "$unit"
)
echo 'PASS 02: new and replaced links, certificates, service definition, activity and autostart'
(
    init_case uninstall
    mkdir "$root/src"
    cp -r "$repo"/{core,lib,modules,nexus.sh,install.sh} "$root/src/"
    echo 72 > "$root/src/.version"
    nx_install_app "$root/src"; nx_register_commands "$NX_APP"
    for f in "$NX_APP/notes.txt" "$NX_APP/lib/.other" "$NX_APP/core/notes.txt" "$NX_APP/modules/extra"; do
        echo user > "$f"
        reject uninstall_all
        [[ $(<"$f") == user && -x $NX_COMMANDS/nx && -x $NX_COMMANDS/nexus ]]
        nx_owned "$NX_APP/nexus.sh"; nx_owned "$XRAY_BIN"; nx_load_id
        rm -- "$f"
    done
    uninstall_all
    [[ ! -e $NX_STATE && ! -e $NX_APP ]]
)
echo 'PASS 03: unknown and hidden panel files preserve both commands and allow retry'
for fallback in 0 1; do (
    init_case "socks-$fallback"
    configure_socks_outbound 192.0.2.2:1080 all
    if (( fallback )); then ln() { return 1; }; fi
    fail_path=$SOCKS_CONF
    reject configure_socks_outbound 192.0.2.3:1080 all
    nx_owned "$SOCKS_CONF"; load_socks_outbound
    [[ -f $NX_RUN/injected && $SOCKS_OUT_HOST == 192.0.2.2 ]]
    configure_socks_outbound 192.0.2.3:1080 all
    nx_owned "$SOCKS_CONF"; load_socks_outbound
    [[ $SOCKS_OUT_HOST == 192.0.2.3 ]]
); done
echo 'PASS 04: SOCKS5 rollback and retry with both hardlink and copy restoration'
(
    init_case hopping
    open_firewall_port() { [[ $1 != *:* ]]; }
    reject snode 30000:40000
    [[ ! -e $NX_RUN/cards && ! -e $slink && ! -e $SINGBOX_CFG && ! -e $certdir && ! -e $NX_OPENRC/nexus-singbox ]]
    open_firewall_port() { :; }
    snode 30000:40000
    hop="$NX_STATE/hop-12345"; old=$(nx_signature "$slink")
    fail_path=$hop
    reject snode 31000:39000
    nx_owned "$hop"; nx_verify_node_link "$slink"
    [[ -e $NX_RUN/injected && $(<"$hop") == 'nft 30000 40000' && $(nx_signature "$slink") == "$old" ]]
    [[ $(wc -l < "$NX_RUN/cards") == 1 ]]
    setup_hy2_port_hopping() { return 1; }
    reject snode 32000:36000
    [[ $(nx_signature "$slink") == "$old" && $(wc -l < "$NX_RUN/cards") == 1 ]]
)
echo 'PASS 05: failed hop setup, firewall and record writes never advertise failed ranges'
for core in xray singbox; do (
    init_case "switch-$core"
    if [[ $core == xray ]]; then
        xnode; cfg=$XRAY_CFG; tag=xray-vision-12345; old_link=$xlink
        switch_mode() { xnode xhttp; }
    else
        snode; cfg=$SINGBOX_CFG; tag=sb-hy2-12345; old_link=$slink
        switch_mode() { deploy_singbox_node mixed 12345; }
    fi
    configure_socks_outbound 192.0.2.2:1080 "$tag"
    grep -q socks-out "$cfg"
    apply_all_routing() { echo unexpected > "$NX_RUN/late"; return 1; }
    fail_path="$NX_OPENRC/nexus-$core"
    reject switch_mode
    [[ -e $NX_RUN/injected ]]; nx_owned "$SOCKS_CONF"; nx_verify_node_link "$old_link"
    nx_owned "$NX_OPENRC/nexus-$core"
    grep -q socks-out "$cfg"
    switch_mode
    [[ ! -e $NX_RUN/late && ! -e $SOCKS_CONF && ! -e $old_link ]]
    if grep -Eq "socks-out|$tag" "$cfg"; then exit 1; fi
    nx_owned "$cfg"
); done
echo 'PASS 06: same-port switches and failed switches preserve route consistency on both cores'
(
    init_case interrupt
    NON_INTERACTIVE=false
    reject snode </dev/null
    reject snode <<< N
    for signal in INT TERM HUP; do
        ui_ask() { kill -s "$signal" "$BASHPID"; }
        reject snode
    done
    if compgen -G "$NX_STATE/sbcert.*" >/dev/null; then exit 1; fi
    nx_uninstall_preflight
    [[ ! -e $SINGBOX_CFG && ! -e $slink ]]
)
echo 'PASS 07: EOF and signals during certificate staging leave no temporary directories'
(
    init_case cloudflare
    check_domain_direct_status() { return 1; }
    is_port_in_use() { return 0; }
    prompt_cert_for_domain() { touch "$NX_RUN/cert"; }
    deploy_xray_transaction() { touch "$NX_RUN/deploy"; }
    for NON_INTERACTIVE in true false; do reject deploy_xray_node ws-tls '' www.example.org </dev/null; done
    [[ ! -e $NX_RUN/cert && ! -e $NX_RUN/deploy ]]
)
echo 'PASS 08: exhausted CF ports stop before certificate and deployment actions'
