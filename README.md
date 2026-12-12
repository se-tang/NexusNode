<div align="center">
  <a href="https://github.com/se-tang/NexusNode">
    <img src="./assets/logo.svg" alt="NexusNode" width="520" />
  </a>

  <h1>NexusNode</h1>
  <p><strong>在一个 SSH 终端里管理 Xray-core 和 sing-box</strong></p>
  <p>两套内核可以单独部署，也可以同时运行。打开 <code>nx</code>，就能查看各内核的运行状态和节点数量，以及 WARP 和 SOCKS5 出口状态。</p>

  <p>
    <img src="https://img.shields.io/badge/NexusNode-v2.0-5964C9?style=flat-square" alt="NexusNode v2.0" />
    <img src="https://img.shields.io/badge/1-Xray--core-A78BFA?style=flat-square" alt="1 Xray-core" />
    <img src="https://img.shields.io/badge/2-sing--box-31C5D8?style=flat-square" alt="2 sing-box" />
    <img src="https://img.shields.io/badge/Linux-systemd%20%2F%20OpenRC-334155?style=flat-square" alt="Linux · systemd / OpenRC" />
  </p>

  <p>
    <a href="#start">快速开始</a>　·　<a href="#panel">面板预览</a>　·　<a href="#cores">协议对照</a>　·　<a href="#ops">日常运维</a>
  </p>
</div>

<a name="start"></a>

## 🚀 快速开始

在 Linux 服务器上以 **root** 身份打开 Bash。远程安装需要 `curl` 和 `tar`，可先查看 [安装脚本](./install.sh)。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/se-tang/NexusNode/main/install.sh)
```

首次运行会安装到 `/opt/NexusNode/managed/` 并打开面板。以后输入 `nx` 或 `nexus` 即可进入。如果旧面板已有安装标识，但发现新版后只提示重跑命令，请先执行一次上方命令。之后就能在面板内更新。

<a name="panel"></a>

## 🖥️ 双核面板

<p align="center">
  <img src="./assets/terminal.png" width="760" alt="NexusNode 双核面板示例，Xray-core 保存了 2 个节点，sing-box 保存了 1 个节点" />
</p>

紫色的 **`1`** 进入 Xray-core，青色的 **`2`** 进入 sing-box。图中数据为示例。**运行状态**来自服务检查，**节点数**来自本机保存的分享链接，即使服务停止，已保存的节点仍会计入总数。

<details>
<summary>📱 手机 SSH 效果 · 终端不足 64 列时自动切换</summary>

<p align="center">
  <img src="./assets/terminal-mobile.png" width="390" alt="窄屏面板示例，Xray-core 正在运行，sing-box 已停止，两套内核分行显示" />
</p>

窄屏下每个内核占一行，菜单编号不变。设置 `NO_COLOR=1` 可关闭彩色输出。

</details>

| 想做什么 | 面板按键 |
| --- | --- |
| 部署节点 | `1` 或 `2`，再选下方对应的协议编号 |
| 查看服务状态与日志 | `3` → `4` |
| 网络性能调优 | `3` → `5`，查看 BBR、默认队列和出口队列 |
| 查看节点链接或删除指定节点 | `4` 查看，进入后按 `d` 删除 |
| [面板更新](assets/terminal-update.png) | `U` 查看版本、立即更新或切换自动更新 |
| 退出或返回上一级 | `0` |

**面板更新** · 每次按 `U` 或 `u` 进入更新页都会立即检查稳定版，页内按 `1` 可再次检查。发现新版后按 **`2` 立即更新**，完成后自动打开新版面板。按 `3` 可开启或关闭自动更新，默认仅提醒。

主面板会在上次成功检查满 6 小时后，于下次打开时后台检查。进入更新页或手动复查成功后，6 小时从这次检查重新计算。更新只替换管理脚本，保留节点配置，不重启运行中的服务。

截图中的版本号仅作演示。默认版核对官方源码的 SHA-256，签名版还会验证发布签名。详见[发布配置](docs/panel-release.md)。

<a name="cores"></a>

## 🧩 协议对照

表格按二级菜单的实际顺序排列。主菜单直接回车进入 Xray-core。进入内核菜单后，回车选择该列的**默认项**。

| 编号 | 🟣 `1`　Xray-core | 🔵 `2`　sing-box |
| :---: | --- | --- |
| `1` | **VLESS · TCP + Reality（Vision）** `vision` | VLESS · TCP + Reality `reality` |
| `2` | VLESS · XHTTP + Reality `xhttp` | **Hysteria 2** `hy2` |
| `3` | VLESS · TCP + TLS（Vision） `tcp-tls` | TUIC v5 `tuic` |
| `4` | VLESS · WebSocket + TLS `ws-tls` | AnyTLS `anytls` |
| `5` | VLESS · gRPC + TLS `grpc-tls` | Shadowsocks-2022 `ss2022` |
| `6` | Trojan · TCP 或 gRPC + TLS `trojan` | SOCKS5 / HTTP `mixed` |

Xray-core 的 `3` 至 `6` 需要自有域名。sing-box 的 `6` 在同一端口提供 SOCKS5 和 HTTP 服务。已有节点的 **SOCKS5 出口** 可在 `3` → `6` 设置，在 `3` → `7` 确认后清除。

<details>
<summary>☁️ 自有域名与 Cloudflare 回源证书</summary>

Xray-core 会先检查该域名已有的证书。没有可复用的证书时，脚本根据域名解析情况选择签发方式。

| 域名状态 | 脚本行为 |
| --- | --- |
| 直接解析到服务器 | 使用 acme.sh 申请证书。独立验证需要服务器的 TCP 80 端口可用。 |
| 检测到 Cloudflare 代理 | 生成自签名回源证书。脚本会提示使用 Full，自签名证书无法通过 Full (strict) 校验。 |

如果站点要求严格校验证书，请先确认回源证书受信任，再切换代理状态。

</details>

<a name="ops"></a>

## 🧰 日常运维

`nx` 与 `nexus` 接受相同参数。下面用 `nx` 展示常用操作。

| 操作 | 命令 | 说明 |
| --- | --- | --- |
| 查看帮助 | `nx --help` | 查看子命令和可选参数 |
| 汇总节点 | `nx links` | 打印本机保存的分享链接，请勿公开输出 |
| 管理 WARP | `nx warp enable` / `nx warp disable` | 开启或关闭 WARP 分流 |
| 管理 SOCKS5 出口 | `nx socks` / `nx socks off` | 交互输入出口信息，或清除配置 |
| 检查系统 | `nx doctor` | 查看系统时间、服务和网络参数 |
| 尝试修复 | `nx doctor --fix` | 尝试校时并重启已部署的节点服务 |
| 网络调优 | `nx tune` | `nx tune status` 只查看，`nx tune restore` 可恢复 |

<details>
<summary>⚡ 网络性能调优 · 工具箱 3 → 5</summary>

打开页面不会改变网络。先看当前拥塞控制和出口队列，选择方案后核对变更，按回车取消。应用需要 `sysctl` 和 `flock`。显示出口队列还需要 `ip` 和 `tc`。

- **BBR + FQ** 只调整拥塞控制和默认队列，也可选择 FQ_CODEL 或 FQ_PIE。保留当前网卡队列，不更换内核。
- **温和 / 高吞吐** 同时调整 TCP 收发上限。按内存分档，温和档目标为 4–32 MiB，高吞吐档为 8–64 MiB。保留更高的原始上限。高吞吐档可能增加内存压力。
- **UDP / QUIC** 单独调整系统套接字收发上限。内存不超过 128 MiB 时跳过缓冲调优。

调优影响整个系统。原值与开机配置一起记录在 `/etc/sysctl.d/99-nexusnode-tuning.conf`。恢复和卸载时保留外部修改。旧版诊断没有保存历史原值，恢复范围从本次调优开始。旧面板如未显示新入口，请重新执行一次顶部安装命令。

</details>

<details>
<summary>⌨️ 用命令行选择内核与协议</summary>

协议表中每一项末尾的英文短名都是命令行参数。命令行里的 `singbox` 不带连字符。

| 命令 | 对应面板选择 |
| --- | --- |
| `nx add xray vision` | `1` → `1`，也是 `nx add xray` 的默认选择 |
| `nx add xray xhttp` | `1` → `2` |
| `nx add singbox hy2` | `2` → `2`，也是 `nx add singbox` 的默认选择 |
| `nx add singbox tuic` | `2` → `3` |

</details>

<details>
<summary>🔎 查看源码</summary>

- [安装引导](./install.sh) · [菜单与 CLI](./nexus.sh) · [终端渲染](./lib/ui.sh)
- [Xray-core](./core/xray.sh) · [sing-box](./core/singbox.sh) · [环境与服务](./lib/env.sh) · [网络与证书](./lib/net.sh)
- [WARP](./modules/warp.sh) · [SOCKS5 出口](./modules/socks_out.sh) · [诊断](./modules/doctor.sh) · [网络调优](./modules/tune.sh)

</details>

<details>
<summary>📱 客户端项目</summary>

[v2rayN](https://github.com/2dust/v2rayN) · [Karing](https://github.com/KaringX/karing) · [Hiddify](https://github.com/hiddify/hiddify-app) · [Clash Verge Rev](https://github.com/clash-verge-rev/clash-verge-rev) · Shadowrocket · Stash · Surge

</details>
