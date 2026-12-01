import Foundation

extension Provider {
    /// The official installation or download page for this provider.
    public var installURL: URL {
        switch self {
        case .claude: URL(string: "https://code.claude.com/docs/en/setup")!
        case .codex: URL(string: "https://developers.openai.com/codex/cli")!
        case .cursor: URL(string: "https://cursor.com/download")!
        case .antigravity: URL(string: "https://antigravity.google/download")!
        }
    }

    /// The executable name Uzzy looks up for CLI-backed providers, or `nil`
    /// for Cursor.
    public var cliExecutableName: String? {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .cursor: nil
        case .antigravity: "agy"
        }
    }

    /// Arguments passed to the official CLI to start its interactive sign-in
    /// flow in Terminal. Antigravity's `agy` has no `login` subcommand and
    /// starts its sign-in flow when invoked with no arguments.
    public var signInArguments: [String] {
        switch self {
        case .claude: ["auth", "login"]
        case .codex: ["login"]
        case .cursor, .antigravity: []
        }
    }
}

/// Detection and sign-in helpers shared by onboarding and popover cards.
public enum ProviderSetup {
    /// Default directories where macOS applications live.
    public static func defaultApplicationsDirectories(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            URL(filePath: "/Applications", directoryHint: .isDirectory),
            home.appending(path: "Applications", directoryHint: .isDirectory),
        ]
    }

    /// The `Cursor.app` bundle if installed in `/Applications` or
    /// `~/Applications`.
    public static func cursorAppURL(
        applicationsDirectories: [URL]? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        let directories = applicationsDirectories ?? defaultApplicationsDirectories(home: home)
        let files = FileManager.default
        for directory in directories {
            let candidate = directory.appending(path: "Cursor.app", directoryHint: .isDirectory)
            if files.fileExists(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        return nil
    }

    /// Cursor is considered installed when its app bundle or its `state.vscdb`
    /// storage exists on this Mac.
    public static func isCursorInstalled(
        applicationsDirectories: [URL]? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        if cursorAppURL(applicationsDirectories: applicationsDirectories, home: home) != nil {
            return true
        }
        let database = home.appending(path: "Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        return FileManager.default.fileExists(atPath: database.path(percentEncoded: false))
    }

    /// Detects which providers are installed on this Mac: official CLIs via
    /// `ExecutableLocator`, and Cursor via its app bundle or `state.vscdb`.
    public static func detectedProviders(
        locator: any ExecutableLocating,
        applicationsDirectories: [URL]? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async -> Set<Provider> {
        var detected: Set<Provider> = []
        for provider in Provider.allCases {
            if let executable = provider.cliExecutableName {
                if await locator.locate(executable) != nil {
                    detected.insert(provider)
                }
            } else if provider == .cursor {
                if isCursorInstalled(applicationsDirectories: applicationsDirectories, home: home) {
                    detected.insert(.cursor)
                }
            }
        }
        return detected
    }

    /// Safely single-quotes a value for POSIX shells (`sh`/`zsh`).
    public static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    /// Builds a self-cleaning `.command` script that runs the exact CLI binary
    /// resolved by `ExecutableLocator` with its sign-in arguments.
    public static func signInScript(
        executable: URL,
        arguments: [String],
        searchPath: [String]
    ) -> String {
        let binaryPath = executable.path(percentEncoded: false)
        let directory = executable.deletingLastPathComponent().path(percentEncoded: false)
        let cleanDir = directory.count > 1 && directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        let entries = ([cleanDir] + searchPath).filter { !$0.isEmpty }.uniqued()
        let pathPrefix = entries.joined(separator: ":")
        let commandParts = ([binaryPath] + arguments).map(shellQuote).joined(separator: " ")

        var lines = [
            "#!/bin/zsh",
            "trap 'rm -f -- \"$0\"' EXIT",
        ]
        if !pathPrefix.isEmpty {
            lines.append("export PATH=\(shellQuote(pathPrefix)):\"$PATH\"")
        }
        lines.append(commandParts)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes a temporary executable `.command` script (0700) that cleans
    /// itself up on exit.
    public static func createSignInScriptFile(
        for provider: Provider,
        executable: URL,
        searchPath: [String],
        directory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let fileName = "uzzy-signin-\(provider.identifier)-\(UUID().uuidString).command"
        let fileURL = directory.appending(path: fileName)
        let content = signInScript(
            executable: executable,
            arguments: provider.signInArguments,
            searchPath: searchPath
        )
        let path = fileURL.path(percentEncoded: false)
        let created = FileManager.default.createFile(
            atPath: path,
            contents: Data(content.utf8),
            attributes: [.posixPermissions: 0o700]
        )
        guard created else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        return fileURL
    }
}

/// The trailing state of a provider row in onboarding Step 2.
public enum OnboardingRowState: Sendable, Equatable {
    case checking
    case ready
    case needsInstall
    case needsSignIn
    case needsCursorAccess
    case failedToCheck

    /// Resolves a provider's Step 2 row state from its card content.
    /// Stale readings still surface setup failures (such as an expired session
    /// or uninstalled CLI) so the user can fix them, while transient errors on
    /// a stale reading remain Ready.
    public static func resolve(
        for provider: Provider,
        content: CardContent?,
        isQuerying: Bool,
        isCursorInstalled: Bool
    ) -> OnboardingRowState {
        if isQuerying {
            return .checking
        }
        guard let content else {
            return .checking
        }
        switch content {
        case .quotas:
            return .ready
        case .loading, .loadingNewAccount:
            return .checking
        case .stale(_, let failure):
            return setupState(for: failure, provider: provider, isCursorInstalled: isCursorInstalled) ?? .ready
        case .failed(let failure):
            return setupState(for: failure, provider: provider, isCursorInstalled: isCursorInstalled) ?? .failedToCheck
        }
    }

    private static func setupState(
        for failure: Failure,
        provider: Provider,
        isCursorInstalled: Bool
    ) -> OnboardingRowState? {
        switch failure {
        case .cliNotFound:
            return .needsInstall
        case .noSession:
            if provider == .cursor, !isCursorInstalled {
                return .needsInstall
            }
            return .needsSignIn
        case .sessionExpired, .sessionWithoutSubscriptionQuotas:
            return .needsSignIn
        case .sessionNeedsAccess, .sessionAccessDenied:
            return .needsCursorAccess
        default:
            return nil
        }
    }
}

/// Pure selection rules for Step 1 of onboarding.
public enum OnboardingSelection {
    /// Preserves saved preferences for existing users who already configured
    /// providers; otherwise pre-checks only the providers detected on this Mac.
    public static func initialSelection(
        hasSavedPreferences: Bool,
        savedEnabled: Set<Provider>,
        detected: Set<Provider>
    ) -> Set<Provider> {
        hasSavedPreferences ? savedEnabled : detected
    }

    /// On Skip or window close in Step 1: preserves saved preferences if the
    /// user already had them; otherwise keeps detected providers enabled, or
    /// all four if none were detected.
    public static func skipSelection(
        hasSavedPreferences: Bool,
        savedEnabled: Set<Provider>,
        detected: Set<Provider>
    ) -> Set<Provider> {
        if hasSavedPreferences {
            return savedEnabled
        }
        return detected.isEmpty ? Set(Provider.allCases) : detected
    }
}
