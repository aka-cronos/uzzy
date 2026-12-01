import Foundation

// Debug scenarios: never in a Release build.
#if DEBUG

/// A state of the panel to review by eye in a Debug build, without touching
/// the accounts. It drives a usage core through the same seam as the tests:
/// fake sessions, a fake transport answering with the sample responses, and
/// a clock that only moves when the scenario moves it. All data is fictional.
public struct Scenario: Sendable, Identifiable, Hashable {
    /// Stable, for choosing a scenario from the command line.
    public let id: String
    /// The state it shows, in plain English: debug builds only, so it is
    /// not localized.
    public let name: String
    private let play: @MainActor @Sendable (Stage) async -> Void

    init(_ id: String, _ name: String, play: @escaping @MainActor @Sendable (Stage) async -> Void) {
        self.id = id
        self.name = name
        self.play = play
    }

    /// A usage core with its panel open, showing the scenario. Closing and
    /// opening the panel again keeps showing it.
    @MainActor
    public func start(
        enabledProviders: Set<Provider> = Set(Provider.allCases),
        order: [Provider] = Provider.allCases
    ) async -> UsageCore {
        let stage = Stage(enabledProviders: enabledProviders, order: order)
        await play(stage)
        return stage.core
    }

    public static func == (lhs: Scenario, rhs: Scenario) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension Scenario {
    /// Every scenario, in the order to review them. Together they show every
    /// visible state of the panel.
    public static let all: [Scenario] = [
        quotas, cursorWeekly, creditBalances, staleCreditBalances, hiddenCreditBalances, usageCredits, uncappedUsageCredits, loading, newAccount, stale, pendingConfirmation, unknownReset, unusedWindows, unavailable, withoutSubscriptionQuotas,
        uninterpretable, noSession, cliNotFound, sessionExpired, reusedSessionRejected, sessionAccessDenied, cursorNeedsAccess, unavailableSessionStores,
        incompatibleSession, incompatibleResponse, incompatibleCursorReset,
        networkFailures, refused, longContent, bankedResets,
    ]

    /// Every card shows the sample quotas, and its plan next to its name:
    /// «Claude · Max», «Codex · Plus» and «Cursor · Pro+».
    public static let quotas = Scenario("quotas", "Usage limits up to date") { stage in
        await stage.openPanel()
    }

    public static let cursorWeekly = Scenario("cursorWeekly", "Cursor weekly included usage") { stage in
        await stage.sessionReaders[.cursor]!.answer(with: .session(
            Session(accessToken: "sample-token", accountID: "sample-account", plan: "super")
        ))
        await stage.transport.answer(with: .json("""
            {"billingCycleEnd":"1791590400000","planUsage":{"totalPercentUsed":0,"autoPercentUsed":0}}
            """), for: .cursor)
        await stage.transport.answerCursorMetadata(with: .json("""
            {"isMerged":true,"planInfo":{"includedUsagePeriod":"INCLUDED_USAGE_PERIOD_WEEKLY","includedUsageResetsAt":"1790726400000"}}
            """))
        await stage.openPanel()
    }

    /// «Usage credits»: after its subscription quotas, Claude reports
    /// 53.06 US dollars of usage credits spent against a 40-dollar monthly
    /// limit. Spending past the limit is shown as it is.
    public static let usageCredits = Scenario("usageCredits", "Usage credits") { stage in
        await stage.transport.answer(with: .json(claudeWithUsageCredits(monthlyLimit: "4000")), for: .claude)
        await stage.openPanel()
    }

    /// «Usage credits» without a monthly limit: only the spend is shown.
    public static let uncappedUsageCredits = Scenario("uncappedUsageCredits", "Usage credits without a limit") { stage in
        await stage.transport.answer(with: .json(claudeWithUsageCredits(monthlyLimit: "null")), for: .claude)
        await stage.openPanel()
    }

    /// Claude's sample windows with 5306 cents of usage credits spent.
    private static func claudeWithUsageCredits(monthlyLimit: String) -> String {
        #"""
        {
          "five_hour": {"utilization": 35.0, "resets_at": "2026-09-23T17:00:00.000000+00:00"},
          "seven_day": {"utilization": 62.0, "resets_at": "2026-09-25T09:00:00.000000+00:00"},
          "extra_usage": {"is_enabled": true, "monthly_limit": \#(monthlyLimit), "used_credits": 5306, "utilization": null, "currency": "USD"}
        }
        """#
    }

    /// «Checking usage limits…»: the first query of every card is still running.
    public static let loading = Scenario("loading", "Checking usage limits") { stage in
        await stage.transport.hold()
        await stage.openPanel(waitingFor: [])
        await stage.transport.waitForQuotaRequests(stage.core.enabledProviders.count)
    }

    /// «Checking new account…»: every session changed to another account,
    /// whose first query is still running.
    public static let newAccount = Scenario("newAccount", "Checking a new account") { stage in
        await stage.openPanel()
        await stage.answerEverySession(with: .session(Session(accessToken: "other-token", accountID: "other-account")))
        await stage.transport.hold()
        let sent = await stage.transport.quotaRequests.count
        stage.core.refresh()
        await stage.transport.waitForQuotaRequests(sent + stage.core.enabledProviders.count)
    }

    /// «Out of date»: a later query of every card failed, so each keeps
    /// its last valid reading, 20 minutes old.
    public static let stale = Scenario("stale", "Out of date") { stage in
        await stage.openPanel()
        stage.core.panelClosed()
        stage.clock.advance(by: 20 * 60)
        await stage.transport.answer(with: .networkError, for: .claude)
        await stage.transport.answer(with: .status(503), for: .codex)
        await stage.transport.answer(with: .timeout, for: .cursor)
        await stage.transport.answer(with: .failure(.cliFailed), for: .antigravity)
        await stage.openPanel()
    }

    /// «Reset pending confirmation»: Claude's 5-hour reset passed and the query
    /// after it failed, so the figure is stale and the reset unconfirmed.
    public static let pendingConfirmation = Scenario("pendingConfirmation", "Pending confirmation") { stage in
        await stage.openPanel()
        stage.core.panelClosed()
        // 2026-09-23T17:30:00Z, half an hour after Claude's 5-hour reset.
        stage.clock.move(to: Date(timeIntervalSince1970: 1_790_184_600))
        await stage.transport.answer(with: .networkError, for: .claude)
        await stage.openPanel()
    }

    /// «Reset unknown»: Claude sends no date for the weekly reset.
    public static let unknownReset = Scenario("unknownReset", "Reset unknown") { stage in
        await stage.transport.answer(with: .json(#"""
        {
          "five_hour": {"utilization": 35.0, "resets_at": "2026-09-23T17:00:00.000000+00:00"},
          "seven_day": {"utilization": 62.0, "resets_at": null}
        }
        """#), for: .claude)
        await stage.openPanel()
    }

    /// Codex has not been used: both windows are at 0%, and the dates it
    /// reports are the reading moment plus each window's length, so neither
    /// shows a reset.
    public static let unusedWindows = Scenario("unusedWindows", "Unused windows") { stage in
        await stage.transport.answer(with: .codex(rateLimit: #"""
        {
          "primary": {"usedPercent": 0, "windowDurationMins": 300, "resetsAt": 1790191920},
          "secondary": {"usedPercent": 0, "windowDurationMins": 10080, "resetsAt": 1790778720}
        }
        """#), for: .codex)
        await stage.openPanel()
    }

    /// «Usage limit unavailable»: Claude leaves out the weekly quota.
    public static let unavailable = Scenario("unavailable", "Usage limit unavailable") { stage in
        await stage.transport.answer(with: .json(#"""
        {"five_hour": {"utilization": 35.0, "resets_at": "2026-09-23T17:00:00.000000+00:00"}}
        """#), for: .claude)
        await stage.openPanel()
    }

    /// «This session has no subscription usage limits»: Codex CLI is signed in
    /// with an API key, which has no subscription quotas. It stands in for
    /// «No usage limits for this plan»: no validated response shows
    /// that a plan has no quotas yet, so the core has no such state.
    public static let withoutSubscriptionQuotas = Scenario(
        "withoutSubscriptionQuotas", "Session without subscription usage limits"
    ) { stage in
        await stage.sessionReaders[.codex]?.answer(with: .withoutSubscriptionQuotas)
        await stage.openPanel()
    }

    /// «Unreadable data»: Claude's 5-hour figure is over 100 and its
    /// weekly copies contradict each other; Cursor's Other Models is negative.
    public static let uninterpretable = Scenario("uninterpretable", "Unreadable data") { stage in
        await stage.transport.answer(with: .json(#"""
        {
          "five_hour": {"utilization": 140.0, "resets_at": "2026-09-23T17:00:00.000000+00:00"},
          "seven_day": {"utilization": 62.0, "resets_at": "2026-09-25T09:00:00.000000+00:00"},
          "limits": [{"kind": "weekly_all", "percent": 80.0, "resets_at": "2026-09-25T09:00:00.000000+00:00", "scope": null}]
        }
        """#), for: .claude)
        await stage.transport.answer(with: .json(#"""
        {"billingCycleEnd": "1791590400000", "planUsage": {"autoPercentUsed": 18.5, "apiPercentUsed": -3}}
        """#), for: .cursor)
        await stage.openPanel()
    }

    /// «Not signed in»: no official app is signed in.
    public static let noSession = Scenario("noSession", "Not signed in") { stage in
        await stage.answerEverySession(with: .noSession)
        await stage.openPanel()
    }

    /// The official CLI Uzzy asks for Antigravity's usage limits is not
    /// installed.
    public static let cliNotFound = Scenario("cliNotFound", "CLI not installed") { stage in
        await stage.sessionReaders[.antigravity]?.answer(with: .cliNotFound)
        await stage.openPanel()
    }

    /// «Session expired»: every provider rejects its session (401).
    public static let sessionExpired = Scenario("sessionExpired", "Session expired") { stage in
        await stage.transport.answer(with: .status(401))
        await stage.openPanel()
    }

    /// «Unconfirmed»: five minutes after a successful reading, every
    /// provider rejects the session the automatic query reused (401), so the
    /// figures go stale. The check made on opening the panel again is held,
    /// so reopening keeps showing the state.
    public static let reusedSessionRejected = Scenario("reusedSessionRejected", "Unconfirmed") { stage in
        await stage.openPanel()
        await stage.transport.answer(with: .status(401))
        stage.clock.advance(by: UsageCore.refreshInterval)
        await stage.core.queriesFinished()
        stage.core.panelClosed()
        await stage.transport.hold()
        let sent = await stage.transport.quotaRequests.count
        stage.core.panelOpened()
        await stage.transport.waitForQuotaRequests(sent + stage.core.enabledProviders.count)
    }

    /// «No access to the session»: the user denied the Keychain prompt for
    /// Claude Code's session.
    public static let sessionAccessDenied = Scenario("sessionAccessDenied", "No access to the session") { stage in
        await stage.sessionReaders[.claude]?.answer(with: .accessDenied)
        await stage.openPanel()
    }

    /// Cursor's session is encrypted and the user has not allowed reading
    /// its key: the card asks for access.
    public static let cursorNeedsAccess = Scenario("cursorNeedsAccess", "Cursor asks for access") { stage in
        await stage.sessionReaders[.cursor]?.answer(with: .needsAccess)
        await stage.openPanel()
    }

    /// The Keychain cannot be read, and Cursor's session database is busy.
    public static let unavailableSessionStores = Scenario("unavailableSessionStores", "Sessions unavailable") { stage in
        await stage.sessionReaders[.claude]?.answer(with: .storeUnavailable)
        await stage.sessionReaders[.cursor]?.answer(with: .storeBusy)
        await stage.openPanel()
    }

    /// «Incompatible session»: every session is stored in an unknown format.
    public static let incompatibleSession = Scenario("incompatibleSession", "Incompatible session") { stage in
        await stage.answerEverySession(with: .unknownFormat)
        await stage.openPanel()
    }

    /// «Incompatible response»: every provider answers in a format the app
    /// does not understand.
    public static let incompatibleResponse = Scenario("incompatibleResponse", "Incompatible response") { stage in
        await stage.transport.answer(with: .json("<html>Sample maintenance page</html>"), for: .claude)
        await stage.transport.answer(with: .codex(rateLimit: "null"), for: .codex)
        await stage.transport.answer(with: .json("{}"), for: .cursor)
        await stage.transport.answer(with: .json(#"{"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": []}}}"#), for: .antigravity)
        await stage.openPanel()
    }

    /// Cursor sends its billing-cycle end as a number instead of a string.
    public static let incompatibleCursorReset = Scenario("incompatibleCursorReset", "Incompatible Cursor reset") { stage in
        await stage.transport.answer(with: .json("""
            {"billingCycleEnd": 1791590400000, "planUsage": {"autoPercentUsed": 18.5, "apiPercentUsed": 42.75}}
            """), for: .cursor)
        await stage.openPanel()
    }

    /// Network and server failures with no previous reading: no connection,
    /// no answer in time and server errors.
    public static let networkFailures = Scenario("networkFailures", "Network or server failures") { stage in
        await stage.transport.answer(with: .networkError, for: .claude)
        await stage.transport.answer(with: .timeout, for: .codex)
        await stage.transport.answer(with: .status(503), for: .cursor)
        await stage.transport.answer(with: .networkError, for: .antigravity)
        await stage.openPanel()
    }

    /// Claude refuses the query (403); Codex asks to wait 10 minutes and
    /// Cursor asks to wait without saying how long (429).
    public static let refused = Scenario("refused", "Access refused and too many queries") { stage in
        await stage.transport.answer(with: .status(403), for: .claude)
        await stage.transport.answer(
            with: .response(HTTPResponse(status: 429, headers: ["Retry-After": "600"], body: Data())), for: .codex
        )
        await stage.transport.answer(with: .status(429), for: .cursor)
        await stage.openPanel()
    }
}

extension Scenario {
    /// Names long enough to wrap, one of them without spaces to break at.
    public static let longLimitNames = [
        "Sample Model with a Deliberately Long Display Name",
        "Another-Sample-Model-Name-Without-Any-Spaces",
    ]

    /// A panel taller than a short screen: Claude and Codex add per-model
    /// limits, some with long names, and Cursor's figures went stale after a
    /// timeout, so its card also explains the failure.
    public static let longContent = Scenario("longContent", "Long content") { stage in
        await stage.transport.answer(with: .json(#"""
        {
          "five_hour": {"utilization": 35.0, "resets_at": "2026-09-23T17:00:00.000000+00:00"},
          "seven_day": {"utilization": 62.0, "resets_at": "2026-09-25T09:00:00.000000+00:00"},
          "seven_day_sonnet": {"utilization": 12.0, "resets_at": "2026-09-25T09:00:00.000000+00:00"},
          "seven_day_opus": {"utilization": 48.0, "resets_at": "2026-09-25T09:00:00.000000+00:00"},
          "limits": [
            {"kind": "weekly_scoped", "percent": 20.0, "resets_at": "2026-09-25T09:00:00.000000+00:00",
             "scope": {"model": {"display_name": "\#(longLimitNames[0])"}}},
            {"kind": "weekly_scoped", "percent": 7.5, "resets_at": "2026-09-25T09:00:00.000000+00:00",
             "scope": {"model": {"display_name": "\#(longLimitNames[1])"}}}
          ]
        }
        """#), for: .claude)
        let windowFields = #"""
          "primary": {"usedPercent": 3, "windowDurationMins": 300, "resetsAt": 1790186400},
          "secondary": {"usedPercent": 9, "windowDurationMins": 10080, "resetsAt": 1790575200}
        """#
        let windows = "{\(windowFields)}"
        let additional = (["Sample-Model"] + longLimitNames)
            .map { #"{"limitName": "\#($0)", \#(windowFields)}"# }
            .joined(separator: ", ")
        await stage.transport.answer(with: .codex(rateLimit: windows, additional: "[\(additional)]"), for: .codex)
        await stage.openPanel()
        stage.core.panelClosed()
        stage.clock.advance(by: 20 * 60)
        await stage.transport.answer(with: .timeout, for: .cursor)
        await stage.openPanel()
    }
}

extension Scenario {
    /// «3 resets available»: the Codex account holds 3 banked
    /// resets, so its card shows the count next to its name.
    public static let bankedResets = Scenario("bankedResets", "Banked resets") { stage in
        await stage.transport.answer(with: .codex(
            rateLimit: #"""
            {
              "primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1790186400},
              "secondary": {"usedPercent": 41, "windowDurationMins": 10080, "resetsAt": 1790575200}
            }
            """#,
            resetCredits: #"{"availableCount": 3, "applicableAvailableCount": 3}"#
        ), for: .codex)
        await stage.openPanel()
    }
}

/// The fakes behind a scenario's usage core.
@MainActor
final class Stage {
    let clock = ManualClock(Samples.readingMoment)
    let transport = ControlledTransport()
    /// Each official app's sample session, with its plan where the app keeps
    /// one. Codex's plan comes in its sample response.
    let sessionReaders: [Provider: ControlledSessionReader] = [
        .claude: ControlledSessionReader(session: Samples.claudeSession),
        .codex: ControlledSessionReader(),
        .cursor: ControlledSessionReader(session: Samples.cursorSession),
        .antigravity: ControlledSessionReader(),
    ]
    let core: UsageCore

    init(enabledProviders: Set<Provider> = Set(Provider.allCases), order: [Provider] = Provider.allCases) {
        core = UsageCore(
            claudeSessionReader: sessionReaders[.claude]!,
            codexSessionReader: sessionReaders[.codex]!,
            cursorSessionReader: sessionReaders[.cursor]!,
            antigravitySessionReader: sessionReaders[.antigravity]!,
            transport: transport,
            clock: clock,
            // Keeps the scenarios' failures out of the system log.
            log: RecordingLog(),
            initialEnabledProviders: enabledProviders,
            initialOrder: order
        )
    }

    func answerEverySession(with reading: SessionReading) async {
        for reader in sessionReaders.values {
            await reader.answer(with: reading)
        }
    }

    /// Opens the panel and waits for the queries of `providers` to finish.
    /// The others may be held by the transport.
    func openPanel(waitingFor providers: [Provider]? = nil) async {
        core.panelOpened()
        for provider in providers ?? Provider.allCases.filter({ core.enabledProviders.contains($0) }) {
            await core.queriesFinished(of: provider)
        }
    }
}

#endif

#if DEBUG
extension Scenario {
    public static let creditBalances = Scenario("creditBalances", "Positive credit balances and cloud credit") { stage in
        await configureCredits(stage)
        await stage.openPanel()
    }

    public static let staleCreditBalances = Scenario("staleCreditBalances", "Optional balances out of date; usage limits fresh") { stage in
        await configureCredits(stage)
        await stage.openPanel()
        stage.core.panelClosed()
        stage.clock.advance(by: 60)
        let cloudCreditExpiry = stage.clock.now().addingTimeInterval(86_400)
        await stage.transport.answer(
            with: .json(claudeCreditResponse(balance: #""broken""#, cloudCreditExpiry: cloudCreditExpiry)), for: .claude
        )
        await stage.transport.answerCredits(with: .networkError, for: .cursor)
        await stage.transport.answer(with: .json(codexCreditResponse(balance: "broken")), for: .codex)
        stage.core.refresh()
        await stage.core.queriesFinished()
    }

    public static let hiddenCreditBalances = Scenario("hiddenCreditBalances", "Zero, unlimited and expired credit hidden") { stage in
        await configureCredits(stage, cloudCreditLifetime: -1, claudeBalance: #"{"amount_minor":0,"currency":"USD","exponent":2}"#)
        await stage.transport.answerCredits(with: .json(#"{"billingMode":2,"eligible":true}"#), for: .cursor)
        await stage.transport.answer(with: .json(codexCreditResponse(balance: "123.45", unlimited: true)), for: .codex)
        await stage.openPanel()
        stage.core.panelClosed()
    }

    private static func configureCredits(
        _ stage: Stage,
        cloudCreditLifetime: TimeInterval = 86_400,
        claudeBalance: String = #"{"amount_minor":725,"currency":"USD","exponent":2}"#
    ) async {
        let expiry = stage.clock.now().addingTimeInterval(cloudCreditLifetime)
        await stage.transport.answerCredits(with: .json(#"{"billingMode":2,"eligible":true,"availableCents":"725","autoTopUp":{"enabled":false}}"#), for: .cursor)
        await stage.transport.answer(with: .json(claudeCreditResponse(balance: claudeBalance, cloudCreditExpiry: expiry)), for: .claude)
        await stage.transport.answer(with: .json(codexCreditResponse(balance: "123.45")), for: .codex)
    }

    /// The sample Claude usage report with `balance` as its `spend.balance`
    /// JSON, and a cloud-session grant until `cloudCreditExpiry` if given.
    private static func claudeCreditResponse(balance: String, cloudCreditExpiry: Date? = nil) -> String {
        let grant = cloudCreditExpiry.map {
            #"{"remaining_dollars":90,"limit_dollars":120,"used_dollars":30,"resets_at":"\#($0.ISO8601Format())"}"#
        } ?? "null"
        return String(decoding: Samples.claudeUsageResponse, as: UTF8.self)
            .replacingOccurrences(of: #""iguana_necktie": null"#, with: #""iguana_necktie": \#(grant), "spend": {"balance": \#(balance)}"#)
    }

    private static func codexCreditResponse(balance: String, unlimited: Bool = false) -> String {
        String(decoding: Samples.codexUsageResponse, as: UTF8.self)
            .replacingOccurrences(of: #""balance": "0""#, with: #""balance": "\#(balance)""#)
            .replacingOccurrences(of: #""unlimited": false"#, with: #""unlimited": \#(unlimited)"#)
    }
}
#endif
