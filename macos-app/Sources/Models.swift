import Foundation
import SwiftUI

struct CloudflareServiceToken: Codable, Equatable, Sendable {
    var clientId: String = ""
    var clientSecret: String = ""

    var trimmedClientId: String {
        clientId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedClientSecret: String {
        clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isConfigured: Bool {
        !trimmedClientId.isEmpty && !trimmedClientSecret.isEmpty
    }

    var maskedClientId: String {
        let id = trimmedClientId
        guard id.count > 12 else { return id }
        return "\(id.prefix(6))...\(id.suffix(6))"
    }
}

enum TunnelProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case quic = "quic"
    case http2 = "http2"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "auto (默认自动协商)"
        case .quic: return "quic (UDP 7844 低延迟)"
        case .http2: return "http2 (TCP 7844 稳定抗丢包)"
        }
    }

    var shortTitle: String {
        switch self {
        case .auto: return "auto (默认)"
        case .quic: return "quic"
        case .http2: return "http2"
        }
    }
}

enum SSHAuthMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case defaultKey = "defaultKey"
    case privateKey = "privateKey"
    case password = "password"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .defaultKey: return "默认 SSH 密钥 (免密)"
        case .privateKey: return "指定私钥文件"
        case .password: return "SSH 密码"
        }
    }
}

struct VPSHost: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String

    // SSH Configuration
    var sshHostname: String
    var sshUser: String = "ubuntu"
    var sshPort: Int = 22
    var useCloudflareSSH: Bool = true
    var tunnelProtocol: TunnelProtocol = .auto
    var activeTunnelProtocol: String = ""
    var sshAuthMode: SSHAuthMode = .defaultKey
    var sshKeyPath: String = ""
    var sshPassword: String = ""
    var sudoPassword: String = ""

    // Optional RDP Configuration
    var rdpEnabled: Bool = false
    var rdpHostname: String = ""
    var rdpUser: String = "Administrator"
    var rdpPassword: String = ""
    var rdpDomain: String = ""
    var rdpLocalPort: Int = 0
    var rdpFullScreen: Bool = false

    // Selection & Persisted Runtime Metadata
    var isSelected: Bool = true
    var osInfo: String = ""
    var kernelInfo: String = ""
    var needsReboot: Bool = false
    var rebootReason: String = ""
    var lastUpgradedAt: Date? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case sshHostname
        case sshUser
        case sshPort
        case useCloudflareSSH
        case tunnelProtocol
        case activeTunnelProtocol
        case sshAuthMode
        case sshKeyPath
        case sshPassword
        case sudoPassword
        case rdpEnabled
        case rdpHostname
        case rdpUser
        case rdpPassword
        case rdpDomain
        case rdpLocalPort
        case rdpFullScreen
        case isSelected
        case osInfo
        case kernelInfo
        case needsReboot
        case rebootReason
        case lastUpgradedAt
    }

    init(
        id: UUID = UUID(),
        name: String,
        sshHostname: String,
        sshUser: String = "ubuntu",
        sshPort: Int = 22,
        useCloudflareSSH: Bool = true,
        tunnelProtocol: TunnelProtocol = .auto,
        activeTunnelProtocol: String = "",
        sshAuthMode: SSHAuthMode = .defaultKey,
        sshKeyPath: String = "",
        sshPassword: String = "",
        sudoPassword: String = "",
        rdpEnabled: Bool = false,
        rdpHostname: String = "",
        rdpUser: String = "Administrator",
        rdpPassword: String = "",
        rdpDomain: String = "",
        rdpLocalPort: Int = 0,
        rdpFullScreen: Bool = false,
        isSelected: Bool = true,
        osInfo: String = "",
        kernelInfo: String = "",
        needsReboot: Bool = false,
        rebootReason: String = "",
        lastUpgradedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.sshHostname = sshHostname
        self.sshUser = sshUser
        self.sshPort = sshPort
        self.useCloudflareSSH = useCloudflareSSH
        self.tunnelProtocol = tunnelProtocol
        self.activeTunnelProtocol = activeTunnelProtocol
        self.sshAuthMode = sshAuthMode
        self.sshKeyPath = sshKeyPath
        self.sshPassword = sshPassword
        self.sudoPassword = sudoPassword
        self.rdpEnabled = rdpEnabled
        self.rdpHostname = rdpHostname
        self.rdpUser = rdpUser
        self.rdpPassword = rdpPassword
        self.rdpDomain = rdpDomain
        self.rdpLocalPort = rdpLocalPort
        self.rdpFullScreen = rdpFullScreen
        self.isSelected = isSelected
        self.osInfo = osInfo
        self.kernelInfo = kernelInfo
        self.needsReboot = needsReboot
        self.rebootReason = rebootReason
        self.lastUpgradedAt = lastUpgradedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.sshHostname = try c.decode(String.self, forKey: .sshHostname)
        self.sshUser = try c.decodeIfPresent(String.self, forKey: .sshUser) ?? "ubuntu"
        self.sshPort = try c.decodeIfPresent(Int.self, forKey: .sshPort) ?? 22
        self.useCloudflareSSH = try c.decodeIfPresent(Bool.self, forKey: .useCloudflareSSH) ?? true
        self.tunnelProtocol = try c.decodeIfPresent(TunnelProtocol.self, forKey: .tunnelProtocol) ?? .auto
        self.activeTunnelProtocol = try c.decodeIfPresent(String.self, forKey: .activeTunnelProtocol) ?? ""
        self.sshAuthMode = try c.decodeIfPresent(SSHAuthMode.self, forKey: .sshAuthMode) ?? .defaultKey
        self.sshKeyPath = try c.decodeIfPresent(String.self, forKey: .sshKeyPath) ?? ""
        self.sshPassword = try c.decodeIfPresent(String.self, forKey: .sshPassword) ?? ""
        self.sudoPassword = try c.decodeIfPresent(String.self, forKey: .sudoPassword) ?? ""
        self.rdpEnabled = try c.decodeIfPresent(Bool.self, forKey: .rdpEnabled) ?? false
        self.rdpHostname = try c.decodeIfPresent(String.self, forKey: .rdpHostname) ?? ""
        self.rdpUser = try c.decodeIfPresent(String.self, forKey: .rdpUser) ?? "Administrator"
        self.rdpPassword = try c.decodeIfPresent(String.self, forKey: .rdpPassword) ?? ""
        self.rdpDomain = try c.decodeIfPresent(String.self, forKey: .rdpDomain) ?? ""
        self.rdpLocalPort = try c.decodeIfPresent(Int.self, forKey: .rdpLocalPort) ?? 0
        self.rdpFullScreen = try c.decodeIfPresent(Bool.self, forKey: .rdpFullScreen) ?? false
        self.isSelected = try c.decodeIfPresent(Bool.self, forKey: .isSelected) ?? true
        self.osInfo = try c.decodeIfPresent(String.self, forKey: .osInfo) ?? ""
        self.kernelInfo = try c.decodeIfPresent(String.self, forKey: .kernelInfo) ?? ""
        self.needsReboot = try c.decodeIfPresent(Bool.self, forKey: .needsReboot) ?? false
        self.rebootReason = try c.decodeIfPresent(String.self, forKey: .rebootReason) ?? ""
        self.lastUpgradedAt = try c.decodeIfPresent(Date.self, forKey: .lastUpgradedAt)
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? sshHostname : trimmed
    }

    var sshConnectionLabel: String {
        sshPort == 22 ? "\(sshUser)@\(sshHostname)" : "\(sshUser)@\(sshHostname):\(sshPort)"
    }

    var hasValidRDP: Bool {
        rdpEnabled && !rdpHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var rdpConnectionLabel: String {
        let cleanUser = rdpUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = rdpHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanUser.isEmpty ? host : "\(cleanUser)@\(host)"
    }

    var tunnelBadgeLabel: String {
        if tunnelProtocol == .auto && !activeTunnelProtocol.isEmpty {
            return "CF · auto (\(activeTunnelProtocol))"
        }
        return "CF · \(tunnelProtocol.rawValue)"
    }

    var inventoryKey: String {
        let shortId = id.uuidString.prefix(8).lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = displayName
            .components(separatedBy: allowed.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        if cleaned.isEmpty {
            return "vps_\(shortId)"
        }
        return "\(cleaned)_\(shortId)"
    }

    static func normalizeHostname(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "ssh://", "rdp://", "tcp://"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if let slashIdx = s.firstIndex(of: "/") {
            s = String(s[..<slashIdx])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseSSHEndpoint(
        raw: String,
        defaultUser: String,
        defaultPort: Int
    ) -> (user: String, hostname: String, port: Int) {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if working.lowercased().hasPrefix("ssh ") {
            working = String(working.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }
        working = normalizeHostname(working)

        var user = defaultUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if user.isEmpty { user = "ubuntu" }
        var port = (defaultPort > 0 && defaultPort <= 65535) ? defaultPort : 22

        if let atIdx = working.firstIndex(of: "@") {
            let extractedUser = String(working[..<atIdx]).trimmingCharacters(in: .whitespaces)
            if !extractedUser.isEmpty {
                user = extractedUser
            }
            working = String(working[working.index(after: atIdx)...])
        }

        let colonCount = working.filter { $0 == ":" }.count
        if colonCount == 1, let colonIdx = working.lastIndex(of: ":") {
            let portStr = String(working[working.index(after: colonIdx)...])
            if let p = Int(portStr), p > 0 && p <= 65535 {
                port = p
                working = String(working[..<colonIdx])
            }
        }

        return (user, normalizeHostname(working), port)
    }
}

enum HostPhase: String, Equatable, Sendable {
    case idle
    case queued
    case connecting
    case updatingCache
    case checkingPackages
    case upgrading
    case checkingReboot
    case rebooting
    case rebooted
    case switchingProtocol
    case protocolSwitched
    case succeededChanged
    case succeededUpToDate
    case reachable
    case failed
    case unreachable
    case cancelled

    var isRunning: Bool {
        switch self {
        case .queued, .connecting, .updatingCache, .checkingPackages, .upgrading, .checkingReboot, .rebooting, .switchingProtocol:
            return true
        default:
            return false
        }
    }

    var badgeText: String {
        switch self {
        case .idle: return "待命"
        case .queued: return "等待执行"
        case .connecting: return "连接检测中"
        case .updatingCache: return "更新软件源"
        case .checkingPackages: return "检查更新包"
        case .upgrading: return "升级安装中"
        case .checkingReboot: return "收尾检查"
        case .rebooting: return "重启恢复中"
        case .rebooted: return "已重启上线"
        case .switchingProtocol: return "切换协议中"
        case .protocolSwitched: return "协议已切换"
        case .succeededChanged: return "升级完成"
        case .succeededUpToDate: return "已是最新"
        case .reachable: return "连接正常"
        case .failed: return "执行失败"
        case .unreachable: return "无法连接"
        case .cancelled: return "已停止"
        }
    }

    var badgeColor: Color {
        switch self {
        case .idle: return .secondary
        case .queued: return .blue.opacity(0.75)
        case .connecting, .updatingCache, .checkingPackages, .upgrading, .checkingReboot, .switchingProtocol:
            return .blue
        case .rebooting:
            return .orange
        case .succeededChanged, .reachable, .rebooted, .protocolSwitched:
            return .green
        case .succeededUpToDate:
            return .teal
        case .failed, .unreachable:
            return .red
        case .cancelled:
            return .orange
        }
    }
}

struct HostRuntimeState: Equatable, Sendable {
    var phase: HostPhase = .idle
    var progress: Double = 0.0
    var statusDetail: String = "等待操作"
    var upgradablePackages: [String] = []
    var didUpgradePackages: Bool = false
    var upgradedPackageCount: Int = 0
    var rebootRequired: Bool = false
    var rebootReason: String = ""
    var rebootPackages: [String] = []
}

enum RDPTunnelStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(port: Int, pid: Int32)
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var activePort: Int? {
        if case let .running(port, _) = self { return port }
        return nil
    }
}

enum LogLevel: String, Sendable {
    case info
    case step
    case detail
    case success
    case warning
    case error
}

struct LogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let hostId: UUID?
    let hostName: String?
    let level: LogLevel
    let message: String
}

struct AnsibleEvent: Decodable, Sendable {
    let event: String
    let play: String?
    let task: String?
    let host: String?
    let changed: Bool?
    let ignore_errors: Bool?
    let msg: String?
    let stdout: String?
    let stderr: String?
    let stdout_lines: [String]?
    let stderr_lines: [String]?
    let os_info: String?
    let kernel: String?
    let elapsed: Int?
    let stats: [String: AnsibleHostStat]?
}

struct AnsibleHostStat: Decodable, Sendable {
    let ok: Int?
    let failures: Int?
    let unreachable: Int?
    let changed: Int?
    let skipped: Int?
}

enum DependencyKind: String, CaseIterable, Identifiable, Sendable {
    case homebrew
    case ansible
    case cloudflared
    case sshpass
    case windowsApp

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .homebrew: return "Homebrew"
        case .ansible: return "Ansible (ansible-playbook)"
        case .cloudflared: return "Cloudflare Tunnel (cloudflared)"
        case .sshpass: return "sshpass (SSH 密码自动登录)"
        case .windowsApp: return "Windows App (RDP 客户端)"
        }
    }

    var description: String {
        switch self {
        case .homebrew:
            return "macOS 软件包管理器，用于自动安装缺失的命令行或桌面依赖"
        case .ansible:
            return "用于并发执行远程主机检测、系统升级 (apt) 与重启等待"
        case .cloudflared:
            return "Cloudflare Zero Trust 隧道客户端，代理 SSH 与 RDP 连接"
        case .sshpass:
            return "可选：当主机配置为 SSH 密码登录时用于自动填充密码"
        case .windowsApp:
            return "微软官方 RDP 客户端，用于一键连接配置了 RDP 的远程桌面"
        }
    }

    var isCore: Bool {
        switch self {
        case .homebrew, .ansible, .cloudflared:
            return true
        case .sshpass, .windowsApp:
            return false
        }
    }

    var brewInstallArgs: [String]? {
        switch self {
        case .homebrew: return nil
        case .ansible: return ["install", "ansible"]
        case .cloudflared: return ["install", "cloudflared"]
        case .sshpass: return ["install", "sshpass"]
        case .windowsApp: return ["install", "--cask", "windows-app"]
        }
    }
}

struct DependencyState: Identifiable, Equatable, Sendable {
    var id: DependencyKind { kind }
    let kind: DependencyKind
    var isInstalled: Bool = false
    var path: String = ""
    var version: String = ""
    var isInstalling: Bool = false
}

struct DiscoveredSSHHost: Identifiable, Equatable, Sendable {
    var id: String { alias + "@" + hostname }
    let alias: String
    let hostname: String
    let user: String
    let port: Int
    let identityFile: String
    var isSelected: Bool
    let alreadyAdded: Bool
}
