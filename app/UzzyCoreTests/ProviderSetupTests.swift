import Foundation
import Synchronization
import Testing
@testable import UzzyCore

struct ProviderSetupTests {
    @Test func officialInstallURLsAndCLIArguments() {
        #expect(Provider.claude.installURL.absoluteString == "https://code.claude.com/docs/en/setup")
        #expect(Provider.codex.installURL.absoluteString == "https://developers.openai.com/codex/cli")
        #expect(Provider.antigravity.installURL.absoluteString == "https://antigravity.google/download")
        #expect(Provider.cursor.installURL.absoluteString == "https://cursor.com/download")

        #expect(Provider.claude.cliExecutableName == "claude")
        #expect(Provider.codex.cliExecutableName == "codex")
        #expect(Provider.antigravity.cliExecutableName == "agy")
        #expect(Provider.cursor.cliExecutableName == nil)

        #expect(Provider.claude.signInArguments == ["auth", "login"])
        #expect(Provider.codex.signInArguments == ["login"])
        #expect(Provider.antigravity.signInArguments == [])
        #expect(Provider.cursor.signInArguments == [])
    }

    @Test func cursorDetectionChecksAppBundleAndStateDatabase() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let apps = root.appending(path: "Applications", directoryHint: .isDirectory)
        let home = root.appending(path: "Home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        #expect(!ProviderSetup.isCursorInstalled(applicationsDirectories: [apps], home: home))
        #expect(ProviderSetup.cursorAppURL(applicationsDirectories: [apps], home: home) == nil)

        // state.vscdb alone marks Cursor as detected.
        let dbDir = home.appending(path: "Library/Application Support/Cursor/User/globalStorage", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbFile = dbDir.appending(path: "state.vscdb")
        try Data().write(to: dbFile)
        #expect(ProviderSetup.isCursorInstalled(applicationsDirectories: [apps], home: home))
        #expect(ProviderSetup.cursorAppURL(applicationsDirectories: [apps], home: home) == nil)

        // Removing state.vscdb and adding Cursor.app in Applications detects both.
        try FileManager.default.removeItem(at: dbFile)
        let appBundle = apps.appending(path: "Cursor.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)
        #expect(ProviderSetup.isCursorInstalled(applicationsDirectories: [apps], home: home))
        #expect(ProviderSetup.cursorAppURL(applicationsDirectories: [apps], home: home) == appBundle)
    }

    @Test func detectedProvidersCombinesCLILocatorAndCursor() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let apps = root.appending(path: "Applications", directoryHint: .isDirectory)
        let home = root.appending(path: "Home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        let locator = MapLocator(executables: [
            "claude": URL(filePath: "/opt/homebrew/bin/claude"),
            "agy": URL(filePath: "/Users/test/.gemini/bin/agy"),
        ])

        let detected = await ProviderSetup.detectedProviders(
            locator: locator,
            applicationsDirectories: [apps],
            home: home
        )
        #expect(detected == [.claude, .antigravity])
    }

    @Test func shellQuoteEscapesSpacesAndSingleQuotes() {
        #expect(ProviderSetup.shellQuote("/opt/homebrew/bin/claude") == "'/opt/homebrew/bin/claude'")
        #expect(ProviderSetup.shellQuote("/Users/Jane's Mac/bin/agy") == "'/Users/Jane'\\''s Mac/bin/agy'")
    }

    @Test func signInScriptIsExecutableAndCleansItselfUp() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let script = ProviderSetup.signInScript(
            executable: URL(filePath: "/opt/homebrew/bin/claude"),
            arguments: Provider.claude.signInArguments,
            searchPath: ["/opt/homebrew/bin", "/usr/local/bin"]
        )
        #expect(script.contains("trap 'rm -f -- \"$0\"' EXIT"))
        #expect(script.contains("'/opt/homebrew/bin/claude' 'auth' 'login'"))

        let agyScript = ProviderSetup.signInScript(
            executable: URL(filePath: "/Users/test/.gemini/bin/agy"),
            arguments: Provider.antigravity.signInArguments,
            searchPath: []
        )
        #expect(agyScript.hasSuffix("'/Users/test/.gemini/bin/agy'\n"))

        // Create a real .command file invoking `/usr/bin/true` and verify permissions + self-cleanup.
        let fileURL = try ProviderSetup.createSignInScriptFile(
            for: .antigravity,
            executable: URL(filePath: "/usr/bin/true"),
            searchPath: ["/usr/bin"],
            directory: root
        )
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path(percentEncoded: false))
        let perms = attrs[.posixPermissions] as? Int
        #expect(perms == 0o700)
        #expect(FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)))

        let process = Process()
        process.executableURL = fileURL
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)))
    }

    @Test func onboardingSelectionRules() {
        // Fresh install: pre-check only detected providers.
        #expect(OnboardingSelection.initialSelection(
            hasSavedPreferences: false,
            savedEnabled: Set(Provider.allCases),
            detected: [.claude, .cursor]
        ) == [.claude, .cursor])

        // Existing user with saved prefs: preserve saved selection even if different from detected.
        #expect(OnboardingSelection.initialSelection(
            hasSavedPreferences: true,
            savedEnabled: [.codex],
            detected: [.claude, .cursor]
        ) == [.codex])

        // Fresh install Skip with some detected: keep detected.
        #expect(OnboardingSelection.skipSelection(
            hasSavedPreferences: false,
            savedEnabled: Set(Provider.allCases),
            detected: [.antigravity]
        ) == [.antigravity])

        // Fresh install Skip with none detected: keep all four.
        #expect(OnboardingSelection.skipSelection(
            hasSavedPreferences: false,
            savedEnabled: Set(Provider.allCases),
            detected: []
        ) == Set(Provider.allCases))

        // Existing user Skip: preserve saved selection.
        #expect(OnboardingSelection.skipSelection(
            hasSavedPreferences: true,
            savedEnabled: [.claude],
            detected: [.codex, .cursor]
        ) == [.claude])
    }

    @Test func executableLocatorInvalidateCacheRereadsLoginShellPath() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let customBin = root.appending(path: "custom/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: customBin, withIntermediateDirectories: true)

        let runner = MutableOutputRunner(output: "\n__UZZY_PATH__/custom/shell/bin__UZZY_PATH__\n")
        let locator = ExecutableLocator(
            environment: ["PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh"],
            home: root,
            runner: runner
        )

        #expect(await locator.locate("mytool") == nil)
        #expect(await runner.calls == 1)

        // Second miss uses cached login shell path without re-running shell.
        #expect(await locator.locate("mytool") == nil)
        #expect(await runner.calls == 1)

        // Install the tool and update the shell output, then invalidate cache.
        let tool = customBin.appending(path: "mytool")
        try "#!/bin/sh\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path(percentEncoded: false))
        await runner.setOutput("\n__UZZY_PATH__\(customBin.path(percentEncoded: false))__UZZY_PATH__\n")

        locator.invalidateCache()
        // searchPath retains the last login-shell PATH until shellDirectories re-reads.
        #expect(await locator.searchPath().contains("/custom/shell/bin"))
        #expect(await locator.locate("mytool") == tool)
        #expect(await runner.calls == 2)
        #expect(await locator.searchPath().contains(customBin.path(percentEncoded: false)))
    }

    @MainActor
    @Test func usageCoreRefreshInvalidatesLocatorAndTargetsSpecificProviders() async {
        let locator = TrackingLocator()
        let transport = SampleTransport()
        let core = UsageCore(
            claudeSessionReader: SampleSessionReader(),
            codexSessionReader: SampleSessionReader(),
            cursorSessionReader: SampleSessionReader(),
            antigravitySessionReader: SampleSessionReader(),
            cliLocator: locator,
            transport: transport,
            clock: FixedClock(Date(timeIntervalSince1970: 1_700_000_000))
        )

        core.refresh([.claude])
        await core.queriesFinished()
        #expect(locator.invalidations == 1)
        let firstHosts = await transport.quotaRequests.compactMap { $0.url?.host }
        #expect(firstHosts == ["claude"])

        core.refresh()
        await core.queriesFinished()
        #expect(locator.invalidations == 2)
        let allHosts = await transport.quotaRequests.compactMap { $0.url?.host }
        #expect(Set(allHosts.dropFirst()) == ["claude", "codex", "api2.cursor.sh", "antigravity"])
    }

    @Test func onboardingRowStateResolvesFreshStaleAndFailedContent() {
        let sampleQuota = Quota(
            period: .fiveHours,
            value: .percent(25, calculated: false),
            reset: nil,
            readAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        // Querying always shows checking.
        #expect(OnboardingRowState.resolve(for: .claude, content: .quotas([sampleQuota]), isQuerying: true, isCursorInstalled: true) == .checking)
        #expect(OnboardingRowState.resolve(for: .claude, content: nil, isQuerying: false, isCursorInstalled: true) == .checking)
        #expect(OnboardingRowState.resolve(for: .claude, content: .loading, isQuerying: false, isCursorInstalled: true) == .checking)
        #expect(OnboardingRowState.resolve(for: .claude, content: .loadingNewAccount, isQuerying: false, isCursorInstalled: true) == .checking)

        // Fresh quotas are Ready.
        #expect(OnboardingRowState.resolve(for: .claude, content: .quotas([sampleQuota]), isQuerying: false, isCursorInstalled: true) == .ready)

        // Stale readings with setup failures must still surface their setup action.
        #expect(OnboardingRowState.resolve(for: .claude, content: .stale([sampleQuota], failure: .sessionExpired), isQuerying: false, isCursorInstalled: true) == .needsSignIn)
        #expect(OnboardingRowState.resolve(for: .claude, content: .stale([sampleQuota], failure: .cliNotFound), isQuerying: false, isCursorInstalled: true) == .needsInstall)
        #expect(OnboardingRowState.resolve(for: .cursor, content: .stale([sampleQuota], failure: .sessionNeedsAccess), isQuerying: false, isCursorInstalled: true) == .needsCursorAccess)
        #expect(OnboardingRowState.resolve(for: .cursor, content: .stale([sampleQuota], failure: .noSession), isQuerying: false, isCursorInstalled: false) == .needsInstall)

        // Stale readings with transient failures stay Ready.
        #expect(OnboardingRowState.resolve(for: .claude, content: .stale([sampleQuota], failure: .offline), isQuerying: false, isCursorInstalled: true) == .ready)
        #expect(OnboardingRowState.resolve(for: .claude, content: .stale([sampleQuota], failure: .rateLimited(until: nil)), isQuerying: false, isCursorInstalled: true) == .ready)

        // Failed states map accurately.
        #expect(OnboardingRowState.resolve(for: .codex, content: .failed(.cliNotFound), isQuerying: false, isCursorInstalled: true) == .needsInstall)
        #expect(OnboardingRowState.resolve(for: .codex, content: .failed(.noSession), isQuerying: false, isCursorInstalled: true) == .needsSignIn)
        #expect(OnboardingRowState.resolve(for: .codex, content: .failed(.sessionWithoutSubscriptionQuotas), isQuerying: false, isCursorInstalled: true) == .needsSignIn)
        #expect(OnboardingRowState.resolve(for: .cursor, content: .failed(.noSession), isQuerying: false, isCursorInstalled: false) == .needsInstall)
        #expect(OnboardingRowState.resolve(for: .cursor, content: .failed(.noSession), isQuerying: false, isCursorInstalled: true) == .needsSignIn)
        #expect(OnboardingRowState.resolve(for: .cursor, content: .failed(.sessionNeedsAccess), isQuerying: false, isCursorInstalled: true) == .needsCursorAccess)
        #expect(OnboardingRowState.resolve(for: .cursor, content: .failed(.sessionAccessDenied), isQuerying: false, isCursorInstalled: true) == .needsCursorAccess)
        #expect(OnboardingRowState.resolve(for: .claude, content: .failed(.offline), isQuerying: false, isCursorInstalled: true) == .failedToCheck)
    }

    @Test func providerAndOnboardingPreferencesPersistInUserDefaults() {
        let suite = "uzzy-prefs-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!ProviderPreferences.hasSavedPreferences(in: defaults))
        #expect(ProviderPreferences.enabledProviders(in: defaults) == Set(Provider.allCases))
        #expect(!OnboardingPreferences.isCompleted(in: defaults))

        ProviderPreferences.saveEnabledProviders([.claude, .cursor], in: defaults)
        #expect(ProviderPreferences.hasSavedPreferences(in: defaults))
        #expect(ProviderPreferences.enabledProviders(in: defaults) == [.claude, .cursor])

        ProviderPreferences.setEnabled(false, for: .cursor, in: defaults)
        #expect(ProviderPreferences.enabledProviders(in: defaults) == [.claude])

        OnboardingPreferences.markCompleted(in: defaults)
        #expect(OnboardingPreferences.isCompleted(in: defaults))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "uzzy-setup-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private struct MapLocator: ExecutableLocating {
    let executables: [String: URL]

    func locate(_ name: String) async -> URL? {
        executables[name]
    }

    func searchPath() async -> [String] {
        []
    }
}

private final class TrackingLocator: ExecutableLocating {
    private let count = Mutex(0)

    var invalidations: Int {
        count.withLock { $0 }
    }

    func locate(_ name: String) async -> URL? { nil }
    func searchPath() async -> [String] { [] }
    nonisolated func invalidateCache() {
        count.withLock { $0 += 1 }
    }
}

private actor MutableOutputRunner: CommandRunning {
    private(set) var calls = 0
    private var output: String

    init(output: String) {
        self.output = output
    }

    func setOutput(_ newOutput: String) {
        output = newOutput
    }

    func run(_ command: Command) async -> CommandResult {
        calls += 1
        return .finished(status: 0, output: Data(output.utf8), errorOutput: Data())
    }
}
