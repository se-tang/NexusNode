#!/usr/bin/env bash
# Stable panel releases. Local preferences and manifests are data, never shell code.
PANEL_VERSION=2.0
PANEL_REV=0
PANEL_KEY=''
PU_PROJECT=NexusNode
PU_URL="https://raw.githubusercontent.com/se-tang/$PU_PROJECT/panel-stable"
PU_STATUS=未检查 PU_AUTO=off PU_PID='' PU_WHEN=尚未检查 PU_NEW='' PU_NOTE='' PU_NEXT=0
PU_DIR='' PU_CACHED_RESULT=0 PU_AVAILABLE=0 PU_ACTIVE=0 PU_COLOR='' PU_ID=''

# A private, installation-specific directory keeps cache and preferences out of backups.
pu_init() {
    pu_identify || return 1
    PU_DIR="$PU_ROOT/.panel-$PU_ID"
    if [[ ! -e $PU_DIR && ! -L $PU_DIR ]]; then mkdir -m 700 "$PU_DIR" || return 1; fi
    [[ -d $PU_DIR && -O $PU_DIR && ! -L $PU_DIR && $(stat -c %a "$PU_DIR") == 700 &&
       $(readlink -f "$PU_DIR") == "$PU_DIR" ]] || return 1
    local f
    for f in "$PU_DIR"/{mode,stable}; do
        [[ ! -L $f && ( ! -e $f || ( -f $f && -O $f ) ) ]] || return 1
    done
    PU_ACTIVE=1
    PU_AUTO=off
    if [[ -f $PU_DIR/mode && $(<"$PU_DIR/mode") == on ]]; then PU_AUTO=on; fi
}

pu_mode() {
    local tmp
    [[ $PU_ACTIVE == 1 && ( $1 == on || $1 == off ) ]] || return 1
    tmp=$(mktemp "$PU_DIR/pref.XXXXXX") || return 1
    if printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$PU_DIR/mode"; then PU_AUTO=$1
    else rm -f "$tmp"; return 1; fi
}

pu_ask() {
    local answer
    pu_title
    printf '  首次使用 · 面板更新偏好\n\n  主面板缓存 6 小时，按 U 即时检查。\n  仅更新管理脚本，不重启节点。\n\n  开启自动更新？[y/N]  '
    read -r answer || exit 0
    case $answer in y|Y|yes|YES) pu_mode on ;; *) pu_mode off ;; esac
}

# The signature covers the exact header and one UTF-8 changelog line, including LF.
pu_verify() {
    local file=$1 header project channel extra signature
    local -a lines
    [[ -f $file && ! -L $file && $(stat -c %s "$file") -le 8192 ]] || return 1
    mapfile -t lines < "$file" || return 1
    [[ ${#lines[@]} == 3 ]] || return 1
    header=${lines[0]} signature=${lines[2]}
    # Only a pinned key authorizes a release archive or remote changelog.
    # Otherwise the source must independently match the official main branch.
    if [[ -n $PANEL_KEY ]]; then
        [[ $signature =~ ^[A-Za-z0-9+/]+=*$ && ! ${lines[1]} =~ [[:cntrl:]] ]] || return 1
        openssl dgst -sha256 -verify <(printf '%s' "$PANEL_KEY" | openssl base64 -d -A) \
            -signature <(printf '%s' "$signature" | openssl base64 -d -A) \
            < <(printf '%s\n' "$header" "${lines[1]}") >/dev/null 2>&1 || return 1
    fi
    read -r project channel PU_NEW PU_NEXT PU_COMMIT PU_HASH PU_SOURCE extra <<< "$header"
    [[ $project == "$PU_PROJECT" && $channel == stable && -z $extra &&
       $PU_NEW =~ ^[0-9]{1,4}(\.[0-9]{1,4}){1,2}$ && $PU_NEXT =~ ^[1-9][0-9]{0,11}$ &&
       $PU_COMMIT =~ ^[0-9a-f]{40}$ && $PU_HASH =~ ^[0-9a-f]{64}$ && $PU_SOURCE =~ ^[0-9a-f]{64}$ ]] || return 1
    if [[ -z $PANEL_KEY ]]; then
        if [[ $signature == unsigned ]]; then
            [[ $PU_HASH =~ ^0{64}$ ]] || return 1
        else
            [[ $signature =~ ^[A-Za-z0-9+/]+=*$ && ! $PU_HASH =~ ^0{64}$ ]] || return 1
        fi
    fi
    PU_HEADER=$header PU_NOTE=''
    if [[ -n $PANEL_KEY ]]; then PU_NOTE=${lines[1]}; fi
}

pu_fetch() (
    local dest=${1:-$PU_DIR/stable} tmp floor=0
    tmp=$(mktemp "$PU_DIR/check.XXXXXX") || exit 1
    trap 'rm -f "$tmp"' EXIT
    curl -qfsSL --proto '=https' --connect-timeout 3 --max-time 3 --max-filesize 8192 \
        -o "$tmp" "$PU_URL/version" || exit 1
    # Reject a replay of an older revision, even after the cache expires.
    if pu_verify "$PU_DIR/stable"; then floor=$PU_NEXT; fi
    pu_verify "$tmp" || exit 2
    (( PU_NEXT >= floor )) || exit 3
    touch "$tmp" && mv -f "$tmp" "$dest"
)

pu_cached() {
    local ts age
    [[ -f $PU_DIR/stable && ! -L $PU_DIR/stable ]] || return 1
    ts=$(stat -c %Y "$PU_DIR/stable") || return 1
    age=$(( $(date +%s) - ts ))
    PU_WHEN=$(date -r "$PU_DIR/stable" '+%m-%d %H:%M' 2>/dev/null || printf '%s 分钟前' "$((age/60))")
    (( age >= 0 && age < 21600 ))
}

pu_result() {
    PU_CACHED_RESULT=0 PU_AVAILABLE=0 PU_COLOR=$PU_WARN PU_STATUS=检查失败 PU_NEW='' PU_NOTE='' PU_NEXT=0
    case $1 in
        1) # A network failure may reuse a verified, unexpired manifest for manual updates.
           if pu_cached && pu_verify "$PU_DIR/stable" && pu_owned; then
               PU_CACHED_RESULT=1
               if (( PU_NEXT > PANEL_REV )) && [[ $(printf '%s\n' "$PANEL_VERSION" "$PU_NEW" | sort -V | head -1) == "$PANEL_VERSION" ]] &&
                  { (( PANEL_REV != 0 )) || [[ $(pu_digest) != "$PU_SOURCE" ]]; }; then
                   PU_AVAILABLE=1 PU_STATUS=发现新版（缓存）
               fi
           else
               PU_NEW='' PU_NOTE='' PU_NEXT=0
           fi
           return 0 ;;
        2) PU_STATUS=校验失败; return 0 ;;
        3) PU_STATUS=发布版本过旧; return 0 ;;
    esac
    if ! pu_cached || ! pu_verify "$PU_DIR/stable"; then
        PU_STATUS=校验失败 PU_NEW='' PU_NEXT=0; return 0
    fi
    if ! pu_owned; then PU_STATUS=本地已修改; return 0; fi
    if (( PU_NEXT < PANEL_REV )) || [[ $(printf '%s\n' "$PANEL_VERSION" "$PU_NEW" | sort -V | head -1) != "$PANEL_VERSION" ]]; then
        PU_STATUS=本机版本较新
    elif (( PU_NEXT == PANEL_REV )) || { (( PANEL_REV == 0 )) && [[ $(pu_digest) == "$PU_SOURCE" ]]; }; then
        PU_STATUS=已是最新 PU_COLOR=$PU_OK
    else
        PU_AVAILABLE=1 PU_STATUS="可更新至 v$PU_NEW"
        [[ $PU_NEW != "$PANEL_VERSION" ]] || PU_STATUS="有新修订 r$PU_NEXT"
    fi
}

pu_check() {
    PU_CACHED_RESULT=0 PU_AVAILABLE=0 PU_COLOR=$PU_WARN PU_NEW='' PU_NOTE='' PU_NEXT=0
    if (( ! PU_ACTIVE )); then PU_STATUS=非托管面板; return; fi
    if ! pu_owned; then PU_STATUS=本地已修改; return; fi
    if ! command -v curl >/dev/null || { [[ -n $PANEL_KEY ]] && ! command -v openssl >/dev/null; }; then PU_STATUS=缺少依赖; return; fi
    if pu_cached && [[ $1 != force ]] && pu_verify "$PU_DIR/stable"; then pu_result 0; return; fi
    PU_STATUS=检查中… PU_COLOR=$PU_DIM
    pu_fetch </dev/null >/dev/null 2>&1 &
    PU_PID=$!
}

pu_finish() {
    local rc=0
    [[ -n $PU_PID ]] || return 0
    wait "$PU_PID" || rc=$?
    PU_PID=''
    pu_result "$rc"
}

# Never replace scripts from a background process or while a submenu is in use.
pu_apply() (
    set -o pipefail
    [[ $PU_AVAILABLE == 1 ]] || exit 1
    local expected=$PU_HEADER stage rel digest
    exec 9< "$PU_DIR" || exit 1
    flock -n 9 || exit 3
    pu_cached && pu_verify "$PU_DIR/stable" && [[ $expected == "$PU_HEADER" ]] &&
        (( PU_NEXT > PANEL_REV )) && pu_owned || exit 1
    if [[ $1 == auto ]]; then [[ -f $PU_DIR/mode && $(<"$PU_DIR/mode") == on ]] || exit 1; fi
    stage=$(mktemp -d "$PU_DIR/stage.XXXXXX") || exit 1
    trap 'pu_clear_stage "$stage"' EXIT
    if [[ -n $PANEL_KEY ]]; then
        curl -qfsSL --proto '=https' --connect-timeout 3 --max-time 30 --max-filesize 2097152 \
            -o "$stage/bundle" "$PU_URL/$PU_COMMIT.tar.gz" || exit 1
        digest=$(sha256sum < "$stage/bundle") || exit 1
        [[ ${digest%% *} == "$PU_HASH" ]] || exit 1
        tar -xzf "$stage/bundle" -C "$stage" "${PU_FILES[@]}" || exit 1
    else
        pu_stage_source "$stage" || exit 1
    fi
    for rel in "${PU_FILES[@]}"; do
        [[ -f $stage/$rel && ! -L $stage/$rel ]] && bash -n "$stage/$rel" || exit 1
    done
    if [[ -z $PANEL_KEY ]]; then
        # The manifest cannot select a URL, a commit to execute or a public key.
        if [[ $(pu_digest "$stage") != "$PU_SOURCE" ]]; then
            # Bounded single manifest refresh for unsigned publish-window skew (never relaxes digest check)
            if pu_fetch "$PU_DIR/stable.refresh" 2>/dev/null && pu_verify "$PU_DIR/stable.refresh" 2>/dev/null; then
                mv -f "$PU_DIR/stable.refresh" "$PU_DIR/stable" 2>/dev/null || true
                expected=$PU_HEADER
            fi
            rm -f "$PU_DIR/stable.refresh" 2>/dev/null || true
            [[ $(pu_digest "$stage") == "$PU_SOURCE" ]] || exit 5
        fi
        # A first signing key must come from the verified main source. Verify
        # its signature before running the probe. This scope is a subshell.
        PANEL_KEY=$(sed -n "s/^PANEL_KEY='\([^']*\)'$/\1/p" "$stage/$PU_META") || exit 1
        [[ -n $PANEL_KEY || $PU_HASH =~ ^0{64}$ ]] || exit 1
        pu_verify "$PU_DIR/stable" && [[ $expected == "$PU_HEADER" ]] || exit 1
        sed -i "s/^PANEL_REV=0$/PANEL_REV=$PU_NEXT/" "$stage/$PU_META" || exit 1
    fi
    pu_probe "$stage/$PU_ENTRY" && pu_owned || exit 1
    if [[ $1 == auto ]]; then [[ -f $PU_DIR/mode && $(<"$PU_DIR/mode") == on ]] || exit 1; fi
    pu_verify "$PU_DIR/stable" && [[ $expected == "$PU_HEADER" ]] || exit 1
    pu_replace "$stage"
)

pu_install() {
    local rc=0
    (( PU_AVAILABLE )) || return 0
    if [[ $1 == auto && $PU_CACHED_RESULT == 1 ]]; then return 0; fi
    if ! command -v flock >/dev/null || ! command -v tar >/dev/null; then PU_STATUS='缺少 flock 或 tar'; return; fi
    printf '\n  %s正在验证并更新面板…%s\n' "$PU_ACCENT" "$PU_END"
    pu_apply "$1" 2>/dev/null || rc=$?
    case $rc in
        0) export PANEL_REOPEN="$PU_PROJECT:$PU_NEXT"; exec bash "$PU_EXE" ;;
        2) PU_STATUS=已回退至原版 ;;
        3) PU_STATUS=正在更新中 ;;
        4) PU_STATUS=回退异常请检查 ;;
        5) PU_STATUS=源码与发布版本不符 ;;
        *) PU_STATUS=更新失败 ;;
    esac
    PU_COLOR=$PU_WARN
    if (( rc == 4 )); then PU_AVAILABLE=0
    elif ! pu_owned; then PU_STATUS=本地已修改 PU_AVAILABLE=0; fi
}

pu_start() {
    [[ -t 0 && -t 1 ]] || return 0
    pu_init || { PU_STATUS=非托管面板; return 0; }
    if [[ ${PANEL_REOPEN:-} == "$PU_PROJECT:$PANEL_REV" ]]; then
        unset PANEL_REOPEN
        pu_result 0
        PU_STATUS=更新完成 PU_COLOR=$PU_OK
        return 0
    fi
    pu_check normal
    if [[ -n $PANEL_KEY && ! -f $PU_DIR/mode ]]; then pu_ask || PU_AUTO=off; fi
    if [[ -z $PU_PID && $PU_AUTO == on ]]; then pu_install auto; fi
}

# Keep the version and product on the same grid. Count terminal cells before color.
pu_line() {
    local width=$1 col=${2:-0} status=$PU_STATUS label=版本管理 mark=○
    local version="面板 v$PANEL_VERSION" gap=$((6 - ${#PANEL_VERSION}))
    if (( gap < 1 )); then version="v$PANEL_VERSION"; gap=$((gap + 5)); fi
    if (( gap < 1 )); then version=面板; gap=8; fi
    if (( PU_AVAILABLE )); then label=查看更新; mark=↑
    elif [[ $status == 已是最新 || $status == 更新完成 ]]; then mark=●; fi

    # Status strings contain ASCII, full-width Chinese and a single-cell ellipsis.
    local LC_ALL=C text=${status//…/.} ascii used
    ascii=${text//[! -~]/}
    used=$((14 + ${#ascii} + (${#text} - ${#ascii}) * 2 / 3))
    if (( (col && used + 2 > col) || used + 5 > width )); then
        case $status in
            可更新至*|有新修订*) status=发现新版; used=22 ;;
        esac
    fi
    printf '  %s%s%s%*s%s%s %s%s' "$PU_DIM" "$version" "$PU_END" "$gap" '' "$PU_COLOR" "$mark" "$status" "$PU_END"
    if (( col > 0 )); then
        (( col >= used + 2 )) || col=$((used + 2))
        printf '%*s%s[U]%s %s\n' "$((col - used))" '' "$PU_ACCENT" "$PU_END" "$label"
    elif (( used + 5 <= width )); then
        printf '%*s%s[U]%s\n' "$((width - used - 3))" '' "$PU_ACCENT" "$PU_END"
    else
        printf '\n  %s[U]%s %s\n' "$PU_ACCENT" "$PU_END" "$label"
    fi
}

pu_details() {
    local mode=仅提醒 action=开启 remote=待确认 localver="v$PANEL_VERSION"
    [[ $PU_AUTO != on ]] || { mode=已开启; action=关闭; }
    [[ -z $PU_NEW ]] || remote="v$PU_NEW  r$PU_NEXT"
    (( PANEL_REV == 0 )) || localver+="  r$PANEL_REV"
    pu_title
    printf '  %s本机版本%s    %s\n  %s稳定版本%s    %s\n' "$PU_DIM" "$PU_END" "$localver" "$PU_DIM" "$PU_END" "$remote"
    printf '  %s检查结果%s    %s%s%s\n' "$PU_DIM" "$PU_END" "$PU_COLOR" "$PU_STATUS" "$PU_END"
    printf '  %s自动更新%s    %s\n  %s上次检查%s    %s\n' "$PU_DIM" "$PU_END" "$mode" "$PU_DIM" "$PU_END" "$PU_WHEN"
    pu_rule
    if (( PU_CACHED_RESULT )); then
        printf '  本次刷新失败，显示上次成功检查的结果。\n'
    fi
    case $PU_STATUS in
        本地已修改) printf '  已保留本地修改，暂停更新。\n' ;;
        检查失败) printf '  无法连接发布源，继续使用本机版。\n' ;;
        已回退至原版) printf '  新版未通过启动检查，已恢复旧版。\n' ;;
        更新失败) printf '  下载或校验失败，保留原版。\n' ;;
        校验失败) printf '  发布信息或签名异常，暂停更新。\n' ;;
        源码与发布版本不符) printf '  已保留原版，请稍后按 1 复查。\n' ;;
        缺少依赖) printf '  检查需要 curl 和 openssl。\n' ;;
        非托管面板) printf '  请通过安装脚本打开受管面板。\n' ;;
        *) [[ -z $PU_NOTE ]] || printf '  %s\n' "$PU_NOTE" ;;
    esac
    printf '  %s只更新管理脚本，不重启节点。%s\n\n' "$PU_DIM" "$PU_END"
    pu_option 1 重新检查
    if (( PU_AVAILABLE )); then pu_option 2 立即更新; fi
    if [[ $PU_ACTIVE == 1 ]]; then pu_option 3 "${action}自动更新"; fi
    pu_option 0 返回主面板
}

pu_menu_check() {
    printf '  正在检查稳定版…\n'
    # Share a live startup request. Reap a check that finished in another menu.
    if [[ -n $PU_PID ]] && ! kill -0 "$PU_PID" 2>/dev/null; then pu_finish; fi
    if [[ -z $PU_PID ]]; then pu_check force; fi
    pu_finish
}

pu_menu() {
    local reply mode
    pu_menu_check
    while true; do
        pu_details
        pu_prompt
        read -r reply || exit 0
        case $reply in
            0|'') return 0 ;;
            1) pu_menu_check ;;
            2) pu_install manual ;;
            3) [[ $PU_ACTIVE == 1 ]] || continue
               mode=on; [[ $PU_AUTO != on ]] || mode=off
               pu_mode "$mode" || PU_STATUS=设置保存失败 ;;
        esac
    done
}

# Wait only while the prompt is idle. Never consume a partial command on timeout.
pu_refresh() {
    [[ -n $PU_PID ]] || return 1
    while kill -0 "$PU_PID" 2>/dev/null; do
        if read -r -t 0; then return 1; fi
        sleep 0.1
    done
    pu_finish
    if [[ $PU_AUTO == on ]]; then pu_install auto; fi
    return 0
}

pu_probe() {
    local result
    result=$(bash "$1" --panel-probe) && [[ $result == "$PU_PROJECT $PU_NEW $PU_NEXT $PANEL_KEY" ]]
}

PU_ENTRY=nexus.sh PU_META=lib/update.sh PU_FILES=("${nx_app_files[@]}")
PU_ACCENT=$C_CYAN PU_DIM=$C_GRAY PU_WARN=$C_YELLOW PU_OK=$C_GREEN PU_END=$C_RESET
pu_title() { ui_title 面板更新; }
pu_rule() { ui_rule; }
pu_option() { ui_option "$@"; }
pu_prompt() { printf '\n  %s回车返回%s\n  %s%snx %s›%s ' "$C_GRAY" "$C_RESET" "$C_BOLD" "$C_PURPLE" "$C_CYAN" "$C_RESET"; }
pu_identify() {
    [[ $SCRIPT_DIR == "$NX_APP" ]] && nx_load_id || return 1
    PU_ID=$NX_ID PU_ROOT=$NX_STATE PU_EXE=$NX_APP/nexus.sh
}
pu_stage_source() {
    local stage=$1
    curl -qfsS --proto '=https' --connect-timeout 5 --max-time 30 --max-filesize 8388608 \
        -o "$stage/bundle" 'https://codeload.github.com/se-tang/NexusNode/tar.gz/refs/heads/main' || return 1
    tar -xzf "$stage/bundle" -C "$stage" --strip-components=1 "${PU_FILES[@]/#/NexusNode-main/}"
}
pu_digest() { (cd "${1:-$NX_APP}" && sha256sum "${PU_FILES[@]}" | sha256sum | cut -d' ' -f1); }
pu_owned() {
    local f
    nx_load_id && [[ $NX_ID == "$PU_ID" ]] && grep -Fxq "PANEL_REV=$PANEL_REV" "$NX_APP/lib/update.sh" || return 1
    for f in "${PU_FILES[@]}" .version; do nx_owned "$NX_APP/$f" || return 1; done
}
pu_clear_stage() { rm -rf -- "$1"; }
pu_replace() {
    printf '%s\n' "$PU_COMMIT" > "$1/.version" && nx_replace_app "$1" pu_probe
}
