#!/usr/bin/env bash
# Offline tests only. No root, real service manager, network or host paths.
set -euo pipefail
cd "$(dirname "$0")/.."
for f in *.sh lib/*.sh core/*.sh modules/*.sh tests/*.sh; do bash -n "$f"; done
source lib/ui.sh
source lib/ownership.sh
source lib/env.sh
source lib/cleanup.sh
source modules/tune.sh
root=$(mktemp -d)
child=''
finish() {
    if [[ -n $child && $(readlink "/proc/$child/exe") == "$root/public/xray" ]]; then
        builtin kill -TERM "$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
    fi
    rm -rf -- "$root"
}
trap finish EXIT
NEXUS_USER=$(id -un)
NX_STATE=$root/state; NX_APP=$root/opt/managed; NX_COMMANDS=$root/public
NEXUS_BIN=$NX_STATE/bin; NEXUS_LOG=$NX_STATE/log/install.log
NX_SYSTEMD=$root/systemd; NX_OPENRC=$root/init; NX_RUN=$root/run
NX_SYSCTL=$root/shared.conf; NEXUS_DIR=$root/etc
mkdir "$NX_SYSTEMD" "$NX_OPENRC" "$NX_RUN" "$NX_COMMANDS" "$root/stage"
cp -r lib core modules install.sh nexus.sh "$root/stage/"
echo fixture > "$root/stage/.version"
ensure_nexus_user(){ :; }
run_step(){ :; }
kill(){ echo 'Unexpected signal' >&2; exit 1; }
rc-service(){ if [[ $2 == status ]]; then return 3; fi; echo 'Unexpected OpenRC action' >&2; exit 1; }
systemctl(){
    case $1 in
        show) case $4 in
            LoadState) echo not-found;; FragmentPath) echo "$NX_SYSTEMD/$2";;
            DropInPaths) echo "${override:-}";; NeedDaemonReload) echo no;; MainPID) echo "${mainpid:-0}";; *) exit 1;; esac ;;
        stop|disable) [[ $2 == nexus-xray.service || $2 == nexus-singbox.service ]] || exit 1
            echo "$*" >> "$root/actions"; [[ ${fail_stop:-no} == no ]] ;;
        daemon-reload) : ;;
        *) exit 1 ;;
    esac
}
reject(){ if "$@"; then echo "Expected refusal: $*" >&2; exit 1; fi; }
owned(){ echo "${2:-demo}" > "$1"; nx_record "$1"; }
touch "$NX_COMMANDS"/{xray,sing-box,wireproxy,wgcf,nx} "$NX_SYSTEMD"/{xray,sing-box,nexus-other}.service
# Exercise a real, unrelated xray-named process without any network services.
install -m 755 "$BASH" "$NX_COMMANDS/xray"
mkfifo "$root/wait"
"$NX_COMMANDS/xray" --noprofile --norc -c 'read -rt 60 _' <> "$root/wait" &
child=$!
sleep 0.05
[[ $(<"/proc/$child/comm") == xray ]]
reject uninstall_all
[[ ! -e $NX_STATE ]]
nx_install_app "$root/stage"
nx_prepare_dirs
[[ ! -e $NEXUS_DIR/backup ]]
# Simulate an old installation so uninstall must also trim its empty directory.
nx_directory "$NEXUS_DIR/backup"
nx_register_commands "$NX_APP"
[[ -L $NX_COMMANDS/nexus && ! -L $NX_COMMANDS/nx ]]
# Replacing either shortcut must leave both the replacement and the app intact.
mv "$NX_COMMANDS/nexus" "$root/old-command"
ln -s "$NX_COMMANDS/xray" "$NX_COMMANDS/nexus"
reject uninstall_all
[[ $(readlink "$NX_COMMANDS/nexus") == "$NX_COMMANDS/xray" && -f $NX_APP/nexus.sh ]]
unlink "$NX_COMMANDS/nexus"
mv "$root/old-command" "$NX_COMMANDS/nexus"
mkdir -m 700 "$NX_STATE/.panel-$NX_ID"
touch "$NX_STATE/.panel-$NX_ID"/{mode,stable}
id1=$NX_ID
old=$NX_APP/modules/migrate.sh
owned "$old"
echo modified >> "$old"
reject nx_retire_old_module
[[ -f $old ]]
nx_record "$old"
nx_install_app "$root/stage"
[[ ! -e $old && ! -e $(nx_receipt "$old") ]]
[[ $NX_ID == "$id1" ]]
for svc in nexus-xray nexus-singbox; do create_service "$svc" "$(nx_service_cmd "$svc")" demo; done
owned "$NEXUS_BIN/xray"; owned "$NEXUS_BIN/sing-box"
owned "$NEXUS_DIR/xray/config.json" '{"inbounds":[{"port":1234}]}'
owned "$NEXUS_DIR/sing-box/config.json"
nx_save_link xray vision 1234 demo
nx_save_link singbox hy2 2345 demo
link=$NEXUS_DIR/links/xray_vision_1234.txt
nx_delete_node "$link" <<< n
[[ -e $link && ! -e $root/actions ]]
owned "$NEXUS_DIR/xray/config.json" '{}'
reject nx_delete_node "$link" <<< y
[[ -e $link && ! -e $root/actions ]]
unit=$NX_SYSTEMD/nexus-xray.service
cp "$unit" "$root/saved"
echo changed >> "$unit"
reject uninstall_core xray
cat "$root/saved" > "$unit"
override=foreign.conf reject uninstall_core xray
mv "$NEXUS_BIN/xray" "$root/old-binary"
cp "$root/old-binary" "$NEXUS_BIN/xray"
reject uninstall_core xray
mv -f "$root/old-binary" "$NEXUS_BIN/xray"
mainpid=$child reject uninstall_core xray
[[ ! -e $root/actions && -f $NEXUS_BIN/xray ]]
fail_stop=yes reject uninstall_core xray
[[ -f $unit && -f $NEXUS_BIN/xray ]]
uninstall_core xray
[[ ! -e $unit && ! -e $NEXUS_BIN/xray && ! -e $link && -f $NEXUS_BIN/sing-box && -f $NX_SYSTEMD/nexus-singbox.service ]]
# Replacement files, links and unrelated files must survive cleanup.
ln -s "$NX_COMMANDS/xray" "$NEXUS_BIN/xray"
reject uninstall_core xray
[[ -L $NEXUS_BIN/xray && -f $NX_COMMANDS/xray ]]
unlink "$NEXUS_BIN/xray"
mkdir "$NEXUS_DIR/xray"
echo keep > "$NEXUS_DIR/xray/config.json"
reject uninstall_core xray
[[ $(<"$NEXUS_DIR/xray/config.json") == keep ]]
# A shared table and a second installation's table must not be removed.
nft(){
    case "$*" in
        'list tables') printf '%s\n' 'table inet nexus_hop' 'table inet nx_other_2345' "table inet nx_${NX_ID}_2345" ;;
        "delete table inet nx_${NX_ID}_2345") touch "$root/hop-removed" ;;
        *) exit 1 ;;
    esac
}
owned "$NX_STATE/hop-2345" 'nft 30000 40000'
uninstall_core singbox
[[ -e $root/hop-removed ]]
INIT_SYSTEM=openrc
mkdir "$NX_RUN/openrc"
create_service nexus-warp "$(nx_service_cmd nexus-warp)" demo
pidfile=$NX_RUN/nexus-warp-$NX_ID.pid
echo "$child" > "$pidfile"
reject nx_remove_component warp
[[ -f $pidfile && -f $NX_OPENRC/nexus-warp ]]
unlink "$pidfile"
unlink "$NEXUS_DIR/xray/config.json"; rmdir "$NEXUS_DIR/xray"
uninstall_all
[[ ! -e $NX_STATE && ! -e $NX_APP && ! -L $NX_COMMANDS/nexus && ! -e $NEXUS_DIR ]]
for f in "$NX_COMMANDS"/{xray,sing-box,wireproxy,wgcf,nx} "$NX_SYSTEMD"/{xray,sing-box,nexus-other}.service; do [[ -f $f ]]; done
[[ $(readlink "/proc/$child/exe") == "$NX_COMMANDS/xray" ]]
builtin kill -0 "$child"
echo 'Ownership checks passed. Unrelated xray process is still running.'
