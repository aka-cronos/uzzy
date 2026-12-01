import Foundation
import Testing
@testable import UzzyCore

/// The Antigravity card, end to end: the official CLI (`agy`) found on this
/// Mac, its `/usage` report and each model group's quotas.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct AntigravityPanelTests {
    let clock = ManualClock(Samples.readingMoment)
    let sessionReader = ControlledSessionReader()
    let transport = ControlledTransport()
    // 2026-09-23T18:17:00Z and 2026-09-28T12:32:00Z, from the sample report.
    let geminiFiveHourReset = Date(timeIntervalSince1970: 1_790_187_420)
    let geminiWeeklyReset = Date(timeIntervalSince1970: 1_790_598_720)

    func makeCore(backgroundRefresh: Bool = false) -> UsageCore {
        UsageCore(
            claudeSessionReader: NoSessionReader(),
            codexSessionReader: NoSessionReader(),
            cursorSessionReader: NoSessionReader(),
            antigravitySessionReader: sessionReader,
            transport: transport,
            clock: clock,
            log: RecordingLog(),
            initialEnabledProviders: [.antigravity],
            initialBackgroundRefresh: BackgroundRefresh(isOn: backgroundRefresh)
        )
    }

    func content(of core: UsageCore) -> CardContent? {
        core.state.cards.first { $0.provider == .antigravity }?.content
    }

    func report(groups: String) -> HTTPResult {
        .json(#"{"status": "SUCCESS", "num_turns": 0, "command": {"name": "usage", "data": {"groups": \#(groups)}}}"#)
    }

    @Test func openingThePanelShowsEachGroupsLimitsFiveHoursFirst() async {
        let core = makeCore()
        core.panelOpened()
        await core.queriesFinished()

        #expect(content(of: core) == .quotas([
            Quota(period: .limit("Gemini", .fiveHours), value: .percent(4, calculated: false), reset: .at(geminiFiveHourReset), readAt: Samples.readingMoment),
            Quota(period: .limit("Gemini", .weekly), value: .percent(36, calculated: false), reset: .at(geminiWeeklyReset), readAt: Samples.readingMoment),
            Quota(period: .limit("Claude and GPT", .fiveHours), value: .percent(0, calculated: false), reset: nil, readAt: Samples.readingMoment),
            Quota(period: .limit("Claude and GPT", .weekly), value: .percent(0, calculated: false), reset: nil, readAt: Samples.readingMoment),
        ]))
        #expect(core.state.cards.first?.plan == nil)
        #expect(core.state.cards.first?.creditBalance == nil)
    }

    /// The query names only the CLI and where it is installed: no token.
    @Test func theQueryRunsTheCLIFoundAndSendsNoToken() async {
        let agy = URL(filePath: "/opt/homebrew/bin/agy")
        await sessionReader.answer(with: .session(Session(accessToken: "", accountID: CLISessionReader.accountID, endpoint: agy)))
        let core = makeCore()
        core.panelOpened()
        await core.queriesFinished()

        let request = await transport.quotaRequests(to: .antigravity).first
        #expect(request?.url?.scheme == "uzzy-cli")
        #expect(request?.url?.host == "antigravity")
        #expect(request?.url?.path(percentEncoded: false) == "/opt/homebrew/bin/agy")
        #expect(request?.allHTTPHeaderFields?.isEmpty ?? true)
    }

    @Test func aMissingCLIShowsItIsNotInstalledAndQueriesNothing() async {
        await sessionReader.answer(with: .cliNotFound)
        let core = makeCore()
        core.panelOpened()
        await core.queriesFinished()

        #expect(content(of: core) == .failed(.cliNotFound))
        #expect(await transport.quotaRequests.isEmpty)
    }

    /// An unused bucket is full and resets at the Unix epoch: no reset is
    /// shown. A used one with that date has no date it can have.
    @Test func onlyAnUnusedBucketHidesItsEpochReset() async {
        await transport.answer(with: report(groups: """
            [{"name": "Gemini Models", "buckets": [
              {"id": "gemini-5h", "window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
              {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.5, "reset_time": "1970-01-01T00:00:00Z"}
            ]}]
            """), for: .antigravity)
        let core = makeCore()
        core.panelOpened()
        await core.queriesFinished()

        guard case .quotas(let quotas) = content(of: core) else {
            Issue.record("No quotas: \(String(describing: content(of: core)))")
            return
        }
        #expect(quotas.map(\.value) == [.percent(0, calculated: false), .percent(50, calculated: false)])
        #expect(quotas.map(\.reset) == [nil, .unknown])
    }

    /// A group Uzzy has no short name for goes by the report's own name;
    /// buckets of an unknown window are left out.
    @Test func anotherGroupKeepsItsNameAndUnknownWindowsAreLeftOut() async {
        await transport.answer(with: report(groups: """
            [{"name": "Sample Models", "buckets": [
              {"id": "sample-daily", "window": "daily", "remaining_fraction": 0.1, "reset_time": "2026-09-24T00:00:00Z"},
              {"id": "sample-weekly", "window": "weekly", "remaining_fraction": 0.75, "reset_time": "2026-09-28T12:32:00Z"}
            ]}]
            """), for: .antigravity)
        let core = makeCore()
        core.panelOpened()
        await core.queriesFinished()

        guard case .quotas(let quotas) = content(of: core) else {
            Issue.record("No quotas: \(String(describing: content(of: core)))")
            return
        }
        #expect(quotas.map(\.period) == [.limit("Sample Models", .weekly)])
        #expect(quotas.map(\.value) == [.percent(25, calculated: false)])
    }

    @Test(arguments: [
        #"{"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": []}}}"#,
        #"{"status": "SUCCESS", "command": {"name": "usage"}}"#,
        #"{"groups": []}"#,
        "not json",
    ])
    func aReportWithoutKnownLimitsIsIncompatible(body: String) async {
        await transport.answer(with: .json(body), for: .antigravity)
        let core = makeCore()
        core.panelOpened()
        await core.queriesFinished()

        #expect(content(of: core) == .failed(.incompatibleResponse))
    }

    /// Closing the panel stops a CLI still running, unless background
    /// refresh needs it: the card keeps what it showed.
    @Test func closingThePanelStopsTheQueryOnlyWithoutBackgroundRefresh() async {
        for backgroundRefresh in [false, true] {
            let transport = ControlledTransport()
            let core = UsageCore(
                claudeSessionReader: NoSessionReader(), codexSessionReader: NoSessionReader(),
                cursorSessionReader: NoSessionReader(), antigravitySessionReader: SampleSessionReader(),
                transport: transport, clock: clock, log: RecordingLog(), initialEnabledProviders: [.antigravity],
                initialBackgroundRefresh: BackgroundRefresh(isOn: backgroundRefresh)
            )
            await transport.hold(.antigravity)
            core.panelOpened()
            await transport.waitForQuotaRequests(1)

            core.panelClosed()
            #expect(core.state.isQuerying == backgroundRefresh)
            await transport.release()
            await core.queriesFinished()

            if backgroundRefresh {
                guard case .quotas = content(of: core) else {
                    Issue.record("The query did not finish with background refresh on")
                    continue
                }
            } else {
                #expect(content(of: core) == .loading)
            }
        }
    }

    // MARK: The CLI's answer

    func finished(_ output: String, status: Int32 = 0, errorOutput: String = "") -> CommandResult {
        .finished(status: status, output: Data(output.utf8), errorOutput: Data(errorOutput.utf8))
    }

    @Test func theCommandAsksForTheUsageReportInJSON() {
        let command = Antigravity.command(executable: URL(filePath: "/usr/local/bin/agy"), searchPath: ["/usr/local/bin"])

        #expect(command.arguments == ["-p", "/usage", "--output-format", "json", "--print-timeout", "15s"])
        #expect(command.input.isEmpty)
        #expect(command.isComplete?(Samples.antigravityUsageResponse) == true)
        #expect(command.isComplete?(Data("Authentication required. Please visit the URL to log in:\n".utf8)) == true)
        #expect(command.isComplete?(Data("{\"status\":".utf8)) == false)
        #expect(command.searchPath == ["/usr/local/bin"])
    }

    @Test func aSuccessfulReportIsTheAnswer() {
        let output = String(decoding: Samples.antigravityUsageResponse, as: UTF8.self)

        #expect(Antigravity.answer(to: finished(output)) == .json(Samples.antigravityUsageResponse))
    }

    @Test func anInteractiveAuthPromptWithTimeoutTextReportsNotSignedIn() {
        let prompt = "Authentication required. Please visit the URL to log in:\nWaiting for authentication (timeout 60s)...\n"

        #expect(Antigravity.answer(to: finished("", status: SIGTERM, errorOutput: prompt)) == .failure(.noSession))
        #expect(Antigravity.answer(to: finished(prompt, status: SIGTERM)) == .failure(.noSession))
    }

    @Test(arguments: [
        (#"{"status": "ERROR", "response": "You are not logged in. Run agy to sign in."}"#, Int32(1), "", HTTPResult.failure(.noSession)),
        (#"{"status": "ERROR", "error": "network is unreachable"}"#, 1, "", .networkError),
        (#"{"status": "ERROR", "error": "something else"}"#, 1, "", .failure(.cliFailed)),
        ("", 1, "Error: could not resolve host", .networkError),
        ("", 2, "", .failure(.cliFailed)),
    ])
    func aFailedRunSaysWhy(output: String, status: Int32, errorOutput: String, expected: HTTPResult) {
        #expect(Antigravity.answer(to: finished(output, status: status, errorOutput: errorOutput)) == expected)
    }

    @Test(arguments: [
        (CommandResult.launchFailed, HTTPResult.failure(.cliFailed)),
        (.timedOut, .timeout),
        (.outputTooLarge, .responseTooLarge),
    ])
    func aRunThatDidNotFinishSaysWhy(result: CommandResult, expected: HTTPResult) {
        #expect(Antigravity.answer(to: result) == expected)
    }
}

/// The CLI transport runs the executable a session found, and only that.
struct CLITransportTests {
    actor RecordingRunner: CommandRunning {
        private(set) var commands: [Command] = []
        let result: CommandResult

        init(result: CommandResult) {
            self.result = result
        }

        func run(_ command: Command) async -> CommandResult {
            commands.append(command)
            return result
        }
    }

    struct FixedLocator: ExecutableLocating {
        let found: URL?

        func locate(_ name: String) async -> URL? { found }
        func searchPath() async -> [String] { ["/opt/homebrew/bin"] }
    }

    @Test func aSessionNamesTheCLIFoundAndNoCredential() async {
        let agy = URL(filePath: "/bin/sh")
        let reader = CLISessionReader(executableName: "agy", locator: FixedLocator(found: agy))

        #expect(await reader.read() == .session(Session(accessToken: "", accountID: CLISessionReader.accountID, endpoint: agy)))
        #expect(await CLISessionReader(executableName: "agy", locator: FixedLocator(found: nil)).read() == .cliNotFound)
    }

    @Test func theTransportRunsTheSessionsExecutableWithItsDirectoryFirst() async throws {
        let runner = RecordingRunner(result: .finished(
            status: 0, output: Samples.antigravityUsageResponse, errorOutput: Data()
        ))
        let transport = CLITransport(runner: runner, locator: FixedLocator(found: nil))
        let session = Session(accessToken: "", accountID: CLISessionReader.accountID, endpoint: URL(filePath: "/bin/sh"))

        let result = await transport.send(Antigravity.request(for: session))

        #expect(result == .json(Samples.antigravityUsageResponse))
        let command = try #require(await runner.commands.first)
        #expect(command.executable.path(percentEncoded: false) == "/bin/sh")
        #expect(command.searchPath == ["/bin", "/opt/homebrew/bin"])
    }

    @Test func aCLIRemovedSinceItWasFoundIsNotInstalled() async {
        let runner = RecordingRunner(result: .launchFailed)
        let transport = CLITransport(runner: runner, locator: FixedLocator(found: nil))
        let session = Session(accessToken: "", accountID: CLISessionReader.accountID, endpoint: URL(filePath: "/nonexistent/agy"))

        #expect(await transport.send(Antigravity.request(for: session)) == .failure(.cliNotFound))
        #expect(await runner.commands.isEmpty)
    }

    @Test func theProviderTransportSendsOnlyCLIQueriesToTheCLI() async {
        let web = SingleAnswerTransport(.status(204))
        let cli = SingleAnswerTransport(.status(200))
        let transport = ProviderTransport(web: web, cli: cli)

        #expect(await transport.send(URLRequest(url: URL(string: "https://example.com/usage")!)) == .status(204))
        #expect(await transport.send(Antigravity.request(for: Samples.session)) == .status(200))
        #expect(await web.requests.count == 1)
        #expect(await cli.requests.count == 1)
    }
}
