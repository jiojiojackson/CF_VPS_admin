import AppKit
import Combine
import Foundation

@MainActor
final class DependencyManager: ObservableObject {
    @Published var states: [DependencyKind: DependencyState] = {
        var dict: [DependencyKind: DependencyState] = [:]
        for kind in DependencyKind.allCases {
            dict[kind] = DependencyState(kind: kind)
        }
        return dict
    }()

    @Published var isRefreshing: Bool = false
    @Published var isAutoInstalling: Bool = false
    @Published var lastError: String? = nil

    var brewPath: String? {
        let path = states[.homebrew]?.path ?? ""
        return path.isEmpty ? nil : path
    }

    var ansiblePlaybookPath: String? {
        let path = states[.ansible]?.path ?? ""
        return path.isEmpty ? nil : path
    }

    var cloudflaredPath: String? {
        let path = states[.cloudflared]?.path ?? ""
        return path.isEmpty ? nil : path
    }

    var sshpassPath: String? {
        let path = states[.sshpass]?.path ?? ""
        return path.isEmpty ? nil : path
    }

    var windowsAppURL: URL? {
        let path = states[.windowsApp]?.path ?? ""
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    var missingCoreDependencies: [DependencyKind] {
        [.ansible, .cloudflared].filter { !(states[$0]?.isInstalled ?? false) }
    }

    var missingInstallableDependencies: [DependencyKind] {
        DependencyKind.allCases.filter { kind in
            kind != .homebrew && !(states[kind]?.isInstalled ?? false)
        }
    }

    var allCoreReady: Bool {
        (states[.ansible]?.isInstalled ?? false) && (states[.cloudflared]?.isInstalled ?? false)
    }

    func state(for kind: DependencyKind) -> DependencyState {
        states[kind] ?? DependencyState(kind: kind)
    }

    // MARK: - Detection

    func refreshAll() async {
        isRefreshing = true
        defer { isRefreshing = false }

        let results = await Task.detached(priority: .userInitiated) {
            Self.probeAllSync()
        }.value

        for item in results {
            let currentlyInstalling = states[item.kind]?.isInstalling ?? false
            var merged = item
            merged.isInstalling = currentlyInstalling
            states[item.kind] = merged
        }
    }

    nonisolated static func probeAllSync() -> [DependencyState] {
        DependencyKind.allCases.map { probeSync($0) }
    }

    nonisolated static func probeSync(_ kind: DependencyKind) -> DependencyState {
        switch kind {
        case .homebrew:
            if let path = findExecutable(named: "brew", extraCandidates: [
                "/opt/homebrew/bin/brew",
                "/usr/local/bin/brew"
            ]) {
                let ver = readCommandFirstLine(path, args: ["--version"])
                return DependencyState(kind: kind, isInstalled: true, path: path, version: ver)
            }
            return DependencyState(kind: kind)

        case .ansible:
            let home = NSHomeDirectory()
            if let path = findExecutable(named: "ansible-playbook", extraCandidates: [
                "/opt/homebrew/bin/ansible-playbook",
                "/usr/local/bin/ansible-playbook",
                "\(home)/.local/bin/ansible-playbook",
                "\(home)/Library/Python/3.15/bin/ansible-playbook",
                "\(home)/Library/Python/3.14/bin/ansible-playbook",
                "\(home)/Library/Python/3.13/bin/ansible-playbook",
                "\(home)/Library/Python/3.12/bin/ansible-playbook",
                "/usr/bin/ansible-playbook"
            ]) {
                let rawVer = readCommandFirstLine(path, args: ["--version"], ignoreWarnings: true)
                return DependencyState(kind: kind, isInstalled: true, path: path, version: rawVer)
            }
            return DependencyState(kind: kind)

        case .cloudflared:
            if let path = findExecutable(named: "cloudflared", extraCandidates: [
                "/opt/homebrew/bin/cloudflared",
                "/usr/local/bin/cloudflared",
                "/usr/bin/cloudflared"
            ]) {
                let ver = readCommandFirstLine(path, args: ["--version"])
                return DependencyState(kind: kind, isInstalled: true, path: path, version: ver)
            }
            return DependencyState(kind: kind)

        case .sshpass:
            if let path = findExecutable(named: "sshpass", extraCandidates: [
                "/opt/homebrew/bin/sshpass",
                "/usr/local/bin/sshpass",
                "/usr/bin/sshpass"
            ]) {
                let ver = readCommandFirstLine(path, args: ["-V"])
                return DependencyState(kind: kind, isInstalled: true, path: path, version: ver)
            }
            return DependencyState(kind: kind)

        case .windowsApp:
            if let appURL = findWindowsAppBundle() {
                let infoPlist = appURL.appendingPathComponent("Contents/Info.plist")
                var ver = ""
                if let dict = NSDictionary(contentsOf: infoPlist),
                   let shortVer = dict["CFBundleShortVersionString"] as? String {
                    ver = "Windows App \(shortVer)"
                }
                return DependencyState(kind: kind, isInstalled: true, path: appURL.path, version: ver)
            }
            return DependencyState(kind: kind)
        }
    }

    nonisolated private static func findExecutable(named name: String, extraCandidates: [String]) -> String? {
        let fm = FileManager.default
        for path in extraCandidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    nonisolated private static func findWindowsAppBundle() -> URL? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let directPaths = [
            "/Applications/Windows App.app",
            "\(home)/Applications/Windows App.app",
            "/Applications/Microsoft Remote Desktop.app",
            "\(home)/Applications/Microsoft Remote Desktop.app"
        ]
        for path in directPaths where fm.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        for bundleId in ["com.microsoft.rdc.macos", "com.microsoft.rdc.mac"] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                return url
            }
        }
        return nil
    }

    nonisolated private static func readCommandFirstLine(
        _ executable: String,
        args: [String],
        ignoreWarnings: Bool = false
    ) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:\(existingPath)"
        if ignoreWarnings {
            env["PYTHONWARNINGS"] = "ignore"
        }
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let combined = String(decoding: outData, as: UTF8.self) + "\n" + String(decoding: errData, as: UTF8.self)
            let lines = combined
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && (!ignoreWarnings || !$0.contains("DeprecationWarning")) }
            return lines.first ?? ""
        } catch {
            return ""
        }
    }

    // MARK: - Auto Installation

    func ensureInstalled(
        _ required: [DependencyKind],
        autoInstall: Bool,
        onLog: @escaping @MainActor @Sendable (LogLevel, String) -> Void
    ) async -> Bool {
        await refreshAll()

        let missing = required.filter { !(states[$0]?.isInstalled ?? false) }
        if missing.isEmpty {
            return true
        }

        guard autoInstall else {
            let names = missing.map(\.displayName).joined(separator: "、")
            await MainActor.run {
                onLog(.error, "缺少必要依赖：\(names)。请点击顶部「环境依赖」进行安装。")
            }
            return false
        }

        if states[.homebrew]?.isInstalled != true {
            await MainActor.run {
                onLog(.error, "未检测到 Homebrew，无法自动安装缺失依赖（\(missing.map(\.displayName).joined(separator: "、"))）。请先安装 Homebrew (https://brew.sh)。")
            }
            return false
        }

        for kind in missing {
            let ok = await install(kind, onLog: onLog)
            if !ok {
                return false
            }
        }
        return true
    }

    @discardableResult
    func install(
        _ kind: DependencyKind,
        onLog: @escaping @MainActor @Sendable (LogLevel, String) -> Void
    ) async -> Bool {
        if kind == .homebrew {
            await MainActor.run {
                onLog(.warning, "Homebrew 需要通过官方安装脚本在终端中安装：/bin/bash -c \"$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\"")
            }
            return false
        }

        guard let brewArgs = kind.brewInstallArgs else { return false }

        if states[.homebrew]?.isInstalled != true {
            await refreshAll()
        }
        guard let brew = brewPath else {
            let msg = "未找到 Homebrew，无法自动安装 \(kind.displayName)"
            lastError = msg
            await MainActor.run { onLog(.error, msg) }
            return false
        }

        var st = state(for: kind)
        st.isInstalling = true
        states[kind] = st
        isAutoInstalling = true
        lastError = nil

        defer {
            var updated = state(for: kind)
            updated.isInstalling = false
            states[kind] = updated
            isAutoInstalling = states.values.contains(where: \.isInstalling)
        }

        await MainActor.run {
            onLog(.step, "正在通过 Homebrew 自动安装 \(kind.displayName): brew \(brewArgs.joined(separator: " "))")
        }

        let (exitCode, outputLines) = await runBrewCommand(brewPath: brew, args: brewArgs, onLog: onLog)

        if exitCode != 0 && kind == .windowsApp {
            let combined = outputLines.joined(separator: "\n").lowercased()
            if combined.contains("sudo") || combined.contains("password") || combined.contains("administrator") {
                await MainActor.run {
                    onLog(.info, "Windows App 安装包需要管理员权限，正在请求系统授权...")
                }
                let adminOK = await installCaskWithAdminPrompt(brewPath: brew, caskName: "windows-app")
                if adminOK {
                    await refreshAll()
                    let installed = states[kind]?.isInstalled ?? false
                    await MainActor.run {
                        onLog(installed ? .success : .warning, installed ? "\(kind.displayName) 安装完成。" : "授权安装已结束，但未检测到 \(kind.displayName)。")
                    }
                    return installed
                }
            }
        }

        await refreshAll()
        let installed = states[kind]?.isInstalled ?? false
        if exitCode == 0 && installed {
            await MainActor.run {
                onLog(.success, "\(kind.displayName) 自动安装成功 (\(self.states[kind]?.path ?? ""))")
            }
            return true
        } else {
            let msg = "安装 \(kind.displayName) 失败 (退出码 \(exitCode))"
            lastError = msg
            await MainActor.run {
                onLog(.error, msg)
            }
            return false
        }
    }

    private func runBrewCommand(
        brewPath: String,
        args: [String],
        onLog: @escaping @MainActor @Sendable (LogLevel, String) -> Void
    ) async -> (Int32, [String]) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: brewPath)
                proc.arguments = args

                var env = ProcessInfo.processInfo.environment
                let home = NSHomeDirectory()
                let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
                env["PATH"] = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:\(home)/.local/bin:\(existingPath)"
                env["HOME"] = home
                env["NONINTERACTIVE"] = "1"
                env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
                env["HOMEBREW_NO_ENV_HINTS"] = "1"
                proc.environment = env

                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe

                final class OutputCollector: @unchecked Sendable {
                    private let lock = NSLock()
                    var lines: [String] = []
                    var buffer = Data()

                    func append(_ data: Data) -> [String] {
                        lock.lock()
                        defer { lock.unlock() }
                        buffer.append(data)
                        var emitted: [String] = []
                        while let nl = buffer.firstIndex(of: 0x0A) {
                            let lineData = buffer.subdata(in: 0..<nl)
                            buffer.removeSubrange(0...nl)
                            var text = String(decoding: lineData, as: UTF8.self)
                            if text.hasSuffix("\r") { text.removeLast() }
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                lines.append(trimmed)
                                emitted.append(trimmed)
                            }
                        }
                        return emitted
                    }

                    func flush() -> [String] {
                        lock.lock()
                        defer { lock.unlock() }
                        guard !buffer.isEmpty else { return [] }
                        let text = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        buffer.removeAll()
                        if text.isEmpty { return [] }
                        lines.append(text)
                        return [text]
                    }
                }

                let collector = OutputCollector()
                let handle = pipe.fileHandleForReading

                let readGroup = DispatchGroup()
                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    while true {
                        let data = handle.availableData
                        if data.isEmpty { break }
                        let newLines = collector.append(data)
                        if !newLines.isEmpty {
                            Task { @MainActor in
                                for l in newLines {
                                    onLog(.detail, "  [brew] \(l)")
                                }
                            }
                        }
                    }
                    let rem = collector.flush()
                    if !rem.isEmpty {
                        Task { @MainActor in
                            for l in rem {
                                onLog(.detail, "  [brew] \(l)")
                            }
                        }
                    }
                    readGroup.leave()
                }

                do {
                    try proc.run()
                    proc.waitUntilExit()
                    readGroup.wait()
                    continuation.resume(returning: (proc.terminationStatus, collector.lines))
                } catch {
                    continuation.resume(returning: (-1, [error.localizedDescription]))
                }
            }
        }
    }

    private func installCaskWithAdminPrompt(brewPath: String, caskName: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let escapedBrew = brewPath.replacingOccurrences(of: "'", with: "'\\''")
                let script = "do shell script \"NONINTERACTIVE=1 HOMEBREW_NO_AUTO_UPDATE=1 '\(escapedBrew)' install --cask \(caskName)\" with administrator privileges"
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: proc.terminationStatus == 0)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }
}
