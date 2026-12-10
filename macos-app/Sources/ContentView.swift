import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var vm: AdminViewModel

    @MainActor
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            summaryStrip
            Divider()

            HSplitView {
                hostListPane
                    .frame(minWidth: 450, idealWidth: 510, maxWidth: 640)

                logConsolePane
                    .frame(minWidth: 430, maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $vm.showingAddSheet) {
            AddHostSheet(vm: vm)
        }
        .sheet(item: $vm.editingHost) { host in
            EditHostSheet(vm: vm, originalHost: host)
        }
        .sheet(isPresented: $vm.showingServiceTokenSheet) {
            ServiceTokenSheet(vm: vm)
        }
        .sheet(isPresented: $vm.showingDependencySheet) {
            DependencySheet(vm: vm, manager: vm.dependencyManager)
        }
        .alert("确认重启建议重启的云主机？", isPresented: $vm.showingRebootConfirm) {
            Button("取消", role: .cancel) {
                vm.pendingRebootTargets = []
            }
            Button("立即重启 (\(vm.pendingRebootTargets.count) 台)", role: .destructive) {
                vm.confirmReboot()
            }
        } message: {
            let names = vm.pendingRebootTargets.map(\.displayName).joined(separator: "、")
            Text("即将重启：\(names)\n\n重启期间 Cloudflare Tunnel SSH 会短暂断开，Ansible 将自动等待云主机恢复上线并校验内核状态。")
        }
    }

    // MARK: - Top Header Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.96, green: 0.50, blue: 0.12),
                                Color(red: 0.10, green: 0.45, blue: 0.92)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 38, height: 38)
                Image(systemName: "cloud.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text("CF VPS 综合管理面板")
                        .font(.headline)
                    serviceTokenBadge
                    dependencyBadge
                }
                Text("Cloudflare Tunnel + Ansible 运维 · 一键 Terminal SSH & Windows App RDP")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Toggle("清理无用依赖", isOn: $vm.autoRemovePackages)
                .toggleStyle(.checkbox)
                .font(.caption)
                .disabled(vm.isRunning)
                .help("升级时自动执行 apt autoremove & autoclean")

            Button {
                vm.showingAddSheet = true
            } label: {
                Label("添加主机", systemImage: "plus")
            }
            .disabled(vm.isRunning)

            Button {
                vm.runPingCheck()
            } label: {
                Label("测试连接", systemImage: "bolt.horizontal")
            }
            .disabled(vm.isRunning || vm.selectedHosts.isEmpty)
            .help("通过 Cloudflare Tunnel 验证 SSH 连接、Sudo 权限与待重启状态")

            Menu {
                ForEach(TunnelProtocol.allCases) { proto in
                    Button("批量切换为 \(proto.rawValue) 协议\(proto == .auto ? " (默认)" : "")") {
                        vm.runSwitchProtocol(to: proto)
                    }
                }
            } label: {
                Label("隧道协议", systemImage: "arrow.left.arrow.right.circle")
            }
            .disabled(vm.isRunning || vm.selectedHosts.isEmpty)
            .help("批量切换已选云主机的 Cloudflare Tunnel 传输协议 (默认 auto，可选 quic / http2)")

            Button {
                vm.requestRebootSuggestedHosts()
            } label: {
                Label("一键重启 (\(vm.rebootRequiredCount))", systemImage: "power")
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(vm.isRunning || vm.rebootRequiredCount == 0)
            .help(
                vm.rebootRequiredCount > 0
                    ? "一键重启所有标记为「建议重启」的云主机并等待恢复上线"
                    : "当前暂无标记为「建议重启」的主机（升级或测试连接后自动检测）"
            )

            if vm.isRunning {
                Button(role: .destructive) {
                    vm.stopCurrentTask()
                } label: {
                    Label("停止执行", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else {
                Button {
                    vm.runUpgrade()
                } label: {
                    Label("一键升级 (\(vm.selectedHosts.count) 台)", systemImage: "arrow.triangle.2.circlepath")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.selectedHosts.isEmpty)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var serviceTokenBadge: some View {
        Button {
            vm.showingServiceTokenSheet = true
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(vm.serviceToken.isConfigured ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(vm.serviceToken.isConfigured ? "Service Token 已就绪" : "配置 Service Token")
                    .font(.caption2.weight(.medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (vm.serviceToken.isConfigured ? Color.green : Color.orange).opacity(0.13),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .help(
            vm.serviceToken.isConfigured
                ? "点击修改统一的 Cloudflare Access Service Token (\(vm.serviceToken.maskedClientId))"
                : "点击填写统一的 Cloudflare Access Client ID 与 Client Secret"
        )
    }

    private var dependencyBadge: some View {
        let mgr = vm.dependencyManager
        let ready = mgr.allCoreReady && mgr.missingInstallableDependencies.isEmpty
        let coreReady = mgr.allCoreReady

        return Button {
            vm.showingDependencySheet = true
        } label: {
            HStack(spacing: 4) {
                if mgr.isAutoInstalling {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Circle()
                        .fill(ready ? Color.green : (coreReady ? Color.blue : Color.red))
                        .frame(width: 6, height: 6)
                }
                Text(mgr.isAutoInstalling ? "正在安装依赖..." : (ready ? "环境依赖完整" : (coreReady ? "核心就绪 · 可选缺失" : "缺少核心依赖")))
                    .font(.caption2.weight(.medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (ready ? Color.green : (coreReady ? Color.blue : Color.red)).opacity(0.12),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .help("点击查看并自动安装 Ansible、cloudflared、sshpass 与 Windows App 依赖")
    }

    // MARK: - Summary Strip

    private var summaryStrip: some View {
        HStack(spacing: 12) {
            SummaryMetricTile(
                title: "已选云主机",
                value: "\(vm.selectedHosts.count) / \(vm.hosts.count)",
                subtitle: vm.activeRDPTunnelCount > 0 ? "活跃 RDP 隧道 \(vm.activeRDPTunnelCount) 个" : "CF Tunnel 并发运维",
                icon: "desktopcomputer",
                tint: .blue
            )

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("执行总进度", systemImage: "gauge.with.dots.needle.67percent")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(vm.isRunning ? "耗时 \(vm.formattedElapsed)" : (vm.elapsedSeconds > 0 ? "上次耗时 \(vm.formattedElapsed)" : "就绪"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(vm.isRunning ? .blue : .secondary)
                }
                HStack(spacing: 10) {
                    ProgressView(value: vm.overallProgress)
                        .tint(vm.failedCount > 0 ? .orange : .blue)
                    Text("\(Int((vm.overallProgress * 100).rounded()))%")
                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                        .frame(width: 42, alignment: .trailing)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            SummaryMetricTile(
                title: "已完成主机",
                value: "\(vm.completedCount)",
                subtitle: "升级 / 检测 / 重启",
                icon: "checkmark.seal.fill",
                tint: .green
            )

            SummaryMetricTile(
                title: "失败 / 需重启",
                value: "\(vm.failedCount) / \(vm.rebootRequiredCount)",
                subtitle: vm.rebootRequiredCount > 0 ? "部分主机建议重启" : "运行状态统计",
                icon: "exclamationmark.triangle.fill",
                tint: vm.failedCount > 0 ? .red : (vm.rebootRequiredCount > 0 ? .orange : .secondary)
            )
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    // MARK: - Left Host List Pane

    private var hostListPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("主机列表 (\(vm.hosts.count))")
                    .font(.subheadline.weight(.semibold))

                Spacer()

                if !vm.hosts.isEmpty {
                    Button("全选") { vm.setAllSelected(true) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(vm.isRunning)

                    Text("·").foregroundStyle(.tertiary)

                    Button("全不选") { vm.setAllSelected(false) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(vm.isRunning)

                    Text("·").foregroundStyle(.tertiary)
                }

                Button {
                    vm.showingServiceTokenSheet = true
                } label: {
                    Label("Token", systemImage: "key")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("设置统一的 Cloudflare Access Service Token")

                Text("·").foregroundStyle(.tertiary)

                Button {
                    vm.openConfigFolder()
                } label: {
                    Label("Ansible 目录", systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("在 Finder 中打开生成的 inventory.ini 与 Playbook")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Divider()

            if vm.hosts.isEmpty {
                emptyHostsPlaceholder
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(vm.hosts) { host in
                            HostRowCard(
                                host: host,
                                state: vm.runtimeStates[host.id] ?? HostRuntimeState(),
                                rdpStatus: vm.rdpStatuses[host.id] ?? .stopped,
                                isFocused: vm.focusedHostId == host.id,
                                isRunningGlobal: vm.isRunning,
                                onToggleSelect: { vm.toggleSelection(for: host.id) },
                                onFocusToggle: {
                                    if vm.focusedHostId == host.id {
                                        vm.focusedHostId = nil
                                    } else {
                                        vm.focusedHostId = host.id
                                    }
                                },
                                onConnectSSH: { vm.connectTerminalSSH(for: host) },
                                onConnectRDP: { vm.connectWindowsAppRDP(for: host) },
                                onStopRDP: { vm.stopRDPTunnel(for: host) },
                                onRunSingle: {
                                    vm.focusedHostId = host.id
                                    vm.runUpgrade(onlyHost: host)
                                },
                                onPingSingle: {
                                    vm.focusedHostId = host.id
                                    vm.runPingCheck(onlyHost: host)
                                },
                                onRebootSingle: {
                                    vm.focusedHostId = host.id
                                    vm.requestRebootSingleHost(host)
                                },
                                onSwitchProtocol: { proto in
                                    vm.focusedHostId = host.id
                                    vm.runSwitchProtocol(to: proto, onlyHost: host)
                                },
                                onEdit: { vm.editingHost = host },
                                onDelete: { vm.removeHost(host) }
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var emptyHostsPlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "network.badge.shield.half.filled")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)

            Text("尚未添加云主机")
                .font(.title3.weight(.semibold))

            Text("先配置统一的 Cloudflare Service Token，再添加主机 SSH 域名与可选 RDP 域名。\n支持一键打开 macOS 终端 SSH、Windows App RDP 以及 Ansible 批量升级。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                if !vm.serviceToken.isConfigured {
                    Button {
                        vm.showingServiceTokenSheet = true
                    } label: {
                        Label("配置 Service Token", systemImage: "key.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

                Button {
                    vm.showingAddSheet = true
                } label: {
                    Label("添加第一台主机", systemImage: "plus.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Right Real-Time Log Console

    private var logConsolePane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "terminal.fill")
                    .foregroundStyle(.secondary)
                if let focusedId = vm.focusedHostId,
                   let host = vm.hosts.first(where: { $0.id == focusedId }) {
                    Text("实时日志：\(host.displayName)")
                        .font(.subheadline.weight(.semibold))
                    Button("显示全部主机") {
                        vm.focusedHostId = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Text("实时运维日志 (全部主机)")
                        .font(.subheadline.weight(.semibold))
                }

                Spacer()

                Toggle("自动滚动", isOn: $vm.autoScrollLogs)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Button {
                    vm.copyLogsToClipboard()
                    vm.copiedToast = true
                    Task {
                        try? await Task.sleep(for: .milliseconds(1500))
                        vm.copiedToast = false
                    }
                } label: {
                    Label(vm.copiedToast ? "已复制" : "复制", systemImage: vm.copiedToast ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    vm.clearLogs()
                } label: {
                    Label("清空", systemImage: "trash")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(vm.filteredLogs) { entry in
                            logRow(entry)
                                .id(entry.id)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(red: 0.08, green: 0.09, blue: 0.12))
                .onChange(of: vm.filteredLogs.count) { _, _ in
                    guard vm.autoScrollLogs, let lastId = vm.filteredLogs.last?.id else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func logRow(_ entry: LogEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.timeFormatter.string(from: entry.timestamp))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.38))

            if let hostName = entry.hostName {
                Text("[\(hostName)]")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.cyan.opacity(0.9))
            }

            Text(entry.message)
                .font(.system(size: 12, weight: entry.level == .step ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(logTextColor(for: entry.level))
                .textSelection(.enabled)
        }
    }

    private func logTextColor(for level: LogLevel) -> Color {
        switch level {
        case .info:
            return Color.white.opacity(0.88)
        case .step:
            return Color(red: 0.45, green: 0.82, blue: 1.0)
        case .detail:
            return Color.white.opacity(0.65)
        case .success:
            return Color(red: 0.35, green: 0.92, blue: 0.55)
        case .warning:
            return Color(red: 1.0, green: 0.80, blue: 0.32)
        case .error:
            return Color(red: 1.0, green: 0.42, blue: 0.42)
        }
    }
}

// MARK: - Subviews

private struct SummaryMetricTile: View {
    let title: String
    let value: String
    let subtitle: String
    let icon: String
    let tint: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(tint)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(.callout, design: .rounded).weight(.bold))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 178)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct HostRowCard: View {
    let host: VPSHost
    let state: HostRuntimeState
    let rdpStatus: RDPTunnelStatus
    let isFocused: Bool
    let isRunningGlobal: Bool
    let onToggleSelect: () -> Void
    let onFocusToggle: () -> Void
    let onConnectSSH: () -> Void
    let onConnectRDP: () -> Void
    let onStopRDP: () -> Void
    let onRunSingle: () -> Void
    let onPingSingle: () -> Void
    let onRebootSingle: () -> Void
    let onSwitchProtocol: (TunnelProtocol) -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Toggle("", isOn: Binding(get: { host.isSelected }, set: { _ in onToggleSelect() }))
                    .labelsHidden()
                    .disabled(isRunningGlobal)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(host.displayName)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)

                        if host.useCloudflareSSH {
                            Button {
                                presentHostProtocolMenu(current: host.tunnelProtocol, onSelect: onSwitchProtocol)
                            } label: {
                                HStack(spacing: 3) {
                                    Text(host.tunnelBadgeLabel)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isRunningGlobal)
                            .help("点击切换该主机 Cloudflare Tunnel 传输协议（默认 auto，可选 quic / http2）")
                        }

                        if !host.osInfo.isEmpty {
                            Text(host.osInfo)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }

                        if state.rebootRequired {
                            let tooltip = !state.rebootReason.isEmpty
                                ? state.rebootReason
                                : (!state.rebootPackages.isEmpty ? "涉及软件包: \(state.rebootPackages.joined(separator: ", "))" : "系统检测到待生效内核或核心库更新，建议重启")
                            Text("建议重启")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                                .help(tooltip)
                        }
                    }

                    Text("SSH: \(host.sshConnectionLabel)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if host.hasValidRDP {
                        HStack(spacing: 6) {
                            Text("RDP: \(host.rdpConnectionLabel)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            if let port = rdpStatus.activePort {
                                Text(verbatim: "127.0.0.1:\(port)")
                                    .font(.system(.caption2, design: .monospaced).weight(.medium))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.green.opacity(0.12), in: Capsule())
                            }
                        }
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 6) {
                        if state.phase.isRunning {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(state.phase.badgeText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(state.phase.badgeColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(state.phase.badgeColor.opacity(0.12), in: Capsule())
                    }

                    // One-Click SSH & RDP Quick Launch Icons
                    HStack(spacing: 6) {
                        Button {
                            onConnectSSH()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "terminal.fill")
                                Text("SSH")
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.blue.opacity(0.13), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .foregroundStyle(.blue)
                        }
                        .buttonStyle(.plain)
                        .help("一键打开 macOS 自带终端连接 SSH (\(host.sshConnectionLabel))")

                        if host.hasValidRDP {
                            HStack(spacing: 2) {
                                Button {
                                    onConnectRDP()
                                } label: {
                                    HStack(spacing: 4) {
                                        if case .starting = rdpStatus {
                                            ProgressView()
                                                .controlSize(.mini)
                                        } else {
                                            Image(systemName: "display")
                                        }
                                        Text("RDP")
                                    }
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        (rdpStatus.isRunning ? Color.green : Color.purple).opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .foregroundStyle(rdpStatus.isRunning ? .green : .purple)
                                }
                                .buttonStyle(.plain)
                                .help("一键打开 Windows App 连接 RDP (\(host.rdpConnectionLabel))")

                                if rdpStatus.isRunning {
                                    Button {
                                        onStopRDP()
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("关闭此主机的本地 RDP 隧道")
                                }
                            }
                        }
                    }
                }
            }

            if state.phase != .idle {
                ProgressView(value: state.progress)
                    .tint(state.phase.badgeColor)
                    .controlSize(.small)
            }

            HStack {
                Text(state.statusDetail)
                    .font(.caption)
                    .foregroundStyle(state.phase == .failed || state.phase == .unreachable ? .red : .secondary)
                    .lineLimit(1)

                Spacer()

                HStack(spacing: 6) {
                    if state.rebootRequired {
                        Button {
                            onRebootSingle()
                        } label: {
                            HStack(spacing: 2) {
                                Image(systemName: "power")
                                Text("重启")
                            }
                            .foregroundStyle(.orange)
                        }
                        .buttonStyle(.borderless)
                        .disabled(isRunningGlobal)
                        .help("重启该建议重启的主机并等待恢复上线")
                    }

                    Button {
                        onPingSingle()
                    } label: {
                        Image(systemName: "bolt.horizontal.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRunningGlobal)
                    .help("测试该主机 SSH 连接与待重启状态")

                    Button {
                        onRunSingle()
                    } label: {
                        Image(systemName: "play.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRunningGlobal)
                    .help("单独升级该主机")

                    Button {
                        onEdit()
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRunningGlobal)
                    .help("编辑主机 SSH / RDP 配置")

                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red.opacity(0.8))
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRunningGlobal)
                    .help("移除主机")
                }
                .font(.caption)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isFocused ? Color.accentColor.opacity(0.09) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    isFocused ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.16),
                    lineWidth: isFocused ? 1.5 : 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture {
            onFocusToggle()
        }
    }
}

@MainActor
private final class ProtocolMenuTarget: NSObject {
    let onSelect: (TunnelProtocol) -> Void

    init(onSelect: @escaping (TunnelProtocol) -> Void) {
        self.onSelect = onSelect
    }

    @objc func selectProtocol(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let proto = TunnelProtocol(rawValue: raw) {
            onSelect(proto)
        }
    }
}

@MainActor
private func presentHostProtocolMenu(
    current: TunnelProtocol,
    onSelect: @escaping (TunnelProtocol) -> Void
) {
    let menu = NSMenu()
    let target = ProtocolMenuTarget(onSelect: onSelect)

    for proto in TunnelProtocol.allCases {
        let title = "切换为 \(proto.rawValue) 协议\(proto == .auto ? " (默认)" : "")"
        let item = NSMenuItem(
            title: title,
            action: #selector(ProtocolMenuTarget.selectProtocol(_:)),
            keyEquivalent: ""
        )
        item.target = target
        item.representedObject = proto.rawValue
        item.state = (proto == current) ? .on : .off
        menu.addItem(item)
    }

    withExtendedLifetime(target) {
        _ = menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}
