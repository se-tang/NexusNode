#!/usr/bin/env bash
# All writes are to fixtures. No real network, kernel changes or services.
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/ui.sh
source lib/ownership.sh
source lib/cleanup.sh
source modules/tune.sh
source modules/doctor.sh
source <(sed -n '/^print_cli_help() {/,/^}/p; /^tui_ops_menu() {/,/^}/p' nexus.sh)
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
NX_STATE=$root/state NEXUS_BIN=$root/state/bin NEXUS_LOG=$root/state/log/install.log
NX_SYSCTL=$root/99-nexusnode.conf NEXUS_DIR=$root/nodes
conf=$root/99-nexusnode-tuning.conf
mkdir "$NEXUS_DIR" "$root/mock"
nx_init
# Never consult host /proc/sys when a fixture key is absent.
nx_tune_proc_path() { printf '%s/mock/%s' "$root" "$1"; }
nx_tune_writable() { [[ -f $root/mock/$1 && $1 != "${readonly_key:-none}" ]]; }
sysctl() {
    case $1 in
        -n) [[ $2 != "${unreadable_key:-none}" ]] && cat "$root/mock/$2" ;;
        -w) echo "$2" >> "$root/writes"; local key=${2%%=*}; [[ $key != "${fail_key:-none}" ]] || return 1
            printf '%s\n' "${2#*=}" > "$root/mock/$key" ;;
        *) exit 99 ;;
    esac
}
modprobe() { return 1; }
ip() { echo 'default via 192.0.2.1 dev eth0'; }
tc() { printf 'qdisc mq 0: root\nqdisc fq_codel 0: parent :1\n'; }
nx_tune_memory() { echo "${mem_mb:-1024}"; }
service_ctl() { exit 95; }
reject() { if "$@"; then echo "unexpected success: $*"; exit 1; fi; }
reset_values() {
    local i values=(cubic fq_codel '4096 131072 6291456' '4096 16384 4194304' 212992 33554432)
    for i in "${!values[@]}"; do echo "${values[i]}" > "$root/mock/${nx_tune_keys[i]}"; done
    echo 'reno cubic bbr' > "$root/mock/net.ipv4.tcp_available_congestion_control"
}
reset_values
cp -r "$root/mock" "$root/base"
run_doctor false > "$root/diagnostic"
grep -q 'mq/fq_codel' "$root/diagnostic"
print_cli_help > "$root/help"
tui_ops_menu <<< 0 > "$root/ops"
! grep -Ei 'migrate|迁移|SSH|backup|备份' "$root/ops" "$root/help" || exit 1
grep -Eq '\[5\].*网络性能调优' "$root/ops"
grep -Eq '\[6\].*设置 SOCKS5 出口' "$root/ops"
grep -Eq '\[7\].*清除 SOCKS5 出口' "$root/ops"
! grep -Fq '[8]' "$root/ops" || exit 1
[[ ! -e modules/migrate.sh ]]
for f in "${nx_app_files[@]}"; do [[ -f $f ]]; done
(
    ui_pause() { :; }
    nx_tune() { action=tune; }
    install_base_deps() { :; }
    configure_socks_outbound() { action=set; }
    disable_socks_outbound() { action=clear; }
    action=none
    tui_ops_menu <<< 5
    [[ $action == tune ]]
    tui_ops_menu <<< 6
    [[ $action == set ]]
    action=none
    tui_ops_menu <<< $'7\n'
    [[ $action == none ]]
    tui_ops_menu <<< $'7\ny'
    [[ $action == clear ]]
) > /dev/null
nx_tune_change mild <<< ''
mem_mb=128 reject nx_tune_change fast <<< y
fail_key=net.core.default_qdisc reject nx_tune_change mild <<< y
[[ ! -e $conf ]]
diff -ru "$root/base" "$root/mock"
nx_tune_change mild <<< y
nx_owned "$conf"
[[ $(nx_tune_get net.ipv4.tcp_rmem) == '4096 131072 16777216' ]]
nx_tune_change fast <<< y
[[ $(nx_tune_get net.ipv4.tcp_wmem) == '4096 16384 33554432' ]]
nx_tune_change udp <<< y
[[ $(nx_tune_get net.core.wmem_max) == 33554432 ]]
nx_tune_change fq_pie <<< y
[[ $(nx_tune_get net.core.default_qdisc) == fq_pie ]]
nx_tune_change restore <<< y
diff -ru "$root/base" "$root/mock"
[[ ! -e $conf && ! -e $(nx_receipt "$conf") ]]
# Restricted Alpine guest: BBR already active, no core queue or socket limits.
(
    mem_mb=488
    tc() { echo 'qdisc noqueue 0: root refcnt 2'; }
    rm "$root/mock/net.core."{default_qdisc,rmem_max,wmem_max}
    echo bbr > "$root/mock/net.ipv4.tcp_congestion_control"
    echo '4096 131072 33554432' > "$root/mock/net.ipv4.tcp_rmem"
    echo '4096 16384 33554432' > "$root/mock/net.ipv4.tcp_wmem"
    : > "$root/writes"
    COLUMNS=40 nx_tune_menu > "$root/guest"
    grep -q 'noqueue  eth0' "$root/guest"
    grep -q '32 / 32 MiB' "$root/guest"
    grep -q '默认队列.*不可用' "$root/guest"
    grep -q '收发上限.*不可用' "$root/guest"
    ! grep -Eq 'BBR \+ FQ|\? / \?' "$root/guest" || exit 1
    nx_tune_change bbr <<< y > "$root/bbr"
    grep -q 'BBR 已开启' "$root/bbr"
    nx_tune_change mild <<< y
    nx_tune_change fast <<< y
    reject nx_tune_change udp <<< y
    reject nx_tune_change fq_pie <<< y
    nx_tune <<< $'5\n\n0' > "$root/options"
    ! grep -q 'FQ_CODEL' "$root/options" || exit 1
    [[ ! -s $root/writes && ! -e $conf ]]

    # BBR and TCP still work without the optional sysctls. Restore only our keys.
    reset_values
    rm "$root/mock/net.core."{default_qdisc,rmem_max,wmem_max}
    nx_tune_change mild <<< y
    nx_owned "$conf"
    [[ $(nx_tune_get net.ipv4.tcp_congestion_control) == bbr ]]
    [[ $(nx_tune_get net.ipv4.tcp_rmem) == '4096 131072 8388608' ]]
    ! grep -q 'net.core' "$conf" || exit 1
    nx_tune_change restore <<< y
    [[ ! -e $conf && $(nx_tune_get net.ipv4.tcp_congestion_control) == cubic ]]
    ! grep -q 'net.core' "$root/writes" || exit 1
    reset_values
    unreadable_key=net.core.default_qdisc
    [[ $(nx_tune_get net.core.default_qdisc) == fq_codel ]]
    readonly_key=net.core.default_qdisc
    nx_tune_change bbr <<< y
    ! grep -q 'net.core' "$conf" || exit 1
    nx_tune_cleanup
    readonly_key=net.core.wmem_max
    reject nx_tune_change udp <<< y
    [[ ! -e $conf ]]
    unset readonly_key unreadable_key
    rm "$root/mock/net.core.wmem_max"
    : > "$root/writes"
    reject nx_tune_change udp <<< y
    [[ ! -s $root/writes && ! -e $conf ]]
    reset_values

    # An inaccessible key already in our snapshot must not be forgotten.
    nx_tune_change bbr <<< y
    mv "$root/mock/net.core.default_qdisc" "$root/hidden"
    : > "$root/writes"
    reject nx_tune_change mild <<< y
    reject nx_tune_change restore <<< y
    nx_owned "$conf"
    [[ ! -s $root/writes ]]
    mv "$root/hidden" "$root/mock/net.core.default_qdisc"
    nx_tune_cleanup
)
diff -ru "$root/base" "$root/mock"
nx_tune_change bbr <<< y
echo cake > "$root/mock/net.core.default_qdisc"
reject nx_tune_change mild <<< y
nx_tune_cleanup
[[ $(nx_tune_get net.core.default_qdisc) == cake && $(nx_tune_get net.ipv4.tcp_congestion_control) == cubic ]]
echo keep > "$conf"
reject nx_tune_change mild <<< y
[[ $(<"$conf") == keep ]]
echo 'Tuning and toolbox tests passed.'
