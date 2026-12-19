import Foundation

enum ArkUsageError: Error, LocalizedError, Equatable, Sendable {
    case invalidResponse
    case commandFailed(exitCode: Int32)
    case timedOut
    case noPlan
    case notLoggedIn
    case bucketFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return ProviderUsageErrorText.invalidResponse
        case .commandFailed(let exitCode):
            return "arkcli usage plan failed (exit \(exitCode))."
        case .timedOut:
            return "arkcli usage plan timed out. Check your connection."
        case .noPlan:
            return "No Ark Coding Plan or Agent Plan."
        case .notLoggedIn:
            return ArkAuthError.notLoggedIn.localizedDescription
        case .bucketFailed(let message):
            return message
        }
    }
}

/// Runs `arkcli usage plan` and returns its JSON stdout.
///
/// The default command discovers every subscribed personal and team SKU. Quota numbers come from
/// that snapshot only — not from local coding-agent logs, and not from the plan's inference API key.
struct ArkUsageClient: Sendable {
    static let timeout: TimeInterval = 20

    var runner: any ProcessRunning
    var timeout: TimeInterval

    init(runner: any ProcessRunning = SystemProcessRunner(), timeout: TimeInterval = ArkUsageClient.timeout) {
        self.runner = runner
        self.timeout = timeout
    }

    func fetchPlan(binaryPath: String) throws -> Data {
        let result: ProcessResult
        do {
            result = try runner.run(
                executable: binaryPath,
                arguments: ["usage", "plan"],
                environment: [:],
                timeout: timeout
            )
        } catch let error as ProcessRunnerError {
            switch error {
            case .timedOut:
                throw ArkUsageError.timedOut
            }
        }
        guard result.succeeded else {
            throw ArkUsageError.commandFailed(exitCode: result.exitCode)
        }
        guard let data = result.stdout.data(using: .utf8), !data.isEmpty else {
            throw ArkUsageError.invalidResponse
        }
        return data
    }
}
