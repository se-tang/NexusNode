#!/usr/bin/env bash
# Offline release, install and rollback tests. No real host paths or services.
set -euo pipefail
if [[ ${1:-} != --source ]]; then bash "$0" --source; fi
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir "$root/repo" "$root/public"
openssl genrsa -out "$root/test.pem" 2048 2>/dev/null
pub=$(openssl pkey -in "$root/test.pem" -pubout | openssl base64 -A)
if [[ ${1:-} == --source ]]; then pub=''; fi
commit=0123456789012345678901234567890123456789
cp -r scripts lib core modules install.sh nexus.sh "$root/repo/"
cd "$root/repo"
target=lib/update.sh
sed -i "s|^PANEL_KEY=.*|PANEL_KEY='$pub'|" "$target"
sed -i "s|^NX_STATE=.*|NX_STATE=$root/state|;s|^NX_APP=.*|NX_APP=$root/opt/app|;s|^NX_COMMANDS=.*|NX_COMMANDS=$root/public|" lib/ownership.sh
sed -i "s|^export NEXUS_DIR=.*|export NEXUS_DIR=$root/etc|" lib/env.sh
sed -i 's/^detect_environment$/: # offline test/' nexus.sh
source lib/ui.sh
source lib/ownership.sh
NX_STATE=$root/state NX_APP=$root/opt/app NX_COMMANDS=$root/public
NEXUS_BIN=$NX_STATE/bin NEXUS_LOG=$NX_STATE/log/install.log SCRIPT_DIR=$NX_APP
echo fixture > .version
nx_install_app "$PWD"
nx_register_commands "$NX_APP"
source "$NX_APP/lib/update.sh"

# The two status labels must start in the same cell, even on narrow terminals.
(
    export LC_ALL=C.UTF-8
    ui_service_active() { return 1; }
    NEXUS_DIR=$root/empty
    PU_AVAILABLE=1 PU_STATUS='可更新至 v12.34.56'
    render=ui_header
    for COLUMNS in 32 40 64 80; do
        for PANEL_VERSION in 2.0 1.5.0 12.34.56; do
            "$render" > "$root/layout"
            sed -E 's/\x1b\[[0-9;]*m//g' "$root/layout" > "$root/plain"
            title=$(sed -n '2p' "$root/plain")
            version=$(sed -n '3p' "$root/plain")
            [[ $title == *'○ 暂未运行'* ]]
            [[ $version == *'↑ '* ]]
            grep -Fq '[U]' "$root/plain"
            [[ $(printf %s "${title%%○*}" | wc -L) == "$(printf %s "${version%%↑*}" | wc -L)" ]]
            (( $(wc -L < "$root/plain") <= COLUMNS ))
        done
    done
)

# Stub curl only. Everything after the download, including signature verification, is real.
curl() {
    local output='' url=${!#}
    while (( $# )); do
        if [[ $1 == -o ]]; then output=$2; break; fi
        shift
    done
    echo "$url" >> "$root/requests"
    [[ ${offline:-0} == 0 ]] || return 28
    cp "$root/pub/${url##*/}" "$output"
}
systemctl() { echo unexpected >> "$root/events"; return 1; }
rc-service() { echo unexpected >> "$root/events"; return 1; }
release() {
    bash scripts/release.sh "$root/pub" "$1" "$commit" '改进面板显示' < "$root/test.pem"
    if [[ -z $PANEL_KEY ]]; then
        tar -czf "$root/pub/main" --transform='s,^,NexusNode-main/,' "${PU_FILES[@]}"
    fi
}
pu_init
pu_owned
pu_ask <<< '' >/dev/null
[[ $(<"$PU_DIR/mode") == off ]]
release 11
pu_menu <<< $'3\n0' >/dev/null
[[ $PU_STATUS == 已是最新 && -z $PU_PID ]]
pu_init
[[ $PU_AUTO == on && $(stat -c %a "$PU_DIR") == 700 ]]
pu_mode off
cp "$root/pub/version" "$root/old-version"
pu_check normal
pu_finish
[[ $PU_STATUS == 已是最新 ]]
pu_check normal
[[ -z $PU_PID && $(wc -l < "$root/requests") == 1 ]]
# Entering U refreshes a valid cache once. Redrawing after a toggle does not.
touch -d '5 hours ago' "$PU_DIR/stable"
old_time=$(stat -c %Y "$PU_DIR/stable")
pu_menu <<< $'3\n3\n0' >/dev/null
[[ $(wc -l < "$root/requests") == 2 && $PU_AUTO == off ]]
[[ $(stat -c %Y "$PU_DIR/stable") -gt $old_time && $PU_WHEN == "$(date -r "$PU_DIR/stable" '+%m-%d %H:%M')" ]]
pu_check normal
[[ -z $PU_PID && $(wc -l < "$root/requests") == 2 ]]
pu_menu <<< $'1\n0' >/dev/null
[[ $(wc -l < "$root/requests") == 4 ]]
# A failed check must not renew the previous six-hour window.
touch -d '5 hours ago' "$PU_DIR/stable"
old_time=$(stat -c %Y "$PU_DIR/stable")
offline=1
pu_menu <<< 0 >/dev/null
[[ $PU_STATUS == 检查失败 && $(stat -c %Y "$PU_DIR/stable") == "$old_time" ]]
touch -d '7 hours ago' "$PU_DIR/stable"
pu_check normal
pu_finish
[[ $PU_STATUS == 检查失败 && $PU_AVAILABLE == 0 ]]
offline=0
printf '\n# changed\n' >> "$target"

release 12
sed -i 's/stable/beta/' "$root/pub/version"
pu_check force
pu_finish
[[ $PU_STATUS == 校验失败 && $PU_AVAILABLE == 0 ]]
release 12
# The old cache is still valid, but entering the menu must find r12.
touch "$PU_DIR/stable"
pu_check normal
[[ $PU_NEXT == 11 && -z $PU_PID ]]
pu_menu <<< 0 > "$root/fresh"
grep -q '立即更新' "$root/fresh"
[[ $PU_NEXT == 12 && $PU_AVAILABLE == 1 && $PU_STATUS == 有新修订* ]]
# A transient outage keeps the verified update, with no extension of its TTL.
offline=1
old_time=$(stat -c %Y "$PU_DIR/stable")
pu_menu <<< 0 > "$root/offline-update"
[[ $PU_CACHED_RESULT == 1 && $PU_AVAILABLE == 1 && $PU_NEXT == 12 ]]
[[ $(stat -c %Y "$PU_DIR/stable") == "$old_time" ]]
grep -q '本次刷新失败' "$root/offline-update"; grep -q '立即更新' "$root/offline-update"
( pu_apply() { touch "$root/unexpected-auto"; return 1; }; pu_install auto )
[[ ! -e $root/unexpected-auto ]]
touch -d '7 hours ago' "$PU_DIR/stable"
pu_menu <<< 0 > "$root/expired"
[[ $PU_AVAILABLE == 0 && $PU_CACHED_RESULT == 0 && $PU_STATUS == 检查失败 ]]
offline=0
pu_menu <<< 0 >/dev/null
[[ $PU_AVAILABLE == 1 && $PU_CACHED_RESULT == 0 ]]
if [[ -z $pub ]]; then
    [[ -z $PU_NOTE && $PU_HASH =~ ^0{64}$ ]]
    # A different release with the same all-zero bundle hash cannot be installed.
    sed -i 's/ 12 / 13 /' "$PU_DIR/stable"
    if pu_apply manual; then exit 1; fi
    cp "$root/pub/version" "$PU_DIR/stable"
else
    # A signed client must never switch to unsigned source on verification failure.
    sed -i '3cunsigned' "$root/pub/version"
    pu_check force
    pu_finish
    [[ $PU_STATUS == 校验失败 && $PU_AVAILABLE == 0 ]]
    release 12
    pu_check normal
fi
cp "$root/pub/version" "$root/current"
cp "$root/old-version" "$root/pub/version"
pu_check force
pu_finish
[[ $PU_STATUS == 发布版本过旧 && $PU_AVAILABLE == 0 ]]
cp "$root/current" "$root/pub/version"
pu_check normal
pu_menu <<< $'0' >/dev/null
pu_owned
if pu_apply auto; then exit 1; fi
cp "$PU_EXE" "$root/original"
echo '# local edit' >> "$PU_EXE"
pu_check force
[[ $PU_STATUS == 本地已修改 && $PU_AVAILABLE == 0 ]]
cat "$root/original" > "$PU_EXE"
pu_check normal
pu_owned
if [[ -z $pub ]]; then
    # A valid script with different content must be rejected before its probe.
    echo '# not released yet' >> "$target"
    tar -czf "$root/pub/main" --transform='s,^,NexusNode-main/,' "${PU_FILES[@]}"
    sed -i '$d' "$target"
    rc=0
    pu_apply manual || rc=$?
    [[ $rc == 5 ]]
else
    echo bad >> "$root/pub/$commit.tar.gz"
    if pu_apply manual; then exit 1; fi
fi
pu_owned
release 12
# Simulate a failure only at the post-install probe, after replacing every file.
(
    pu_probe() { [[ $1 != "$PU_EXE" ]]; }
    rc=0
    pu_apply manual || rc=$?
    [[ $rc == 2 ]]
)
pu_owned
cmp "$root/original" "$PU_EXE"
# Exercise the real shortcut and exec path in a pseudo-terminal, including a
# keystroke arriving while the background check is still running.
mkdir "$root/mock"
export root PATH="$root/mock:$PATH" TERM=dumb NO_COLOR=1
{ echo '#!/bin/bash'; declare -f curl; echo 'sleep 0.2; curl "$@"'; } > "$root/mock/curl"
for svc in rc-service systemctl; do
    printf '%s\n' '#!/bin/bash' '[[ $1 == is-active || $2 == status ]] || echo "$*" >> "$root/events"' 'exit 1' > "$root/mock/$svc"
done
chmod 755 "$root/mock/"*
shortcut="$root/public/nx"
touch -d '7 hours ago' "$PU_DIR/stable"
before=$(wc -l < "$root/requests")
script -qec "bash '$shortcut'" /dev/null <<< $'u\n0\n0' > "$root/menu"
grep -q '立即更新' "$root/menu"
[[ $(wc -l < "$root/requests") == $((before + 1)) ]]
# One numeric choice installs and reopens the new panel, without a y/N prompt.
script -qec "bash '$shortcut'" /dev/null <<< $'U\n2\n0' > "$root/manual"
grep -q '更新完成' "$root/manual"
[[ $(bash "$PU_EXE" --panel-probe) == "$PU_PROJECT $PANEL_VERSION 12 $pub" ]]
PANEL_REV=12
pu_owned
pu_check normal
[[ $PU_STATUS == 已是最新 && $PU_AVAILABLE == 0 ]]
pu_menu <<< $'3\n0' >/dev/null
[[ $PU_AUTO == on ]]
release 13
pu_check force
pu_finish
[[ $PU_NEXT == 13 && $PU_AVAILABLE == 1 ]]
script -qec "bash '$shortcut'" /dev/null <<< $'U\n0\n0' > "$root/screen"
[[ $(grep -c '正在验证并更新面板' "$root/screen") == 1 ]]
grep -q '更新完成' "$root/screen"
grep -q '关闭自动更新' "$root/screen"
PANEL_REV=13
pu_owned
pu_check normal
[[ $PU_STATUS == 已是最新 && $PU_AVAILABLE == 0 && ! -f $root/events ]]
[[ $(bash "$PU_EXE" --panel-probe) == "$PU_PROJECT $PANEL_VERSION 13 $pub" ]]
[[ $(<"$PU_DIR/mode") == on ]]
if [[ -z $pub ]]; then
    # First signed release: require a real signature under the key in main.
    pub=$(openssl pkey -in "$root/test.pem" -pubout | openssl base64 -A)
    sed -i "s|^PANEL_KEY=.*|PANEL_KEY='$pub'|" "$target"
    release 14
    cp "$root/pub/version" "$root/signed"
    sed -i '2cchanged' "$root/pub/version"
    pu_check force
    pu_finish
    [[ $PU_AVAILABLE == 1 && -z $PU_NOTE ]]
    if pu_apply manual; then exit 1; fi
    pu_owned
    cp "$root/signed" "$root/pub/version"
    pu_check force
    pu_finish
    pu_apply manual
    [[ $(bash "$PU_EXE" --panel-probe) == "$PU_PROJECT $PANEL_VERSION 14 $pub" ]]
fi
echo "$PU_PROJECT ${1:-signed} update tests passed"
