import Foundation
import Testing
@testable import UzzyCore

/// The Codex card, end to end: the rate limits Codex CLI's app server
/// reports, each named by the length of its quota period.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CodexPanelTests {
    let clock = ManualClock(Samples.readingMoment)
    let claudeSessionReader = ControlledSessionReader()
    let codexSessionReader = ControlledSessionReader()
    let transport = ControlledTransport()
    let core: UsageCore
    // 2026-09-23T18:00:00Z and 2026-09-28T06:00:00Z, from the sample response.
    let fiveHourReset = Date(timeIntervalSince1970: 1_790_186_400)
    let weeklyReset = Date(timeIntervalSince1970: 1_790_575_200)

    init() {
        core = UsageCore(
            claudeSessionReader: claudeSessionReader,
            codexSessionReader: codexSessionReader,
            cursorSessionReader: NoSessionReader(),
            antigravitySessionReader: NoSessionReader(),
            transport: transport,
            clock: clock,
            log: RecordingLog()
        )
    }

    func codexContent() -> CardContent? {
        core.state.cards.first(where: { $0.provider == .codex })?.content
    }

    func openPanel() async {
        core.panelOpened()
        await core.queriesFinished()
    }

    @Test func openingThePanelShowsEachCodexQuotaSeparately() async {
        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .percent(12, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
            Quota(period: .weekly, value: .percent(41, calculated: false), reset: .at(weeklyReset), readAt: Samples.readingMoment),
        ]))
    }

    /// The provider may send its windows in any order, so position says nothing.
    @Test func quotaPeriodsAreNamedByTheirLengthNotByTheirPosition() async {
        await transport.answer(with: .codex(rateLimit: """
            {
              "primary": {"usedPercent": 41, "windowDurationMins": 10080, "resetsAt": 1790575200},
              "secondary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1790186400}
            }
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .percent(12, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
            Quota(period: .weekly, value: .percent(41, calculated: false), reset: .at(weeklyReset), readAt: Samples.readingMoment),
        ]))
    }

    @Test(arguments: [3_600, 86_400, 2_592_000])
    func aQuotaPeriodOfAnotherLengthIsNamedByThatLength(seconds: Int) async {
        await transport.answer(with: .codex(rateLimit: """
            {"primary": {"usedPercent": 7.5, "windowDurationMins": \(seconds / 60), "resetsAt": 1790186400}}
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .lasting(seconds: seconds), value: .percent(7.5, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
        ]))
    }

    @Test func additionalLimitsAreShownAsSeparateQuotasNamedByTheProvider() async {
        await transport.answer(with: .codex(
            rateLimit: """
                {"primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1790186400}}
                """,
            additional: """
                [{
                  "limitName": "Sample-Model",
                  "normalModelSlug": "sample-model",
                  "primary": {"usedPercent": 3, "windowDurationMins": 300, "resetsAt": 1790186400},
                  "secondary": {"usedPercent": 9, "windowDurationMins": 10080, "resetsAt": 1790575200},
                  "credits": null,
                  "planType": "plus"
                }]
                """
        ), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .percent(12, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
            Quota(period: .limit("Sample-Model", .fiveHours), value: .percent(3, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
            Quota(period: .limit("Sample-Model", .weekly), value: .percent(9, calculated: false), reset: .at(weeklyReset), readAt: Samples.readingMoment),
        ]))
    }

    /// A named limit is one quota per name and period, however many entries
    /// of the response repeat it.
    @Test func copiesOfANamedLimitThatAgreeAreShownOnce() async {
        await transport.answer(with: .codex(
            rateLimit: "null",
            additional: """
                [
                  {"limitName": "Model", "primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": 1790186400}},
                  {"limitName": "Model", "primary": {"usedPercent": 10.5, "windowDurationMins": 300, "resetsAt": 1790186430}}
                ]
                """
        ), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .limit("Model", .fiveHours), value: .percent(10, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
        ]))
    }

    /// Copies that contradict each other are one quota whose figure cannot be
    /// trusted, whichever copy comes first.
    @Test(arguments: [(10, 90), (90, 10)])
    func contradictoryCopiesOfANamedLimitAreOneUninterpretableQuota(first: Int, second: Int) async {
        await transport.answer(with: .codex(
            rateLimit: "null",
            additional: """
                [
                  {"limitName": "Model", "primary": {"usedPercent": \(first), "windowDurationMins": 300, "resetsAt": 1790186400}},
                  {"limitName": "Model", "primary": {"usedPercent": \(second), "windowDurationMins": 300, "resetsAt": 1790186400}}
                ]
                """
        ), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .limit("Model", .fiveHours), value: .uninterpretable, reset: .at(fiveHourReset), readAt: Samples.readingMoment),
        ]))
    }

    /// Copies that disagree on the reset give no date to trust, so the reset
    /// is unknown and the agreeing figure is kept.
    @Test(arguments: [(1790186400, 1790190000), (1790190000, 1790186400)])
    func copiesOfANamedLimitWithContradictoryResetsHaveAnUnknownReset(first: Int, second: Int) async {
        await transport.answer(with: .codex(
            rateLimit: "null",
            additional: """
                [
                  {"limitName": "Model", "primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": \(first)}},
                  {"limitName": "Model", "secondary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": \(second)}}
                ]
                """
        ), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .limit("Model", .fiveHours), value: .percent(10, calculated: false), reset: .unknown, readAt: Samples.readingMoment),
        ]))
    }

    /// Only the same name over the same period is reconciled. A name's quotas
    /// stay together, by name, the shortest first.
    @Test func namedLimitsAreReconciledOnlyWithTheSameNameAndPeriod() async {
        await transport.answer(with: .codex(
            rateLimit: """
                {"primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1790186400}}
                """,
            additional: """
                [
                  {"limitName": "Model-A", "primary": {"usedPercent": 30, "windowDurationMins": 10080, "resetsAt": 1790575200}},
                  {"limitName": "Model-B", "primary": {"usedPercent": 20, "windowDurationMins": 300, "resetsAt": 1790186400}},
                  {"limitName": "Model-A", "primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": 1790186400}},
                  {"limitName": "Model-A", "primary": {"usedPercent": 30, "windowDurationMins": 10080, "resetsAt": 1790575200}}
                ]
                """
        ), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .percent(12, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
            Quota(period: .limit("Model-A", .fiveHours), value: .percent(10, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
            Quota(period: .limit("Model-A", .weekly), value: .percent(30, calculated: false), reset: .at(weeklyReset), readAt: Samples.readingMoment),
            Quota(period: .limit("Model-B", .fiveHours), value: .percent(20, calculated: false), reset: .at(fiveHourReset), readAt: Samples.readingMoment),
        ]))
    }

    @Test func aQuotaWithoutUsageOrResetShowsWhatIsMissingWithoutInventingIt() async {
        await transport.answer(with: .codex(rateLimit: """
            {
              "primary": {"usedPercent": null, "windowDurationMins": 300, "resetsAt": 1790186400},
              "secondary": {"usedPercent": 41, "windowDurationMins": 10080, "resetsAt": null}
            }
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .unavailable, reset: .at(fiveHourReset), readAt: Samples.readingMoment),
            Quota(period: .weekly, value: .percent(41, calculated: false), reset: .unknown, readAt: Samples.readingMoment),
        ]))
    }

    /// An untouched window has not started: the provider reports the reading
    /// moment plus the window's length, a date that moves with every query.
    @Test func anUntouchedWindowHasNoReset() async {
        // The reading moment, 2026-09-23T14:32:00Z, plus 5 hours and 7 days.
        await transport.answer(with: .codex(rateLimit: """
            {
              "primary": {"usedPercent": 0, "windowDurationMins": 300, "resetsAt": 1790191920},
              "secondary": {"usedPercent": 0, "windowDurationMins": 10080, "resetsAt": 1790778720}
            }
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .percent(0, calculated: false), reset: nil, readAt: Samples.readingMoment),
            Quota(period: .weekly, value: .percent(0, calculated: false), reset: nil, readAt: Samples.readingMoment),
        ]))
    }

    /// A window in use, or an unused one whose reset is not the reading
    /// moment plus its length, has a real reset.
    @Test(arguments: [(0.5, 1790191920), (0, 1790186400), (0, 1790192400)])
    func aStartedWindowKeepsItsReset(usedPercent: Double, resetAt: Int) async {
        await transport.answer(with: .codex(rateLimit: """
            {"primary": {"usedPercent": \(usedPercent), "windowDurationMins": 300, "resetsAt": \(resetAt)}}
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(
                period: .fiveHours,
                value: .percent(usedPercent, calculated: false),
                reset: .at(Date(timeIntervalSince1970: TimeInterval(resetAt))),
                readAt: Samples.readingMoment
            ),
        ]))
    }

    /// A reset more than a year away from the reading, ahead or behind,
    /// cannot be the quota's reset. The figure is kept.
    @Test(arguments: ["1e30", "-1e30", "1.7976931348623157e308", "0", "1853882000", "1726000000"])
    func aResetOutsideAYearOfTheReadingIsUnknownAndTheFigureIsKept(resetAt: String) async {
        await transport.answer(with: .codex(rateLimit: """
            {"primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": \(resetAt)}}
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .percent(10, calculated: false), reset: .unknown, readAt: Samples.readingMoment),
        ]))
        // The other cards are not affected.
        guard case .quotas = core.state.cards.first(where: { $0.provider == .claude })?.content else {
            Issue.record("The Claude card does not show its quotas")
            return
        }
    }

    /// The bounds are a year either side of the reading, leap years included.
    @Test(arguments: [366.0, -366.0])
    func aResetWithinAYearOfTheReadingIsKept(days: Double) async {
        let reset = Samples.readingMoment.addingTimeInterval(days * 86_400)
        await transport.answer(with: .codex(rateLimit: """
            {"primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": \(reset.timeIntervalSince1970)}}
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(
                period: .fiveHours,
                value: .percent(10, calculated: false),
                reset: days > 0 ? .at(reset) : .pendingConfirmation,
                readAt: Samples.readingMoment,
                isStale: days < 0
            ),
        ]))
    }

    @Test(arguments: ["1e400", "-1e400"])
    func anUnrepresentableResetKeepsTheValidPercentage(reset: String) async {
        await transport.answer(with: .codex(rateLimit: """
            {"primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": \(reset)}}
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .percent(10, calculated: false),
                  reset: .unknown, readAt: Samples.readingMoment),
        ]))
    }

    @Test func anUnrepresentableCopyDoesNotBorrowAnotherCopysReset() async {
        await transport.answer(with: .codex(rateLimit: """
            {"primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": 1e400},
             "secondary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": 1790186400}}
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .percent(10, calculated: false),
                  reset: .unknown, readAt: Samples.readingMoment),
        ]))
    }

    @Test func aPercentOutOfRangeIsUninterpretable() async {
        await transport.answer(with: .codex(rateLimit: """
            {"primary": {"usedPercent": 104, "windowDurationMins": 300, "resetsAt": 1790186400}}
            """), for: .codex)

        await openPanel()

        #expect(codexContent() == .quotas([
            Quota(period: .fiveHours, value: .uninterpretable, reset: .at(fiveHourReset), readAt: Samples.readingMoment),
        ]))
    }

    /// Without its length a window cannot be named, and it is never named by
    /// its position.
    @Test(arguments: [
        #"{"primary": {"usedPercent": 12, "resetsAt": 1790186400}}"#,
        #"{"primary": null, "secondary": null}"#,
        "null",
    ])
    func aResponseWithoutNamedWindowsIsIncompatible(rateLimit: String) async {
        await transport.answer(with: .codex(rateLimit: rateLimit), for: .codex)

        await openPanel()

        #expect(codexContent() == .failed(.incompatibleResponse))
    }

    /// E.g. Codex CLI signed in with an API key.
    @Test func anAccountWithoutSubscriptionQuotasSaysSo() async {
        await transport.answer(with: .failure(.sessionWithoutSubscriptionQuotas), for: .codex)

        await openPanel()

        #expect(codexContent() == .failed(.sessionWithoutSubscriptionQuotas))
    }

    /// The query runs the app server the session found, and sends no token.
    @Test func queriesCodexThroughItsCLIWithoutAToken() async {
        await codexSessionReader.answer(with: .session(Session(accessToken: "", accountID: CLISessionReader.accountID, endpoint: URL(filePath: "/opt/homebrew/bin/codex"))))
        await openPanel()

        let requests = await transport.quotaRequests(to: .codex)
        #expect(requests.count == 1)
        #expect(requests.first?.url?.scheme == "uzzy-cli")
        #expect(requests.first?.url?.path(percentEncoded: false) == "/opt/homebrew/bin/codex")
        #expect(requests.first?.allHTTPHeaderFields?.isEmpty ?? true)
    }
}

/// The app server's JSON-RPC conversation: what Uzzy sends, and what its
/// answers mean.
struct CodexAppServerTests {
    func finished(_ lines: [String], status: Int32 = 0, errorOutput: String = "") -> CommandResult {
        .finished(status: status, output: Data(lines.joined(separator: "\n").utf8), errorOutput: Data(errorOutput.utf8))
    }

    let initialized = #"{"id": 1, "result": {"userAgent": "sample", "platformFamily": "unix", "platformOs": "macos"}}"#
    let chatGPT = #"{"id": 2, "result": {"account": {"type": "chatgpt", "email": null, "planType": "plus"}, "requiresOpenaiAuth": true}}"#
    let notification = #"{"method": "account/updated", "params": {"authMode": "chatgpt", "planType": "plus"}}"#

    @Test func theCommandAsksForTheAccountAndItsRateLimits() throws {
        let command = Codex.command(executable: URL(filePath: "/usr/local/bin/codex"), searchPath: [])
        let methods = CodexAppServerTestsSupport.methods(in: command.input)

        #expect(command.arguments == ["app-server"])
        #expect(methods == ["initialize", "initialized", "account/read", "account/rateLimits/read"])
        let isComplete = try #require(command.isComplete)
        #expect(!isComplete(Data((initialized + "\n" + chatGPT).utf8)))
        #expect(!isComplete(Data(#"{"id": 3, "result": {}}"#.utf8)))
        #expect(isComplete(Data((chatGPT + "\n" + #"{"id": 3, "result": {}}"#).utf8)))
        #expect(isComplete(Data(#"{"id": 1, "error": {"code": -32600, "message": "bad"}}"#.utf8)))
    }

    @Test func theRateLimitsResultIsTheAnswer() throws {
        let result = String(decoding: Samples.codexUsageResponse, as: UTF8.self).replacingOccurrences(of: "\n", with: " ")
        let answer = Codex.answer(to: finished([initialized, notification, chatGPT, #"{"id": 3, "result": \#(result)}"#]))

        guard case .response(let response) = answer else {
            Issue.record("No response: \(answer)")
            return
        }
        #expect(response.status == 200)
        let quotas = try Codex.quotas(from: response.body, metadata: nil, readAt: Samples.readingMoment).get()
        #expect(quotas.map(\.period) == [.fiveHours, .weekly])
        #expect(Codex.plan(of: Samples.session, response: response.body) == "Plus")
    }

    @Test(arguments: [
        (#"{"id": 2, "result": {"account": null, "requiresOpenaiAuth": true}}"#, HTTPResult.failure(.noSession)),
        (#"{"id": 2, "result": {"account": {"type": "apiKey"}, "requiresOpenaiAuth": true}}"#, .failure(.sessionWithoutSubscriptionQuotas)),
        (#"{"id": 2, "result": {"account": {"type": "amazonBedrock"}, "requiresOpenaiAuth": false}}"#, .failure(.sessionWithoutSubscriptionQuotas)),
    ])
    func anAccountWithoutChatGPTSaysWhy(account: String, expected: HTTPResult) {
        #expect(Codex.answer(to: finished([initialized, account, #"{"id": 3, "error": {"code": -32600, "message": "codex account authentication required"}}"#])) == expected)
    }

    @Test(arguments: [
        ("You are not logged in", HTTPResult.failure(.noSession)),
        ("chatgpt authentication required", .failure(.sessionWithoutSubscriptionQuotas)),
        ("error sending request: network unreachable", .networkError),
        ("something unexpected", .failure(.cliFailed)),
    ])
    func aRateLimitsErrorSaysWhy(message: String, expected: HTTPResult) {
        let error = #"{"id": 3, "error": {"code": -32603, "message": "\#(message)"}}"#
        #expect(Codex.answer(to: finished([initialized, chatGPT, error])) == expected)
    }

    @Test func noAnswerAtAllReadsItsErrorOutput() {
        #expect(Codex.answer(to: finished([], status: 1, errorOutput: "failed to connect: dns error")) == .networkError)
        #expect(Codex.answer(to: finished([], status: 2, errorOutput: "Usage: codex [OPTIONS]\nCommands:\n  login  Manage login")) == .failure(.cliFailed))
        #expect(Codex.answer(to: finished([#"{"id": 1, "error": {"code": -32600, "message": "bad init"}}"#], status: 0, errorOutput: "run codex login")) == .failure(.cliFailed))
        #expect(Codex.answer(to: finished([], status: 1)) == .failure(.cliFailed))
        #expect(Codex.answer(to: .timedOut) == .timeout)
    }
}

enum CodexAppServerTestsSupport {
    /// The `method` of each JSON line Uzzy writes, in order.
    static func methods(in input: Data) -> [String] {
        input.split(separator: UInt8(ascii: "\n")).compactMap { line in
            ((try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any])?["method"] as? String
        }
    }
}
