#!/usr/bin/env bash
# ==============================================================================
# NexusNode v2.0 One-Key Bootstrap Installer
# ==============================================================================
set -eo pipefail

[[ $EUID -ne 0 ]] && printf "\033[38;5;196m✖\033[0m 请使用 root 权限运行此脚本 (sudo -i)\n" && exit 1

REPO_TAR_URL="https://github.com/se-tang/NexusNode/archive/refs/heads/main.tar.gz"
REPO_ATOM_URL="https://github.com/se-tang/NexusNode/commits/main.atom"
INSTALL_DIR="/opt/NexusNode/managed"

fetch_remote_sha() {
    local sha=""
    if command -v git >/dev/null 2>&1; then
        sha="$(git ls-remote https://github.com/se-tang/NexusNode.git refs/heads/main 2>/dev/null | awk '{print $1}' | head -n 1 || true)"
    fi
    if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
        sha="$(curl -fsSL --connect-timeout 3 --max-time 5 "$REPO_ATOM_URL" 2>/dev/null | grep -m 1 -oE '[0-9a-f]{40}' || true)"
    fi
    if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
        echo "$sha"
    fi
}

download_and_exec() {
    local sha="${1:-}"
    shift || true
    if ! command -v curl >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
        printf "\033[38;5;196m✖\033[0m 缺少 curl 或 tar，无法拉取 NexusNode。\n"
        exit 1
    fi
    local stage
    if [[ $sha =~ ^[0-9a-f]{40}$ ]]; then REPO_TAR_URL="https://github.com/se-tang/NexusNode/archive/$sha.tar.gz"; fi
    stage=$(mktemp -d) || exit 1
    trap 'rm -rf -- "$stage"' EXIT
    if curl -fsSL --connect-timeout 5 --max-time 30 "$REPO_TAR_URL" | tar -xz -C "$stage" --strip-components=1; then
        printf '%s\n' "$sha" > "$stage/.version"
        source "$stage/lib/ui.sh"
        source "$stage/lib/ownership.sh"
        nx_install_app "$stage" || { ui_err '安装失败，已保留无法确认归属的文件。'; exit 1; }
        rm -rf -- "$stage"
        trap - EXIT
        exec bash "${INSTALL_DIR}/nexus.sh" "$@"
    else
        printf "\033[38;5;196m✖\033[0m 拉取 NexusNode 失败，请检查网络连接。\n"
        exit 1
    fi
}

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
if [[ -z "$DIR" || ! -f "$DIR/nexus.sh" || ! -f "$DIR/lib/ui.sh" || ! -f "$DIR/core/xray.sh" || ! -f "$DIR/core/singbox.sh" || ! -f "$DIR/core/tsubasa.sh" ]]; then
    if [[ ${1:-} == uninstall || ${1:-} == rm ]]; then
        [[ -f $INSTALL_DIR/lib/cleanup.sh ]] || { echo '未找到受管理的安装，已保留旧版资源。'; exit 1; }
        exec bash "$INSTALL_DIR/nexus.sh" "$@"
    fi
    # Managed panels handle stable updates themselves, including when offline.
    if [[ -f $INSTALL_DIR/lib/update.sh && -f $INSTALL_DIR/nexus.sh && -f $INSTALL_DIR/modules/tune.sh ]] &&
        grep -q "^PANEL_KEY='[A-Za-z0-9]" "$INSTALL_DIR/lib/update.sh"; then
        exec bash "$INSTALL_DIR/nexus.sh" "$@"
    fi
    printf '  正在安装 NexusNode 管理面板…\n'
    download_and_exec "$(fetch_remote_sha)" "$@"
fi

chmod +x "${DIR}/nexus.sh" 2>/dev/null || true
exec bash "${DIR}/nexus.sh" "$@"
