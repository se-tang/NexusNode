<div align="center">
  <a href="https://github.com/se-tang/NexusNode">
    <img src="./assets/logo.svg" width="320" alt="NexusNode" />
  </a>
  <h1>NexusNode</h1>
  <p><strong>Xray-core、sing-box 与 tsubasa，单独部署或同时运行。</strong></p>
  <p>
    <img src="https://img.shields.io/badge/NexusNode-v2.0-5964C9?style=flat-square" alt="NexusNode v2.0" />
    <img src="https://img.shields.io/badge/1-Xray--core-A78BFA?style=flat-square" alt="1 Xray-core" />
    <img src="https://img.shields.io/badge/2-sing--box-31C5D8?style=flat-square" alt="2 sing-box" />
    <img src="https://img.shields.io/badge/3-tsubasa-439877?style=flat-square" alt="3 tsubasa" />
    <img src="https://img.shields.io/badge/Linux-systemd%20%2F%20OpenRC-334155?style=flat-square" alt="Linux · systemd / OpenRC" />
  </p>
  <p><a href="#cores">🧩 选协议</a>　·　<a href="#panel">🖥️ 看面板</a>　·　<a href="#ops">🧰 打开工具箱</a></p>
</div>

<a id="start"></a>

## 安装面板

部署 tsubasa 前，请先确认服务器支持 TUN 和 `CAP_NET_ADMIN`。详见 [tsubasa 部署与客户端配置](docs/tsubasa.md)。

在装有 `curl` 和 `tar` 的 Linux 服务器上，以 `root` 身份在 Bash 中运行。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/se-tang/NexusNode/main/install.sh)
```

首次运行自动打开面板。以后输入 `nx` 或 `nexus`，按 <kbd>0</kbd> 返回或退出。

<a id="cores"></a>

## 先选内核，再选协议

🟣 <kbd>1</kbd> → <kbd>2</kbd>　用 Xray-core 部署 **XHTTP**。

🔵 <kbd>2</kbd> → <kbd>2</kbd>　用 sing-box 部署 **Hysteria 2**。

| 键 | ① Xray-core | ② sing-box |
| :---: | --- | --- |
| <kbd>1</kbd> | **VLESS · TCP + Reality** | VLESS · TCP + Reality |
| <kbd>2</kbd> | VLESS · XHTTP + Reality | **Hysteria 2** |
| <kbd>3</kbd> | VLESS · TCP + TLS | TUIC v5 |
| <kbd>4</kbd> | VLESS · WebSocket + TLS | AnyTLS |
| <kbd>5</kbd> | VLESS · gRPC + TLS | Shadowsocks-2022 |
| <kbd>6</kbd> | Trojan · TCP / gRPC + TLS | SOCKS5 / HTTP |

回车选择该列的**粗体项**。Xray-core 的第 3–6 项需要自有域名。

🟢 <kbd>3</kbd> → <kbd>1</kbd>　用 tsubasa 部署 **UDP + 混淆** 隧道出口，客户端用 yamabiko。首次部署手填 UDP 端口；双入口（`3 → 2`）再填 TCP 端口。NAT 主机请填服务商分配的端口。

<details>
<summary>🟢 tsubasa 是什么？四种模式怎么选？</summary>

tsubasa 是 [AFK-in-RL](https://github.com/AFK-in-RL/tsubasa) 写的隧道协议，面向高丢包、乱序、UDP 受限的链路。服务端部署在这台服务器上，客户端用 [yamabiko](https://github.com/AFK-in-RL/yamabiko)。按 <kbd>3</kbd> 进入后选模式：

| 键 | 模式 | 适用场景 |
| :---: | --- | --- |
| <kbd>1</kbd> | **UDP + 混淆** | 默认，最省事 |
| <kbd>2</kbd> | UDP + TCP 回退 | UDP 被完全封锁时改走 TCP |
| <kbd>3</kbd> | QUIC 伪装 | 端口看起来像访问一个真实站点 |
| <kbd>4</kbd> | UDP / fake-TCP 自适应 | UDP 不通时自动换 fake-TCP |

已有部署时，按 `3 → 1` 新增客户端。按 `5 → 3` 查看或复制完整的 `yamabiko.toml`，也可以直接扫码导入。每台设备应使用独立客户端，保留分配的 `tun-addr`。配置含密码，请勿公开。

需要支持 TUN 的 Linux x86_64 / arm64 服务器。服务以 root 运行并管理转发与 NAT。增删客户端会短暂重启服务。详见 [前置条件、模式与常见问题](docs/tsubasa.md)。

tsubasa 采用 PolyForm Noncommercial 1.0.0 许可：非商业使用免费，商业使用需向作者申请许可。面板只从官方发布页下载二进制，不分发、不修改。

</details>

<details>
<summary>🌐 Xray-core 第 3–6 项怎么配证书？</summary>

脚本优先复用已有证书。域名直连服务器时，用 acme.sh 签发，独立验证需要 TCP 80 端口。启用 Cloudflare 代理时，脚本会生成自签名回源证书，适用于 Full 模式。Full (strict) 需要受信任的回源证书。

</details>

<a id="panel"></a>

## `nx` 主面板

主菜单按 `1` 部署 Xray-core、`2` 部署 sing-box、`3` 部署 tsubasa。下图展示 Xray-core 和 sing-box 的运行状态，菜单编号以当前面板为准。

<p align="center">
  <img src="./assets/terminal.png" width="720" alt="NexusNode 主面板，两套内核同时运行，共保存 3 个节点" />
</p>

<p align="center"><a href="./assets/terminal-mobile.png">📱 手机 SSH</a>　·　<a href="./assets/terminal-update.png">🔄 更新页面</a></p>

🔗 **节点管理**　按 `5` 后选 `1` Xray-core、`2` sing-box 或 `3` tsubasa。进入分组只显示节点名称，不展开连接凭据。

| 操作 | Xray-core / sing-box | tsubasa |
| --- | --- | --- |
| `1` 查看 / 复制 | 节点分享链接 | 完整 `yamabiko.toml` |
| `2` 显示二维码 | 节点分享链接 | 完整配置，默认 UDP |
| `3` / `4` | — | 双入口的 TCP 优先配置 / 二维码 |
| `d` / `c` | 删除节点 / 清理失效链接 | 删除客户端 / 清理失效记录 |
| `u` / `x` | 升级 / 卸载当前内核 | 升级 / 卸载 tsubasa |

单节点查看和扫码无需再选编号。文本页按 `1` 请求复制到本地剪贴板，需 SSH 终端支持并允许 OSC 52；不支持时可手动选中正文。删除需要选择编号并确认，删除最后一个节点会同时卸载对应内核。

🔄 **更新面板**　按 <kbd>U</kbd> 立即检查，有新版按 <kbd>2</kbd> 安装，按 <kbd>3</kbd> 切换自动更新。

<a id="ops"></a>

## 按 `4` 打开工具箱

| 功能 | 工具箱按键 |
| --- | --- |
| ☁️ WARP 分流 | <kbd>1</kbd> 开启　<kbd>2</kbd> 关闭 |
| 🩺 系统诊断 | <kbd>3</kbd> 检查并选择修复 |
| 📋 服务日志 | <kbd>4</kbd> 查看状态和日志 |
| ⚡ 网络调优 | <kbd>5</kbd> 选择 BBR、TCP 或 UDP 方案 |
| 🔀 SOCKS5 出口 | <kbd>6</kbd> 设置　<kbd>7</kbd> 清除 |

<details>
<summary>⚡ BBR、TCP 和 UDP 怎么选？</summary>

- **BBR + FQ** 调整拥塞控制和默认队列，保留当前网卡队列。 默认队列不可调时，面板跳过 FQ，仍可单独开启 BBR。
- **TCP** 可选温和或高吞吐，按内存调整收发缓冲上限。高吞吐档需要更多内存。
- **UDP / QUIC** 单独调整套接字缓冲上限。内存不超过 128 MB 时跳过缓冲调优。

调优影响整台服务器。用 `nx tune status` 查看现状，`nx tune restore` 恢复调优前的参数。

</details>

<details>
<summary>⌨️ 常用命令速查</summary>

| 操作 | 命令 |
| --- | --- |
| VLESS · Vision | `nx add xray vision` |
| VLESS · XHTTP | `nx add xray xhttp` |
| Hysteria 2 | `nx add singbox hy2` |
| TUIC v5 | `nx add singbox tuic` |
| tsubasa 出口 | `nx add tsubasa udp --port 47776`，双入口用 `dual --port 47776 --tcp-port 47777` |
| tsubasa 新增客户端 | `nx add tsubasa-client <名称>` |
| 查看 tsubasa 客户端配置 | `nx links tsubasa [名称] [--tcp] [--qr]`，单客户端免填名称。面板 `5 → 3 → 2` 显示配置码，`5 → 3 → 4` 显示 TCP 优先配置码 |
| 单独更新 tsubasa | `nx upgrade tsubasa`（常规 `nx upgrade` 不包含它） |
| 卸载 tsubasa 和全部客户端 | `nx rm tsubasa` |
| 查看链接 | `nx links` 显示 Xray / sing-box 链接及 tsubasa 配置导出命令 |
| WARP 分流 | `nx warp enable` / `nx warp disable` |
| SOCKS5 出口 | `nx socks` / `nx socks off` |
| 系统诊断 | `nx doctor` / `nx doctor --fix` |
| 网络调优 | `nx tune` |
| 更新内核 | `nx upgrade` / `nx upgrade geo` |

Xray 或 sing-box 重装已有节点时，请用 `--port` 指定端口并加 `--replace` 确认覆盖。原分享链接会失效。Hy2 重装默认保留原跳跃设置，传入 `--hop off` 可关闭。

**tsubasa 例外**：`--replace` 会在二次确认后重建整套出口，使所有旧链接失效。只想加设备请用 `nx add tsubasa-client <名称>`。

运行 `nx --help` 查看完整参数。

</details>

---

<div align="center">

**NexusNode v2.0** · [安装脚本](./install.sh) · [更新说明](docs/panel-release.md)

Linux · systemd / OpenRC

</div>
