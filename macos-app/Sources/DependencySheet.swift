import SwiftUI

struct DependencySheet: View {
    @ObservedObject var vm: AdminViewModel
    @ObservedObject var manager: DependencyManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.blue.opacity(0.14))
                        .frame(width: 34, height: 34)
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.blue)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("运行环境与依赖管理")
                        .font(.title3.weight(.semibold))
                    Text("自动检测所需命令行工具与客户端，缺失项支持通过 Homebrew 一键自动安装")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task { await manager.refreshAll() }
                } label: {
                    Label("重新检测", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .disabled(manager.isRefreshing || manager.isAutoInstalling)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)

            Divider()

            List {
                ForEach(DependencyKind.allCases) { kind in
                    let st = manager.state(for: kind)
                    HStack(spacing: 12) {
                        statusIcon(for: st)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(kind.displayName)
                                    .font(.body.weight(.semibold))
                                if kind.isCore {
                                    Text("核心")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.blue)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.blue.opacity(0.12), in: Capsule())
                                } else {
                                    Text("按需")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.12), in: Capsule())
                                }
                            }

                            Text(kind.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            if st.isInstalled {
                                Text("\(st.version.isEmpty ? "已安装" : st.version) · \(st.path)")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Spacer()

                        if st.isInstalling {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("安装中...")
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                            }
                        } else if st.isInstalled {
                            Text("已就绪")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.green.opacity(0.12), in: Capsule())
                        } else if kind == .homebrew {
                            Link("官网安装", destination: URL(string: "https://brew.sh")!)
                                .font(.caption)
                        } else {
                            Button("自动安装") {
                                Task {
                                    await manager.install(kind) { level, msg in
                                        vm.appendLog(hostId: nil, level: level, message: msg)
                                    }
                                    vm.syncInventoryFiles()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(manager.isAutoInstalling || !manager.state(for: .homebrew).isInstalled)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .listStyle(.inset)

            Divider()

            HStack {
                Toggle(
                    "执行任务或启动时若缺少依赖自动安装",
                    isOn: Binding(
                        get: { vm.autoInstallDependencies },
                        set: { vm.setAutoInstallDependencies($0) }
                    )
                )
                .toggleStyle(.checkbox)
                .font(.caption)

                Spacer()

                let missingAll = manager.missingInstallableDependencies
                if !missingAll.isEmpty {
                    Button("一键安装全部缺失项 (\(missingAll.count))") {
                        Task {
                            _ = await manager.ensureInstalled(missingAll, autoInstall: true) { level, msg in
                                vm.appendLog(hostId: nil, level: level, message: msg)
                            }
                            vm.syncInventoryFiles()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.isAutoInstalling || !manager.state(for: .homebrew).isInstalled)
                }

                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 650, height: 470)
        .onAppear {
            Task { await manager.refreshAll() }
        }
    }

    @ViewBuilder
    private func statusIcon(for st: DependencyState) -> some View {
        if st.isInstalling {
            ProgressView()
                .frame(width: 22, height: 22)
        } else if st.isInstalled {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
                .frame(width: 22)
        } else {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
                .frame(width: 22)
        }
    }
}
