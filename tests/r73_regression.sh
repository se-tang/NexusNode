#!/usr/bin/env bash
# Offline regression tests. All binaries, managers and network calls are fixtures.
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$repo/tests/r72_fixtures.bash"
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
trap 'echo "Failure at line $LINENO" >&2' ERR
reject() { if "$@"; then echo "Unexpected success: $1" >&2; exit 1; fi; }
(
    setup_managed_case ports
    deploy_xray_node ws-tls '' one.example.org
    deploy_xray_node grpc-tls '' two.example.org
    nx_verify_node_link "$NEXUS_DIR/links/xray_ws-tls_443.txt"
    nx_verify_node_link "$NEXUS_DIR/links/xray_grpc-tls_8443.txt"
    deploy_xray_node vision 12345 www.kernel.org
    [[ $(tail -1 "$NX_RUN/cards") == '192.0.2.1 12345' ]]
    deploy_xray_node ws-tls 443 three.example.org
    [[ $(tail -1 "$NX_RUN/cards") == 'three.example.org 443' ]]
    deploy_singbox_node reality 2053 '' www.kernel.org
    [[ $(get_cf_https_port) == 2083 ]]
    # Simulate a competing deployment after the initial automatic choice.
    random_high_port() { echo 12345; }
    reject deploy_xray_node xhttp '' www.kernel.org
    reject deploy_singbox_node reality '' '' www.kernel.org
    nx_verify_node_link "$NEXUS_DIR/links/xray_vision_12345.txt"
    nx_save_link xray vision 33333 stale
    ui_header > "$NX_RUN/header"
    grep -q '4 节点' "$NX_RUN/header"; grep -q '3 个节点' "$NX_RUN/header"
    printf 'broken\n' > "$XRAY_CFG"; nx_record "$XRAY_CFG"
    ui_header > "$NX_RUN/header"; grep -Fq '? 节点' "$NX_RUN/header"
    reject nx_recheck_auto_port 32123
)
echo 'PASS: stopped ports, cross-core conflicts, lock recheck, explicit reinstall, card and counts'
(
    setup_managed_case preflight
    deploy_xray_node vision 12345 www.kernel.org
    deploy_singbox_node reality 23456 '' www.kernel.org
    mkdir "$root/src"; cp -r "$repo"/{core,lib,modules,nexus.sh,install.sh} "$root/src/"
    echo 72 > "$root/src/.version"; nx_install_app "$root/src"; nx_register_commands "$NX_APP"
    : > "$NX_RUN/actions"
    for target in "$SINGBOX_BIN" "$SINGBOX_CFG" "$NX_OPENRC/nexus-singbox" "$NX_STATE/log/nexus-singbox.log"; do
        mv "$target" "$NX_RUN/saved"; cp "$NX_RUN/saved" "$target"
        reject uninstall_all
        nx_owned "$XRAY_BIN"; nx_owned "$XRAY_CFG"; nx_owned "$NX_OPENRC/nexus-xray"
        [[ ! -s $NX_RUN/actions && -x $NX_COMMANDS/nx && -x $NX_COMMANDS/nexus ]]
        mv -f "$NX_RUN/saved" "$target"
    done
    for target in "$NX_STATE/log/.other" "$NX_STATE/hop-23456" "$SOCKS_CONF" "$NEXUS_DIR/warp/.other"; do
        echo external > "$target"; reject uninstall_all
        nx_owned "$XRAY_BIN"; nx_owned "$SINGBOX_CFG"; [[ ! -s $NX_RUN/actions ]]
        rm -- "$target"
    done
    uninstall_all
    [[ ! -e $NX_STATE && ! -e $NEXUS_DIR ]]
)
echo 'PASS: late component, service, log, hop and shared file conflicts stop uninstall before first removal'
(
    setup_managed_case deletion
    deploy_singbox_node hy2 12345 30000:40000 www.kernel.org
    deploy_singbox_node reality 23456 '' www.kernel.org
    printf '%s\n' '{"host":"192.0.2.2","port":1080,"scope":"sb-hy2-12345"}' > "$SOCKS_CONF"; nx_record "$SOCKS_CONF"
    eval "$(declare -f nx_remove | sed '1s/nx_remove/remove_real/')"
    nx_remove() { if [[ $1 == "$failure" ]]; then echo injected >> "$NX_RUN/fail"; return 1; fi; remove_real "$@"; }
    ui_service_active() { return 0; }; service_ctl() { echo "$*" >> "$NX_RUN/restarts"; }
    before=$(nx_signature "$SINGBOX_CFG")
    for failure in "$slink" "$SOCKS_CONF" "$certdir/key.pem" "$NX_STATE/hop-12345"; do
        : > "$NX_RUN/fail"; reject nx_delete_node "$slink"
        [[ -s $NX_RUN/fail && $(nx_signature "$SINGBOX_CFG") == "$before" ]]
        nx_verify_node_link "$slink"
        for f in "$SOCKS_CONF" "$certdir"/{key,cert}.pem "$NX_STATE/hop-12345"; do nx_owned "$f"; done
    done
    failure=''
    (
        nx_drop_hop_rule() { return 1; }
        nx_apply_hop_rule() { echo "$*" > "$NX_RUN/replay"; }
        reject nx_delete_node "$slink"
        [[ $(<"$NX_RUN/replay") == '12345 nft 30000 40000' ]]
        nx_verify_node_link "$slink"; nx_owned "$SOCKS_CONF"; nx_owned "$certdir/key.pem"
    )
    nx_delete_node "$slink"
    [[ ! -e $slink && ! -e $certdir && ! -e $SOCKS_CONF && ! -e $NX_STATE/hop-12345 ]]
    nx_verify_node_link "$NEXUS_DIR/links/singbox_reality_23456.txt"
)
echo 'PASS: link, exclusive route, certificate and hop cleanup failures roll back and allow retry'
(
    setup_managed_case restart
    deploy_xray_node vision 12345 www.kernel.org
    deploy_xray_node vision 23456 www.kernel.org
    ui_service_active() { return 0; }; service_ctl() { echo restart >> "$NX_RUN/count"; return 1; }
    reject nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" > "$NX_RUN/out"
    [[ $(wc -l < "$NX_RUN/count") == 2 ]]; grep -q '服务恢复失败' "$NX_RUN/out"
    nx_verify_node_link "$NEXUS_DIR/links/xray_vision_12345.txt"
    [[ $NX_LINK_TOTAL == 2 ]]; compgen -G "$NX_STATE/delete.*/recovery/old_config.json" >/dev/null
    reject uninstall_all; nx_owned "$XRAY_CFG"
)
echo 'PASS: failed rollback restart reports service state and retains recovery data'
(
    setup_managed_case reinstall
    deploy_singbox_node hy2 12345 off www.kernel.org
    echo 'SOCKS_OUT_SCOPE=sb-hy2-12345' > "$SOCKS_CONF"
    reject nx_delete_node "$slink"; nx_owned "$SINGBOX_CFG"; nx_owned "$NX_OPENRC/nexus-singbox"
    rm -- "$SOCKS_CONF"; nx_delete_node "$slink"; [[ ! -d $NEXUS_DIR/sing-box ]]
    make_mock_singbox
    deploy_singbox_node hy2 12345 off www.kernel.org
    nx_verify_node_link "$slink"; nx_owned "$NEXUS_DIR/sing-box/certs" dir
)
echo 'PASS: last-node preflight and immediate same-session redeployment'
for stage in xray geoip.dat geosite.dat sing-box; do (
    setup_managed_case "install-$stage" empty
    if [[ $stage == sing-box ]]; then installer=ensure_singbox_binary; files=(sing-box); else installer=ensure_xray_binary; files=(xray geoip.dat geosite.dat); fi
    run_step() {
        local item
        for item in "${files[@]}"; do printf '#!/usr/bin/env bash\nexit 0\n' > "$work/new/$item"; chmod +x "$work/new/$item"; done
    }
    eval "$(declare -f nx_record | sed '1s/nx_record/record_real/')"
    nx_record() { if [[ $1 == "$NEXUS_BIN/$stage" && $inject == 1 ]]; then inject=0; return 1; fi; record_real "$@"; }
    inject=1; reject "$installer"; [[ $inject == 0 ]]
    for item in "${files[@]}"; do [[ ! -e $NEXUS_BIN/$item && ! -e $(nx_receipt "$NEXUS_BIN/$item") ]]; done
    for item in "${files[@]}"; do echo old > "$NEXUS_BIN/$item"; nx_record "$NEXUS_BIN/$item"; done
    inject=1; reject "$installer"; [[ $inject == 0 ]]
    for item in "${files[@]}"; do nx_owned "$NEXUS_BIN/$item"; [[ $(<"$NEXUS_BIN/$item") == old ]]; done
    "$installer"; for item in "${files[@]}"; do nx_owned "$NEXUS_BIN/$item"; [[ -x $NEXUS_BIN/$item ]]; done
); done
echo 'PASS: first install and replacement receipt failure at each stage, then successful retry'
(
    setup_managed_case cli
    eval "$(awk '/^handle_cli_args\(\)/,/^}/' "$repo/nexus.sh")"
    install_base_deps() { :; }; deploy_singbox_node() { printf '%s|%s' "$1" "$3"; }
    for arg in '' off 30000:40000; do
        opts=(); if [[ -n $arg ]]; then opts=(--hop "$arg"); fi
        [[ $(handle_cli_args add hy2 "${opts[@]}") == "hy2|$arg" ]]
        [[ $(handle_cli_args add singbox hy2 "${opts[@]}") == "hy2|$arg" ]]
    done
)
echo 'PASS: both Hy2 CLI forms agree on defaults and explicit options'
