import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum AddHostTab: String, CaseIterable, Identifiable {
    case single = "单台添加"
    case batch = "批量导入"
    case sshConfig = "SSH Config 导入"

    var id: String { rawValue }
}

@MainActor
final class HostFormModel: ObservableObject {
    @Published var selectedTab: AddHostTab = .single

    // Single / Edit Fields
    @Published var name: String = ""
    @Published var sshHostname: String = ""
    @Published var sshUser: String = "ubuntu"
    @Published var sshPortText: String = "22"
    @Published var useCloudflareSSH: Bool = true
    @Published var tunnelProtocol: TunnelProtocol = .auto
    @Published var sshAuthMode: SSHAuthMode = .defaultKey
    @Published var sshKeyPath: String = ""
    @Published var sshPassword: String = ""
    @Published var sudoPassword: String = ""

    // Optional RDP Fields
    @Published var rdpEnabled: Bool = false
    @Published var rdpHostname: String = ""
    @Published var rdpUser: String = "Administrator"
    @Published var rdpPassword: String = ""
    @Published var rdpDomain: String = ""
    @Published var rdpLocalPortText: String = ""
    @Published var rdpFullScreen: Bool = false

    // Batch Fields
    @Published var batchText: String = ""
    @Published var batchUser: String = "ubuntu"
    @Published var batchPortText: String = "22"

    private var loaded = false

    func loadIfNeeded(from host: VPSHost) {
        guard !loaded else { return }
        loaded = true
        name = host.name
        sshHostname = host.sshHostname
        sshUser = host.sshUser
        sshPortText = "\(host.sshPort)"
        useCloudflareSSH = host.useCloudflareSSH
        tunnelProtocol = host.tunnelProtocol
        sshAuthMode = host.sshAuthMode
        sshKeyPath = host.sshKeyPath
        sshPassword = host.sshPassword
        sudoPassword = host.sudoPassword

        rdpEnabled = host.rdpEnabled
        rdpHostname = host.rdpHostname
        rdpUser = host.rdpUser
        rdpPassword = host.rdpPassword
        rdpDomain = host.rdpDomain
        rdpLocalPortText = host.rdpLocalPort > 1024 ? "\(host.rdpLocalPort)" : ""
        rdpFullScreen = host.rdpFullScreen
    }

    func buildDraft(id: UUID = UUID(), base: VPSHost? = nil, suggestedRDPPort: Int) -> VPSHost {
        let sshPort = Int(sshPortText.trimmingCharacters(in: .whitespaces)) ?? 22
        let parsedPort = Int(rdpLocalPortText.trimmingCharacters(in: .whitespaces)) ?? 0
        let finalRdpPort = rdpEnabled ? (parsedPort > 1024 ? parsedPort : suggestedRDPPort) : (base?.rdpLocalPort ?? 0)

        var host = base ?? VPSHost(name: name, sshHostname: sshHostname)
        host.id = id
        host.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        host.sshHostname = sshHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        host.sshUser = cleanUser.isEmpty ? "ubuntu" : cleanUser
        host.sshPort = (sshPort > 0 && sshPort <= 65535) ? sshPort : 22
        host.useCloudflareSSH = useCloudflareSSH
        host.tunnelProtocol = tunnelProtocol
        host.sshAuthMode = sshAuthMode
        host.sshKeyPath = sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        host.sshPassword = sshPassword
        host.sudoPassword = sudoPassword

        host.rdpEnabled = rdpEnabled
        host.rdpHostname = VPSHost.normalizeHostname(rdpHostname)
        host.rdpUser = rdpUser.trimmingCharacters(in: .whitespacesAndNewlines)
        host.rdpPassword = rdpPassword
        host.rdpDomain = rdpDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        host.rdpLocalPort = finalRdpPort
        host.rdpFullScreen = rdpFullScreen
        return host
    }
}

struct AddHostSheet: View {
    @ObservedObject var vm: AdminViewModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = HostFormModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("添加云主机")
                        .font(.title3.weight(.semibold))
                    Text("配置 Cloudflare Tunnel SSH 接入与可选 RDP 远程桌面")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $form.selectedTab) {
                    ForEach(AddHostTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 310)
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()

            Group {
                switch form.selectedTab {
                case .single:
                    HostDetailFormFields(form: form, defaultRDPPortHint: vm.nextAvailableRDPPort())
                case .batch:
                    batchFormView
                case .sshConfig:
                    sshConfigDiscoveryView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack {
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                switch form.selectedTab {
                case .single:
                    Button("添加主机") {
                        let draft = form.buildDraft(suggestedRDPPort: vm.nextAvailableRDPPort())
                        vm.addHost(draft)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSaveSingle)
                    .keyboardShortcut(.defaultAction)

                case .batch:
                    Button("批量导入") {
                        let p = Int(form.batchPortText.trimmingCharacters(in: .whitespaces)) ?? 22
                        _ = vm.importBatchLines(form.batchText, defaultUser: form.batchUser, defaultPort: p)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(form.batchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                case .sshConfig:
                    let count = vm.discoveredSSHHosts.filter { $0.isSelected && !$0.alreadyAdded }.count
                    Button("导入已选 (\(count) 台)") {
                        _ = vm.importDiscoveredSSHHosts()
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(count == 0)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 620, height: 600)
        .onChange(of: form.selectedTab) { _, newValue in
            if newValue == .sshConfig && vm.discoveredSSHHosts.isEmpty && !vm.isLoadingSSHConfig {
                vm.scanSSHConfigForCloudflareHosts()
            }
        }
    }

    private var canSaveSingle: Bool {
        let sshOK = !form.sshHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !sshOK { return false }
        if form.rdpEnabled {
            return !form.rdpHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    private var batchFormView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("每行输入一台云主机，支持可选 rdp= 参数：")
                .font(.callout.weight(.medium))
            Text("ssh-hk1.example.com\n香港节点 ubuntu@ssh-hk1.example.com\n东京Win ubuntu@ssh-jp.example.com rdp=Administrator@rdp-jp.example.com")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))

            TextEditor(text: $form.batchText)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )

            HStack(spacing: 16) {
                HStack(spacing: 6) {
                    Text("默认用户:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("ubuntu", text: $form.batchUser)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                }
                HStack(spacing: 6) {
                    Text("默认端口:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("22", text: $form.batchPortText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                }
                Spacer()
            }
        }
        .padding(20)
    }

    private var sshConfigDiscoveryView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("自动扫描 ~/.ssh/config 中配置了 cloudflared ProxyCommand 的主机")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    vm.scanSSHConfigForCloudflareHosts()
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .disabled(vm.isLoadingSSHConfig)
            }

            if vm.isLoadingSSHConfig {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取 ~/.ssh/config ...")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.discoveredSSHHosts.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("未在 ~/.ssh/config 中发现使用 cloudflared 的主机条目")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach($vm.discoveredSSHHosts) { $item in
                        HStack(spacing: 10) {
                            Toggle("", isOn: $item.isSelected)
                                .labelsHidden()
                                .disabled(item.alreadyAdded)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.alias)
                                        .font(.body.weight(.medium))
                                    if item.alreadyAdded {
                                        Text("已添加")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text("\(item.user)@\(item.hostname):\(item.port)")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                if !item.identityFile.isEmpty {
                                    Text("密钥: \(item.identityFile)")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            }
        }
        .padding(18)
    }
}

struct EditHostSheet: View {
    @ObservedObject var vm: AdminViewModel
    let originalHost: VPSHost
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = HostFormModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("编辑云主机")
                        .font(.title3.weight(.semibold))
                    Text(originalHost.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)

            Divider()

            HostDetailFormFields(
                form: form,
                defaultRDPPortHint: originalHost.rdpLocalPort > 1024 ? originalHost.rdpLocalPort : vm.nextAvailableRDPPort()
            )

            Divider()

            HStack {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存修改") {
                    let updated = form.buildDraft(
                        id: originalHost.id,
                        base: originalHost,
                        suggestedRDPPort: vm.nextAvailableRDPPort()
                    )
                    vm.updateHost(updated)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    form.sshHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    (form.rdpEnabled && form.rdpHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                )
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 600, height: 580)
        .onAppear {
            form.loadIfNeeded(from: originalHost)
        }
    }
}

private struct HostDetailFormFields: View {
    @ObservedObject var form: HostFormModel
    let defaultRDPPortHint: Int

    var body: some View {
        Form {
            Section("基本信息") {
                TextField("主机备注名称 (选填)", text: $form.name, prompt: Text("例如 香港生产节点-1"))
            }

            Section {
                TextField("SSH Tunnel 域名 (必填)", text: $form.sshHostname, prompt: Text("例如 ssh-hk1.example.com 或 ubuntu@ssh-hk1.example.com"))
                    .font(.system(.body, design: .monospaced))
                TextField("SSH 用户名", text: $form.sshUser, prompt: Text("ubuntu"))
                TextField("SSH 端口", text: $form.sshPortText, prompt: Text(verbatim: "22"))
                    .font(.system(.body, design: .monospaced))

                Toggle("通过 Cloudflare Tunnel + 统一 Service Token 连接", isOn: $form.useCloudflareSSH)

                if form.useCloudflareSSH {
                    Picker("Cloudflare Tunnel 协议", selection: $form.tunnelProtocol) {
                        ForEach(TunnelProtocol.allCases) { proto in
                            Text(proto.title).tag(proto)
                        }
                    }
                }

                Picker("SSH 认证方式", selection: $form.sshAuthMode) {
                    ForEach(SSHAuthMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                if form.sshAuthMode == .privateKey {
                    HStack {
                        TextField("私钥路径", text: $form.sshKeyPath, prompt: Text("例如 ~/.ssh/id_ed25519"))
                            .font(.system(.body, design: .monospaced))
                        Button("选择文件...") {
                            choosePrivateKeyFile()
                        }
                    }
                } else if form.sshAuthMode == .password {
                    SecureField("SSH 登录密码", text: $form.sshPassword)
                }

                SecureField("Sudo 密码 (若服务器已配置免密 sudo 可留空)", text: $form.sudoPassword)
            } header: {
                Text("SSH 配置")
            }

            Section {
                Toggle("启用 RDP 远程桌面配置 (可选)", isOn: $form.rdpEnabled)

                if form.rdpEnabled {
                    TextField("RDP Tunnel 域名 (必填)", text: $form.rdpHostname, prompt: Text("例如 rdp-hk1.example.com"))
                        .font(.system(.body, design: .monospaced))
                    TextField("RDP 用户名", text: $form.rdpUser, prompt: Text("例如 Administrator 或 ubuntu"))
                    SecureField("RDP 密码 (选填，连接时自动填入登录)", text: $form.rdpPassword, prompt: Text("选填"))
                    TextField("域 / Domain (选填)", text: $form.rdpDomain, prompt: Text("无域环境留空即可"))
                    TextField("本地转发端口 (选填)", text: $form.rdpLocalPortText, prompt: Text(verbatim: "\(defaultRDPPortHint)"))
                        .font(.system(.body, design: .monospaced))
                    Toggle("以全屏模式打开 Windows App", isOn: $form.rdpFullScreen)
                }
            } header: {
                Text("RDP 配置 (Windows App)")
            } footer: {
                if form.rdpEnabled {
                    Text("点击卡片上的「RDP 桌面」图标时，将自动启动 cloudflared access rdp 隧道并弹出已连接的 Windows App。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func choosePrivateKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.allowedContentTypes = [.item]
        if panel.runModal() == .OK, let url = panel.url {
            form.sshKeyPath = url.path
        }
    }
}
