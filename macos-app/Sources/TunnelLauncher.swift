import AppKit
import ApplicationServices
import Darwin
import Foundation

@MainActor
final class TunnelLauncher {
    struct ManagedRDPTunnel {
        let hostId: UUID
        let rdpHostname: String
        let localPort: Int
        let process: Process
        let keepAlivePipe: Pipe
        let clientId: String
        let clientSecret: String
    }

    let configDir: URL
    let sessionsDir: URL
    let rdpDir: URL

    var proxyScriptURL: URL {
        configDir.appendingPathComponent("cf_ssh_proxy.sh")
    }

    var rdpWatchdogScriptURL: URL {
        configDir.appendingPathComponent("cf_rdp_watchdog.sh")
    }

    private var tokenIdURL: URL {
        configDir.appendingPathComponent("token_id")
    }

    private var tokenSecretURL: URL {
        configDir.appendingPathComponent("token_secret")
    }

    private var cloudflaredPathURL: URL {
        configDir.appendingPathComponent("cloudflared_path")
    }

    private var activeRDPTunnels: [UUID: ManagedRDPTunnel] = [:]
    private var isShuttingDown: Bool = false

    init(appSupportDir: URL) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.configDir = home.appendingPathComponent(".config/cf-vps-admin", isDirectory: true)
        self.sessionsDir = configDir.appendingPathComponent("sessions", isDirectory: true)
        self.rdpDir = appSupportDir.appendingPathComponent("rdp", isDirectory: true)

        ensureDirectories()
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: rdpDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configDir.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessionsDir.path)
    }

    // MARK: - Sync Cloudflare Proxy Script & Credentials

    func syncProxyConfiguration(token: CloudflareServiceToken, cloudflaredPath: String?) {
        ensureDirectories()
        let fm = FileManager.default

        let cfPath = (cloudflaredPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        writeSecretFile(cfPath, to: cloudflaredPathURL, removeIfEmpty: false)
        writeSecretFile(token.trimmedClientId, to: tokenIdURL, removeIfEmpty: true)
        writeSecretFile(token.trimmedClientSecret, to: tokenSecretURL, removeIfEmpty: true)

        let script = """
        #!/bin/sh
        set -eu
        CONF_DIR="$(cd "$(dirname "$0")" && pwd)"
        HOST="${1:-}"
        if [ -z "$HOST" ]; then
          echo "Missing target hostname" >&2
          exit 2
        fi
        CF_BIN=""
        if [ -r "$CONF_DIR/cloudflared_path" ]; then
          IFS= read -r CF_BIN < "$CONF_DIR/cloudflared_path" || true
        fi
        if [ -z "$CF_BIN" ] || [ ! -x "$CF_BIN" ]; then
          for cand in /opt/homebrew/bin/cloudflared /usr/local/bin/cloudflared /usr/bin/cloudflared; do
            if [ -x "$cand" ]; then
              CF_BIN="$cand"
              break
            fi
          done
        fi
        if [ -z "$CF_BIN" ]; then
          echo "cloudflared binary not found" >&2
          exit 127
        fi
        if [ -r "$CONF_DIR/token_id" ]; then
          IFS= read -r TOKEN_ID < "$CONF_DIR/token_id" || true
          if [ -n "$TOKEN_ID" ]; then
            export TUNNEL_SERVICE_TOKEN_ID="$TOKEN_ID"
          fi
        fi
        if [ -r "$CONF_DIR/token_secret" ]; then
          IFS= read -r TOKEN_SECRET < "$CONF_DIR/token_secret" || true
          if [ -n "$TOKEN_SECRET" ]; then
            export TUNNEL_SERVICE_TOKEN_SECRET="$TOKEN_SECRET"
          fi
        fi
        exec "$CF_BIN" access ssh --hostname "$HOST"
        """
        try? script.write(to: proxyScriptURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: proxyScriptURL.path)
        removexattr(proxyScriptURL.path, "com.apple.quarantine", 0)

        ensureRDPWatchdogScript()
    }

    private func ensureRDPWatchdogScript() {
        ensureDirectories()
        let fm = FileManager.default
        let watchdogScript = """
        #!/bin/sh
        CF_BIN="$1"
        RDP_HOST="$2"
        LOCAL_URL="$3"
        exec 3<&0 </dev/null
        "$CF_BIN" access rdp --hostname "$RDP_HOST" --url "$LOCAL_URL" &
        CF_PID=$!
        (
          cat <&3 >/dev/null 2>&1
          kill -TERM "$CF_PID" 2>/dev/null || true
          sleep 0.15
          kill -KILL "$CF_PID" 2>/dev/null || true
        ) &
        WATCH_PID=$!
        exec 3<&-
        trap 'kill -TERM "$CF_PID" 2>/dev/null || true; sleep 0.1; kill -KILL "$CF_PID" "$WATCH_PID" 2>/dev/null || true; exit 0' TERM INT HUP
        wait "$CF_PID" 2>/dev/null
        RC=$?
        kill -TERM "$WATCH_PID" 2>/dev/null || true
        exit "$RC"
        """
        try? watchdogScript.write(to: rdpWatchdogScriptURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rdpWatchdogScriptURL.path)
        removexattr(rdpWatchdogScriptURL.path, "com.apple.quarantine", 0)
    }

    private func writeSecretFile(_ content: String, to url: URL, removeIfEmpty: Bool) {
        let fm = FileManager.default
        if content.isEmpty && removeIfEmpty {
            try? fm.removeItem(at: url)
            return
        }
        try? content.write(to: url, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - One-Click SSH in macOS Built-in Terminal.app

    func launchTerminalSSH(
        host: VPSHost,
        token: CloudflareServiceToken,
        cloudflaredPath: String?,
        sshpassPath: String?
    ) throws {
        syncProxyConfiguration(token: token, cloudflaredPath: cloudflaredPath)
        ensureDirectories()

        let fm = FileManager.default
        let shortId = host.id.uuidString.prefix(8).lowercased()
        let scriptURL = sessionsDir.appendingPathComponent("ssh-\(shortId).command")
        let pwFileURL = sessionsDir.appendingPathComponent("pw-\(shortId).secret")

        var sshArgs: [String] = [
            "/usr/bin/ssh",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4"
        ]

        if host.sshPort != 22 {
            sshArgs.append(contentsOf: ["-p", "\(host.sshPort)"])
        }

        if host.useCloudflareSSH {
            sshArgs.append(contentsOf: ["-o", "ProxyCommand=\(proxyScriptURL.path) %h"])
        }

        var useSSHPass = false
        switch host.sshAuthMode {
        case .defaultKey:
            break
        case .privateKey:
            let expanded = NSString(string: host.sshKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)).expandingTildeInPath
            if !expanded.isEmpty {
                sshArgs.append(contentsOf: ["-i", expanded, "-o", "IdentitiesOnly=yes"])
            }
        case .password:
            if !host.sshPassword.isEmpty, let sshpassPath, !sshpassPath.isEmpty {
                writeSecretFile(host.sshPassword, to: pwFileURL, removeIfEmpty: false)
                useSSHPass = true
                sshArgs.insert(contentsOf: [sshpassPath, "-f", pwFileURL.path], at: 0)
                sshArgs.append(contentsOf: ["-o", "PreferredAuthentications=password,keyboard-interactive", "-o", "PubkeyAuthentication=no"])
            } else {
                try? fm.removeItem(at: pwFileURL)
            }
        }

        if !useSSHPass {
            try? fm.removeItem(at: pwFileURL)
        }

        sshArgs.append("\(host.sshUser)@\(host.sshHostname)")

        let quotedCommand = sshArgs.map(shellQuote).joined(separator: " ")
        let safeTitle = "\(host.displayName) (\(host.sshConnectionLabel))"
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\\", with: "")

        let tunnelLabel = host.useCloudflareSSH ? "Cloudflare Tunnel + Service Token" : "Direct SSH"
        let scriptContent = """
        #!/bin/zsh
        printf '\\033]0;\(safeTitle)\\007'
        clear
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  CF VPS Admin · 一键 SSH 终端"
        echo "  主机: \(safeTitle)"
        echo "  通道: \(tunnelLabel)"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        exec \(quotedCommand)
        """

        try scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        removexattr(scriptURL.path, "com.apple.quarantine", 0)

        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalURL, configuration: config)
    }

    // MARK: - One-Click RDP via cloudflared + Windows App.app

    func launchWindowsAppRDP(
        host: VPSHost,
        token: CloudflareServiceToken,
        cloudflaredPath: String,
        windowsAppURL: URL,
        onStatusUpdate: @escaping @MainActor @Sendable (RDPTunnelStatus) -> Void,
        onLog: @escaping @MainActor @Sendable (LogLevel, String) -> Void
    ) async throws -> Int {
        guard !isShuttingDown else {
            throw NSError(domain: "CFVPSAdmin", code: 3, userInfo: [NSLocalizedDescriptionKey: "应用正在退出，已取消建立 RDP 隧道"])
        }

        let rdpHost = VPSHost.normalizeHostname(host.rdpHostname)
        guard !rdpHost.isEmpty else {
            throw NSError(domain: "CFVPSAdmin", code: 1, userInfo: [NSLocalizedDescriptionKey: "未配置 RDP Tunnel 域名"])
        }

        let localPort: Int
        if let existing = activeRDPTunnels[host.id],
           existing.process.isRunning,
           existing.rdpHostname == rdpHost,
           existing.clientId == token.trimmedClientId,
           existing.clientSecret == token.trimmedClientSecret,
           Self.canConnectTCP(port: existing.localPort) {
            localPort = existing.localPort
            await MainActor.run {
                onStatusUpdate(.running(port: localPort, pid: existing.process.processIdentifier))
                onLog(.info, "复用已运行中的 RDP 隧道 (127.0.0.1:\(localPort) -> \(rdpHost))")
            }
        } else {
            stopRDPTunnel(for: host.id)
            ensureRDPWatchdogScript()
            await MainActor.run {
                onStatusUpdate(.starting)
            }

            let desiredPort = host.rdpLocalPort > 1024 ? host.rdpLocalPort : 13389
            if !Self.isTCPPortAvailable(desiredPort) {
                await Self.reclaimStaleCloudflaredOnPort(desiredPort, rdpHostname: rdpHost)
            }
            let chosenPort = Self.isTCPPortAvailable(desiredPort) ? desiredPort : (Self.findAvailableLocalPort() ?? desiredPort)

            let keepAlivePipe = Pipe()
            let proc = Process()
            proc.executableURL = rdpWatchdogScriptURL
            proc.arguments = [
                cloudflaredPath,
                rdpHost,
                "127.0.0.1:\(chosenPort)"
            ]

            var env = ProcessInfo.processInfo.environment
            if token.isConfigured {
                env["TUNNEL_SERVICE_TOKEN_ID"] = token.trimmedClientId
                env["TUNNEL_SERVICE_TOKEN_SECRET"] = token.trimmedClientSecret
            }
            proc.environment = env

            let errPipe = Pipe()
            proc.standardInput = keepAlivePipe
            proc.standardOutput = Pipe()
            proc.standardError = errPipe

            let hostId = host.id
            proc.terminationHandler = { [weak self] finished in
                Task { @MainActor in
                    guard let self else { return }
                    if let current = self.activeRDPTunnels[hostId],
                       current.process.processIdentifier == finished.processIdentifier {
                        self.activeRDPTunnels.removeValue(forKey: hostId)
                        try? current.keepAlivePipe.fileHandleForWriting.close()
                        onStatusUpdate(.stopped)
                    }
                }
            }

            try proc.run()
            try? keepAlivePipe.fileHandleForReading.close()

            let tunnel = ManagedRDPTunnel(
                hostId: host.id,
                rdpHostname: rdpHost,
                localPort: chosenPort,
                process: proc,
                keepAlivePipe: keepAlivePipe,
                clientId: token.trimmedClientId,
                clientSecret: token.trimmedClientSecret
            )
            activeRDPTunnels[host.id] = tunnel

            let ready = await Self.waitForLocalPort(chosenPort, process: proc, timeoutSeconds: 4.5)
            if !ready || isShuttingDown {
                stopRDPTunnel(for: host.id)
                let errData = errPipe.fileHandleForReading.availableData
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = isShuttingDown
                    ? "应用正在退出，已断开 RDP 隧道"
                    : (errText.isEmpty ? "cloudflared RDP 隧道启动超时" : errText)
                await MainActor.run {
                    onStatusUpdate(.failed(msg))
                }
                throw NSError(domain: "CFVPSAdmin", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
            }

            localPort = chosenPort
            await MainActor.run {
                onStatusUpdate(.running(port: localPort, pid: proc.processIdentifier))
                onLog(.success, "RDP 隧道已就绪: 127.0.0.1:\(localPort) -> \(rdpHost)")
            }
        }

        // Write .rdp file and open with Windows App
        let shortId = host.id.uuidString.prefix(8).lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safePrefix = host.displayName
            .components(separatedBy: allowed.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        let hostRdpDir = rdpDir.appendingPathComponent(shortId, isDirectory: true)
        try? FileManager.default.createDirectory(at: hostRdpDir, withIntermediateDirectories: true)
        let fileName = (safePrefix.isEmpty ? "rdp" : safePrefix) + ".rdp"
        let rdpFileURL = hostRdpDir.appendingPathComponent(fileName)

        let passwordToFill = host.rdpPassword
        let promptOnClient = passwordToFill.isEmpty ? 0 : 1

        var rdpLines: [String] = [
            "full address:s:127.0.0.1:\(localPort)",
            "prompt for credentials on client:i:\(promptOnClient)",
            "authentication level:i:0",
            "screen mode id:i:\(host.rdpFullScreen ? 2 : 1)",
            "use multimon:i:0",
            "desktopwidth:i:0",
            "desktopheight:i:0",
            "session bpp:i:32",
            "dynamic resolution:i:1",
            "smart sizing:i:1",
            "allow font smoothing:i:1",
            "forcehidpioptimizations:i:0",
            "redirectclipboard:i:1",
            "audiomode:i:0",
            "autoreconnection enabled:i:0"
        ]
        let cleanRdpUser = host.rdpUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanRdpUser.isEmpty {
            rdpLines.append("username:s:\(cleanRdpUser)")
        }
        let cleanDomain = host.rdpDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDomain.isEmpty {
            rdpLines.append("domain:s:\(cleanDomain)")
        }

        let rdpContent = rdpLines.joined(separator: "\r\n") + "\r\n"
        try rdpContent.write(to: rdpFileURL, atomically: true, encoding: .utf8)
        removexattr(rdpFileURL.path, "com.apple.quarantine", 0)

        if !passwordToFill.isEmpty {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(passwordToFill, forType: .string)
            pb.setString(passwordToFill, forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        _ = try await NSWorkspace.shared.open([rdpFileURL], withApplicationAt: windowsAppURL, configuration: config)

        if !passwordToFill.isEmpty {
            Task { @MainActor in
                await Self.autoFillWindowsAppPassword(password: passwordToFill, onLog: onLog)
            }
        }
        return localPort
    }

    func stopRDPTunnel(for hostId: UUID) {
        if let existing = activeRDPTunnels.removeValue(forKey: hostId) {
            terminateTunnelSync(existing)
            Self.closeWindowsAppSessionWindows(forPorts: [existing.localPort])
        }
    }

    func stopAllRDPTunnels() {
        isShuttingDown = true
        let all = Array(activeRDPTunnels.values)
        activeRDPTunnels.removeAll()
        let ports = all.map(\.localPort)
        Self.closeWindowsAppSessionWindows(forPorts: ports)
        for tunnel in all {
            terminateTunnelSync(tunnel)
        }
    }

    private func terminateTunnelSync(_ tunnel: ManagedRDPTunnel) {
        try? tunnel.keepAlivePipe.fileHandleForWriting.close()
        let pid = tunnel.process.processIdentifier
        if pid > 0 {
            let killChildrenTerm = Process()
            killChildrenTerm.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            killChildrenTerm.arguments = ["-TERM", "-P", "\(pid)"]
            try? killChildrenTerm.run()
            killChildrenTerm.waitUntilExit()
        }
        if tunnel.process.isRunning {
            tunnel.process.terminate()
        }
        for _ in 0..<10 {
            if !tunnel.process.isRunning { break }
            usleep(25_000)
        }
        if pid > 0 && tunnel.process.isRunning {
            let killChildrenForce = Process()
            killChildrenForce.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            killChildrenForce.arguments = ["-KILL", "-P", "\(pid)"]
            try? killChildrenForce.run()
            killChildrenForce.waitUntilExit()
            kill(pid, SIGKILL)
        }
    }

    private static func closeWindowsAppSessionWindows(forPorts ports: [Int]) {
        guard !ports.isEmpty, AXIsProcessTrusted(), let runningApp = findRunningWindowsApp() else { return }
        let appEl = AXUIElementCreateApplication(runningApp.processIdentifier)
        let windows = axElementArray(appEl, "AXWindows")
        let portMarkers = ports.map { "127.0.0.1:\($0)" }

        for win in windows {
            let title = axStringAttribute(win, "AXTitle") ?? ""
            guard portMarkers.contains(where: { title.contains($0) }) else { continue }

            for sheet in axElementArray(win, "AXSheets") {
                if let cancelBtn = axSingleElement(sheet, "AXCancelButton") ?? findCancelOrOKButton(in: sheet) {
                    AXUIElementPerformAction(cancelBtn, "AXPress" as CFString)
                }
            }
            if let closeBtn = axSingleElement(win, "AXCloseButton") {
                AXUIElementPerformAction(closeBtn, "AXPress" as CFString)
            }
        }
    }

    private static func findCancelOrOKButton(in container: AXUIElement) -> AXUIElement? {
        findElement(in: container, maxDepth: 6) { el in
            guard axStringAttribute(el, "AXRole") == "AXButton" else { return false }
            let title = axStringAttribute(el, "AXTitle")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title == "Cancel" || title == "取消" || title == "OK" || title == "确定" || title == "Close" || title == "关闭"
        }
    }

    // MARK: - Windows App Auto-Fill & Port Reclamation

    private static func reclaimStaleCloudflaredOnPort(_ port: Int, rdpHostname: String) async {
        let escapedHost = NSRegularExpression.escapedPattern(for: rdpHostname)
        let pattern = "cloudflared access rdp --hostname \(escapedHost) --url 127\\.0\\.0\\.1:\(port)"
        let killer = Process()
        killer.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        killer.arguments = ["-TERM", "-f", pattern]
        try? killer.run()
        killer.waitUntilExit()
        try? await Task.sleep(for: .milliseconds(160))
    }

    private static func autoFillWindowsAppPassword(
        password: String,
        onLog: @escaping @MainActor @Sendable (LogLevel, String) -> Void
    ) async {
        var trusted = AXIsProcessTrusted()
        if !trusted {
            let promptKey = "AXTrustedCheckOptionPrompt" as CFString
            let opts = [promptKey: kCFBooleanTrue!] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(opts)
            onLog(.warning, "请在弹出的系统授权提示中允许「CF VPS 管理面板」控制电脑（系统设置 -> 隐私与安全性 -> 辅助功能），以便自动填入 RDP 密码；当前密码也已复制到剪贴板 (⌘V)。")
        }

        let deadline = Date().addingTimeInterval(15.0)
        while Date() < deadline {
            if AXIsProcessTrusted(),
               let runningApp = findRunningWindowsApp(),
               let appEl = Optional(AXUIElementCreateApplication(runningApp.processIdentifier)),
               let match = findCredentialSecureField(in: appEl) {
                runningApp.activate()
                AXUIElementSetAttributeValue(match.secureField, "AXFocused" as CFString, kCFBooleanTrue)

                let existingLen = axValueLength(match.secureField)
                if existingLen > 0, let selectAllItem = findMenuBarCommandItem(in: appEl, keyChar: "A", modifiers: 0) {
                    AXUIElementPerformAction(selectAllItem, "AXPress" as CFString)
                    try? await Task.sleep(for: .milliseconds(30))
                }

                // Re-write clipboard right before pasting to guarantee integrity
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(password, forType: .string)
                pb.setString(password, forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))

                var pastedViaMenu = false
                if let pasteItem = findMenuBarCommandItem(in: appEl, keyChar: "V", modifiers: 0) {
                    let pasteErr = AXUIElementPerformAction(pasteItem, "AXPress" as CFString)
                    pastedViaMenu = (pasteErr == .success)
                    try? await Task.sleep(for: .milliseconds(60))
                }

                if !pastedViaMenu {
                    postCmdV(to: runningApp.processIdentifier)
                    try? await Task.sleep(for: .milliseconds(60))
                }

                try? await Task.sleep(for: .milliseconds(80))

                if let submitBtn = findContinueButton(in: match.container) {
                    AXUIElementPerformAction(submitBtn, "AXPress" as CFString)
                    onLog(.success, "已自动填入 RDP 密码并提交连接。")
                } else {
                    onLog(.info, "已自动填入 RDP 密码，请点击 Continue 继续连接。")
                }
                return
            }

            try? await Task.sleep(for: .milliseconds(120))
        }

        if AXIsProcessTrusted() {
            onLog(.info, "未检测到需要输入密码的窗口（可能已通过保存的凭据直接连接），密码仍保留在剪贴板中。")
        }
    }

    private static func findRunningWindowsApp() -> NSRunningApplication? {
        for bundleId in ["com.microsoft.rdc.macos", "com.microsoft.rdc.mac"] {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
                return app
            }
        }
        return nil
    }

    private static func findCredentialSecureField(in appEl: AXUIElement) -> (container: AXUIElement, secureField: AXUIElement)? {
        let windows = axElementArray(appEl, "AXWindows")
        for win in windows {
            let sheets = axElementArray(win, "AXSheets")
            for sheet in sheets {
                if let field = findElement(in: sheet, maxDepth: 8, predicate: { el in
                    axStringAttribute(el, "AXSubrole") == "AXSecureTextField"
                }) {
                    return (sheet, field)
                }
            }
            if let field = findElement(in: win, maxDepth: 8, predicate: { el in
                axStringAttribute(el, "AXSubrole") == "AXSecureTextField"
            }) {
                return (win, field)
            }
        }
        return nil
    }

    private static func findContinueButton(in container: AXUIElement) -> AXUIElement? {
        if let defBtn = axSingleElement(container, "AXDefaultButton") {
            return defBtn
        }
        return findElement(in: container, maxDepth: 8) { el in
            guard axStringAttribute(el, "AXRole") == "AXButton" else { return false }
            let title = axStringAttribute(el, "AXTitle")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title == "Continue" || title == "继续" || title == "OK" || title == "确定"
        }
    }

    private static func findMenuBarCommandItem(in appEl: AXUIElement, keyChar: String, modifiers: Int) -> AXUIElement? {
        guard let menuBar = axSingleElement(appEl, "AXMenuBar") else { return nil }
        return findElement(in: menuBar, maxDepth: 6) { el in
            guard axStringAttribute(el, "AXRole") == "AXMenuItem" else { return false }
            guard let ch = axStringAttribute(el, "AXMenuItemCmdChar"),
                  ch.caseInsensitiveCompare(keyChar) == .orderedSame else { return false }
            let mods = axIntAttribute(el, "AXMenuItemCmdModifiers") ?? 0
            return mods == modifiers
        }
    }

    private static func findElement(
        in root: AXUIElement,
        maxDepth: Int,
        predicate: (AXUIElement) -> Bool
    ) -> AXUIElement? {
        if predicate(root) { return root }
        guard maxDepth > 0 else { return nil }
        for child in axElementArray(root, "AXChildren") {
            if let found = findElement(in: child, maxDepth: maxDepth - 1, predicate: predicate) {
                return found
            }
        }
        return nil
    }

    private static func axSingleElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private static func axElementArray(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let arr = ref as? [AXUIElement] else { return [] }
        return arr
    }

    private static func axStringAttribute(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success else { return nil }
        return ref as? String
    }

    private static func axValueLength(_ el: AXUIElement) -> Int {
        if let count = axIntAttribute(el, "AXNumberOfCharacters") {
            return count
        }
        return axStringAttribute(el, "AXValue")?.count ?? 0
    }

    private static func axIntAttribute(_ el: AXUIElement, _ attr: String) -> Int? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let num = ref as? NSNumber else { return nil }
        return num.intValue
    }

    private static func postCmdV(to pid: pid_t) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.postToPid(pid)
        keyUp.postToPid(pid)
    }

    // MARK: - Helpers

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func waitForLocalPort(_ port: Int, process: Process, timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !process.isRunning {
                return false
            }
            if canConnectTCP(port: port) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(70))
        }
        return canConnectTCP(port: port)
    }

    private static func canConnectTCP(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    private static func isTCPPortAvailable(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    private static func findAvailableLocalPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return nil }

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
