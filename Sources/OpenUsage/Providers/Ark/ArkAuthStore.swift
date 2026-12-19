import Foundation

struct ArkSession: Hashable, Sendable {
    var binaryPath: String
}

enum ArkAuthError: Error, LocalizedError, Equatable, Sendable {
    case cliMissing
    case notLoggedIn

    var errorDescription: String? {
        switch self {
        case .cliMissing:
            return "arkcli is not installed. Install it, then run arkcli auth login."
        case .notLoggedIn:
            return "Not logged in to arkcli. Run arkcli auth login."
        }
    }
}

/// Finds the `arkcli` binary and whether an identity directory already exists.
///
/// The menu-bar app does not inherit a login-shell `PATH`, so the probe checks an absolute
/// `ARKCLI`, the usual install locations, the process `PATH`, then the captured login-shell
/// `PATH`. A non-empty `~/.arkcli/identities` subdirectory means `arkcli auth login` has been
/// used. Token files are never opened.
struct ArkAuthStore: Sendable {
    var homeDirectory: @Sendable () -> URL
    var environment: @Sendable () -> [String: String]
    var loginPath: @Sendable () -> String?
    var isExecutable: @Sendable (String) -> Bool
    var hasIdentityDirectory: @Sendable (URL) -> Bool

    init(
        homeDirectory: @escaping @Sendable () -> URL = { FileManager.default.homeDirectoryForCurrentUser },
        environment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        loginPath: @escaping @Sendable () -> String? = { LoginShellEnvironment.shared.value(for: "PATH") },
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        hasIdentityDirectory: @escaping @Sendable (URL) -> Bool = Self.defaultHasIdentityDirectory
    ) {
        self.homeDirectory = homeDirectory
        self.environment = environment
        self.loginPath = loginPath
        self.isExecutable = isExecutable
        self.hasIdentityDirectory = hasIdentityDirectory
    }

    func probe() -> Result<ArkSession, ArkAuthError> {
        guard let binaryPath = binaryCandidates().first(where: isExecutable) else {
            return .failure(.cliMissing)
        }
        guard hasIdentityDirectory(homeDirectory()) else {
            return .failure(.notLoggedIn)
        }
        return .success(ArkSession(binaryPath: binaryPath))
    }

    static func defaultHasIdentityDirectory(_ home: URL) -> Bool {
        let identities = home.appendingPathComponent(".arkcli/identities", isDirectory: true)
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: identities,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        return children.contains { child in
            (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    private func binaryCandidates() -> [String] {
        let env = environment()
        var candidates: [String] = []
        if let override = env["ARKCLI"], override.hasPrefix("/") {
            candidates.append(override)
        }
        let home = homeDirectory()
        candidates.append(home.appendingPathComponent(".local/share/npm-global/bin/arkcli").path)
        candidates.append("/opt/homebrew/bin/arkcli")
        candidates.append("/usr/local/bin/arkcli")
        candidates.append(contentsOf: Self.binaries(on: env["PATH"]))
        let processPath = env["PATH"]
        if let loginPath = loginPath(), loginPath != processPath {
            candidates.append(contentsOf: Self.binaries(on: loginPath))
        }
        return candidates
    }

    private static func binaries(on path: String?) -> [String] {
        guard let path else { return [] }
        return path.split(separator: ":", omittingEmptySubsequences: true).compactMap { entry in
            guard entry.hasPrefix("/") else { return nil }
            let directory = entry.hasSuffix("/") ? entry.dropLast() : entry
            return "\(directory)/arkcli"
        }
    }
}
