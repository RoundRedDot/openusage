import Foundation

/// The menu-bar app does not inherit the shell's PATH. Use the agy install locations directly.
struct AntigravityCLI: Sendable {
    var runner: ProcessRunning = SystemProcessRunner()
    var executable: @Sendable () -> String? = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func quota() throws -> [MetricLine] {
        guard let path = executable() else { throw UsageError.missing }
        let result: ProcessResult
        do {
            result = try runner.run(executable: path, arguments: ["usage", "--json"], environment: [:], timeout: 20)
        } catch {
            throw UsageError.failed
        }
        guard result.succeeded else { throw UsageError.failed }
        guard let lines = AntigravityUsageMapper.parseCLIUsage(Data(result.stdout.utf8)), !lines.isEmpty else {
            throw UsageError.invalidResponse
        }
        return lines
    }

    /// Only the CLI renames quota fields. Preserve command.name and the HTTP wire format.
    static func usageDecoder() -> JSONDecoder {
        enum Key: String, CodingKey { case bucketId, displayName, remainingFraction, resetTime }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .custom { path in
            let key = path[path.count - 1]
            switch key.stringValue {
            case "name" where path.dropLast().last?.intValue != nil: return Key.displayName
            case "id": return Key.bucketId
            case "remaining_fraction": return Key.remainingFraction
            case "reset_time": return Key.resetTime
            default: return key
            }
        }
        return decoder
    }

    enum UsageError: LocalizedError {
        case missing, failed, invalidResponse

        var errorDescription: String? {
            switch self {
            case .missing: "Install agy to read Antigravity quota windows."
            case .failed: "Couldn't run agy usage. Check your Antigravity sign-in and try again."
            case .invalidResponse: "No usable quota windows in agy usage. Update agy and try again."
            }
        }
    }
}
