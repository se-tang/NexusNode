#!/usr/bin/env bash
# ==============================================================================
# NexusNode - tsubasa (by AFK-in-RL) exit for yamabiko clients
#
# One root service reads two files:
#   $NEXUS_DIR/tsubasa/exit.toml    service level: mode, port, tunnel subnet
#   $NEXUS_DIR/tsubasa/peers.toml   one [name] section per client = one node
# tsubasa is source-available (PolyForm Noncommercial 1.0.0). This panel only
# downloads the official binary and never redistributes it.
# ==============================================================================

TSUBASA_VERSION=313.34
TSUBASA_REPO=https://github.com/AFK-in-RL/tsubasa
TSUBASA_CLIENT_REPO=https://github.com/AFK-in-RL/yamabiko
# Default look site for QUIC deployments.
TSUBASA_DEFAULT_LOOK_SITE=www.kernel.org:443
TSUBASA_DEFAULT_SUBNET=10.9.0.1/24
TSUBASA_NOTICE='tsubasa by AFK-in-RL · PolyForm Noncommercial 1.0.0 · 非商业使用免费，商业使用需向作者申请许可'
TSUBASA_LIMITS='作者自述局限：握手为自研、未经外部审查；FEC 消耗带宽；混淆不模仿任何协议；建议只用于自己掌控的链路。'

ts_notice() {
    ui_warn "$TSUBASA_NOTICE"
    ui_info "$TSUBASA_LIMITS"
    ui_info "项目主页  ${TSUBASA_REPO}"
}

# ui_err / ui_warn print to stdout. The helpers below return their value on
# stdout and are read with $(...), which would swallow the message, so their
# diagnostics go to stderr instead.
ts_err()  { printf '  %s✗%s %s\n' "$C_RED" "$C_RESET" "$1" >&2; }
ts_warn() { printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$1" >&2; }

# ------------------------------------------------------------------------------
# Binary
# ------------------------------------------------------------------------------
ts_asset_name() {
    local arch=$1
    case "$arch" in
        x86_64|amd64) printf 'tsubasa-%s-linux-amd64.tar.gz' "$TSUBASA_VERSION" ;;
        aarch64|arm64) printf 'tsubasa-%s-linux-arm64.tar.gz' "$TSUBASA_VERSION" ;;
        *) return 1 ;;
    esac
}

ts_version() {
    local bin=$1
    [[ -x $bin ]] || return 1
    local output
    output=$("$bin" -version 2>/dev/null) || return 1
    [[ $output =~ ^tsubasa-tun[[:space:]]+([0-9]+\.[0-9]+)([[:space:]]|$) ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}"
}

# Pin the release checksums along with the version. Do not trust a replaced
# archive just because the checksum file at the same URL was replaced too.
ts_pinned_hash() {
    case $1 in
        tsubasa-313.34-linux-amd64.tar.gz) printf '%s' 3b021ad7aa36b9c31b0aa3940bccf31f66a40106e9891218618b9243a04ea95b ;;
        tsubasa-313.34-linux-arm64.tar.gz) printf '%s' 3bb2efcc7d868d6e393a38afd4812283125e4a2b50091b2f426eaf07389f7654 ;;
        *) return 1 ;;
    esac
}

ts_expected_hash() {
    local sums=$1 asset=$2 line
    [[ -f $sums && ! -L $sums ]] || return 1
    line=$(awk -v asset="$asset" '$2 == asset || $2 == "*" asset { print $1; exit }' "$sums") || return 1
    line=${line,,}
    [[ $line =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$line"
}

# Download into the caller's work directory: $work/new/tsubasa-tun and
# $work/new/licenses/{LICENSE,NOTICE,THIRD-PARTY-LICENSES.txt}. Nothing is run.
ts_download() {
    local work=$1 arch asset sums top want got ver base tool
    for tool in tar sha256sum; do
        command -v "$tool" >/dev/null 2>&1 || { ui_err "缺少命令 $tool，请先安装后再下载 tsubasa。"; return 1; }
    done
    arch=$(uname -m)
    asset=$(ts_asset_name "$arch") || { ui_err "暂不支持的 CPU 架构: $arch (仅支持 x86_64 / arm64)"; return 1; }
    sums="SHA256SUMS-${TSUBASA_VERSION}"
    top=${asset%.tar.gz}
    base="${TSUBASA_REPO}/releases/download/v${TSUBASA_VERSION}"
    mkdir -p "$work/new/licenses" || return 1
    if ! run_step "下载官方 tsubasa v${TSUBASA_VERSION} (${arch})" "
        curl -fsSL --retry 3 --connect-timeout 15 --max-time 600 '${base}/${sums}' -o '${work}/${sums}' &&
        curl -fsSL --retry 3 --connect-timeout 15 --max-time 900 '${base}/${asset}' -o '${work}/${asset}'
    "; then
        ui_err "下载失败，请检查网络后重试（下载地址 ${base}）。"
        return 1
    fi
    want=$(ts_expected_hash "$work/$sums" "$asset") || {
        ui_err "校验文件 ${sums} 中没有 ${asset} 的哈希，已放弃安装。"
        return 1
    }
    got=$(sha256sum < "$work/$asset" | cut -d' ' -f1)
    [[ $want == "$(ts_pinned_hash "$asset")" ]] || { ui_err '官方校验清单与面板固定的摘要不符。'; return 1; }
    if [[ $got != "$want" ]]; then
        ui_err "tsubasa 安装包哈希不一致，已放弃安装（期望 ${want:0:12}… 实际 ${got:0:12}…）。"
        return 1
    fi
    # Stream just the four required members to known destinations. Never unpack
    # arbitrary paths or links from an archive into a root-owned directory.
    local dst member
    for member in tsubasa-tun LICENSE NOTICE THIRD-PARTY-LICENSES.txt; do
        dst="$work/new/licenses/$member"
        [[ $member != tsubasa-tun ]] || dst="$work/new/$member"
        tar -xOzf "$work/$asset" "$top/$member" > "$dst" && [[ -s $dst ]] || {
            ui_err "安装包缺少有效的 $member。"; return 1
        }
    done
    chmod 755 "$work/new/tsubasa-tun" || return 1
    chmod 644 "$work/new/licenses/"* || return 1
    ver=$(ts_version "$work/new/tsubasa-tun") || { ui_err '下载的 tsubasa 无法运行，已放弃安装。'; return 1; }
    if [[ $ver != "$TSUBASA_VERSION" ]]; then
        ui_err "下载的 tsubasa 版本异常 (${ver:-未知})，已放弃安装。"
        return 1
    fi
}

# -check parses the configuration without binding a port or opening TUN.
# Never print the kernel's raw diagnostics here: a rejected peer can contain a password.
ts_check_config() {
    "$1" -check -config "$2" >/dev/null 2>&1 || {
        ui_err "tsubasa $TSUBASA_VERSION 未通过配置校验，请核对 exit.toml 和 peers.toml。"; return 1
    }
}

# Publish the binary and notices as one transaction. Keep the previous files
# until a running service has actually restarted and passed the health check.
ts_publish_binary() {
    local work=$1 restart=$2 i attempted=0 failed=0
    local -a files=(licenses/LICENSE licenses/NOTICE licenses/THIRD-PARTY-LICENSES.txt tsubasa-tun) paths=()
    local dir="$NEXUS_DIR/tsubasa"
    nx_directory "$dir" && nx_directory "$dir/licenses" || return 1
    # Stage the old dual -> UDP conversion alongside the binary. Never infer a
    # UDP endpoint from a TCP port or regenerate a client's password/address.
    local exit_ name link item clients candidate
    exit_=$(nx_tsubasa_exit)
    if [[ -f $exit_ && $(nx_tsubasa_meta "$exit_" mode) == dual ]]; then
        nx_owned "$exit_" && nx_owned "$(nx_tsubasa_peers)" && ts_validate_exit "$exit_" || return 1
        ts_validate_peers "$(nx_tsubasa_peers)" "$(nx_tsubasa_field "$exit_" tun-addr)" || return 1
        sed -e 's/^# nexus-mode: dual$/# nexus-mode: udp/' -e '/^# nexus-sni:/d' \
            -e '/^tcp-\(listen\|cert\|key\)[[:space:]]*=/d' "$exit_" > "$work/new/exit.toml" || return 1
        [[ $(nx_tsubasa_meta "$work/new/exit.toml" mode) == udp ]] && ts_validate_exit "$work/new/exit.toml" || return 1
        chmod 600 "$work/new/exit.toml" || return 1
        files+=(exit.toml)
        clients=$(nx_tsubasa_clients) || return 1
        while IFS= read -r name; do
            ts_valid_client_name "$name" || return 1
            item="tsubasa_${name}.txt"; link="$NEXUS_DIR/links/$item"
            nx_verify_node_link "$link" || { ui_err "旧客户端 $name 的链接无法核实，已取消升级。"; return 1; }
            grep -F "?obfs=tls#$name" "$link" > "$work/new/$item" || return 1
            chmod 600 "$work/new/$item" || return 1
            files+=("$item")
        done <<< "$clients"
    fi
    if [[ -f $exit_ ]]; then
        candidate=$exit_
        [[ ! -f $work/new/exit.toml ]] || candidate="$work/new/exit.toml"
        nx_tsubasa_deployed && ts_check_config "$work/new/tsubasa-tun" "$candidate" || return 1
    fi
    for i in "${!files[@]}"; do
        paths[i]="$dir/${files[i]}"
        if [[ ${files[i]} == tsubasa_*.txt ]]; then paths[i]="$NEXUS_DIR/links/${files[i]}"; fi
        [[ ${files[i]} != tsubasa-tun ]] || paths[i]="$NEXUS_BIN/tsubasa-tun"
        nx_snapshot_file "${paths[i]}" "$work/old-$i" || return 1
    done
    for i in "${!files[@]}"; do
        mv -f -- "$work/new/${files[i]}" "${paths[i]}" && nx_record "${paths[i]}" || { failed=1; break; }
    done
    if (( ! failed && restart )); then
        attempted=1
        nx_restart_verified nexus-tsubasa && ts_service_healthy || failed=1
    fi
    (( failed )) || return 0
    failed=0
    for i in "${!files[@]}"; do nx_restore_file "${paths[i]}" "$work/old-$i" || failed=1; done
    if (( attempted )); then nx_restart_verified nexus-tsubasa && ts_service_healthy || failed=1; fi
    if (( failed )); then
        ui_err "tsubasa 回退未完成，已保留恢复文件，卸载前请人工核对  $work"
        return 2
    fi
    ui_err 'tsubasa 安装或重启失败，已恢复原版本和许可文件。'
    return 1
}

ts_install_release() (
    local restart=$1 work rc=0
    work=$(umask 077 && mktemp -d "$NX_STATE/download.XXXXXX") || return 1
    # Unlike per-core .tx.* snapshots, download.* can hold the last working
    # binary. Keep it unregistered on rc=2 so nx_uninstall_preflight blocks
    # automatic removal until the operator has reviewed the recovery files.
    trap 'if (( rc != 2 )); then rm -rf -- "$work"; fi' EXIT
    ts_download "$work" || return 1
    trap ':' INT TERM HUP
    ts_publish_binary "$work" "$restart" || rc=$?
    return "$rc"
)

ts_licenses_present() {
    local file
    for file in "$NEXUS_DIR"/tsubasa/licenses/{LICENSE,NOTICE,THIRD-PARTY-LICENSES.txt}; do
        [[ -s $file ]] && nx_owned "$file" || return 1
    done
}

ensure_tsubasa_binary() {
    local bin="$NEXUS_BIN/tsubasa-tun" ver
    nx_available "$bin" || return 1
    if [[ -e $bin ]]; then
        ver=$(ts_version "$bin") || { ui_err '无法读取当前 tsubasa 版本。'; return 1; }
        if [[ $ver != "$TSUBASA_VERSION" ]]; then
            ui_err '请先运行 nx upgrade tsubasa 确认切换版本，再部署。'; return 1
        fi
        ts_licenses_present && return 0
    fi
    ts_install_release 0 || return 1
    ui_ok "tsubasa v${TSUBASA_VERSION} 已就绪"
}

# Never switch a tunnel version as part of the general core upgrade.
upgrade_tsubasa_binary() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock upgrade_tsubasa_binary "$@"; return $?; fi
    local bin="$NEXUS_BIN/tsubasa-tun" cur restart=0
    nx_available "$bin" || return 1
    if [[ ! -e $bin ]]; then ui_info '未安装 tsubasa，已跳过。'; return 0; fi
    cur=$(ts_version "$bin") || { ui_err '无法读取当前 tsubasa 版本。'; return 1; }
    local mode=''
    if nx_tsubasa_has_config; then
        nx_tsubasa_deployed || { ui_err '现有配置不完整，已取消升级。'; return 1; }
        mode=$(nx_tsubasa_meta "$(nx_tsubasa_exit)" mode) || return 1
    fi
    if [[ $mode == dual ]]; then
        ui_warn '313.34 取消独立 TCP 入口，将保留原 UDP 地址、密码与隧道地址。请同步更新客户端；原 TCP 放行规则请按需自行关闭。'
    fi
    if [[ $mode != dual && $cur == "$TSUBASA_VERSION" ]] && ts_licenses_present; then
        ui_ok "tsubasa 已是面板固定版本 (v${cur})"; return 0
    fi
    nx_guard_service nexus-tsubasa new || return 1
    if ui_service_active nexus-tsubasa; then
        ts_check_runtime_files || return 1
        restart=1
    fi
    ui_warn "本机 v${cur}，面板固定 v${TSUBASA_VERSION}。请先确认客户端兼容，运行中的服务会短暂断开。"
    nx_confirm '确认切换到面板固定版本并补齐许可文件？' || return 0
    ts_install_release "$restart" || return 1
    ui_ok "tsubasa 已更新到 v${TSUBASA_VERSION}"
}

# ------------------------------------------------------------------------------
# Static checks supplement the 313.34 binary’s -check before a service restart.
# ------------------------------------------------------------------------------
ts_valid_ipv4() {
    local ip=$1 a b c d
    [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
    c=$((10#${BASH_REMATCH[3]})); d=$((10#${BASH_REMATCH[4]}))
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 ))
}

# "10.9.0.5/24" -> "10.9.0.0/24"
ts_subnet_network() {
    local cidr=$1 ip pfx a b c d mask base
    [[ $cidr =~ ^([0-9.]+)/([0-9]{1,2})$ ]] || { ts_err "网段格式应为 10.9.0.1/24: $cidr"; return 1; }
    ip=${BASH_REMATCH[1]}; pfx=$((10#${BASH_REMATCH[2]}))
    ts_valid_ipv4 "$ip" || { ts_err "非法 IPv4 地址: $ip"; return 1; }
    (( pfx >= 24 && pfx <= 30 )) || { ts_err "隧道网段前缀只能是 /24 到 /30: $cidr"; return 1; }
    IFS=. read -r a b c d <<< "$ip"
    mask=$(( (0xFFFFFFFF << (32 - pfx)) & 0xFFFFFFFF ))
    base=$(( (((10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d) & mask) ))
    printf '%d.%d.%d.%d/%d' $(( (base >> 24) & 255 )) $(( (base >> 16) & 255 )) \
        $(( (base >> 8) & 255 )) $(( base & 255 )) "$pfx"
}

# Nth address of "net/prefix" counted from the network address (1 = server).
ts_subnet_host() {
    local net=$1 n=$2 ip pfx a b c d base
    ip=${net%/*}; pfx=${net#*/}
    IFS=. read -r a b c d <<< "$ip"
    base=$(( (((10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d) + n) ))
    printf '%d.%d.%d.%d' $(( (base >> 24) & 255 )) $(( (base >> 16) & 255 )) \
        $(( (base >> 8) & 255 )) $(( base & 255 ))
}

# The upstream rate parser requires a unit, except for an explicit disable.
ts_valid_rate() {
    [[ $1 == 0 || $1 == none ]] && return 0
    [[ $1 =~ ^[0-9]{1,15}([.][0-9]{1,6})?[kKmMgG]$ ]] || return 1
    LC_ALL=C awk -v v="$1" 'BEGIN {
        u=tolower(substr(v,length(v))); bits=(v+0)*(u=="g" ? 1e9 : u=="m" ? 1e6 : 1e3)
        exit !(bits >= 1 && bits <= 4.611686018427388e18)
    }'
}

# Reject exit.toml keys the server never reads and enforce the mode's rules.
ts_validate_exit() {
    local file=$1 ok=1 line key val req listen port ta norm mode rate
    local -A seen=()
    [[ -f $file && ! -L $file ]] || { ui_err "候选配置不存在  $file"; return 1; }
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line#"${line%%[![:space:]]*}"}
        line=${line%"${line##*[![:space:]]}"}
        [[ -z $line || $line == \#* ]] && continue
        [[ $line =~ ^([a-z][a-z0-9-]*)[[:space:]]*=[[:space:]]*(.*)$ ]] || {
            ui_err "配置行无法解析: $line"; ok=0; continue
        }
        key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
        case "$key" in
            mode|listen|tun|tun-addr|gateway|fec|streams|idle|peers|transport|obfs|obfs-prefix|look|look-site|tcp-listen|tcp-cert|tcp-key|max-rate|v) ;;
            *) ui_err "配置含服务端不读取的键: $key"; ok=0; continue ;;
        esac
        [[ -z ${seen[$key]+x} ]] || { ui_err "配置键重复: $key"; ok=0; }
        seen[$key]=1
    done < "$file"
    (( ok )) || return 1
    for req in mode listen tun-addr gateway fec streams peers; do
        [[ -n ${seen[$req]+x} ]] || { ui_err "配置缺少必需键: $req"; ok=0; }
    done
    (( ok )) || return 1
    [[ $(nx_tsubasa_field "$file" mode) == server ]] || { ui_err 'mode 必须是 "server"。'; ok=0; }
    listen=$(nx_tsubasa_field "$file" listen)
    [[ $listen =~ ^:([1-9][0-9]{0,4})$ ]] || { ui_err "listen 必须是单个端口（如 :15300）: $listen"; return 1; }
    port=${listen#:}
    (( 10#$port <= 65535 )) || { ui_err "端口超出范围: $port"; ok=0; }
    ta=$(nx_tsubasa_field "$file" tun-addr)
    if norm=$(ts_subnet_network "$ta"); then
        [[ $ta == "$(ts_subnet_host "${norm%/*}" 1)/${norm#*/}" ]] ||
            { ui_err "tun-addr 必须是网段的第一个可用地址: $ta"; ok=0; }
    else
        ok=0
    fi
    [[ $(nx_tsubasa_field "$file" peers) == "$NEXUS_DIR/tsubasa/peers.toml" ]] || { ui_err 'peers 必须指向面板管理的 peers.toml。'; ok=0; }
    mode=$(nx_tsubasa_meta "$file" mode)
    case "$mode" in
        udp)
            [[ $(nx_tsubasa_field "$file" obfs) == true && $(nx_tsubasa_field "$file" obfs-prefix) == tls ]] || { ui_err 'udp 模式必须开启 obfs 且 obfs-prefix = "tls"。'; ok=0; }
            [[ -z ${seen[transport]+x} && -z ${seen[look]+x} && -z ${seen[tcp-listen]+x} ]] || { ui_err 'udp 模式不应包含 transport / look / tcp-listen。'; ok=0; }
            ;;
        dual)
            [[ $(nx_tsubasa_field "$file" obfs) == true && $(nx_tsubasa_field "$file" obfs-prefix) == tls ]] || { ui_err 'dual 模式必须开启 obfs 且 obfs-prefix = "tls"。'; ok=0; }
            [[ -z ${seen[transport]+x} && -z ${seen[look]+x} ]] || { ui_err 'dual 模式不应包含 transport / look。'; ok=0; }
            [[ -n ${seen[tcp-listen]+x} && -n ${seen[tcp-cert]+x} && -n ${seen[tcp-key]+x} ]] || { ui_err 'dual 模式必须同时给出 tcp-listen / tcp-cert / tcp-key。'; ok=0; }
            [[ $(nx_tsubasa_field "$file" tcp-listen) =~ ^:([1-9][0-9]{0,4})$ ]] && (( 10#${BASH_REMATCH[1]} <= 65535 )) || { ui_err 'tcp-listen 必须是单个端口（如 :443）。'; ok=0; }
            [[ $(nx_tsubasa_field "$file" tcp-listen) != "$listen" ]] || { ui_err 'tcp-listen 不能与 listen 相同。'; ok=0; }
            [[ $(nx_tsubasa_field "$file" tcp-cert) == "$NEXUS_DIR/tsubasa/certs/cert.pem" && $(nx_tsubasa_field "$file" tcp-key) == "$NEXUS_DIR/tsubasa/certs/key.pem" ]] ||
                { ui_err 'tcp-cert / tcp-key 必须指向面板管理的证书。'; ok=0; }
            ;;
        quic)
            [[ $(nx_tsubasa_field "$file" look) == quic && -n $(nx_tsubasa_field "$file" look-site) ]] || { ui_err 'quic 模式必须设置 look = "quic" 和 look-site。'; ok=0; }
            [[ -z ${seen[obfs]+x} && -z ${seen[obfs-prefix]+x} && -z ${seen[transport]+x} && -z ${seen[tcp-listen]+x} ]] || { ui_err 'quic 模式与 obfs / transport / tcp-listen 互斥。'; ok=0; }
            ;;
        faketcp)
            [[ $(nx_tsubasa_field "$file" transport) == auto ]] || { ui_err 'faketcp 模式必须设置 transport = "auto"。'; ok=0; }
            [[ $(nx_tsubasa_field "$file" obfs) == true && $(nx_tsubasa_field "$file" obfs-prefix) == tls ]] || { ui_err 'faketcp 模式必须开启 obfs 且 obfs-prefix = "tls"。'; ok=0; }
            [[ -z ${seen[look]+x} && -z ${seen[tcp-listen]+x} ]] || { ui_err 'faketcp 模式不应包含 look / tcp-listen。'; ok=0; }
            ;;
        *) ui_err "未知的模式标记: ${mode:-缺失}"; ok=0 ;;
    esac
    if [[ -n ${seen[max-rate]+x} ]]; then
        rate=$(nx_tsubasa_field "$file" max-rate)
        ts_valid_rate "$rate" || { ui_err "max-rate 格式应为 100M / 1G: $rate"; ok=0; }
    fi
    (( ok ))
}

# peers.toml must be exactly what tsubasa's own parser accepts.
ts_validate_peers() {
    local file=$1 subnet=$2
    local ok=1 line name names=0 sec='' key val pass='' ips='' ip
    local -A seen_name=() seen_pass=() seen_ip=() seen_ips=() seen_key=()
    [[ -f $file && ! -L $file ]] || { ui_err "客户端配置不存在  $file"; return 1; }
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line#"${line%%[![:space:]]*}"}
        line=${line%"${line##*[![:space:]]}"}
        [[ -z $line || $line == \#* ]] && continue
        if [[ $line =~ ^\[(.+)\]$ ]]; then
            if [[ -n $sec ]]; then
                [[ -n $pass ]] || { ui_err "[$sec] 缺少 password"; ok=0; }
                [[ -n $ips ]] || { ui_err "[$sec] 缺少 ips"; ok=0; }
            fi
            name=${BASH_REMATCH[1]}
            if [[ ! $name =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then
                ui_err "客户端名称非法: $name (只能是小写字母、数字和连字符，最长 32 位)"; ok=0
            fi
            [[ -z ${seen_name[$name]+x} ]] || { ui_err "客户端名称重复: $name"; ok=0; }
            seen_name[$name]=1; names=$((names+1)); sec=$name; pass=''; ips=''
            continue
        fi
        if [[ -z $sec ]]; then ui_err '客户端配置键不属于任何 [client] 段。'; ok=0; continue; fi
        [[ $line =~ ^([a-z]+)[[:space:]]*=[[:space:]]*(.*)$ ]] || { ui_err "客户端配置行无法解析: $line"; ok=0; continue; }
        key=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
        [[ -z ${seen_key[$sec:$key]+x} ]] || { ui_err "[$sec] 配置键重复: $key"; return 1; }
        seen_key[$sec:$key]=1
        case "$key" in
            password)
                pass=${val//\"/}
                [[ $pass =~ ^[0-9a-f]{32}$ ]] || { ui_err "[$sec] 的密码必须是 32 位十六进制"; return 1; }
                [[ -z ${seen_pass[$pass]+x} ]] || { ui_err "[$sec] 与其他客户端密码相同"; ok=0; }
                seen_pass[$pass]=1 ;;
            ips)
                ips=${val//[\"\[ \]]/}
                [[ -n $ips ]] || { ui_err "[$sec] 的 ips 不能为空"; ok=0; }
                seen_ips[$sec]=$ips ;;
            # tsubasa keeps a refused client's key; a hand-written marker must not block the panel.
            refuse) ;;
            *) ui_err "[$sec] 含未知键 $key (只允许 password / ips / refuse)"; ok=0 ;;
        esac
    done < "$file"
    if [[ -n $sec ]]; then
        [[ -n $pass ]] || { ui_err "[$sec] 缺少 password"; ok=0; }
        [[ -n $ips ]] || { ui_err "[$sec] 缺少 ips"; ok=0; }
    fi
    (( names >= 1 )) || { ui_err '客户端配置至少要有一个 [client] 段。'; ok=0; }
    (( names <= 64 )) || { ui_err "客户端数量超过上限 64 (当前 $names)。"; ok=0; }
    (( ok )) || return 1
    if [[ -n $subnet ]]; then
        local net pfx last base n a b c d
        # Normalised to the network address, so either "10.9.0.0/24" or "10.9.0.1/24" works.
        net=$(ts_subnet_network "$subnet") || { ui_err "隧道网段无法解析: $subnet"; return 1; }
        pfx=${net#*/}; net=${net%/*}
        last=$(( (1 << (32 - pfx)) - 1 ))
        IFS=. read -r a b c d <<< "$net"
        base=$(( ((10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d) ))
        for name in "${!seen_ips[@]}"; do
            while IFS= read -r ip; do
                [[ -n $ip ]] || continue
                ts_valid_ipv4 "$ip" || { ui_err "[$name] 的地址非法: $ip"; ok=0; continue; }
                [[ -z ${seen_ip[$ip]+x} ]] || { ui_err "客户端地址重复: $ip"; ok=0; }
                seen_ip[$ip]=1
                IFS=. read -r a b c d <<< "$ip"
                # Offsets from the network address: 0 is the network, 1 the exit, last the broadcast.
                n=$(( ((10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d) - base ))
                (( n >= 2 && n < last )) || { ui_err "[$name] 的地址 $ip 不在隧道网段 $subnet 的可用范围内"; ok=0; }
            done < <(tr ',' '\n' <<< "${seen_ips[$name]}")
        done
    fi
    (( ok ))
}

# ------------------------------------------------------------------------------
# Rendering
# ------------------------------------------------------------------------------
# Render exit.toml. Args: file mode port subnet sni look_site max_rate tcp_port
ts_render_exit() {
    local file=$1 mode=$2 port=$3 subnet=$4 sni=$5 look_site=$6 max_rate=$7 tcp_port=$8
    {
        printf '# NexusNode tsubasa exit — managed by NexusNode, do not edit while the panel is running\n'
        printf '# nexus-mode: %s\n' "$mode"
        [[ -z $sni ]] || printf '# nexus-sni: %s\n' "$sni"
        printf 'mode = "server"\n'
        printf 'listen = ":%s"\n' "$port"
        printf 'tun = "tsub0"\n'
        printf 'tun-addr = "%s"\n' "$subnet"
        printf 'gateway = true\n'
        printf 'fec = true\n'
        printf 'streams = true\n'
        printf 'idle = "2m"\n'
        printf 'peers = "%s/tsubasa/peers.toml"\n' "$NEXUS_DIR"
        case "$mode" in
            udp)
                printf 'obfs = true\n'
                printf 'obfs-prefix = "tls"\n' ;;
            dual)
                printf 'obfs = true\n'
                printf 'obfs-prefix = "tls"\n'
                printf 'tcp-listen = ":%s"\n' "$tcp_port"
                printf 'tcp-cert = "%s/tsubasa/certs/cert.pem"\n' "$NEXUS_DIR"
                printf 'tcp-key = "%s/tsubasa/certs/key.pem"\n' "$NEXUS_DIR" ;;
            quic)
                printf 'look = "quic"\n'
                printf 'look-site = "%s"\n' "$look_site"
                # tsubasa reports what it learned about the site with -v only.
                printf 'v = true\n' ;;
            faketcp)
                printf 'transport = "auto"\n'
                printf 'obfs = true\n'
                printf 'obfs-prefix = "tls"\n' ;;
        esac
        [[ -z $max_rate ]] || printf 'max-rate = "%s"\n' "$max_rate"
    } > "$file"
}

ts_render_peers() {
    local file=$1 name=$2 pass=$3 ip=$4
    {
        printf '# NexusNode tsubasa clients — one section per client, managed by NexusNode\n'
        printf '[%s]\npassword = "%s"\nips = ["%s"]\n' "$name" "$pass" "$ip"
    } > "$file"
}

# Legacy dual rendering is retained only for migration fixtures. Deployment rejects it.
ts_render_link() {
    local mode=$1 host=$2 port=$3 pass=$4 name=$5 sni=$6 look_site=$7 tcp_port=$8
    case "$mode" in
        udp) printf 'tsubasa://%s@%s:%s?obfs=tls#%s\n' "$pass" "$host" "$port" "$name" ;;
        dual)
            # yamabiko refuses two nodes with one name, so the TCP fallback gets its own.
            printf 'tsubasa://%s@%s:%s?obfs=tls#%s\n' "$pass" "$host" "$port" "$name"
            printf 'tsubasa://%s@%s:%s?transport=tcp&sni=%s#%s-tcp\n' "$pass" "$host" "$tcp_port" "$sni" "$name" ;;
        quic) printf 'tsubasa://%s@%s:%s?look=quic&sni=%s#%s\n' "$pass" "$host" "$port" "${look_site%:*}" "$name" ;;
        faketcp) printf 'tsubasa://%s@%s:%s?transport=faketcp-auto&obfs=tls#%s\n' "$pass" "$host" "$port" "$name" ;;
        *) return 1 ;;
    esac
}

# Minimal yamabiko.toml for 313.34.
# Keep nodes on a single line and all global keys before [tables].
ts_render_client_snippet() {
    local mode=$1 name=$2 ip=$3 subnet=$4 link=$5 active=$2
    [[ -z ${6:-} ]] || { ui_err '313.34 已取消独立 TCP 入口。'; return 1; }
    # Older, not-yet-upgraded deployments still store a pair in the link file.
    if [[ $mode == dual ]]; then
        link=$(grep -F "?obfs=tls#$name" <<< "$link") || return 1
    fi
    printf 'nodes = ["%s"]\n' "$link"
    printf 'active = "%s"\n' "$active"
    printf 'tun-addr = "%s/%s"\n' "$ip" "${subnet#*/}"
    printf '\n[fec]\nenabled = true\n'
    case "$mode" in
        udp|faketcp|dual) printf '\n[obfs]\nenabled = true\nprefix = "tls"\n' ;;
        quic) : ;;
    esac
}

ts_subnet_conflict() {
    local subnet=$1 net pfx routes a b c d base mask
    net=${subnet%/*}; pfx=${subnet#*/}
    routes=$(ip -4 route show 2>/dev/null) || return 1
    IFS=. read -r a b c d <<< "$net"
    base=$(( ((10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d) ))
    mask=$(( (0xFFFFFFFF << (32 - pfx)) & 0xFFFFFFFF ))
    awk -v n="$base" -v m="$mask" -v cpfx="$pfx" '
        function ip2n(s,   p) { split(s, p, "."); return (p[1]*16777216) + (p[2]*65536) + (p[3]*256) + p[4] }
        BEGIN { ns = 4294967296 - m; nm = n - (n % ns) }
        /dev tsub0/ { next }
        {
            for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) {
                split($i, p, "/")
                if (p[2] < 1 || p[2] > 32) continue
                # Only a route at least as specific as the candidate can take traffic
                # away from tsub0: the kernel gives tsub0 a connected route for the
                # candidate subnet, and a shorter prefix always loses to it. So a
                # VPN on the same host (0.0.0.0/1 + 128.0.0.0/1) is not a conflict.
                if (p[2] + 0 < cpfx + 0) continue
                r = ip2n(p[1]); rs = 2^(32 - p[2]); rn = r - (r % rs)
                # With that guaranteed, an overlap is either the route inside our
                # block (ns) or our block inside the route (rs).
                if (int(rn / ns) == int(n / ns) || int(nm / rs) == int(rn / rs)) { found = 1; exit }
            }
        }
        END { exit !found }' <<< "$routes"
}

# Every entry point that touches the host (TUN device, NAT rules, the service)
# needs root. One check, one message.
ts_require_root() {
    (( EUID == 0 )) || { ui_err 'tsubasa 需要 root 权限运行（创建 TUN 设备并配置 NAT）。'; return 1; }
}

# Root in a container is not necessarily allowed to create an interface. Check
# the low 16 bits only; Bash need not parse an entire kernel capability mask.
ts_check_gateway_access() {
    local caps=$1 tun=$2 failed=0
    if [[ $caps =~ [[:xdigit:]]{4}$ ]] && (( (16#${caps: -4} & 0x1000) == 0 )); then
        ui_err '当前环境缺少 CAP_NET_ADMIN，root 也无法配置隧道、路由和 NAT。'
        failed=1
    fi
    if [[ ! -c $tun ]]; then
        ui_err "缺少 TUN 字符设备 $tun。"
        failed=1
    elif ! (exec 9<>"$tun") 2>/dev/null; then
        ui_err "当前环境无法打开 TUN 设备 $tun。"
        failed=1
    fi
    if (( failed )); then
        ui_info '容器需由宿主机提供 /dev/net/tun 和 NET_ADMIN；仅放行端口或在容器内安装软件无法解决。'
        return 1
    fi
}

ts_gateway_preflight() {
    local caps=''
    if [[ -r /proc/self/status ]]; then caps=$(awk '$1 == "CapEff:" {print $2}' /proc/self/status); fi
    if [[ ! -e /dev/net/tun && $caps =~ [[:xdigit:]]{5}$ ]] && (( (16#${caps: -5} & 0x10000) != 0 )); then
        modprobe tun 2>/dev/null || true
    fi
    ts_check_gateway_access "$caps" /dev/net/tun
}

# Returns 1 when the host cannot run a tsubasa exit at all.
ts_preflight() {
    local mode=$1 subnet=$2 look_site=$3 failed=0 tool host
    ts_require_root || return 1
    for tool in ip ss; do
        command -v "$tool" >/dev/null 2>&1 || { ui_err "缺少命令 $tool，请先安装 iproute2（RPM 系统为 iproute）。"; failed=1; }
    done
    command -v sysctl >/dev/null 2>&1 || { ui_err '缺少命令 sysctl，请安装 procps 或 procps-ng。'; failed=1; }
    if ! command -v iptables >/dev/null 2>&1 && ! command -v nft >/dev/null 2>&1; then
        ui_err '缺少 iptables 或 nft：tsubasa 的网关模式需要其中之一来做 NAT。'; failed=1
    fi
    (( ! failed )) || return 1
    ip route show default 2>/dev/null | grep -q . || { ui_err '没有默认路由，无法作为出口网关。'; return 1; }
    if ts_subnet_conflict "$subnet"; then
        ui_err "隧道网段 $subnet 与本机现有路由冲突，请换一个网段（--subnet）。"; return 1
    fi
    if [[ $mode == quic ]]; then
        host=${look_site%:*}
        getent ahosts "$host" >/dev/null 2>&1 || { ui_err "伪装站点 $host 无法解析，请换一个 --look-site。"; return 1; }
    fi
    if [[ -e /sys/class/net/tsub0 ]] && ! ui_service_active nexus-tsubasa; then
        ui_err '网卡 tsub0 已存在且不属于本面板的 tsubasa 服务，请先排查后再部署。'; return 1
    fi
    return 0
}

ts_last_error() {
    local out=''
    if [[ $INIT_SYSTEM == systemd ]]; then
        out=$(journalctl -u nexus-tsubasa.service -n 15 --no-pager 2>/dev/null || true)
    else
        out=$(tail -n 15 "$NX_STATE/log/nexus-tsubasa.log" 2>/dev/null || true)
    fi
    [[ -z $out ]] || { ui_info 'tsubasa 最近日志：'; printf '%s\n' "$out" | sed 's/^/    /'; }
}

# The service is only healthy when it stays up past one restart interval,
# owns tsub0 and listens.
ts_service_healthy() {
    local exit_ mode port tcp_port out
    exit_=$(nx_tsubasa_exit)
    mode=$(nx_tsubasa_meta "$exit_" mode || true)
    port=$(nx_tsubasa_port || true)
    tcp_port=$(nx_tsubasa_field "$exit_" tcp-listen || true); tcp_port=${tcp_port#:}
    sleep 2
    ui_service_active nexus-tsubasa || { ui_err 'tsubasa 服务未能启动。'; ts_last_error; return 1; }
    sleep 6
    ui_service_active nexus-tsubasa || { ui_err 'tsubasa 服务启动后又退出。'; ts_last_error; return 1; }
    ip link show tsub0 >/dev/null 2>&1 || { ui_err '服务在运行，但网卡 tsub0 未建立。'; ts_last_error; return 1; }
    out=$(ss -lun 2>/dev/null) || { ui_err '无法检查 UDP 监听状态。'; return 1; }
    if [[ -z $port ]] || ! grep -qE "[:.]${port}[[:space:]]" <<< "$out"; then
        ui_err "服务在运行，但 UDP 端口 $port 未监听。"; ts_last_error; return 1
    fi
    # Only a restored legacy deployment still has a TCP listener.
    if [[ $mode == dual ]]; then
        out=$(ss -ltn 2>/dev/null) || { ui_err '无法检查 TCP 监听状态。'; return 1; }
        if [[ -z $tcp_port ]] || ! grep -qE "[:.]${tcp_port}[[:space:]]" <<< "$out"; then
            ui_err "服务在运行，但 TCP 端口 $tcp_port 未监听。"; ts_last_error; return 1
        fi
    fi
    [[ $mode != quic ]] || ts_look_site_ok 12
    return 0
}

# tsubasa reports a look site it cannot follow with -v only. Read the log.
# $1 = seconds to wait for the first report (0 = report what is already there).
ts_look_site_ok() {
    local wait=${1:-0} i line=''
    for (( i = 0; i <= wait; i += 3 )); do
        if [[ $INIT_SYSTEM == systemd ]]; then
            line=$(journalctl -u nexus-tsubasa.service -n 300 --no-pager 2>/dev/null | grep -F "the look's site" | tail -n 1 || true)
        else
            line=$(grep -F "the look's site" "$NX_STATE/log/nexus-tsubasa.log" 2>/dev/null | tail -n 1 || true)
        fi
        [[ -z $line ]] || break
        (( i + 3 > wait )) || sleep 3
    done
    [[ -n $line ]] || return 0
    if [[ $line == *"answers a QUIC handshake with datagrams"* ]]; then
        ui_ok "伪装站点检查通过  ${line##*server: }"
        return 0
    fi
    ui_warn "伪装站点未通过检查：${line##*server: }"
    ui_info '服务本身可用，但主动探测者可能发现这不是该站点。请换一个提供 HTTP/3 的站点（--look-site）。'
    return 0
}

# ------------------------------------------------------------------------------
# Service
# ------------------------------------------------------------------------------
create_tsubasa_service() {
    local cmd
    cmd=$(nx_service_cmd nexus-tsubasa) || return 1
    nx_guard_service nexus-tsubasa new || return 1
    if [[ $INIT_SYSTEM == systemd ]]; then
        local unit="$NX_SYSTEMD/nexus-tsubasa.service" tmp
        tmp=$(mktemp "$unit.tmp.XXXXXX") || return 1
        cat > "$tmp" <<EOF || { rm -f -- "$tmp"; return 1; }
# NexusNode $NX_ID
[Unit]
Description=NexusNode tsubasa Service
Documentation=${TSUBASA_REPO}
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
ExecStart=${cmd}
Restart=on-failure
RestartSec=5s
KillSignal=SIGTERM
TimeoutStopSec=20s
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE
DeviceAllow=/dev/net/tun rw
NoNewPrivileges=yes
ProtectHome=yes
ProtectControlGroups=yes
RestrictNamespaces=yes
LockPersonality=yes

[Install]
WantedBy=multi-user.target
EOF
        chmod 644 "$tmp" && mv -f -- "$tmp" "$unit" || { rm -f -- "$tmp"; return 1; }
        if [[ ${tx_service:-} == nexus-tsubasa ]]; then tx_unit_written=1; fi
        nx_record "$unit" || return 1
        tx_start_attempted=1
        run_step "注册并启动 nexus-tsubasa 服务" \
            "systemctl daemon-reload && systemctl enable nexus-tsubasa && systemctl restart nexus-tsubasa && sleep 1 && systemctl is-active --quiet nexus-tsubasa"
        return $?
    fi
    local log="$NX_STATE/log/nexus-tsubasa.log" init="$NX_OPENRC/nexus-tsubasa" tmp enable=''
    nx_available "$log" inode || return 1
    if [[ ! -e $log ]]; then
        (umask 077; set -C; : > "$log") || return 1
        nx_record "$log" inode || { rm -f -- "$log"; return 1; }
    fi
    tmp=$(mktemp "$init.tmp.XXXXXX") || return 1
    cat > "$tmp" <<EOF || { rm -f -- "$tmp"; return 1; }
#!/sbin/openrc-run
# NexusNode $NX_ID
name="NexusNode tsubasa Service"
command="${cmd%% *}"
command_args="${cmd#* }"
command_background=true
pidfile="$NX_RUN/nexus-tsubasa-$NX_ID.pid"
output_log="${log}"
error_log="${log}"
retry="TERM/20/KILL/5"

depend() {
    need net
    after firewall
}
EOF
    chmod 755 "$tmp" && mv -f -- "$tmp" "$init" || { rm -f -- "$tmp"; return 1; }
    if [[ ${tx_service:-} == nexus-tsubasa ]]; then tx_unit_written=1; fi
    nx_record "$init" || return 1
    tx_start_attempted=1
    if [[ -d $NX_RUN/openrc ]]; then
        [[ -L /etc/runlevels/default/nexus-tsubasa ]] || enable='rc-update add nexus-tsubasa default && '
        run_step "注册并启动 nexus-tsubasa (OpenRC) 服务" "${enable}rc-service nexus-tsubasa restart && sleep 1 && rc-service nexus-tsubasa status"
        return $?
    fi
    nx_background restart nexus-tsubasa
}

# ------------------------------------------------------------------------------
# Transaction: publish exit.toml + peers.toml + link, start the service, verify.
# Args: work mode port subnet tcp_port name link cert_dir expected_state
# ------------------------------------------------------------------------------
nx_commit_tsubasa() {
    local work=$1 mode=$2 port=$3 subnet=$4 tcp_port=$5
    local name=$6 link=$7 expected=${9:?} current
    [[ $mode != dual && -z $tcp_port && -z ${8:-} ]] || return 1
    local tx_service=nexus-tsubasa tx_start_attempted=0 tx_unit_written=0
    local exit_ peers unit link_file i ok=1 failed=0 was_active=0 was_enabled=0 keep_unit=0
    local -a paths
    exit_=$(nx_tsubasa_exit); peers=$(nx_tsubasa_peers)
    unit="$NX_OPENRC/nexus-tsubasa"; [[ $INIT_SYSTEM != systemd ]] || unit="$NX_SYSTEMD/nexus-tsubasa.service"
    link_file="$NEXUS_DIR/links/tsubasa_${name}.txt"
    current=$(ts_deployment_state) && [[ $current == "$expected" ]] || {
        ui_err '准备期间 tsubasa 配置已变化，已取消部署，请刷新后重试。'; return 1
    }
    nx_guard_service nexus-tsubasa new || return 1
    nx_directory "$NEXUS_DIR/tsubasa" && nx_directory "$NEXUS_DIR/tsubasa/certs" || return 1
    if [[ -f $unit ]]; then
        ui_service_active nexus-tsubasa && was_active=1
        if [[ $INIT_SYSTEM == systemd ]]; then
            case $(systemctl is-enabled nexus-tsubasa.service 2>/dev/null) in
                enabled) was_enabled=1 ;; disabled) ;; *) ui_err '无法确认原服务自启状态。'; return 1 ;;
            esac
        elif [[ -L /etc/runlevels/default/nexus-tsubasa ]]; then was_enabled=1; fi
    fi
    paths=("$exit_" "$peers" "$link_file")
    for i in "${!paths[@]}"; do
        if [[ -e ${paths[i]} || -L ${paths[i]} ]]; then
            nx_available "${paths[i]}" || return 1
        fi
    done
    ts_validate_exit "$work/exit.toml" || return 1
    ts_validate_peers "$work/peers.toml" "$subnet" || return 1
    ensure_tsubasa_binary || return 1
    chmod 600 "$work/exit.toml" "$work/peers.toml" || return 1
    nx_snapshot_file "$unit" "$work/unit" || return 1
    for i in "${!paths[@]}"; do nx_snapshot_file "${paths[i]}" "$work/file-$i" || return 1; done

    if (( ok )); then mv -f "$work/exit.toml" "$exit_" && nx_record "$exit_" || ok=0; fi
    if (( ok )); then mv -f "$work/peers.toml" "$peers" && nx_record "$peers" || ok=0; fi
    if (( ok )); then _nx_tsubasa_save_link "$link_file" "$link" || ok=0; fi
    if (( ok )); then ts_check_config "$NEXUS_BIN/tsubasa-tun" "$exit_" || ok=0; fi
    if (( ok )); then create_tsubasa_service || ok=0; fi
    if (( ok )); then ts_service_healthy || ok=0; fi
    if (( ok )); then
        open_firewall_port "$port" udp || ui_warn "请检查 UDP 端口 $port 的放行状态。"
        # peers.toml now holds one client; every other tsubasa link is stale.
        for i in "$NEXUS_DIR/links"/tsubasa_*.txt; do
            [[ -e $i || -L $i ]] || continue
            [[ $i != "$link_file" ]] || continue
            nx_owned "$i" || continue
            nx_remove "$i" || ui_warn "旧链接未能删除，请到节点管理里手动清理  $i"
        done
        rm -rf -- "$work"
        return 0
    fi

    # Roll back: stop what this transaction started, restore every file, restart the old service.
    if (( tx_start_attempted )); then
        if [[ $INIT_SYSTEM == systemd ]]; then systemctl daemon-reload || failed=1; fi
        if nx_guard_service nexus-tsubasa; then
            if (( ! was_active )) && { [[ $INIT_SYSTEM == systemd ]] || ui_service_active nexus-tsubasa; }; then
                service_ctl stop nexus-tsubasa || failed=1
            fi
            if (( ! was_active )) && [[ $INIT_SYSTEM != systemd ]] && ! nx_clear_crashed_service nexus-tsubasa; then
                failed=1; keep_unit=1
            fi
            if (( ! was_enabled )); then
                if [[ $INIT_SYSTEM == systemd ]]; then
                    systemctl disable nexus-tsubasa.service || failed=1
                elif [[ -d $NX_RUN/openrc && -L /etc/runlevels/default/nexus-tsubasa ]]; then
                    rc-update del nexus-tsubasa default || failed=1
                fi
            fi
        else failed=1; fi
    fi
    for i in "${!paths[@]}"; do nx_restore_file "${paths[i]}" "$work/file-$i" || failed=1; done
    if (( tx_unit_written && ! keep_unit )); then
        nx_restore_file "$unit" "$work/unit" || failed=1
        if [[ $INIT_SYSTEM == systemd ]]; then systemctl daemon-reload || failed=1; fi
        if (( was_active && tx_start_attempted )); then nx_restart_verified nexus-tsubasa || failed=1; fi
    fi
    if (( failed )); then
        nx_keep_recovery "$work"
        ui_err "部署失败，部分资源未能恢复，已保留恢复记录  $work"
        return 2
    fi
    rm -rf -- "$work"
    ui_err '部署失败，已撤销本次 tsubasa 部署。'
    return 1
}

# ------------------------------------------------------------------------------
# Deploy / add client
# ------------------------------------------------------------------------------
ts_valid_client_name() {
    [[ $1 =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || { ui_err "客户端名称非法: $1 (只能是小写字母、数字和连字符，最长 32 位)"; return 1; }
    [[ $1 != *-tcp ]] || { ui_err "客户端名称不能以 -tcp 结尾：该后缀保留给旧配置迁移。"; return 1; }
}

ts_next_client_name() {
    local n=1 name
    while (( n <= 64 )); do
        name="node$n"
        nx_tsubasa_clients | grep -Fxq "$name" || { printf '%s' "$name"; return 0; }
        (( ++n ))
    done
    return 1
}

ts_next_client_ip() {
    local subnet=$1 n ip last net
    net=$(ts_subnet_network "$subnet") || return 1
    last=$(( (1 << (32 - ${net#*/})) - 1 ))
    local -A used=()
    while IFS= read -r ip; do [[ -n $ip ]] && used[$ip]=1; done < <(
        for n in $(nx_tsubasa_clients); do nx_tsubasa_client_field "$n" ips || true; done | tr ',' '\n')
    # Offsets from the network address: 0 network, 1 exit, 2 first client, last broadcast.
    for (( n = 2; n < last; n++ )); do
        ip=$(ts_subnet_host "$net" "$n")
        [[ -z ${used[$ip]+x} ]] || continue
        printf '%s\n' "$ip"; return 0
    done
    return 1
}

# Echoes the server address form ("10.9.0.1/24") of a free subnet.
ts_pick_subnet() {
    local want=${1:-} net cand
    if [[ -n $want ]]; then
        net=$(ts_subnet_network "$want") || return 1
        ts_subnet_conflict "$net" && { ts_err "隧道网段 $want 与本机现有路由冲突，请换一个网段（--subnet）。"; return 1; }
        printf '%s/%s' "$(ts_subnet_host "${net%/*}" 1)" "${net#*/}"
        return 0
    fi
    for cand in "$TSUBASA_DEFAULT_SUBNET" 10.10.0.1/24 10.20.0.1/24 172.31.0.1/24 192.168.99.1/24; do
        net=${cand%/*}
        ts_subnet_conflict "$cand" && continue
        printf '%s' "$cand"; return 0
    done
    ts_err '找不到不与本机路由冲突的隧道网段，请用 --subnet 指定。'
    return 1
}

ts_valid_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

# Default to a random high port (no host port probe). Pressing Enter uses it directly;
# typing a port overrides it for NAT/assigned ranges; typing 0 cancels.
ts_ask_deploy_port() {
    local proto=$1 out_var=$2 exclude=${3:-} def_port value
    while :; do
        def_port=$(( RANDOM % 50000 + 10000 ))
        [[ $def_port != "$exclude" ]] && break
    done
    while :; do
        ui_ask "$proto 端口（直接输入指定端口，0 取消）" "$def_port" value "回车随机" || return 1
        [[ $value != 0 ]] || return 2
        ts_valid_port "$value" || { ui_warn '请输入 1–65535 之间的端口号，不含前导零。'; continue; }
        if [[ $value == "$exclude" ]]; then ui_warn 'TCP 和 UDP 需使用不同的端口。'; continue; fi
        printf -v "$out_var" '%s' "$value"
        return 0
    done
}

tui_tsubasa_deploy() (
    local mode=$1 udp_port='' tcp_port='' rc=0 NX_INPUT_EOF_STATUS=1
    ts_require_root && ts_gateway_preflight || return 1
    [[ $mode != dual ]] || { ui_err '313.34 已取消双入口。'; return 1; }
    ts_ask_deploy_port UDP udp_port || rc=$?
    if (( rc == 2 )); then ui_info '已取消部署。'; return 0; fi
    (( rc == 0 )) || return 1
    ui_info "将使用 UDP $udp_port"
    install_base_deps || return 1
    deploy_tsubasa_node "$mode" "$udp_port" '' '' '' '' '' "$tcp_port"
)

# Usage: deploy_tsubasa_node [udp|quic|faketcp] [port] [subnet] [client] [sni] [look_site] [max_rate] [tcp_port] [policy]
deploy_tsubasa_node() (
    local NX_INPUT_EOF_STATUS=1
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    local mode=${1:-udp} port=${2:-} subnet_want=${3:-} client=${4:-} sni=${5:-} look_site=${6:-}
    local max_rate=${7:-} tcp_port=${8:-} policy=${9:-create}

    case "$mode" in udp|quic|faketcp) ;; *) ui_err "未知 tsubasa 模式: $mode (可选: udp | quic | faketcp)"; return 1 ;; esac
    ts_valid_port "$port" || { ui_err '请用 --port 指定 UDP 端口（1–65535）。'; return 1; }
    [[ -z $tcp_port && -z $sni ]] || { ui_err '313.34 不支持独立 TCP 端口或 --sni。'; return 1; }
    [[ $policy == create || $policy == replace ]] || policy=create
    local expected
    expected=$(ts_deployment_state) || { ui_err '现有 tsubasa 配置缺失或归属不明，请先检查。'; return 1; }
    if [[ $expected != empty ]]; then
        if [[ $policy == replace ]]; then
            nx_confirm '重新部署会重写 exit.toml 与 peers.toml，所有已有客户端的链接都会失效。' || return 0
        else
            ui_err 'tsubasa 已部署。请用 nx add tsubasa-client <名称> 增加客户端，或加 --replace 重新部署。'
            return 1
        fi
    fi
    ts_require_root && ts_gateway_preflight || return 1

    ts_notice

    local pub_ip url_ip
    pub_ip=$(get_public_ip)
    [[ -n $pub_ip ]] || { ui_err '无法获取服务器公网 IP。'; return 1; }
    url_ip=$(format_ip_for_url "$pub_ip")

    local subnet; subnet=$(ts_pick_subnet "$subnet_want") || return 1
    # Nothing above may leak UI text into the captured value.
    [[ $subnet =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]{1,2}$ ]] || { ui_err '无法确定隧道网段，请用 --subnet 指定。'; return 1; }
    [[ -n $client ]] || client=node1
    ts_valid_client_name "$client" || return 1
    # A replace rewrites peers.toml, so the same name may be reused there.
    if [[ $policy == create ]] && nx_tsubasa_clients | grep -Fxq "$client"; then ui_err "客户端 $client 已存在，请换一个名称。"; return 1; fi

    if [[ $mode == quic ]]; then
        [[ -n $look_site ]] || look_site=$TSUBASA_DEFAULT_LOOK_SITE
        look_site=${look_site,,}
        [[ $look_site =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+(:[1-9][0-9]{0,4})?$ ]] ||
            { ui_err "伪装站点格式应为 域名 或 域名:端口: $look_site"; return 1; }
        [[ $look_site == *:* ]] || look_site="${look_site}:443"
        (( 10#${look_site##*:} <= 65535 )) || { ui_err '伪装站点端口超出范围。'; return 1; }
    fi
    if [[ -n $max_rate ]]; then
        ts_valid_rate "$max_rate" || { ui_err "无效 --max-rate: $max_rate (示例 100M、1G)"; return 1; }
    fi

    ts_preflight "$mode" "$subnet" "$look_site" || return 1

    local pass ip link snippet work net
    pass=$(openssl rand -hex 16) || { ui_err '生成客户端密码失败。'; return 1; }
    net=$(ts_subnet_network "$subnet") || return 1
    ip=$(ts_subnet_host "$net" 2)
    link=$(ts_render_link "$mode" "$url_ip" "$port" "$pass" "$client" "$sni" "$look_site" "$tcp_port") || return 1

    nx_with_lock nx_prepare_tsubasa_deploy || return 1
    work=$(umask 077 && mktemp -d "$NEXUS_DIR/tsubasa/.tx.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    ts_render_exit "$work/exit.toml" "$mode" "$port" "$subnet" "$sni" "$look_site" "$max_rate" "$tcp_port" || return 1
    ts_render_peers "$work/peers.toml" "$client" "$pass" "$ip" || return 1
    # Finish the short locked commit or rollback before accepting cancellation.
    trap ':' INT TERM HUP
    trap - EXIT
    local tx_rc=0
    nx_with_lock nx_commit_tsubasa "$work" "$mode" "$port" "$subnet" "$tcp_port" \
        "$client" "$link" '' "$expected" || tx_rc=$?
    # 2 keeps a recovery record; 1 means nothing was changed, so drop the staging directory.
    if (( tx_rc == 1 )) && [[ -d $work ]]; then rm -rf -- "$work"; fi
    (( tx_rc == 0 )) || return "$tx_rc"

    snippet=$(ts_render_client_snippet "$mode" "$client" "$ip" "$subnet" "$link")
    ts_print_card "$mode" "$pub_ip" "$port" "$subnet" "$client" "$snippet" "$tcp_port" "$sni" "$look_site" "$ip"
)

ts_print_card() {
    local mode=$1 pub_ip=$2 port=$3 subnet=$4 name=$5 snippet=$6 tcp_port=$7 sni=$8 look_site=$9 ip=${10:-}
    local title
    case "$mode" in
        udp) title='tsubasa · UDP + 混淆' ;;
        quic) title='tsubasa · QUIC 伪装' ;;
        faketcp) title='tsubasa · UDP / fake-TCP 自适应' ;;
    esac
    ui_layout
    printf '\n  %s✓ 部署完成%s  %s%s%s\n' "$C_GREEN" "$C_RESET" "$C_BOLD" "$title" "$C_RESET"
    ui_rule
    printf '  %s服务地址  %s%s\n' "$C_GRAY" "$C_RESET" "$pub_ip"
    printf '  %sUDP 端口  %s%s\n' "$C_GRAY" "$C_RESET" "$port"
    [[ $mode != quic ]] || printf '  %s伪装站点  %s%s\n' "$C_GRAY" "$C_RESET" "$look_site"
    printf '  %s隧道网段  %s%s  客户端 %s = %s\n' "$C_GRAY" "$C_RESET" "$subnet" "$name" "$ip"
    ui_info '节点管理 5 → 3：查看、复制 yamabiko.toml 或显示二维码。'
    if [[ $NON_INTERACTIVE == true ]]; then
        printf '\n  %s客户端配置 yamabiko.toml%s\n%s\n' "$C_BOLD" "$C_RESET" "$snippet"
    fi
    printf '  %s客户端下载  %s%s\n' "$C_GRAY" "$C_RESET" "${TSUBASA_CLIENT_REPO}/releases"
    printf '  %s保存为 yamabiko.toml 后以管理员身份运行  yamabiko -config yamabiko.toml%s\n' "$C_GRAY" "$C_RESET"
    printf '\n'
    ui_rule
    ui_warn "$TSUBASA_NOTICE"
    ui_info "$TSUBASA_LIMITS"
    printf '\n'
}

# Compare both files under the write lock, not just the state at the prompt.
ts_deployment_state() {
    local exit_ peers
    exit_=$(nx_tsubasa_exit); peers=$(nx_tsubasa_peers)
    if [[ ! -e $exit_ && ! -L $exit_ && ! -e $peers && ! -L $peers ]]; then
        printf empty; return 0
    fi
    [[ -f $exit_ && -f $peers ]] && nx_owned "$exit_" && nx_owned "$peers" &&
        nx_signature "$exit_" && nx_signature "$peers"
}

ts_check_runtime_files() {
    local exit_ file
    exit_=$(nx_tsubasa_exit)
    local -a files=("$NEXUS_BIN/tsubasa-tun" "$exit_" "$(nx_tsubasa_peers)")
    if [[ $(nx_tsubasa_meta "$exit_" mode) == dual ]]; then files+=("$NEXUS_DIR"/tsubasa/certs/{cert,key}.pem); fi
    for file in "${files[@]}"; do
        nx_owned "$file" || { ui_err "文件未登记或已变更，已取消操作  $file"; return 1; }
    done
}

nx_prepare_tsubasa_deploy() {
    nx_guard_service nexus-tsubasa new &&
        nx_directory "$NEXUS_DIR/tsubasa" && nx_directory "$NEXUS_DIR/tsubasa/certs"
}

ts_require_deployment() {
    nx_tsubasa_deployed && return 0
    if nx_tsubasa_has_config; then
        ui_err 'tsubasa 配置不完整或已变更，请检查 exit.toml 和 peers.toml。'
    else
        ui_err 'tsubasa 尚未部署。'
    fi
    return 1
}

# Usage: add_tsubasa_client [name]
add_tsubasa_client() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock add_tsubasa_client "$@"; return $?; fi
    local want=${1:-} name pass ip link subnet mode port sni look_site tcp_port pub_ip url_ip count
    ts_require_deployment || return 1
    nx_guard_service nexus-tsubasa || return 1
    local exit_; exit_=$(nx_tsubasa_exit)
    ts_check_runtime_files || return 1
    [[ $(ts_version "$NEXUS_BIN/tsubasa-tun") == "$TSUBASA_VERSION" ]] || { ui_err '请先运行 nx upgrade tsubasa。'; return 1; }
    mode=$(nx_tsubasa_meta "$exit_" mode) || { ui_err '服务配置缺少模式标记，无法生成链接。'; return 1; }
    [[ $mode != dual ]] || { ui_err '请先执行 nx upgrade tsubasa 迁移旧双入口。'; return 1; }
    subnet=$(nx_tsubasa_field "$exit_" tun-addr) || { ui_err '服务配置缺少隧道网段。'; return 1; }
    port=$(nx_tsubasa_port) || { ui_err '服务配置缺少监听端口。'; return 1; }
    sni=$(nx_tsubasa_meta "$exit_" sni || true)
    look_site=$(nx_tsubasa_field "$exit_" look-site || true)
    tcp_port=$(nx_tsubasa_field "$exit_" tcp-listen || true); tcp_port=${tcp_port#:}
    pub_ip=$(get_public_ip)
    [[ -n $pub_ip ]] || { ui_err '无法获取服务器公网 IP。'; return 1; }
    url_ip=$(format_ip_for_url "$pub_ip")

    if [[ -n $want ]]; then
        ts_valid_client_name "$want" || return 1
        if nx_tsubasa_clients | grep -Fxq "$want"; then ui_err "客户端 $want 已存在，请换一个名称。"; return 1; fi
        name=$want
    else
        name=$(ts_next_client_name) || { ui_err '客户端数量已达上限 64。'; return 1; }
        if [[ $NON_INTERACTIVE != true ]]; then
            ui_ask "客户端名称" "$name" name "默认"
            ts_valid_client_name "$name" || return 1
            if nx_tsubasa_clients | grep -Fxq "$name"; then ui_err "客户端 $name 已存在，请换一个名称。"; return 1; fi
        fi
    fi
    count=$(nx_tsubasa_clients | wc -l)
    (( count < 64 )) || { ui_err '客户端数量已达上限 64。'; return 1; }
    pass=$(openssl rand -hex 16) || { ui_err '生成客户端密码失败。'; return 1; }
    ip=$(ts_next_client_ip "$subnet") || { ui_err "隧道网段 $subnet 已没有可用地址。"; return 1; }
    link=$(ts_render_link "$mode" "$url_ip" "$port" "$pass" "$name" "$sni" "$look_site" "$tcp_port") || { ui_err '无法生成节点链接。'; return 1; }
    ui_info '新增客户端会重启 tsubasa 服务，其余客户端会短暂断开。'
    local rc=0
    _nx_tsubasa_peers_commit add "$name" "$pass" "$ip" "$link" || rc=$?
    (( rc == 0 )) || return "$rc"
    ui_ok "已新增 tsubasa 客户端 $name ($ip)"
    ui_info '节点管理 5 → 3：查看、复制 yamabiko.toml 或显示二维码。'
    if [[ $NON_INTERACTIVE == true ]]; then
        printf '\n  %s客户端配置 yamabiko.toml%s\n' "$C_BOLD" "$C_RESET"
        ts_render_client_snippet "$mode" "$name" "$ip" "$subnet" "$link"
    fi
}

# ------------------------------------------------------------------------------
# Rebuild the client config from the managed pair, never from a newly detected
# public address. This keeps the exported profile identical to the original.
ts_show_client() {
    if (( NX_LOCK_HELD == 0 )); then nx_with_lock ts_show_client "$@"; return $?; fi
    local name=$1 file exit_ mode subnet ip
    ts_valid_client_name "$name" || return 1
    file="$NEXUS_DIR/links/tsubasa_${name}.txt"
    nx_verify_node_link "$file" || { ui_err '找不到该客户端，或链接与当前配置不符。'; return 1; }
    exit_=$(nx_tsubasa_exit)
    mode=$(nx_tsubasa_meta "$exit_" mode) && subnet=$(nx_tsubasa_field "$exit_" tun-addr) &&
        ip=$(nx_tsubasa_client_field "$name" ips) || return 1
    local profile
    profile=$(ts_render_client_snippet "$mode" "$name" "$ip" "$subnet" "$(<"$file")" "${2:-}") || return 1
    if [[ ${3:-} == --qr ]]; then
        ui_print_qr "$profile" toml
    else
        printf '%s\n' "$profile"
    fi
}

ts_links_cli() {
    local name=${1:-} pref='' format='' flag
    if [[ -n $name && $name != --* ]]; then shift; else name=''; fi
    for flag in "$@"; do
        case "$flag" in
            --tcp) ui_err '313.34 已取消独立 TCP 入口，请使用 UDP 配置。'; return 1 ;;
            --qr) [[ -z $format ]] || return 1; format=--qr ;;
            *) ui_err '用法  nx links tsubasa [名称] [--qr]'; return 1 ;;
        esac
    done
    ts_require_deployment || return 1
    if [[ -z $name ]]; then
        local -a clients=()
        mapfile -t clients < <(nx_tsubasa_clients)
        (( ${#clients[@]} == 1 )) || { ui_err '请指定一个已有的客户端名称。'; return 1; }
        name=${clients[0]}
    fi
    ts_show_client "$name" "$pref" "$format"
}

# Change only the listener and the authority of verified exported nodes. Keep the
# credential file, public hosts (including bracketed IPv6) and per-mode queries.
_ts_change_port_locked() (
    local new=$1 expected=$2 old file mode names name work i failed=0 active=0 attempted=0 keep=0
    local -a paths
    ts_valid_port "$new" && ts_require_deployment && nx_guard_service nexus-tsubasa && ts_check_runtime_files || return 1
    [[ $(ts_deployment_state) == "$expected" && -n $expected ]] || { ui_err '部署已变化，请刷新后重试。'; return 1; }
    file=$(nx_tsubasa_exit); old=$(nx_tsubasa_port) || return 1
    ts_valid_port "$old" || return 1
    [[ $new != "$old" ]] || { ui_info '端口没有变化。'; return 0; }
    mode=$(nx_tsubasa_meta "$file" mode) || return 1
    [[ $mode != dual && $(ts_version "$NEXUS_BIN/tsubasa-tun") == "$TSUBASA_VERSION" ]] || { ui_err '请先升级到面板指定版本。'; return 1; }
    names=$(nx_tsubasa_clients) || return 1
    paths=("$file")
    umask 077
    work=$(mktemp -d "$NEXUS_DIR/tsubasa/.tx.XXXXXX") || return 1
    trap 'if (( ! keep )); then rm -rf -- "$work"; fi' EXIT
    sed -E "/^[[:space:]]*listen[[:space:]]*=/s/:${old}([^0-9]|$)/:${new}\\1/" "$file" > "$work/new-0" || return 1
    [[ $(nx_tsubasa_field "$work/new-0" listen) == ":$new" ]] && ts_validate_exit "$work/new-0" &&
        ts_check_config "$NEXUS_BIN/tsubasa-tun" "$work/new-0" || return 1
    while IFS= read -r name; do
        [[ -n $name ]] || continue
        ts_valid_client_name "$name" || return 1
        file="$NEXUS_DIR/links/tsubasa_${name}.txt"
        nx_tsubasa_verify_link "$file" || { ui_err "客户端 $name 配置失效，未改动端口。"; return 1; }
        i=${#paths[@]}; paths+=("$file")
        sed "s/:${old}[?]/:${new}?/" "$file" > "$work/new-$i" || return 1
    done <<< "$names"
    for i in "${!paths[@]}"; do nx_snapshot_file "${paths[i]}" "$work/file-$i" || return 1; done
    ui_service_active nexus-tsubasa && active=1
    trap ':' INT TERM HUP
    for i in "${!paths[@]}"; do
        mv -f -- "$work/new-$i" "${paths[i]}" && nx_record "${paths[i]}" || { failed=1; break; }
        if (( i )); then nx_tsubasa_verify_link "${paths[i]}" || { failed=1; break; }; fi
    done
    if (( ! failed && active )); then
        attempted=1
        nx_restart_verified nexus-tsubasa && ts_service_healthy || failed=1
    fi
    if (( failed )); then
        failed=0
        for i in "${!paths[@]}"; do nx_restore_file "${paths[i]}" "$work/file-$i" || failed=1; done
        if (( attempted )); then nx_restart_verified nexus-tsubasa && ts_service_healthy || failed=1; fi
        if (( failed )); then
            keep=1; nx_keep_recovery "$work"
            ui_err "改端口失败，回退未完成，请核对恢复文件  $work"; return 2
        fi
        ui_err '改端口失败，已恢复原配置。'; return 1
    fi
    open_firewall_port "$new" udp || ui_warn "请检查 UDP $new 的放行状态。"
    ui_ok "UDP $old → $new · 已更新所有客户端配置，密码和隧道地址不变。"
    ui_info '请同步修改设备上的端口，或到 5 → 3 → 2 重新扫码。请核对云防火墙与 NAT 映射，旧端口规则未删除。'
    if (( ! active )); then ui_info '原服务未运行，已保持停止状态。'; fi
)

tui_tsubasa_change_port() (
    local expected old value NX_INPUT_EOF_STATUS=1
    ts_require_root && ts_require_deployment || return 1
    expected=$(ts_deployment_state) && old=$(nx_tsubasa_port) || return 1
    while :; do
        ui_ask "新 UDP 端口（当前 $old，回车或 0 取消）" '' value || return 1
        [[ -n $value && $value != 0 ]] || return 0
        ts_valid_port "$value" && break
        ui_warn '请输入 1–65535 之间的端口号，不含前导零。'
    done
    [[ $value != "$old" ]] || { ui_info '端口没有变化。'; return 0; }
    nx_confirm "UDP $old → $value，运行中的服务会重启，所有设备需更新端口。" || return 0
    nx_with_lock _ts_change_port_locked "$value" "$expected"
)

# Panel
# ------------------------------------------------------------------------------
tui_tsubasa_menu() {
    local choice
    ui_title "tsubasa · v${TSUBASA_VERSION}"
    if nx_tsubasa_deployed; then
        local n
        n=$(nx_tsubasa_clients | wc -l)
        ui_info "已部署 · ${n} 个客户端 · UDP $(nx_tsubasa_port 2>/dev/null || echo '?')"
        ui_info '查看配置、扫码或删除客户端，请到 5 → 3「节点管理」。'
        ui_option 1 '新增客户端' '分配独立的隧道地址'
        ui_option 2 '升级 tsubasa' '面板固定版本'
        ui_option 3 '修改监听端口' '保留客户端、密码和隧道地址'
        ui_menu_read 1 choice
        case "$choice" in
            1) add_tsubasa_client ;;
            2) upgrade_tsubasa_binary ;;
            3) tui_tsubasa_change_port ;;
            0) return ;;
            *) ui_warn '无效选项' ;;
        esac
    elif nx_tsubasa_has_config; then
        ui_warn 'tsubasa 配置不完整或已变更，请检查 exit.toml 和 peers.toml。'
    else
        ui_info '面向高丢包 / 乱序 / UDP 受限链路的隧道出口，需搭配 yamabiko 客户端。'
        ui_option 1 'UDP + 混淆' '默认，最省事' default
        ui_option 2 'QUIC 伪装' '端口看起来像访问一个真实站点'
        ui_option 3 'UDP / fake-TCP 自适应' 'UDP 不通时自动换 fake-TCP'
        ui_option 4 '升级 tsubasa' '面板固定版本'
        ui_menu_read 1 choice
        case "$choice" in
            1) tui_tsubasa_deploy udp ;;
            2) tui_tsubasa_deploy quic ;;
            3) tui_tsubasa_deploy faketcp ;;
            4) upgrade_tsubasa_binary ;;
            0) return ;;
            *) ui_warn '无效选项' ;;
        esac
    fi
    ui_pause
}

ts_doctor() {
    local fix=${1:-false} exit_ mode port
    exit_=$(nx_tsubasa_exit)
    if [[ ! -f $exit_ ]]; then
        if [[ -e $(nx_tsubasa_peers) || -e $NX_OPENRC/nexus-tsubasa || -e $NX_SYSTEMD/nexus-tsubasa.service ]]; then
            ui_warn 'tsubasa 服务缺少 exit.toml，请检查安装。'; return 1
        fi
        return 0
    fi
    if [[ $fix == true ]] && (( NX_LOCK_HELD == 0 )); then nx_with_lock ts_doctor true; return $?; fi
    nx_guard_service nexus-tsubasa && ts_check_runtime_files || return 1
    mode=$(nx_tsubasa_meta "$exit_" mode || true); port=$(nx_tsubasa_port || true)
    if [[ $fix == true ]]; then
        service_ctl restart nexus-tsubasa || { ui_warn 'tsubasa 重启失败'; return 1; }
        ts_service_healthy || return 1
    fi
    if ui_service_active nexus-tsubasa; then ui_ok "tsubasa 运行中 (${mode:-?} · UDP ${port:-?})"
    else
        ui_warn 'tsubasa 未运行'
        if [[ -n $(nx_tsubasa_residue) ]]; then ui_warn '发现同名网络规则或网卡，请人工核对归属。'; fi
        return 1
    fi
    if [[ $mode == quic ]]; then ts_look_site_ok 0; fi
    return 0
}
