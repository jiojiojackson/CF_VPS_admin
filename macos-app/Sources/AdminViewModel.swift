import AppKit
import Combine
import Foundation

private final class WeakBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) {
        self.value = value
    }
}

final class StreamLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ chunk: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        var lines: [String] = []
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: 0..<newlineIndex)
            buffer.removeSubrange(0...newlineIndex)
            var text = String(decoding: lineData, as: UTF8.self)
            if text.hasSuffix("\r") {
                text.removeLast()
            }
            lines.append(text)
        }
        return lines
    }

    func flushRemainder() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return nil }
        var text = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll()
        if text.hasSuffix("\r") {
            text.removeLast()
        }
        return text.isEmpty ? nil : text
    }
}

enum RunMode: Equatable, Sendable {
    case ping
    case upgrade
    case reboot
    case switchProtocol(TunnelProtocol)
}

@MainActor
final class AdminViewModel: ObservableObject {
    @Published var hosts: [VPSHost] = []
    @Published var runtimeStates: [UUID: HostRuntimeState] = [:]
    @Published var rdpStatuses: [UUID: RDPTunnelStatus] = [:]
    @Published var logs: [LogEntry] = []
    @Published var focusedHostId: UUID? = nil

    @Published var serviceToken: CloudflareServiceToken = CloudflareServiceToken()
    @Published var autoInstallDependencies: Bool = true

    @Published var isRunning: Bool = false
    @Published var currentMode: RunMode = .upgrade
    @Published var autoRemovePackages: Bool = false
    @Published var autoScrollLogs: Bool = true
    @Published var elapsedSeconds: Int = 0

    @Published var discoveredSSHHosts: [DiscoveredSSHHost] = []
    @Published var isLoadingSSHConfig: Bool = false

    @Published var showingAddSheet: Bool = false
    @Published var editingHost: VPSHost? = nil
    @Published var showingServiceTokenSheet: Bool = false
    @Published var showingDependencySheet: Bool = false
    @Published var copiedToast: Bool = false
    @Published var showingRebootConfirm: Bool = false
    @Published var pendingRebootTargets: [VPSHost] = []

    let dependencyManager = DependencyManager()
    let tunnelLauncher: TunnelLauncher

    private var currentProcess: Process? = nil
    private var keyToHostId: [String: UUID] = [:]
    private var activeHostIds: Set<UUID> = []
    private var timerTask: Task<Void, Never>? = nil
    private var wasCancelledByUser: Bool = false
    private var receivedStatsEvent: Bool = false
    private var cancellables: Set<AnyCancellable> = []

    let appSupportDir: URL
    let runtimeDir: URL

    init() {
        let fm = FileManager.default
        let baseSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        self.appSupportDir = baseSupport.appendingPathComponent("CFVPSAdmin", isDirectory: true)
        self.runtimeDir = URL(fileURLWithPath: "/tmp/cf-vps-admin-\(NSUserName())", isDirectory: true)

        try? fm.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeDir.path)

        self.tunnelLauncher = TunnelLauncher(appSupportDir: appSupportDir)
        self.autoInstallDependencies = UserDefaults.standard.object(forKey: "autoInstallDependencies") as? Bool ?? true

        dependencyManager.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        loadServiceToken()
        loadHosts()
        syncInventoryFiles()

        Task {
            await bootstrapEnvironment()
        }
    }

    private func bootstrapEnvironment() async {
        await dependencyManager.refreshAll()
        tunnelLauncher.syncProxyConfiguration(
            token: serviceToken,
            cloudflaredPath: dependencyManager.cloudflaredPath
        )

        let ansiblePath = dependencyManager.ansiblePlaybookPath ?? ""
        let cfPath = dependencyManager.cloudflaredPath ?? ""

        if !ansiblePath.isEmpty && !cfPath.isEmpty {
            appendLog(hostId: nil, level: .info, message: "系统就绪 · Ansible: \(ansiblePath) · cloudflared: \(cfPath)")
        } else {
            let missing = dependencyManager.missingCoreDependencies.map(\.displayName).joined(separator: "、")
            appendLog(hostId: nil, level: .warning, message: "检测到缺失核心依赖：\(missing)")
            if autoInstallDependencies {
                _ = await dependencyManager.ensureInstalled(
                    [.ansible, .cloudflared],
                    autoInstall: true
                ) { [weak self] level, msg in
                    self?.appendLog(hostId: nil, level: level, message: msg)
                }
                tunnelLauncher.syncProxyConfiguration(
                    token: serviceToken,
                    cloudflaredPath: dependencyManager.cloudflaredPath
                )
            }
        }

        if !serviceToken.isConfigured {
            appendLog(hostId: nil, level: .warning, message: "提示：尚未配置统一的 Cloudflare Service Token（Client ID / Secret），请点击顶部「配置 Service Token」填写。")
        } else {
            appendLog(hostId: nil, level: .info, message: "已加载统一 Cloudflare Service Token (\(serviceToken.maskedClientId))。")
        }
    }

    func setAutoInstallDependencies(_ enabled: Bool) {
        autoInstallDependencies = enabled
        UserDefaults.standard.set(enabled, forKey: "autoInstallDependencies")
    }

    // MARK: - Computed Stats

    var selectedHosts: [VPSHost] {
        hosts.filter(\.isSelected)
    }

    var activeRDPTunnelCount: Int {
        rdpStatuses.values.filter(\.isRunning).count
    }

    var overallProgress: Double {
        guard !activeHostIds.isEmpty else { return 0.0 }
        let total = activeHostIds.reduce(0.0) { sum, id in
            sum + (runtimeStates[id]?.progress ?? 0.0)
        }
        return total / Double(activeHostIds.count)
    }

    var completedCount: Int {
        activeHostIds.filter { id in
            guard let phase = runtimeStates[id]?.phase else { return false }
            return phase == .succeededChanged || phase == .succeededUpToDate || phase == .reachable || phase == .rebooted || phase == .protocolSwitched
        }.count
    }

    var failedCount: Int {
        activeHostIds.filter { id in
            guard let phase = runtimeStates[id]?.phase else { return false }
            return phase == .failed || phase == .unreachable
        }.count
    }

    var rebootRequiredHosts: [VPSHost] {
        hosts.filter { runtimeStates[$0.id]?.rebootRequired == true }
    }

    var rebootRequiredCount: Int {
        rebootRequiredHosts.count
    }

    var formattedElapsed: String {
        let mins = elapsedSeconds / 60
        let secs = elapsedSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    var filteredLogs: [LogEntry] {
        guard let focusedHostId else { return logs }
        return logs.filter { $0.hostId == nil || $0.hostId == focusedHostId }
    }

    // MARK: - Persistence: Service Token & Hosts

    private var serviceTokenFileURL: URL {
        appSupportDir.appendingPathComponent("service_token.json")
    }

    private var hostsFileURL: URL {
        appSupportDir.appendingPathComponent("hosts.json")
    }

    func loadServiceToken() {
        let fm = FileManager.default
        if fm.fileExists(atPath: serviceTokenFileURL.path),
           let data = try? Data(contentsOf: serviceTokenFileURL),
           let decoded = try? JSONDecoder().decode(CloudflareServiceToken.self, from: data) {
            self.serviceToken = decoded
        }
    }

    func saveServiceToken(_ token: CloudflareServiceToken) {
        let cleaned = CloudflareServiceToken(
            clientId: token.trimmedClientId,
            clientSecret: token.trimmedClientSecret
        )
        self.serviceToken = cleaned
        if let data = try? JSONEncoder().encode(cleaned) {
            try? data.write(to: serviceTokenFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: serviceTokenFileURL.path)
        }
        tunnelLauncher.syncProxyConfiguration(
            token: cleaned,
            cloudflaredPath: dependencyManager.cloudflaredPath
        )
        syncInventoryFiles()

        if cleaned.isConfigured {
            appendLog(hostId: nil, level: .success, message: "已更新统一 Cloudflare Service Token (\(cleaned.maskedClientId))。")
        } else {
            appendLog(hostId: nil, level: .warning, message: "已清空 Cloudflare Service Token。")
        }
    }

    func loadHosts() {
        let fm = FileManager.default
        if fm.fileExists(atPath: hostsFileURL.path),
           let data = try? Data(contentsOf: hostsFileURL),
           let decoded = try? JSONDecoder().decode([VPSHost].self, from: data) {
            self.hosts = decoded
            for host in decoded {
                runtimeStates[host.id] = HostRuntimeState(
                    phase: .idle,
                    progress: 0.0,
                    statusDetail: host.needsReboot
                        ? (host.rebootReason.isEmpty ? "上次检测到建议重启" : "建议重启 · \(host.rebootReason)")
                        : "等待操作",
                    rebootRequired: host.needsReboot,
                    rebootReason: host.rebootReason
                )
            }
            backfillSSHKeysFromSSHConfigIfNeeded()
        }
    }

    func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            try? data.write(to: hostsFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hostsFileURL.path)
        }
        syncInventoryFiles()
    }

    func syncInventoryFiles() {
        tunnelLauncher.syncProxyConfiguration(
            token: serviceToken,
            cloudflaredPath: dependencyManager.cloudflaredPath
        )
        let content = buildINIInventoryContent(for: hosts)
        let supportInv = appSupportDir.appendingPathComponent("inventory.ini")
        try? content.write(to: supportInv, atomically: true, encoding: .utf8)

        if let workspaceAnsible = locateAdjacentAnsibleDir() {
            let workspaceInv = workspaceAnsible.appendingPathComponent("inventory.ini")
            try? content.write(to: workspaceInv, atomically: true, encoding: .utf8)
        }
    }

    private func buildINIInventoryContent(for targetHosts: [VPSHost]) -> String {
        var lines: [String] = [
            "# 由 CF VPS 管理面板自动生成 (Cloudflare Tunnel)",
            "# 命令行手动执行: ansible-playbook -i inventory.ini upgrade.yml",
            "",
            "[vps]"
        ]
        for host in targetHosts {
            lines.append("# \(host.displayName)\(host.hasValidRDP ? " | RDP: \(host.rdpHostname)" : "")")
            var parts = [
                host.inventoryKey,
                "ansible_host=\(host.sshHostname)",
                "ansible_user=\(host.sshUser)",
                "ansible_port=\(host.sshPort)"
            ]
            if let commonArgs = buildSSHCommonArgs(for: host) {
                let escaped = commonArgs.replacingOccurrences(of: "'", with: "'\\''")
                parts.append("ansible_ssh_common_args='\(escaped)'")
            }
            if host.sshAuthMode == .privateKey {
                let keyPath = NSString(string: host.sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
                if !keyPath.isEmpty {
                    parts.append("ansible_ssh_private_key_file='\(keyPath)'")
                }
            }
            lines.append(parts.joined(separator: " "))
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private func buildJSONInventoryData(for targetHosts: [VPSHost]) throws -> Data {
        var hostvars: [String: Any] = [:]

        for host in targetHosts {
            let key = host.inventoryKey

            var vars: [String: Any] = [
                "ansible_host": host.sshHostname,
                "ansible_user": host.sshUser,
                "ansible_port": host.sshPort
            ]
            if let commonArgs = buildSSHCommonArgs(for: host) {
                vars["ansible_ssh_common_args"] = commonArgs
            }
            if host.sshAuthMode == .privateKey {
                let keyPath = NSString(string: host.sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
                if !keyPath.isEmpty {
                    vars["ansible_ssh_private_key_file"] = keyPath
                }
            } else if host.sshAuthMode == .password && !host.sshPassword.isEmpty {
                vars["ansible_password"] = host.sshPassword
            }
            if !host.sudoPassword.isEmpty {
                vars["ansible_become_pass"] = host.sudoPassword
            }
            hostvars[key] = vars
        }

        let root: [String: Any] = [
            "all": [
                "children": [
                    "vps": [
                        "hosts": hostvars
                    ]
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    private func buildSSHCommonArgs(for host: VPSHost) -> String? {
        var args: [String] = []
        if host.useCloudflareSSH {
            let proxyPath = tunnelLauncher.proxyScriptURL.path
            args.append("-o ProxyCommand=\"\(proxyPath) %h\"")
        }
        if host.sshAuthMode == .privateKey && !host.sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append("-o IdentitiesOnly=yes")
        }
        if host.sshAuthMode == .password {
            args.append("-o PreferredAuthentications=password,keyboard-interactive -o PubkeyAuthentication=no")
        } else {
            args.append("-o BatchMode=yes")
        }
        return args.isEmpty ? nil : args.joined(separator: " ")
    }

    // MARK: - Host CRUD

    func nextAvailableRDPPort() -> Int {
        let used = Set(hosts.map(\.rdpLocalPort).filter { $0 > 0 })
        var candidate = 13389
        while used.contains(candidate) {
            candidate += 1
        }
        return candidate
    }

    func addHost(_ draft: VPSHost) {
        let parsed = VPSHost.parseSSHEndpoint(
            raw: draft.sshHostname,
            defaultUser: draft.sshUser,
            defaultPort: draft.sshPort
        )
        guard !parsed.hostname.isEmpty else { return }

        var host = draft
        host.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        host.sshHostname = parsed.hostname
        host.sshUser = parsed.user
        host.sshPort = parsed.port
        host.rdpHostname = VPSHost.normalizeHostname(draft.rdpHostname)
        if host.rdpEnabled && host.rdpLocalPort <= 1024 {
            host.rdpLocalPort = nextAvailableRDPPort()
        }

        if let idx = hosts.firstIndex(where: {
            $0.sshHostname == host.sshHostname && $0.sshPort == host.sshPort && $0.sshUser == host.sshUser
        }) {
            if !host.name.isEmpty { hosts[idx].name = host.name }
            hosts[idx].useCloudflareSSH = host.useCloudflareSSH
            hosts[idx].sshAuthMode = host.sshAuthMode
            hosts[idx].sshKeyPath = host.sshKeyPath
            hosts[idx].sshPassword = host.sshPassword
            hosts[idx].sudoPassword = host.sudoPassword
            if host.rdpEnabled {
                hosts[idx].rdpEnabled = true
                hosts[idx].rdpHostname = host.rdpHostname
                hosts[idx].rdpUser = host.rdpUser
                hosts[idx].rdpPassword = host.rdpPassword
                hosts[idx].rdpDomain = host.rdpDomain
                if hosts[idx].rdpLocalPort <= 1024 {
                    hosts[idx].rdpLocalPort = nextAvailableRDPPort()
                }
                hosts[idx].rdpFullScreen = host.rdpFullScreen
            }
            hosts[idx].isSelected = true
            saveHosts()
            appendLog(hostId: hosts[idx].id, level: .info, message: "已更新主机配置 \(hosts[idx].displayName)")
            return
        }

        hosts.append(host)
        runtimeStates[host.id] = HostRuntimeState()
        saveHosts()
        let rdpMsg = host.hasValidRDP ? " · RDP: \(host.rdpHostname)" : ""
        appendLog(hostId: host.id, level: .info, message: "已添加主机 \(host.displayName) (\(host.sshConnectionLabel)\(rdpMsg))")
    }

    func updateHost(_ updated: VPSHost) {
        guard let idx = hosts.firstIndex(where: { $0.id == updated.id }) else { return }
        let parsed = VPSHost.parseSSHEndpoint(
            raw: updated.sshHostname,
            defaultUser: updated.sshUser,
            defaultPort: updated.sshPort
        )
        guard !parsed.hostname.isEmpty else { return }

        var normalized = updated
        normalized.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.sshHostname = parsed.hostname
        normalized.sshUser = parsed.user
        normalized.sshPort = parsed.port
        normalized.rdpHostname = VPSHost.normalizeHostname(updated.rdpHostname)
        if normalized.rdpEnabled && normalized.rdpLocalPort <= 1024 {
            normalized.rdpLocalPort = nextAvailableRDPPort()
        }

        let oldProto = hosts[idx].tunnelProtocol
        if hosts[idx].rdpHostname != normalized.rdpHostname || !normalized.rdpEnabled {
            tunnelLauncher.stopRDPTunnel(for: normalized.id)
            rdpStatuses[normalized.id] = .stopped
        }

        hosts[idx] = normalized
        saveHosts()
        appendLog(hostId: normalized.id, level: .info, message: "已保存主机 \(normalized.displayName) 的配置")

        if normalized.useCloudflareSSH && oldProto != normalized.tunnelProtocol && !isRunning {
            runSwitchProtocol(to: normalized.tunnelProtocol, onlyHost: normalized)
        }
    }

    func removeHost(_ host: VPSHost) {
        tunnelLauncher.stopRDPTunnel(for: host.id)
        rdpStatuses.removeValue(forKey: host.id)
        hosts.removeAll { $0.id == host.id }
        runtimeStates.removeValue(forKey: host.id)
        if focusedHostId == host.id {
            focusedHostId = nil
        }
        saveHosts()
    }

    func setAllSelected(_ selected: Bool) {
        for idx in hosts.indices {
            hosts[idx].isSelected = selected
        }
        saveHosts()
    }

    func toggleSelection(for hostId: UUID) {
        guard let idx = hosts.firstIndex(where: { $0.id == hostId }) else { return }
        hosts[idx].isSelected.toggle()
        saveHosts()
    }

    /// Batch format per line:
    /// - `ssh.domain.com`
    /// - `alias ubuntu@ssh.domain.com:22`
    /// - `alias ubuntu@ssh.domain.com rdp=Administrator@rdp.domain.com`
    func importBatchLines(_ text: String, defaultUser: String = "ubuntu", defaultPort: Int = 22) -> Int {
        var added = 0
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            var tokens = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
            var rdpEnabled = false
            var rdpHost = ""
            var rdpUser = "Administrator"

            if let rdpIdx = tokens.firstIndex(where: { $0.lowercased().hasPrefix("rdp=") }) {
                let rawRdp = String(tokens[rdpIdx].dropFirst(4))
                tokens.remove(at: rdpIdx)
                let parsedRdp = VPSHost.parseSSHEndpoint(raw: rawRdp, defaultUser: "Administrator", defaultPort: 3389)
                if !parsedRdp.hostname.isEmpty {
                    rdpEnabled = true
                    rdpHost = parsedRdp.hostname
                    rdpUser = parsedRdp.user
                }
            }

            guard !tokens.isEmpty else { continue }
            var alias = ""
            var sshToken = ""
            if tokens.count == 1 {
                sshToken = tokens[0]
            } else {
                if tokens[0].contains("@") || tokens[0].contains(".") {
                    sshToken = tokens[0]
                    alias = tokens.dropFirst().joined(separator: " ")
                } else {
                    alias = tokens[0]
                    sshToken = tokens[1]
                }
            }

            let parsedSSH = VPSHost.parseSSHEndpoint(raw: sshToken, defaultUser: defaultUser, defaultPort: defaultPort)
            guard !parsedSSH.hostname.isEmpty else { continue }

            let beforeCount = hosts.count
            addHost(VPSHost(
                name: alias,
                sshHostname: parsedSSH.hostname,
                sshUser: parsedSSH.user,
                sshPort: parsedSSH.port,
                useCloudflareSSH: true,
                rdpEnabled: rdpEnabled,
                rdpHostname: rdpHost,
                rdpUser: rdpUser,
                rdpLocalPort: rdpEnabled ? nextAvailableRDPPort() : 0
            ))
            if hosts.count > beforeCount {
                added += 1
            }
        }
        return added
    }

    // MARK: - ~/.ssh/config Cloudflare Discovery

    nonisolated static func parseCloudflareHostsFromSSHConfig() -> [(alias: String, hostname: String, user: String, port: Int, identityFile: String)] {
        let sshConfigPath = NSHomeDirectory() + "/.ssh/config"
        guard let content = try? String(contentsOfFile: sshConfigPath, encoding: .utf8) else {
            return []
        }

        var entries: [(alias: String, hostname: String, user: String, port: Int, identityFile: String)] = []
        var currentAliases: [String] = []
        var currentHostname: String = ""
        var currentUser: String = "ubuntu"
        var currentPort: Int = 22
        var currentIdentityFile: String = ""
        var usesCloudflared = false

        func stripQuotes(_ s: String) -> String {
            var trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")) ||
               (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
                if trimmed.count >= 2 {
                    trimmed = String(trimmed.dropFirst().dropLast())
                }
            }
            return trimmed
        }

        func flushBlock() {
            guard usesCloudflared else { return }
            for alias in currentAliases where alias != "*" && !alias.contains("*") && !alias.contains("?") {
                let targetHost = currentHostname.isEmpty ? alias : currentHostname
                let cleanHost = VPSHost.normalizeHostname(targetHost)
                guard !cleanHost.isEmpty else { continue }
                entries.append((
                    alias: alias,
                    hostname: cleanHost,
                    user: currentUser,
                    port: currentPort,
                    identityFile: currentIdentityFile
                ))
            }
        }

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("host ") {
                flushBlock()
                let rest = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                currentAliases = rest.split(whereSeparator: \.isWhitespace).map(String.init)
                currentHostname = ""
                currentUser = "ubuntu"
                currentPort = 22
                currentIdentityFile = ""
                usesCloudflared = false
            } else if lower.hasPrefix("hostname ") {
                currentHostname = stripQuotes(String(line.dropFirst(9)))
            } else if lower.hasPrefix("user ") {
                currentUser = stripQuotes(String(line.dropFirst(5)))
            } else if lower.hasPrefix("port ") {
                if let p = Int(stripQuotes(String(line.dropFirst(5)))) {
                    currentPort = p
                }
            } else if lower.hasPrefix("identityfile ") {
                currentIdentityFile = stripQuotes(String(line.dropFirst(13)))
            } else if lower.contains("cloudflared") {
                usesCloudflared = true
            }
        }
        flushBlock()
        return entries
    }

    private func backfillSSHKeysFromSSHConfigIfNeeded() {
        let parsedEntries = Self.parseCloudflareHostsFromSSHConfig()
        guard !parsedEntries.isEmpty else { return }

        var byHostname: [String: String] = [:]
        for entry in parsedEntries where !entry.identityFile.isEmpty {
            let key = entry.hostname.lowercased()
            if byHostname[key] == nil {
                byHostname[key] = entry.identityFile
            }
        }

        let fm = FileManager.default
        var updatedCount = 0
        for idx in hosts.indices {
            if hosts[idx].sshAuthMode == .defaultKey &&
               hosts[idx].sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let lookupKey = hosts[idx].sshHostname.lowercased()
                if let idFile = byHostname[lookupKey] {
                    let expanded = NSString(string: idFile).expandingTildeInPath
                    if fm.fileExists(atPath: expanded) {
                        hosts[idx].sshAuthMode = .privateKey
                        hosts[idx].sshKeyPath = idFile
                        updatedCount += 1
                    }
                }
            }
        }

        if updatedCount > 0 {
            saveHosts()
            appendLog(
                hostId: nil,
                level: .info,
                message: "已自动从 ~/.ssh/config 为 \(updatedCount) 台主机同步私钥文件 (IdentityFile) 配置。"
            )
        }
    }

    func scanSSHConfigForCloudflareHosts() {
        isLoadingSSHConfig = true
        let existingHostnames = Set(hosts.map(\.sshHostname))

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let entries = Self.parseCloudflareHostsFromSSHConfig()
            let discovered = entries.map { entry in
                let already = existingHostnames.contains(entry.hostname)
                return DiscoveredSSHHost(
                    alias: entry.alias,
                    hostname: entry.hostname,
                    user: entry.user,
                    port: entry.port,
                    identityFile: entry.identityFile,
                    isSelected: !already,
                    alreadyAdded: already
                )
            }

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.discoveredSSHHosts = discovered
                    self?.isLoadingSSHConfig = false
                }
            }
        }
    }

    func importDiscoveredSSHHosts() -> Int {
        var added = 0
        for item in discoveredSSHHosts where item.isSelected && !item.alreadyAdded {
            let before = hosts.count
            addHost(VPSHost(
                name: item.alias,
                sshHostname: item.hostname,
                sshUser: item.user,
                sshPort: item.port,
                useCloudflareSSH: true,
                sshAuthMode: item.identityFile.isEmpty ? .defaultKey : .privateKey,
                sshKeyPath: item.identityFile
            ))
            if hosts.count > before {
                added += 1
            }
        }
        return added
    }

    // MARK: - One-Click Terminal SSH & Windows App RDP

    func connectTerminalSSH(for host: VPSHost) {
        Task { [weak self] in
            guard let self else { return }
            if host.useCloudflareSSH && !serviceToken.isConfigured {
                appendLog(hostId: host.id, level: .warning, message: "连接 Cloudflare Tunnel SSH 前，请先配置统一的 Service Token (Client ID / Secret)。")
                showingServiceTokenSheet = true
                return
            }

            var required: [DependencyKind] = []
            if host.useCloudflareSSH { required.append(.cloudflared) }
            if host.sshAuthMode == .password && !host.sshPassword.isEmpty { required.append(.sshpass) }

            if !required.isEmpty {
                let ok = await dependencyManager.ensureInstalled(required, autoInstall: autoInstallDependencies) { [weak self] level, msg in
                    self?.appendLog(hostId: host.id, level: level, message: msg)
                }
                guard ok else { return }
            }

            do {
                try tunnelLauncher.launchTerminalSSH(
                    host: host,
                    token: serviceToken,
                    cloudflaredPath: dependencyManager.cloudflaredPath,
                    sshpassPath: dependencyManager.sshpassPath
                )
                appendLog(hostId: host.id, level: .success, message: "已打开 macOS 终端连接 SSH (\(host.sshConnectionLabel))。")
            } catch {
                appendLog(hostId: host.id, level: .error, message: "启动 SSH 终端失败: \(error.localizedDescription)")
            }
        }
    }

    func connectWindowsAppRDP(for host: VPSHost) {
        guard host.hasValidRDP else {
            appendLog(hostId: host.id, level: .warning, message: "该主机尚未启用或填写 RDP Tunnel 域名。")
            editingHost = host
            return
        }

        Task { [weak self] in
            guard let self else { return }
            if !serviceToken.isConfigured {
                appendLog(hostId: host.id, level: .warning, message: "连接 Cloudflare Tunnel RDP 前，请先配置统一的 Service Token (Client ID / Secret)。")
                showingServiceTokenSheet = true
                return
            }

            let ok = await dependencyManager.ensureInstalled([.cloudflared, .windowsApp], autoInstall: autoInstallDependencies) { [weak self] level, msg in
                self?.appendLog(hostId: host.id, level: level, message: msg)
            }
            guard ok else { return }

            guard let cfPath = dependencyManager.cloudflaredPath,
                  let winAppURL = dependencyManager.windowsAppURL else {
                appendLog(hostId: host.id, level: .error, message: "未找到 cloudflared 或 Windows App，请检查「环境依赖」。")
                return
            }

            do {
                let usedPort = try await tunnelLauncher.launchWindowsAppRDP(
                    host: host,
                    token: serviceToken,
                    cloudflaredPath: cfPath,
                    windowsAppURL: winAppURL,
                    onStatusUpdate: { [weak self] status in
                        self?.rdpStatuses[host.id] = status
                    },
                    onLog: { [weak self] level, msg in
                        self?.appendLog(hostId: host.id, level: level, message: msg)
                    }
                )
                if let idx = hosts.firstIndex(where: { $0.id == host.id }), hosts[idx].rdpLocalPort != usedPort {
                    hosts[idx].rdpLocalPort = usedPort
                    saveHosts()
                }
                appendLog(hostId: host.id, level: .success, message: "已启动 Windows App 连接 RDP (\(host.rdpHostname) -> 127.0.0.1:\(usedPort))。")
            } catch {
                appendLog(hostId: host.id, level: .error, message: "启动 RDP 连接失败: \(error.localizedDescription)")
            }
        }
    }

    func stopRDPTunnel(for host: VPSHost) {
        tunnelLauncher.stopRDPTunnel(for: host.id)
        rdpStatuses[host.id] = .stopped
        appendLog(hostId: host.id, level: .info, message: "已关闭 \(host.displayName) 的本地 RDP 隧道。")
    }

    func shutdownAll() {
        if isRunning {
            stopCurrentTask()
        }
        tunnelLauncher.stopAllRDPTunnels()
    }

    // MARK: - Ansible Execution

    func runPingCheck(onlyHost: VPSHost? = nil) {
        let targets = onlyHost.map { [$0] } ?? selectedHosts
        Task { await startPlaybookWithPreflight(mode: .ping, targets: targets) }
    }

    func runUpgrade(onlyHost: VPSHost? = nil) {
        let targets = onlyHost.map { [$0] } ?? selectedHosts
        Task { await startPlaybookWithPreflight(mode: .upgrade, targets: targets) }
    }

    func requestRebootSuggestedHosts() {
        let targets = rebootRequiredHosts
        guard !targets.isEmpty else {
            appendLog(hostId: nil, level: .info, message: "当前没有标记为「建议重启」的云主机（可先执行一键升级或测试连接）。")
            return
        }
        pendingRebootTargets = targets
        showingRebootConfirm = true
    }

    func requestRebootSingleHost(_ host: VPSHost) {
        pendingRebootTargets = [host]
        showingRebootConfirm = true
    }

    func confirmReboot() {
        let targets = pendingRebootTargets
        pendingRebootTargets = []
        guard !targets.isEmpty else { return }
        Task { await startPlaybookWithPreflight(mode: .reboot, targets: targets) }
    }

    func runSwitchProtocol(to proto: TunnelProtocol, onlyHost: VPSHost? = nil) {
        let candidates = onlyHost.map { [$0] } ?? selectedHosts
        let cfTargets = candidates.filter(\.useCloudflareSSH)
        guard !cfTargets.isEmpty else {
            appendLog(hostId: onlyHost?.id, level: .warning, message: "所选主机未启用 Cloudflare Tunnel 连接，无需切换 Tunnel 协议。")
            return
        }
        if cfTargets.count < candidates.count {
            appendLog(hostId: nil, level: .info, message: "已跳过未启用 Cloudflare Tunnel 的主机，仅切换 \(cfTargets.count) 台主机为 \(proto.rawValue)。")
        }
        Task { await startPlaybookWithPreflight(mode: .switchProtocol(proto), targets: cfTargets) }
    }

    func stopCurrentTask() {
        guard isRunning, let proc = currentProcess else { return }
        wasCancelledByUser = true
        appendLog(hostId: nil, level: .warning, message: "正在终止当前 Ansible 任务...")

        let parentPid = proc.processIdentifier
        if parentPid > 0 {
            let killChildren = Process()
            killChildren.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            killChildren.arguments = ["-TERM", "-P", "\(parentPid)"]
            try? killChildren.run()
        }
        proc.terminate()

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.0) {
            if proc.isRunning {
                if parentPid > 0 {
                    let forceKillChildren = Process()
                    forceKillChildren.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
                    forceKillChildren.arguments = ["-KILL", "-P", "\(parentPid)"]
                    try? forceKillChildren.run()
                }
                kill(parentPid, SIGKILL)
            }
        }
    }

    private func startPlaybookWithPreflight(mode: RunMode, targets: [VPSHost]) async {
        guard !isRunning else { return }
        guard !targets.isEmpty else {
            appendLog(hostId: nil, level: .warning, message: "请先添加并勾选至少一台云主机。")
            return
        }

        let needsCF = targets.contains(where: \.useCloudflareSSH)
        if needsCF && !serviceToken.isConfigured {
            appendLog(hostId: nil, level: .warning, message: "所选主机使用 Cloudflare Tunnel，请先配置统一的 Service Token (Client ID / Secret)。")
            showingServiceTokenSheet = true
            return
        }

        var requiredDeps: [DependencyKind] = [.ansible]
        if needsCF { requiredDeps.append(.cloudflared) }
        if targets.contains(where: { $0.sshAuthMode == .password && !$0.sshPassword.isEmpty }) {
            requiredDeps.append(.sshpass)
        }

        let depsReady = await dependencyManager.ensureInstalled(requiredDeps, autoInstall: autoInstallDependencies) { [weak self] level, msg in
            self?.appendLog(hostId: nil, level: level, message: msg)
        }
        guard depsReady else { return }

        guard let ansibleBin = dependencyManager.ansiblePlaybookPath,
              FileManager.default.isExecutableFile(atPath: ansibleBin) else {
            appendLog(hostId: nil, level: .error, message: "未找到 ansible-playbook 可执行文件。")
            return
        }

        tunnelLauncher.syncProxyConfiguration(
            token: serviceToken,
            cloudflaredPath: dependencyManager.cloudflaredPath
        )

        startPlaybook(mode: mode, targets: targets, ansibleBinaryPath: ansibleBin)
    }

    private func startPlaybook(mode: RunMode, targets: [VPSHost], ansibleBinaryPath: String) {
        guard !isRunning else { return }
        guard let prepared = prepareRuntimeAssets(for: targets) else {
            appendLog(hostId: nil, level: .error, message: "准备 Ansible 运行文件失败。")
            return
        }

        isRunning = true
        wasCancelledByUser = false
        receivedStatsEvent = false
        currentMode = mode
        elapsedSeconds = 0
        keyToHostId.removeAll()
        activeHostIds = Set(targets.map(\.id))

        for host in targets {
            keyToHostId[host.inventoryKey] = host.id
            let existingRebootFlag = runtimeStates[host.id]?.rebootRequired ?? host.needsReboot
            let existingRebootReason = runtimeStates[host.id]?.rebootReason ?? host.rebootReason
            let existingRebootPkgs = runtimeStates[host.id]?.rebootPackages ?? []
            let queueText: String
            switch mode {
            case .upgrade: queueText = "排队等待升级..."
            case .ping: queueText = "等待连接检测..."
            case .reboot: queueText = "准备重启主机..."
            case let .switchProtocol(proto): queueText = "准备切换 Tunnel 协议为 \(proto.rawValue)..."
            }
            runtimeStates[host.id] = HostRuntimeState(
                phase: .queued,
                progress: 0.05,
                statusDetail: queueText,
                upgradablePackages: [],
                didUpgradePackages: false,
                upgradedPackageCount: 0,
                rebootRequired: existingRebootFlag,
                rebootReason: existingRebootReason,
                rebootPackages: existingRebootPkgs
            )
        }

        let actionTitle: String
        switch mode {
        case .upgrade:
            actionTitle = "开始批量升级 \(targets.count) 台云主机 (Cloudflare Tunnel · apt update && apt upgrade -y)"
        case .ping:
            actionTitle = "开始检测 \(targets.count) 台云主机的 SSH 连接、Sudo 权限与待重启状态"
        case .reboot:
            actionTitle = "开始重启 \(targets.count) 台建议重启的云主机并自动等待恢复上线"
        case let .switchProtocol(proto):
            actionTitle = "开始将 \(targets.count) 台云主机的 Cloudflare Tunnel 协议切换为 \(proto.rawValue)"
        }
        appendLog(hostId: nil, level: .step, message: "━━━ \(actionTitle) ━━━")

        startElapsedTimer()

        let playbookURL: URL
        switch mode {
        case .upgrade: playbookURL = prepared.upgradePlaybook
        case .ping: playbookURL = prepared.pingPlaybook
        case .reboot: playbookURL = prepared.rebootPlaybook
        case .switchProtocol: playbookURL = prepared.switchProtocolPlaybook
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ansibleBinaryPath)
        proc.currentDirectoryURL = runtimeDir

        var args = [
            "-i", prepared.inventoryURL.path,
            playbookURL.path
        ]
        if mode == .upgrade {
            args.append(contentsOf: ["-e", "auto_remove=\(autoRemovePackages ? "true" : "false")"])
        } else if case let .switchProtocol(proto) = mode {
            args.append(contentsOf: ["-e", "target_protocol=\(proto.rawValue)"])
        }
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:\(existingPath)"
        env["HOME"] = home
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONWARNINGS"] = "ignore:DSA is deprecated"
        env["ANSIBLE_FORCE_COLOR"] = "0"
        env["ANSIBLE_NOCOLOR"] = "1"
        env["ANSIBLE_HOST_KEY_CHECKING"] = "False"
        env["ANSIBLE_DEPRECATION_WARNINGS"] = "False"
        env["ANSIBLE_CONFIG"] = prepared.configURL.path
        env["ANSIBLE_CALLBACK_PLUGINS"] = prepared.callbackDirURL.path
        env["ANSIBLE_STDOUT_CALLBACK"] = "vps_stream"
        env["ANSIBLE_LOCAL_TEMP"] = runtimeDir.appendingPathComponent("local_tmp").path
        let cpDir = runtimeDir.appendingPathComponent("cp", isDirectory: true)
        try? FileManager.default.createDirectory(at: cpDir, withIntermediateDirectories: true)
        env["ANSIBLE_SSH_CONTROL_PATH_DIR"] = cpDir.path
        proc.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let stdoutBuffer = StreamLineBuffer()
        let stderrBuffer = StreamLineBuffer()
        let ioGroup = DispatchGroup()

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        let weakSelf = WeakBox(self)

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = stdoutHandle.availableData
                if data.isEmpty { break }
                let lines = stdoutBuffer.append(data)
                if !lines.isEmpty {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            for line in lines {
                                weakSelf.value?.handleStdoutLine(line)
                            }
                        }
                    }
                }
            }
            if let remOut = stdoutBuffer.flushRemainder() {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        weakSelf.value?.handleStdoutLine(remOut)
                    }
                }
            }
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = stderrHandle.availableData
                if data.isEmpty { break }
                let lines = stderrBuffer.append(data)
                if !lines.isEmpty {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            for line in lines {
                                weakSelf.value?.handleStderrLine(line)
                            }
                        }
                    }
                }
            }
            if let remErr = stderrBuffer.flushRemainder() {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        weakSelf.value?.handleStderrLine(remErr)
                    }
                }
            }
            ioGroup.leave()
        }

        proc.terminationHandler = { finishedProc in
            let exitCode = finishedProc.terminationStatus
            ioGroup.notify(queue: .main) {
                MainActor.assumeIsolated {
                    weakSelf.value?.handleProcessTermination(exitCode: exitCode)
                }
            }
        }

        do {
            try proc.run()
            self.currentProcess = proc
        } catch {
            stopElapsedTimer()
            isRunning = false
            appendLog(hostId: nil, level: .error, message: "启动 ansible-playbook 失败: \(error.localizedDescription)")
        }
    }

    private func startElapsedTimer() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.isRunning else { break }
                self.elapsedSeconds += 1
            }
        }
    }

    private func stopElapsedTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    // MARK: - Event Stream Parsing

    private func handleStdoutLine(_ line: String) {
        let prefix = "@@VPS_EVENT@@"
        if line.hasPrefix(prefix) {
            let jsonText = String(line.dropFirst(prefix.count))
            guard let data = jsonText.data(using: .utf8) else {
                appendLog(hostId: nil, level: .warning, message: "事件编码异常: \(jsonText)")
                return
            }
            do {
                let ev = try JSONDecoder().decode(AnsibleEvent.self, from: data)
                processAnsibleEvent(ev)
            } catch {
                appendLog(hostId: nil, level: .warning, message: "事件 JSON 解析失败 (\(error.localizedDescription)): \(jsonText.prefix(200))")
            }
        } else {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                appendLog(hostId: nil, level: .detail, message: trimmed)
            }
        }
    }

    private func handleStderrLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.contains("[WARNING]") || trimmed.contains("DEPRECATION") {
            return
        }
        appendLog(hostId: nil, level: .warning, message: trimmed)
    }

    private struct ParsedShellInfo {
        var osInfo: String = ""
        var kernel: String = ""
        var uptime: String = ""
        var rebootRequired: Bool = false
        var rebootReason: String = ""
        var cfProtocol: String = ""
        var cfActiveProtocol: String = ""
        var rebootPackages: [String] = []
    }

    private func parseKeyValueOutput(_ lines: [String]) -> ParsedShellInfo {
        var parsed = ParsedShellInfo()
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("OS_INFO=") {
                parsed.osInfo = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("KERNEL=") {
                parsed.kernel = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("UPTIME=") {
                parsed.uptime = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("REBOOT_REQUIRED=") {
                let val = String(line.dropFirst(16)).trimmingCharacters(in: .whitespaces).lowercased()
                parsed.rebootRequired = (val == "yes" || val == "true" || val == "1")
            } else if line.hasPrefix("REBOOT_REASON=") {
                parsed.rebootReason = String(line.dropFirst(14)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("CF_PROTOCOL=") {
                parsed.cfProtocol = String(line.dropFirst(12)).trimmingCharacters(in: .whitespaces).lowercased()
            } else if line.hasPrefix("CF_ACTIVE_PROTOCOL=") {
                parsed.cfActiveProtocol = String(line.dropFirst(19)).trimmingCharacters(in: .whitespaces).lowercased()
            } else {
                parsed.rebootPackages.append(line)
            }
        }
        return parsed
    }

    private func parseUpgradedCountFromAptOutput(_ lines: [String]) -> Int? {
        for line in lines {
            if let range = line.range(of: #"(\d+)\s+upgraded"#, options: .regularExpression) {
                let match = String(line[range])
                if let numStr = match.split(whereSeparator: { !$0.isNumber }).first, let count = Int(numStr) {
                    return count
                }
            }
        }
        return nil
    }

    private func updatePersistedHostMetadata(
        hostId: UUID,
        osInfo: String? = nil,
        kernelInfo: String? = nil,
        needsReboot: Bool? = nil,
        rebootReason: String? = nil,
        tunnelProtocol: TunnelProtocol? = nil,
        activeTunnelProtocol: String? = nil,
        markUpgraded: Bool = false
    ) {
        guard let idx = hosts.firstIndex(where: { $0.id == hostId }) else { return }
        var changed = false

        if let osInfo, !osInfo.isEmpty, hosts[idx].osInfo != osInfo {
            hosts[idx].osInfo = osInfo
            changed = true
        }
        if let kernelInfo, !kernelInfo.isEmpty, hosts[idx].kernelInfo != kernelInfo {
            hosts[idx].kernelInfo = kernelInfo
            changed = true
        }
        if let needsReboot, hosts[idx].needsReboot != needsReboot {
            hosts[idx].needsReboot = needsReboot
            changed = true
        }
        if let rebootReason, hosts[idx].rebootReason != rebootReason {
            hosts[idx].rebootReason = rebootReason
            changed = true
        }
        if let tunnelProtocol, hosts[idx].tunnelProtocol != tunnelProtocol {
            hosts[idx].tunnelProtocol = tunnelProtocol
            changed = true
        }
        if let activeTunnelProtocol, !activeTunnelProtocol.isEmpty, hosts[idx].activeTunnelProtocol != activeTunnelProtocol {
            hosts[idx].activeTunnelProtocol = activeTunnelProtocol
            changed = true
        }
        if markUpgraded {
            hosts[idx].lastUpgradedAt = Date()
            changed = true
        }

        if changed {
            saveHosts()
        }
    }

    private func processAnsibleEvent(_ ev: AnsibleEvent) {
        let hostId = ev.host.flatMap { keyToHostId[$0] }
        let taskName = ev.task ?? ""

        switch ev.event {
        case "runner_start":
            guard let hostId else { return }
            var state = runtimeStates[hostId] ?? HostRuntimeState()

            if case let .switchProtocol(targetProto) = currentMode {
                if taskName.contains("[STEP:1]") {
                    state.phase = .switchingProtocol
                    state.progress = 0.35
                    state.statusDetail = "正在下发 \(targetProto.rawValue) 协议配置并重启隧道..."
                    appendLog(hostId: hostId, level: .step, message: "正在写入 Tunnel 协议配置 (\(targetProto.rawValue)) 并触发 cloudflared 重启...")
                } else if taskName.contains("[STEP:2]") {
                    state.phase = .switchingProtocol
                    state.progress = 0.70
                    state.statusDetail = "正在等待 Cloudflare Tunnel 重连上线..."
                    appendLog(hostId: hostId, level: .info, message: "等待 Cloudflare Tunnel 使用新协议重新建立边缘连接...")
                } else if taskName.contains("[STEP:3]") {
                    state.phase = .switchingProtocol
                    state.progress = 0.90
                    state.statusDetail = "正在核验生效传输协议..."
                }
                runtimeStates[hostId] = state
                return
            }

            if currentMode == .reboot {
                if taskName.contains("[STEP:1]") {
                    state.phase = .rebooting
                    state.progress = 0.45
                    state.statusDetail = "正在重启主机并等待恢复上线..."
                    appendLog(hostId: hostId, level: .step, message: "已下发重启指令，正在等待云主机重启并重新恢复 Cloudflare Tunnel SSH 连接...")
                } else if taskName.contains("[STEP:2]") {
                    state.phase = .checkingReboot
                    state.progress = 0.88
                    state.statusDetail = "正在验证重启后内核与系统状态..."
                }
                runtimeStates[hostId] = state
                return
            }

            if currentMode == .ping {
                if taskName.contains("[STEP:1]") {
                    state.phase = .connecting
                    state.progress = 0.50
                    state.statusDetail = "正在检测 SSH、Sudo 与待重启状态..."
                    appendLog(hostId: hostId, level: .info, message: "正在检测 SSH 连接、Sudo 权限与系统待重启状态...")
                }
                runtimeStates[hostId] = state
                return
            }

            if taskName.contains("[STEP:1]") {
                state.phase = .connecting
                state.progress = 0.15
                state.statusDetail = "正在建立 SSH 隧道连接并检测系统环境..."
                appendLog(hostId: hostId, level: .info, message: "正在连接主机并检测系统信息...")
            } else if taskName.contains("[STEP:2]") {
                state.phase = .updatingCache
                state.progress = 0.35
                state.statusDetail = "正在执行 sudo apt update..."
                appendLog(hostId: hostId, level: .step, message: "正在更新 APT 软件源索引 (sudo apt update)...")
            } else if taskName.contains("[STEP:3]") {
                state.phase = .checkingPackages
                state.progress = 0.52
                state.statusDetail = "正在检查可升级软件包..."
            } else if taskName.contains("[STEP:4]") {
                state.phase = .upgrading
                state.progress = 0.72
                let count = state.upgradablePackages.count
                state.statusDetail = count > 0
                    ? "正在升级 \(count) 个软件包 (sudo apt upgrade -y)..."
                    : "正在校验系统升级状态 (sudo apt upgrade -y)..."
                appendLog(
                    hostId: hostId,
                    level: .step,
                    message: count > 0
                        ? "开始安装升级 \(count) 个软件包 (sudo apt upgrade -y)..."
                        : "执行 apt upgrade -y 校验..."
                )
            } else if taskName.contains("[STEP:5]") {
                state.phase = .checkingReboot
                state.progress = 0.92
                state.statusDetail = "正在检查系统重启要求..."
            }
            runtimeStates[hostId] = state

        case "runner_ok":
            guard let hostId else { return }
            var state = runtimeStates[hostId] ?? HostRuntimeState()

            if case let .switchProtocol(targetProto) = currentMode {
                if taskName.contains("[STEP:1]") {
                    state.progress = 0.50
                    state.statusDetail = "配置已写入，正在等待隧道重连..."
                } else if taskName.contains("[STEP:2]") {
                    state.progress = 0.85
                    state.statusDetail = "隧道已恢复连通，正在校验协议..."
                } else if taskName.contains("[STEP:3]") {
                    let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                    let detectedCfg = TunnelProtocol(rawValue: info.cfProtocol) ?? targetProto
                    let activeProto = info.cfActiveProtocol

                    state.phase = .protocolSwitched
                    state.progress = 1.0
                    let activeText = activeProto.isEmpty ? detectedCfg.rawValue : activeProto
                    state.statusDetail = detectedCfg == .auto
                        ? "已切换为 auto (当前协商: \(activeText))"
                        : "已切换为 \(detectedCfg.rawValue) (运行中: \(activeText))"

                    updatePersistedHostMetadata(
                        hostId: hostId,
                        tunnelProtocol: detectedCfg,
                        activeTunnelProtocol: activeProto
                    )

                    appendLog(
                        hostId: hostId,
                        level: .success,
                        message: "Tunnel 协议切换完成：配置 \(detectedCfg.rawValue) · 当前实际运行 \(activeText)。"
                    )
                }
                runtimeStates[hostId] = state
                return
            }

            if currentMode == .reboot {
                if taskName.contains("[STEP:1]") {
                    state.progress = 0.80
                    let secsText = ev.elapsed.map { " (耗时 \($0) 秒)" } ?? ""
                    state.statusDetail = "主机已重新上线\(secsText)，正在核验内核..."
                    appendLog(hostId: hostId, level: .success, message: "主机已完成重启并重新建立 SSH 连接\(secsText)。")
                } else if taskName.contains("[STEP:2]") {
                    let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                    state.rebootRequired = info.rebootRequired
                    state.rebootReason = info.rebootReason
                    state.rebootPackages = info.rebootRequired ? info.rebootPackages : []
                    state.phase = .rebooted
                    state.progress = 1.0

                    updatePersistedHostMetadata(
                        hostId: hostId,
                        osInfo: info.osInfo,
                        kernelInfo: info.kernel,
                        needsReboot: info.rebootRequired,
                        rebootReason: info.rebootReason,
                        tunnelProtocol: TunnelProtocol(rawValue: info.cfProtocol),
                        activeTunnelProtocol: info.cfActiveProtocol
                    )

                    let kernelLabel = info.kernel.isEmpty ? "" : " · 内核 \(info.kernel)"
                    if info.rebootRequired {
                        let reasonText = info.rebootReason.isEmpty ? "仍检测到待重启标记" : info.rebootReason
                        state.statusDetail = "已重启上线\(kernelLabel) · \(reasonText)"
                        appendLog(hostId: hostId, level: .warning, message: "重启完成（当前内核 \(info.kernel.isEmpty ? "未知" : info.kernel)，运行时间 \(info.uptime.isEmpty ? "刚刚启动" : info.uptime)），但仍检测到：\(reasonText)")
                    } else {
                        state.statusDetail = "重启成功并已上线\(kernelLabel)"
                        appendLog(hostId: hostId, level: .success, message: "重启验证完成：当前内核 \(info.kernel.isEmpty ? "未知" : info.kernel)，运行时间 \(info.uptime.isEmpty ? "刚刚启动" : info.uptime)，无待重启项。")
                    }
                }
                runtimeStates[hostId] = state
                return
            }

            if currentMode == .ping {
                if taskName.contains("[STEP:1]") {
                    let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                    let osLabel = !info.osInfo.isEmpty ? info.osInfo : (ev.os_info ?? "Linux")
                    let kernelVal = !info.kernel.isEmpty ? info.kernel : (ev.kernel ?? "")

                    state.rebootRequired = info.rebootRequired
                    state.rebootReason = info.rebootReason
                    state.rebootPackages = info.rebootRequired ? info.rebootPackages : []
                    state.phase = .reachable
                    state.progress = 1.0

                    updatePersistedHostMetadata(
                        hostId: hostId,
                        osInfo: osLabel,
                        kernelInfo: kernelVal,
                        needsReboot: info.rebootRequired,
                        rebootReason: info.rebootReason,
                        tunnelProtocol: TunnelProtocol(rawValue: info.cfProtocol),
                        activeTunnelProtocol: info.cfActiveProtocol
                    )

                    let protoLabel = info.cfProtocol.isEmpty ? "" : " · Tunnel: \(info.cfProtocol)\(info.cfActiveProtocol.isEmpty ? "" : "(\(info.cfActiveProtocol))")"
                    let kernelPart = kernelVal.isEmpty ? "" : " · 内核 \(kernelVal)"
                    if info.rebootRequired {
                        let reasonText = info.rebootReason.isEmpty ? "存在待生效更新" : info.rebootReason
                        state.statusDetail = "连接正常 · \(osLabel) · 建议重启 (\(reasonText))"
                        appendLog(hostId: hostId, level: .warning, message: "连接正常：\(osLabel)\(kernelPart)\(protoLabel)，Sudo 正常；检测到建议重启：\(reasonText)。")
                    } else {
                        state.statusDetail = "连接正常 · \(osLabel)\(kernelPart) · 无需重启"
                        appendLog(hostId: hostId, level: .success, message: "连接验证成功：\(osLabel)\(kernelPart)\(protoLabel)，Sudo 权限正常，无需重启。")
                    }
                }
                runtimeStates[hostId] = state
                return
            }

            if taskName.contains("[STEP:1]") {
                let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                let osLabel = !info.osInfo.isEmpty ? info.osInfo : (ev.os_info ?? "Linux")
                let kernelVal = !info.kernel.isEmpty ? info.kernel : (ev.kernel ?? "")
                updatePersistedHostMetadata(
                    hostId: hostId,
                    osInfo: osLabel,
                    kernelInfo: kernelVal,
                    tunnelProtocol: TunnelProtocol(rawValue: info.cfProtocol),
                    activeTunnelProtocol: info.cfActiveProtocol
                )

                state.progress = 0.22
                state.statusDetail = "已连接 · \(osLabel)"
                let kernelLabel = kernelVal.isEmpty ? "" : " (Kernel \(kernelVal))"
                appendLog(hostId: hostId, level: .info, message: "已连接主机：\(osLabel)\(kernelLabel)")
            } else if taskName.contains("[STEP:2]") {
                state.progress = 0.45
                state.statusDetail = "APT 软件源索引已更新"
                appendLog(hostId: hostId, level: .info, message: "软件源索引更新完成 (apt update)。")
            } else if taskName.contains("[STEP:3]") {
                let pkgLines = (ev.stdout_lines ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("Listing...") }
                state.upgradablePackages = pkgLines
                state.progress = 0.60
                if pkgLines.isEmpty {
                    state.statusDetail = "未发现待升级软件包"
                    appendLog(hostId: hostId, level: .info, message: "当前所有软件包均已是最新版本。")
                } else {
                    state.statusDetail = "发现 \(pkgLines.count) 个可升级软件包"
                    appendLog(hostId: hostId, level: .info, message: "发现 \(pkgLines.count) 个待升级软件包：")
                    for line in pkgLines.prefix(25) {
                        appendLog(hostId: hostId, level: .detail, message: "  • \(line)")
                    }
                    if pkgLines.count > 25 {
                        appendLog(hostId: hostId, level: .detail, message: "  ... 以及其余 \(pkgLines.count - 25) 个软件包")
                    }
                }
            } else if taskName.contains("[STEP:4]") {
                state.progress = 0.88
                let outLines = (ev.stdout_lines ?? []).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                for line in outLines {
                    appendLog(hostId: hostId, level: .detail, message: "  \(line)")
                }
                let didChange = (ev.changed == true)
                state.didUpgradePackages = didChange
                if didChange {
                    state.upgradedPackageCount = parseUpgradedCountFromAptOutput(outLines) ?? state.upgradablePackages.count
                    state.statusDetail = "软件包升级安装完成"
                    appendLog(hostId: hostId, level: .success, message: "软件包升级安装已完成。")
                } else {
                    state.upgradedPackageCount = 0
                    if !state.upgradablePackages.isEmpty {
                        state.statusDetail = "有保持暂缓(phased/kept back)包未升级"
                        appendLog(hostId: hostId, level: .info, message: "apt upgrade -y 未实际变更软件包（部分包可能处于 Ubuntu phased/kept-back 状态）。")
                    } else {
                        state.statusDetail = "无需变更，系统已是最新"
                    }
                }
            } else if taskName.contains("[STEP:5]") {
                let info = parseKeyValueOutput(ev.stdout_lines ?? [])
                state.rebootRequired = info.rebootRequired
                state.rebootReason = info.rebootReason
                state.rebootPackages = info.rebootRequired ? info.rebootPackages : []
                state.progress = 1.0

                let upgradedCount = state.didUpgradePackages ? max(state.upgradedPackageCount, 1) : 0
                if state.didUpgradePackages {
                    state.phase = .succeededChanged
                    state.statusDetail = info.rebootRequired
                        ? "已升级 \(upgradedCount) 个包 · 建议重启"
                        : "升级完成 (已更新 \(upgradedCount) 个包)"
                } else {
                    state.phase = .succeededUpToDate
                    if info.rebootRequired {
                        let reasonSuffix = info.rebootReason.isEmpty ? "" : " (\(info.rebootReason))"
                        state.statusDetail = "已是最新 · 建议重启\(reasonSuffix)"
                    } else {
                        state.statusDetail = "已是最新，无需升级"
                    }
                }

                updatePersistedHostMetadata(
                    hostId: hostId,
                    needsReboot: info.rebootRequired,
                    rebootReason: info.rebootReason,
                    markUpgraded: true
                )

                if info.rebootRequired {
                    let reasonDesc = info.rebootReason.isEmpty ? "检测到待生效更新" : info.rebootReason
                    appendLog(hostId: hostId, level: .warning, message: "升级流程完成！\(reasonDesc)，建议重启主机。")
                } else {
                    appendLog(hostId: hostId, level: .success, message: "升级流程全部完成，无需重启。")
                }
            }
            runtimeStates[hostId] = state

        case "runner_failed":
            guard let hostId else { return }
            if ev.ignore_errors == true { return }
            var state = runtimeStates[hostId] ?? HostRuntimeState()
            state.phase = .failed
            state.progress = 1.0
            let reason = firstNonEmpty(ev.msg, ev.stderr, ev.stdout) ?? "任务执行失败"
            state.statusDetail = "失败: \(reason.prefix(60))"
            runtimeStates[hostId] = state

            appendLog(hostId: hostId, level: .error, message: "任务失败 (\(taskName)): \(reason)")
            for errLine in (ev.stderr_lines ?? []).prefix(15) where !errLine.isEmpty {
                appendLog(hostId: hostId, level: .error, message: "  \(errLine)")
            }

        case "runner_unreachable":
            guard let hostId else { return }
            var state = runtimeStates[hostId] ?? HostRuntimeState()
            state.phase = .unreachable
            state.progress = 1.0
            let reason = ev.msg ?? "SSH 无法连接"
            state.statusDetail = "SSH 无法连接"
            runtimeStates[hostId] = state
            appendLog(hostId: hostId, level: .error, message: "无法连接主机: \(reason)")

        case "no_hosts":
            for id in activeHostIds {
                var state = runtimeStates[id] ?? HostRuntimeState()
                state.phase = .failed
                state.progress = 1.0
                state.statusDetail = "未匹配到主机，请检查配置"
                runtimeStates[id] = state
            }
            appendLog(hostId: nil, level: .error, message: "Ansible 未匹配到任何可执行主机，请检查 Inventory 配置。")

        case "stats":
            receivedStatsEvent = true
            let okHosts = completedCount
            let failHosts = failedCount
            if okHosts == 0 && failHosts == 0 && !activeHostIds.isEmpty {
                for id in activeHostIds {
                    if let st = runtimeStates[id], st.phase.isRunning {
                        var updated = st
                        updated.phase = .failed
                        updated.progress = 1.0
                        updated.statusDetail = "任务未执行，请查看日志错误"
                        runtimeStates[id] = updated
                    }
                }
                appendLog(
                    hostId: nil,
                    level: .error,
                    message: "━━━ 执行未完成：未匹配或 Inventory 解析失败，总耗时 \(formattedElapsed) ━━━"
                )
            } else {
                appendLog(
                    hostId: nil,
                    level: failHosts == 0 ? .success : .warning,
                    message: "━━━ 执行汇总：成功 \(okHosts) 台，失败/不可达 \(failHosts) 台，总耗时 \(formattedElapsed) ━━━"
                )
            }

        default:
            break
        }
    }

    private func handleProcessTermination(exitCode: Int32) {
        stopElapsedTimer()
        isRunning = false
        currentProcess = nil

        if wasCancelledByUser {
            for id in activeHostIds {
                if var st = runtimeStates[id], st.phase.isRunning {
                    st.phase = .cancelled
                    st.statusDetail = "已手动停止"
                    runtimeStates[id] = st
                }
            }
            appendLog(hostId: nil, level: .warning, message: "任务已由用户手动停止。")
            return
        }

        for id in activeHostIds {
            if var st = runtimeStates[id], st.phase.isRunning {
                st.phase = .failed
                st.progress = 1.0
                st.statusDetail = exitCode == 0
                    ? "未收到完整状态回执，请重试"
                    : "异常退出 (代码 \(exitCode))"
                runtimeStates[id] = st
            }
        }

        if exitCode != 0 && !receivedStatsEvent {
            appendLog(hostId: nil, level: .error, message: "Ansible 进程异常退出 (代码 \(exitCode))。")
        }
    }

    private func firstNonEmpty(_ values: String?...) -> String? {
        for v in values {
            if let t = v?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                return t
            }
        }
        return nil
    }

    // MARK: - Logging & Helpers

    func appendLog(hostId: UUID?, level: LogLevel, message: String) {
        let hostName = hostId.flatMap { id in hosts.first(where: { $0.id == id })?.displayName }
        logs.append(LogEntry(timestamp: Date(), hostId: hostId, hostName: hostName, level: level, message: message))
        if logs.count > 3000 {
            logs.removeFirst(logs.count - 3000)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    func copyLogsToClipboard() {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let text = filteredLogs.map { entry in
            let ts = formatter.string(from: entry.timestamp)
            if let hostName = entry.hostName {
                return "[\(ts)] [\(hostName)] \(entry.message)"
            } else {
                return "[\(ts)] \(entry.message)"
            }
        }.joined(separator: "\n")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openConfigFolder() {
        if let workspaceAnsible = locateAdjacentAnsibleDir() {
            NSWorkspace.shared.open(workspaceAnsible)
        } else {
            NSWorkspace.shared.open(appSupportDir)
        }
    }

    // MARK: - Runtime Asset Preparation

    private struct PreparedAssets {
        let configURL: URL
        let inventoryURL: URL
        let upgradePlaybook: URL
        let pingPlaybook: URL
        let rebootPlaybook: URL
        let switchProtocolPlaybook: URL
        let callbackDirURL: URL
    }

    private func prepareRuntimeAssets(for targets: [VPSHost]) -> PreparedAssets? {
        let fm = FileManager.default
        let cbDir = runtimeDir.appendingPathComponent("callback_plugins", isDirectory: true)
        try? fm.createDirectory(at: cbDir, withIntermediateDirectories: true)

        guard let sourceAnsible = locateSourceAnsibleDir() else {
            return nil
        }

        let filesToCopy: [(String, URL)] = [
            ("ansible.cfg", runtimeDir.appendingPathComponent("ansible.cfg")),
            ("upgrade.yml", runtimeDir.appendingPathComponent("upgrade.yml")),
            ("ping.yml", runtimeDir.appendingPathComponent("ping.yml")),
            ("reboot.yml", runtimeDir.appendingPathComponent("reboot.yml")),
            ("switch_protocol.yml", runtimeDir.appendingPathComponent("switch_protocol.yml")),
            ("callback_plugins/vps_stream.py", cbDir.appendingPathComponent("vps_stream.py"))
        ]

        for (relPath, destURL) in filesToCopy {
            let srcURL = sourceAnsible.appendingPathComponent(relPath)
            guard fm.fileExists(atPath: srcURL.path) else { return nil }
            try? fm.removeItem(at: destURL)
            do {
                try fm.copyItem(at: srcURL, to: destURL)
            } catch {
                return nil
            }
        }

        let runInventoryURL = runtimeDir.appendingPathComponent("run_inventory.json")
        do {
            let invData = try buildJSONInventoryData(for: targets)
            try invData.write(to: runInventoryURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: runInventoryURL.path)
        } catch {
            return nil
        }

        return PreparedAssets(
            configURL: runtimeDir.appendingPathComponent("ansible.cfg"),
            inventoryURL: runInventoryURL,
            upgradePlaybook: runtimeDir.appendingPathComponent("upgrade.yml"),
            pingPlaybook: runtimeDir.appendingPathComponent("ping.yml"),
            rebootPlaybook: runtimeDir.appendingPathComponent("reboot.yml"),
            switchProtocolPlaybook: runtimeDir.appendingPathComponent("switch_protocol.yml"),
            callbackDirURL: cbDir
        )
    }

    private func locateSourceAnsibleDir() -> URL? {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("ansible"),
           fm.fileExists(atPath: bundled.appendingPathComponent("upgrade.yml").path) {
            return bundled
        }
        if let adjacent = locateAdjacentAnsibleDir() {
            return adjacent
        }
        return nil
    }

    private func locateAdjacentAnsibleDir() -> URL? {
        let fm = FileManager.default
        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent()
        let candidate = bundleParent.appendingPathComponent("ansible", isDirectory: true)
        if fm.fileExists(atPath: candidate.appendingPathComponent("upgrade.yml").path) {
            return candidate
        }
        let cwdCandidate = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("ansible", isDirectory: true)
        if fm.fileExists(atPath: cwdCandidate.appendingPathComponent("upgrade.yml").path) {
            return cwdCandidate
        }
        return nil
    }
}
