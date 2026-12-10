# CF VPS 综合管理面板 (Cloudflare Tunnel + Ansible)

原生 macOS SwiftUI 应用 (`CF VPS Admin.app`)，基于 **Cloudflare Tunnel + Access Service Token** 与 **Ansible**，提供批量运维、一键 SSH 终端和一键 Windows App RDP 远程桌面管理。

## 核心功能

1. **统一 Cloudflare Service Token 配置**：
   - 在面板顶部点击「配置 Service Token」填写 `Client ID` 和 `Client Secret`。
   - 凭据以 `0600` 权限保存，并通过 `TUNNEL_SERVICE_TOKEN_ID` / `TUNNEL_SERVICE_TOKEN_SECRET` 环境变量注入到所有主机的 Ansible、SSH 终端与 RDP 隧道中。
2. **主机管理（SSH + 可选 RDP）**：
   - 支持单台添加、批量文本导入及从 `~/.ssh/config` 自动扫描 `cloudflared` 主机。
   - 每台主机可配置 SSH Tunnel 域名、用户名、端口、密钥/密码认证、可选 Sudo 密码，以及可选的 RDP Tunnel 域名、RDP 用户名/密码/本地端口。
3. **Ansible 批量运维（基于 Cloudflare Tunnel）**：
   - **测试连接**：并发检测 SSH 连通性、Sudo 权限、系统版本、内核版本与 3 层待重启状态检测。
   - **一键升级**：并发执行 `sudo apt update && sudo apt upgrade -y`（可选 `autoremove` 清理无用依赖），实时输出每台主机的升级进度条、可升级列表与日志。
   - **一键重启**：对标记为「建议重启」的主机一键重启，并自动通过 Cloudflare Tunnel 等待 SSH 恢复上线与核验内核。
   - **Tunnel 协议切换**：默认 `auto`，支持在顶部工具栏批量或单台主机卡片一键切换为 `quic`（UDP 7844）或 `http2`（TCP 7844），通过 systemd drop-in (`TUNNEL_TRANSPORT_PROTOCOL`) 平滑切换，若新协议 25 秒内未能建连则自动回滚原配置。
4. **一键连接 SSH / RDP**：
   - **SSH 按钮**：点击直接弹出已连接的 macOS 自带 `Terminal.app`。
   - **RDP 按钮**：配置了 RDP 的主机点击后自动建立 `cloudflared access rdp` 本地转发隧道并弹出已连接的 `Windows App`。
5. **自动检测与安装依赖**：
   - 自动检测 `Homebrew`、`Ansible`、`cloudflared`、`sshpass` 和 `Windows App`。
   - 缺失时可通过 Homebrew 自动安装（或在「环境依赖」面板一键安装）。

## 构建方法

```zsh
chmod +x build.sh
./build.sh
```

构建完成后双击 `CF VPS Admin.app` 即可运行。
