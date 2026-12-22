#!/usr/bin/env bash
# CLI and menu regression tests using real prompts with offline business fixtures.
set -eEuo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$repo/tests/r72_fixtures.bash"
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
trap 'echo "UX test failure at line $LINENO" >&2' ERR
reject() { if "$@"; then echo "Unexpected success: $1" >&2; exit 1; fi; }
eval "$(awk '/^(handle_cli_args|manage_nodes_menu|manage_core_nodes|node_export|show_all_links|main_tui)\(\)/,/^}/' "$repo/nexus.sh")"
init_ux() {
    setup_managed_case "$1"
    eval "$(awk '/^nx_confirm\(\)/,/^}/' "$repo/lib/cleanup.sh")"
    install_base_deps() { :; }
    sleep() { :; }
}
(
    init_ux overwrite
    handle_cli_args add xray vision --port 12345 --sni www.kernel.org
    old=$(nx_signature "$XRAY_CFG")
    reject handle_cli_args add xray xhttp --port 12345 --sni www.kernel.org > "$root/cli"
    grep -q -- '--replace' "$root/cli"
    NON_INTERACTIVE=false
    reject deploy_xray_node xhttp '' www.kernel.org <<< $'12345\nn' > "$root/cancel"
    grep -q 'xray-vision-12345' "$root/cancel"; [[ $(nx_signature "$XRAY_CFG") == "$old" ]]
    ( nx_confirm() { ( NON_INTERACTIVE=true; deploy_xray_node vision 22345 www.kernel.org ); }
      reject deploy_xray_node xhttp '' www.kernel.org <<< $'12345\n' )
    nx_verify_node_link "$NEXUS_DIR/links/xray_vision_12345.txt"
    handle_cli_args add xray xhttp --port 12345 --replace --sni www.kernel.org
    nx_verify_node_link "$NEXUS_DIR/links/xray_xhttp_12345.txt"
)
echo 'PASS: explicit CLI replacement, declined manual overwrite and concurrent change'
(
    init_ux narrow
    source "$repo/lib/update.sh"
    export LC_ALL=C.UTF-8 COLUMNS=32
    PU_STATUS='发现新版（缓存）'; PU_AVAILABLE=1
    jq -n '{inbounds:[range(1;124) | {port:.}]}' > "$XRAY_CFG"; nx_record "$XRAY_CFG"
    ( main_tui <<< 0 ) > "$root/narrow.log"
    grep -q '123 个' "$root/narrow.log"
    (( $(wc -L < "$root/narrow.log") <= 32 ))
)
echo 'PASS: 32-column main menu with a cached release and three-digit node count'
(
    init_ux inventory
    deploy_xray_node vision 12345 www.kernel.org
    nx_save_link xray xhttp 22222 stale-demo
    show_all_links > "$root/links"
    grep -q '已隐藏 1 条失效链接' "$root/links"; ! grep -q stale-demo "$root/links" || exit 1
    nx_remove "$NEXUS_DIR/links/xray_vision_12345.txt"
    manage_nodes_menu <<< $'1\nc\n1\ny\n0\n0' > "$root/menu"
    grep -q '分享链接缺失' "$root/menu"; grep -q 'vision_12345' "$root/menu"
    [[ ! -e $NEXUS_DIR/links/xray_xhttp_22222.txt ]]; nx_owned "$XRAY_CFG"
    _commit_socks_outbound() { echo "$5" > "$NX_RUN/selected"; }
    configure_socks_outbound 192.0.2.2:1080 '' <<< 01 >/dev/null
    [[ $(<"$NX_RUN/selected") == xray-vision-12345 ]]
    nx_save_link xray vision 12345 current
    reject nx_delete_node "$NEXUS_DIR/links/xray_vision_12345.txt" '' c
    nx_verify_node_link "$NEXUS_DIR/links/xray_vision_12345.txt"
)
echo 'PASS: stale link cleanup, missing link status and shared node numbering'
(
    init_ux numbers
    [[ $(ui_menu_index 08 10) == 7 && $(ui_menu_index 010 10) == 9 ]]
    reject ui_menu_index 000 10; reject ui_menu_index 99999999999999999999 10
    jq -n '{inbounds:[range(1;11) | {port:.,tag:("xray-vision-" + tostring)}]}' > "$XRAY_CFG"; nx_record "$XRAY_CFG"
    for i in {1..10}; do nx_save_link xray vision "$i" demo; done
    nx_delete_node() { echo "${1##*/}" > "$NX_RUN/pick"; return 1; }
    manage_nodes_menu <<< $'1\nd\ninvalid\n010\n\n0\n0' > "$root/pick"
    [[ $(<"$NX_RUN/pick") == xray_vision_10.txt ]]; grep -q '按回车返回' "$root/pick"
    _commit_socks_outbound() { echo "$5" > "$NX_RUN/pick"; }
    configure_socks_outbound 192.0.2.2:1080 '' <<< 08 >/dev/null
    [[ $(<"$NX_RUN/pick") == xray-vision-8 ]]
)
echo 'PASS: decimal padded indexes, input retry and failure pause'
(
    init_ux hy2
    NON_INTERACTIVE=false
    deploy_singbox_node hy2 12345 '' www.kernel.org <<< $'\n'
    deploy_singbox_node hy2 23456 '' www.kernel.org <<< $'\n' > "$root/second"
    grep -q '本次默认关闭' "$root/second"; [[ ! -e $NX_STATE/hop-23456 ]]
    deploy_singbox_node hy2 24444 '' www.kernel.org <<< $'\n30000:40000\n41000:42000' > "$root/third"
    [[ $(<"$NX_STATE/hop-24444") == 'nft 41000 42000' ]]
    reject deploy_singbox_node hy2 12345 '' www.kernel.org <<< n
    reject handle_cli_args add hy2 --port 12345 --sni www.kernel.org
    handle_cli_args add hy2 --port 12345 --replace --sni www.kernel.org
    [[ $(<"$NX_STATE/hop-12345") == 'nft 30000 40000' ]]; grep -q mport "$slink"
    handle_cli_args add singbox hy2 --port 12345 --replace --hop off --sni www.kernel.org
    [[ ! -e $NX_STATE/hop-12345 ]]
)
echo 'PASS: consecutive Hy2 defaults, overlap retry, retention and explicit off'
(
    init_ux retry
    deploy_singbox_node hy2 12345 30000:40000 www.kernel.org
    nx_drop_hop_rule() { if [[ ! -e $NX_RUN/failed ]]; then touch "$NX_RUN/failed"; return 1; fi; }
    manage_nodes_menu <<< $'2\nd\n1\ny\n\nd\n1\ny\n0\n0' > "$root/retry.log"
    grep -q '清理端口跳跃失败' "$root/retry.log"; grep -q '按回车返回' "$root/retry.log"
    [[ ! -e $slink && ! -e $SINGBOX_CFG && ! -e $NX_OPENRC/nexus-singbox ]]
    mkdir -m 700 "$NX_STATE/.panel-$NX_ID"; touch "$NX_STATE/.panel-$NX_ID/check.leftover"
    reject uninstall_all > "$root/preflight"; grep -q 'check.leftover' "$root/preflight"
    nx_owned "$XRAY_BIN"
)
echo 'PASS: failed last-node cleanup retries via d, preflight names blocking file'
(
    init_ux groups
    deploy_xray_node vision 12345 www.kernel.org >/dev/null
    deploy_singbox_node hy2 23456 '' www.kernel.org >/dev/null
    nx_save_link xray vision 12345 'vless://demo-xray'
    nx_save_link singbox hy2 23456 'hysteria2://demo-singbox'
    nx_save_link singbox hy2 34567 stale-singbox
    manage_nodes_menu <<< 0 > "$root/groups.log"
    for label in Xray-core sing-box tsubasa; do grep -q "$label" "$root/groups.log"; done
    if grep -Eq '12345|23456|demo-|失效链接|删除指定' "$root/groups.log"; then exit 1; fi
    manage_nodes_menu <<< $'1\n0\n0' > "$root/only-xray"
    grep -q vision_12345 "$root/only-xray"
    if grep -Eq '23456|demo-|失效链接' "$root/only-xray"; then exit 1; fi
    manage_nodes_menu <<< $'2\n1\n1\n\n0\n0' > "$root/only-singbox"
    grep -Fxq 'hysteria2://demo-singbox' "$root/only-singbox"
    grep -q '手动选中' "$root/only-singbox"
    if grep -Eq '12345|demo-xray|stale-singbox|]52;' "$root/only-singbox"; then exit 1; fi
    qrencode() { cat > "$NX_RUN/payload"; echo QRTEST; }
    manage_nodes_menu <<< $'1\n2\n\n0\n0' > "$root/xqr"
    printf '%s' 'vless://demo-xray' | cmp - "$NX_RUN/payload"
    manage_nodes_menu <<< $'2\n2\n\n0\n0' > "$root/sqr"
    printf '%s' 'hysteria2://demo-singbox' | cmp - "$NX_RUN/payload"
    if grep -q 'demo-' "$root/xqr" "$root/sqr"; then exit 1; fi
    nx_node_inventory xray
    reject node_export singbox "${NX_LINKS[0]}" "${NX_SIGS[0]}" '' > "$root/wrong"
    reject node_export xray "${NX_LINKS[0]}" 'old' '' >> "$root/wrong"
    if grep -q 'demo-' "$root/wrong"; then exit 1; fi
    nx_delete_node() { printf '%s %s\n' "${1##*/}" "$3" >> "$NX_RUN/deleted"; }
    manage_nodes_menu <<< $'2\nd\n1\nc\n1\n0\n1\nd\n1\n0\n0' >/dev/null
    printf '%s\n' 'singbox_hy2_23456.txt d' 'singbox_hy2_34567.txt c' 'xray_vision_12345.txt d' | cmp - "$NX_RUN/deleted"
)
echo 'PASS: core isolation, text, QR bytes, stale cleanup and scoped deletion'
