import Darwin
import Foundation

public enum ShadowAppError: LocalizedError, Sendable {
    case weChatNotInstalled
    case cloneFailed(String)
    case signingFailed(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .weChatNotInstalled:
            return "未在 /Applications/WeChat.app 找到微信客户端。"
        case .cloneFailed(let detail):
            return "创建微信临时副本失败：\(detail)"
        case .signingFailed(let detail):
            return "对临时副本进行 ad-hoc 重签名失败：\(detail)"
        case .launchFailed(let detail):
            return "启动微信临时副本失败：\(detail)"
        }
    }
}

/// Manages an isolated ad-hoc signed copy of `/Applications/WeChat.app`.
/// Never modifies the original `/Applications/WeChat.app`.
public final class ShadowAppManager: Sendable {
    public static let officialWeChatURL = URL(fileURLWithPath: "/Applications/WeChat.app", isDirectory: true)
    public static let defaultShadowURL: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return caches
            .appendingPathComponent("WeChatExplorer", isDirectory: true)
            .appendingPathComponent("WeChatShadow.app", isDirectory: true)
    }()

    public let sourceAppURL: URL
    public let shadowAppURL: URL

    public init(
        sourceAppURL: URL = ShadowAppManager.officialWeChatURL,
        shadowAppURL: URL = ShadowAppManager.defaultShadowURL
    ) {
        self.sourceAppURL = sourceAppURL
        self.shadowAppURL = shadowAppURL
    }

    public func isOfficialWeChatRunning() -> Bool {
        let result = runProcess("/usr/bin/pgrep", arguments: ["-f", "^/Applications/WeChat\\.app/Contents/MacOS/WeChat"])
        return result.exitCode == 0 && !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func prepareShadowApp() throws {
        guard FileManager.default.fileExists(atPath: sourceAppURL.path) else {
            throw ShadowAppError.weChatNotInstalled
        }

        let parentDir = shadowAppURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: shadowAppURL.path) {
            try FileManager.default.removeItem(at: shadowAppURL)
        }

        // Prefer APFS clone via `cp -c -R`, fallback to regular `cp -R`
        var copyResult = runProcess("/bin/cp", arguments: ["-c", "-R", sourceAppURL.path, shadowAppURL.path])
        if copyResult.exitCode != 0 {
            try? FileManager.default.removeItem(at: shadowAppURL)
            copyResult = runProcess("/bin/cp", arguments: ["-R", sourceAppURL.path, shadowAppURL.path])
            guard copyResult.exitCode == 0 else {
                throw ShadowAppError.cloneFailed(copyResult.stderr.isEmpty ? "exit \(copyResult.exitCode)" : copyResult.stderr)
            }
        }

        // Remove quarantine attribute if present
        _ = runProcess("/usr/bin/xattr", arguments: ["-cr", shadowAppURL.path])
    }

    public func signShadowApp() throws {
        let workDir = shadowAppURL.deletingLastPathComponent()
        let mainEntitlementsURL = workDir.appendingPathComponent("main-entitlements.plist")

        // 1. Strip Hardened Runtime & App Sandbox cleanly from the outer app and all nested helpers/frameworks
        let stripResult = runProcess(
            "/usr/bin/codesign",
            arguments: ["--force", "--deep", "--sign", "-", shadowAppURL.path]
        )
        guard stripResult.exitCode == 0 else {
            throw ShadowAppError.signingFailed(stripResult.stderr.isEmpty ? "deep sign exit \(stripResult.exitCode)" : stripResult.stderr)
        }

        // 2. Apply minimal non-sandboxed entitlements to outer WeChatShadow.app only
        //    (keeping app-sandbox=true without Tencent's team application-groups causes WeChatAppEx bootstrap_look_up crash)
        let mainPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>com.apple.security.get-task-allow</key>
            <true/>
            <key>com.apple.security.cs.allow-jit</key>
            <true/>
        </dict>
        </plist>
        """
        try mainPlist.data(using: .utf8)?.write(to: mainEntitlementsURL, options: .atomic)

        // Sign outer bundle WITHOUT --deep so nested helper signatures stay clean
        let mainSign = runProcess(
            "/usr/bin/codesign",
            arguments: ["--force", "--sign", "-", "--entitlements", mainEntitlementsURL.path, shadowAppURL.path]
        )
        guard mainSign.exitCode == 0 else {
            throw ShadowAppError.signingFailed(mainSign.stderr.isEmpty ? "exit \(mainSign.exitCode)" : mainSign.stderr)
        }
    }

    public func launchShadowWeChat() throws -> pid_t {
        let executableURL = shadowAppURL
            .appendingPathComponent("Contents/MacOS/WeChat")
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw ShadowAppError.launchFailed("找不到临时副本可执行文件")
        }

        let process = Process()
        process.executableURL = executableURL
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            throw ShadowAppError.launchFailed(error.localizedDescription)
        }
        return process.processIdentifier
    }

    public func terminateShadowWeChat(pid: pid_t) {
        guard pid > 0 else { return }
        kill(pid, SIGTERM)
        // Wait briefly for graceful shutdown before SIGKILL
        for _ in 0..<15 {
            if kill(pid, 0) != 0 { return }
            usleep(100_000)
        }
        kill(pid, SIGKILL)
    }

    public func cleanupShadowApp() {
        // Ensure no child WeChatAppEx Helper processes stay alive before removing the bundle
        _ = runProcess("/usr/bin/pkill", arguments: ["-9", "-f", shadowAppURL.path])
        let workDir = shadowAppURL.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: shadowAppURL)
        try? FileManager.default.removeItem(at: workDir.appendingPathComponent("shadow-entitlements.plist"))
        try? FileManager.default.removeItem(at: workDir.appendingPathComponent("helper-entitlements.plist"))
        try? FileManager.default.removeItem(at: workDir.appendingPathComponent("main-entitlements.plist"))
    }

    private struct ProcessOutput {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runProcess(_ launchPath: String, arguments: [String]) -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return ProcessOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        return ProcessOutput(
            exitCode: process.terminationStatus,
            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
            stderr: String(data: stderrData, encoding: .utf8) ?? ""
        )
    }
}
