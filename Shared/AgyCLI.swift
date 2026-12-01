import Foundation

enum GeminiCLIError: LocalizedError, Equatable {
    case cliNotFound
    case authRequired
    case timedOut
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "Antigravity CLI (agy) not found"
        case .authRequired:
            return "Antigravity CLI (agy) is not signed in"
        case .timedOut:
            return "Antigravity CLI (agy) timed out"
        case .executionFailed(let detail):
            return detail
        }
    }
}

/// Antigravity CLI (`agy`) から公式の `/usage` コマンド経由で使用量 JSON を取得する。
/// トークンや Keychain を直接読まず、認証管理は `agy` に任せる。
enum AgyCLI {
    static let defaultTimeoutSeconds = 20

    static func candidatePaths(
        environment: [String: String]? = nil,
        home: URL = CursorSession.realHomeDirectory
    ) -> [URL] {
        let env = environment ?? ProcessInfo.processInfo.environment
        var urls: [URL] = []
        func add(_ url: URL) {
            let standardized = url.standardizedFileURL
            if !urls.contains(standardized) {
                urls.append(standardized)
            }
        }

        for key in ["AGY_CLI_PATH", "AGY_PATH"] {
            if let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                add(URL(fileURLWithPath: raw))
            }
        }

        add(home.appendingPathComponent(".local/bin/agy"))
        add(URL(fileURLWithPath: "/opt/homebrew/bin/agy"))
        add(URL(fileURLWithPath: "/usr/local/bin/agy"))
        add(URL(fileURLWithPath: "/Applications/Antigravity.app/Contents/Resources/app/bin/agy"))

        if let pathEnv = env["PATH"], !pathEnv.isEmpty {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                add(URL(fileURLWithPath: String(dir), isDirectory: true).appendingPathComponent("agy"))
            }
        }
        return urls
    }

    static func resolveExecutableURL(
        environment: [String: String]? = nil,
        home: URL = CursorSession.realHomeDirectory,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        for url in candidatePaths(environment: environment, home: home) {
            if isExecutable(url.path) {
                return url
            }
        }
        return nil
    }

    /// Launch Services 経由で起動した GUI アプリは PATH が最小限なため、標準的な配置先を補う。
    static func buildEnvironment(
        base: [String: String]? = nil,
        home: URL = CursorSession.realHomeDirectory
    ) -> [String: String] {
        var env = base ?? ProcessInfo.processInfo.environment
        if env["HOME"]?.isEmpty != false {
            env["HOME"] = home.path
        }
        let defaults = [
            home.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var merged: [String] = []
        for entry in defaults + existing where !entry.isEmpty && !merged.contains(entry) {
            merged.append(entry)
        }
        env["PATH"] = merged.joined(separator: ":")
        return env
    }

    static func fetchUsageData(timeoutSeconds: Int = defaultTimeoutSeconds) async throws -> Data {
        guard let executable = resolveExecutableURL() else {
            throw GeminiCLIError.cliNotFound
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try runUsageBlocking(executable: executable, timeoutSeconds: timeoutSeconds)
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runUsageBlocking(executable: URL, timeoutSeconds: Int) throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--print", "/usage",
            "--output-format", "json",
            "--print-timeout", "\(timeoutSeconds)s"
        ]
        process.environment = buildEnvironment()
        process.currentDirectoryURL = FileManager.default.temporaryDirectory

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            usageLogger.error("agy failed to start: \(error.localizedDescription, privacy: .public)")
            throw GeminiCLIError.executionFailed(error.localizedDescription)
        }

        let lock = NSLock()
        var timedOut = false
        let killer = DispatchWorkItem {
            if process.isRunning {
                lock.lock()
                timedOut = true
                lock.unlock()
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .seconds(timeoutSeconds + 5),
            execute: killer
        )

        // パイプ詰まりによるデッドロックを避けるため stdout / stderr を並列に読み切る。
        let readGroup = DispatchGroup()
        var stdoutData = Data()
        var stderrData = Data()

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        process.waitUntilExit()
        killer.cancel()
        readGroup.wait()

        lock.lock()
        let didTimeout = timedOut
        lock.unlock()
        if didTimeout {
            throw GeminiCLIError.timedOut
        }

        let stdoutText = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderrText = String(data: stderrData, encoding: .utf8) ?? ""

        guard process.terminationStatus == 0 else {
            throw classifyFailure(
                exitCode: process.terminationStatus,
                stdout: stdoutText,
                stderr: stderrText
            )
        }

        return extractJSONObject(from: stdoutData)
    }

    /// 先頭にスピナーや警告行が混ざっていても JSON オブジェクト部分だけを取り出す。
    static func extractJSONObject(from data: Data) -> Data {
        guard let start = data.firstIndex(of: UInt8(ascii: "{")),
              let end = data.lastIndex(of: UInt8(ascii: "}")),
              start <= end
        else {
            return data
        }
        return data[start...end]
    }

    static func classifyFailure(exitCode: Int32, stdout: String, stderr: String) -> Error {
        let combined = (stderr + "\n" + stdout).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = combined.lowercased()

        if lower.contains("429")
            || lower.contains("rate limit")
            || lower.contains("resource_exhausted")
            || lower.contains("too many requests")
        {
            return UsageAPIError.rateLimited(retryAfter: nil)
        }

        if lower.contains("not signed in")
            || lower.contains("not logged in")
            || lower.contains("unauthenticated")
            || lower.contains("unauthorized")
            || lower.contains("sign in")
            || lower.contains("please login")
            || lower.contains("run /login")
            || lower.contains("authentication required")
            || lower.contains("401")
        {
            return GeminiCLIError.authRequired
        }

        if lower.contains("timed out") || lower.contains("deadline exceeded") {
            return GeminiCLIError.timedOut
        }

        let firstLine = combined
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        if let firstLine, !firstLine.isEmpty {
            return GeminiCLIError.executionFailed("agy: \(String(firstLine.prefix(160)))")
        }
        return GeminiCLIError.executionFailed("agy exit \(exitCode)")
    }
}
