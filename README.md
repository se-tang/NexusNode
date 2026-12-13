<div align="center">
  <a href="https://github.com/se-tang/NexusNode">
    <img src="./assets/logo.svg" width="320" alt="NexusNode" />
  </a>
  <h1>NexusNode</h1>
  <p><strong>Xray-core 与 sing-box，单独部署或同时运行。</strong></p>
  <p>
    <img src="https://img.shields.io/badge/NexusNode-v2.0-5964C9?style=flat-square" alt="NexusNode v2.0" />
    <img src="https://img.shields.io/badge/1-Xray--core-A78BFA?style=flat-square" alt="1 Xray-core" />
    <img src="https://img.shields.io/badge/2-sing--box-31C5D8?style=flat-square" alt="2 sing-box" />
    <img src="https://img.shields.io/badge/Linux-systemd%20%2F%20OpenRC-334155?style=flat-square" alt="Linux · systemd / OpenRC" />
  </p>
  <p><a href="#cores">🧩 选协议</a>　·　<a href="#panel">🖥️ 看面板</a>　·　<a href="#ops">🧰 打开工具箱</a></p>
</div>

<a id="start"></a>

## 安装面板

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

<details>
<summary>🌐 Xray-core 第 3–6 项怎么配证书？</summary>

脚本优先复用已有证书。域名直连服务器时，用 acme.sh 签发，独立验证需要 TCP 80 端口。启用 Cloudflare 代理时，脚本会生成自签名回源证书，适用于 Full 模式。Full (strict) 需要受信任的回源证书。

</details>

<a id="panel"></a>

## `nx` 双核面板

<p align="center">
  <img src="./assets/terminal.png" width="720" alt="NexusNode 主面板，两套内核同时运行，共保存 3 个节点" />
</p>

<p align="center"><a href="./assets/terminal-mobile.png">📱 手机 SSH</a>　·　<a href="./assets/terminal-update.png">🔄 更新页面</a></p>

🔗 **节点管理**　按 <kbd>4</kbd> 查看链接，再按 <kbd>d</kbd> 删除指定节点，按 <kbd>u</kbd> 平滑更新内核。

🔄 **更新面板**　按 <kbd>U</kbd> 立即检查，有新版按 <kbd>2</kbd> 安装，按 <kbd>3</kbd> 切换自动更新。

<a id="ops"></a>

## 按 `3` 打开工具箱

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
| 查看链接 | `nx links` |
| WARP 分流 | `nx warp enable` / `nx warp disable` |
| SOCKS5 出口 | `nx socks` / `nx socks off` |
| 系统诊断 | `nx doctor` / `nx doctor --fix` |
| 网络调优 | `nx tune` |
| 更新内核 | `nx upgrade` / `nx upgrade geo` |

同一内核重装已有节点时，请用 `--port` 指定端口并加 `--replace` 确认覆盖。原分享链接会失效。Hy2 重装默认保留原跳跃设置，传入 `--hop off` 可关闭。

运行 `nx --help` 查看完整参数。

</details>

---

<div align="center">

**NexusNode v2.0** · [安装脚本](./install.sh) · [更新说明](docs/panel-release.md)

Linux · systemd / OpenRC

</div>
