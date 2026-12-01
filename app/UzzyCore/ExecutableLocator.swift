import Foundation
import Synchronization

/// Finds the official CLIs Uzzy asks for the usage limits.
public protocol ExecutableLocating: Sendable {
    /// The executable called `name`, or `nil` when it is not installed where
    /// Uzzy looks for it.
    func locate(_ name: String) async -> URL?
    /// The directories a CLI's own `PATH` starts with, so one installed as a
    /// script finds its interpreter, e.g. `node`.
    func searchPath() async -> [String]
    /// Clears any cached lookup state so newly installed CLIs are found on the
    /// next check without restarting the app.
    nonisolated func invalidateCache()
}

public extension ExecutableLocating {
    nonisolated func invalidateCache() {}
}

/// Looks for CLIs where people install them on a Mac. An app opened from the
/// Finder gets launchd's short `PATH` rather than the one a terminal has, so
/// after `PATH` it searches Homebrew, `~/.local/bin` and the shims of the
/// common version managers (mise, asdf, nvm), and finally the `PATH` a login
/// shell sets up, read once per launch of the app.
public actor ExecutableLocator: ExecutableLocating {
    /// The longest the login shell may take to print its `PATH`.
    static let loginShellTimeout: Duration = .seconds(5)
    /// Printed around the login shell's `PATH`, so whatever its startup
    /// files print is left out.
    private static let marker = "__UZZY_PATH__"

    private let environment: [String: String]
    private let home: URL
    private let runner: any CommandRunning
    /// The login shell's `PATH` once read; empty when it could not be.
    private var loginShellPath: [String]?
    /// Bumped synchronously when the cache is invalidated so the next miss
    /// re-reads the login shell's `PATH`.
    private let cacheGeneration = Mutex(0)
    private var cachedPathGeneration = -1

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        runner: any CommandRunning = ProcessRunner()
    ) {
        self.environment = environment
        self.home = home
        self.runner = runner
    }

    public nonisolated func invalidateCache() {
        cacheGeneration.withLock { $0 &+= 1 }
    }

    public func locate(_ name: String) async -> URL? {
        if let found = Self.executable(named: name, in: knownDirectories) { return found }
        return Self.executable(named: name, in: await shellDirectories())
    }

    public func searchPath() async -> [String] {
        let generation = cacheGeneration.withLock { $0 }
        let shellPath = cachedPathGeneration == generation ? (loginShellPath ?? []) : []
        return (knownDirectories + shellPath).uniqued()
    }

    /// `PATH`, then where CLIs and interpreters are usually installed, in that
    /// order. Keeping common locations here avoids launching a login shell
    /// (which can read user dotfiles inside TCC-protected folders such as
    /// `~/Documents`) when every CLI is already installed in a standard path.
    var knownDirectories: [String] {
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let homePath = home.path(percentEncoded: false)
        func inHome(_ relative: String) -> String {
            home.appending(path: relative, directoryHint: .isDirectory).path(percentEncoded: false)
        }
        var directories = path + [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            inHome(".local/bin"),
            // Antigravity's standalone macOS installer places `agy` here.
            inHome(".gemini/bin"),
            inHome(".volta/bin"),
            inHome(".fnm/current/bin"),
            inHome("Library/pnpm"),
            inHome(".bun/bin"),
        ]
        // mise and asdf keep shims, which pick each tool's version.
        directories.append(environment["MISE_DATA_DIR"].map { "\($0)/shims" } ?? inHome(".local/share/mise/shims"))
        directories.append(environment["ASDF_DATA_DIR"].map { "\($0)/shims" } ?? inHome(".asdf/shims"))
        // nvm keeps every Node.js version apart; the newest one first.
        if let nvmBin = environment["NVM_BIN"] { directories.append(nvmBin) }
        let nvmVersions = home.appending(path: ".nvm/versions/node", directoryHint: .isDirectory)
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: nvmVersions.path(percentEncoded: false))) ?? []
        directories += versions
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { nvmVersions.appending(path: "\($0)/bin", directoryHint: .isDirectory).path(percentEncoded: false) }
        return directories.filter { !$0.isEmpty && $0 != homePath }.uniqued()
    }

    /// The login shell's `PATH`, read once per cache generation: its startup
    /// files may add the directories of tools installed in other ways.
    private func shellDirectories() async -> [String] {
        let generation = cacheGeneration.withLock { $0 }
        if let loginShellPath, cachedPathGeneration == generation { return loginShellPath }
        let shell = environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let script = #"printf '\n\#(Self.marker)%s\#(Self.marker)\n' "$PATH""#
        let result = await runner.run(Command(
            executable: URL(filePath: shell),
            arguments: ["-l", "-i", "-c", script],
            timeout: Self.loginShellTimeout
        ))
        var directories: [String] = []
        if case .finished(_, let output, _) = result {
            directories = Self.path(in: String(decoding: output, as: UTF8.self))
        }
        loginShellPath = directories
        cachedPathGeneration = generation
        return directories
    }

    /// The directories between the markers in a shell's output.
    static func path(in output: String) -> [String] {
        let parts = output.components(separatedBy: marker)
        guard parts.count >= 3 else { return [] }
        return parts[parts.count - 2].split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
    }

    static func executable(named name: String, in directories: [String]) -> URL? {
        let files = FileManager.default
        for directory in directories {
            let candidate = URL(filePath: directory, directoryHint: .isDirectory).appending(path: name)
            var isDirectory: ObjCBool = false
            let path = candidate.path(percentEncoded: false)
            if files.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
               files.isExecutableFile(atPath: path) {
                return candidate
            }
        }
        return nil
    }
}
