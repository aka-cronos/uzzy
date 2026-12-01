import Foundation
import Testing
import UzzyCore

@MainActor
struct PrepaidStateTests {
    let transport = ControlledTransport()
    let session = ControlledSessionReader()
    let clock = ManualClock(Samples.readingMoment)

    func core(_ provider: Provider) -> UsageCore {
        UsageCore(
            claudeSessionReader: provider == .claude ? session : NoSessionReader(),
            codexSessionReader: provider == .codex ? session : NoSessionReader(),
            cursorSessionReader: provider == .cursor ? session : NoSessionReader(),
            antigravitySessionReader: NoSessionReader(),
            transport: transport, clock: clock, initialEnabledProviders: [provider]
        )
    }

    func open(_ core: UsageCore) async {
        core.panelOpened()
        await core.queriesFinished()
    }

    /// A Claude usage report whose `spend.balance` is `balance` JSON.
    func claudeUsage(balance: String) -> HTTPResult {
        .json(#"{"five_hour":{"utilization":35},"spend":{"used":{"amount_minor":0,"currency":"USD","exponent":2},"balance":\#(balance)}}"#)
    }

    /// Claude's prepaid balance comes with its usage report, in its
    /// currency's minor units and exponent.
    @Test func claudeReadsItsBalanceFromTheUsageReport() async {
        await transport.answer(with: claudeUsage(balance: #"{"amount_minor":725,"currency":"KWD","exponent":3}"#), for: .claude)
        let core = core(.claude)
        await open(core)
        let reading = core.state.cards.first?.creditBalance
        #expect(reading?.value == .money(Money(amount: Decimal(string: "0.725")!, currency: "KWD")))
        #expect(reading?.accountID == "sample-account")
        #expect(reading?.source == .claudePrepaid)
        #expect(await transport.requests.count == 1)
    }

    @Test(arguments: [
        "null", #"{"amount_minor":0,"currency":"USD","exponent":2}"#, #"{"amount_minor":-1,"currency":"USD","exponent":2}"#,
        #"{"amount_minor":7.5,"currency":"USD","exponent":2}"#, #"{"amount_minor":725,"currency":"XYZ","exponent":2}"#,
        #"{"amount_minor":725,"currency":"USD"}"#, #""broken""#,
    ])
    func aZeroMissingOrMalformedClaudeBalanceShowsNoneAndKeepsTheQuotas(_ balance: String) async {
        await transport.answer(with: claudeUsage(balance: balance), for: .claude)
        let core = core(.claude)
        await open(core)
        #expect(core.state.cards.first?.creditBalance == nil)
        guard case .quotas = core.state.cards.first?.content else { Issue.record("Expected fresh usage limits"); return }
    }

    @Test func optionalFailureRetainsItsOwnTimestampWhileQuotasRefresh() async {
        await transport.answerCredits(with: .json(#"{"billingMode":2,"eligible":true,"availableCents":"725"}"#), for: .cursor)
        let core = core(.cursor)
        await open(core)
        clock.advance(by: 60)
        await transport.answerCredits(with: .timeout, for: .cursor)
        core.refresh()
        await core.queriesFinished()
        let card = core.state.cards.first
        #expect(card?.creditBalance?.isStale == true)
        #expect(card?.creditBalance?.readAt == Samples.readingMoment)
        guard case .quotas(let quotas) = card?.content else { Issue.record("Optional failure failed the quota"); return }
        #expect(quotas.allSatisfy { !$0.isStale && $0.readAt == clock.now() })
        let request = await transport.requests.last
        #expect(request?.httpBody == Data(#"{"limit":1,"skipBalanceCache":true}"#.utf8))
    }

    @Test(arguments: [Provider.claude, .codex, .cursor], [SessionReading.noSession, .session(Session(accessToken: "other-token", accountID: "other-account")), .session(Session(accessToken: "uncertain-token", accountID: nil))])
    func signOutAccountChangeAndUncertainIdentityClearCredit(_ provider: Provider, _ next: SessionReading) async {
        await transport.answer(with: .json(#"{"five_hour":{"utilization":35},"iguana_necktie":{"remaining_dollars":90,"resets_at":"2030-01-02T12:00:00Z"},"spend":{"balance":{"amount_minor":725,"currency":"USD","exponent":2}}}"#), for: .claude)
        await transport.answer(with: .json(#"{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300},"credits":{"balance":"123.45","unlimited":false}}}"#), for: .codex)
        await transport.answerCredits(with: .json(#"{"billingMode":2,"eligible":true,"availableCents":"725"}"#), for: .cursor)
        let core = core(provider)
        await open(core)
        #expect(core.state.cards.first?.creditBalance != nil)
        if provider == .claude { #expect(core.state.cards.first?.cloudCredit != nil) }
        await session.answer(with: next)
        await transport.answer(with: .timeout, for: provider)
        await transport.answerCredits(with: .timeout, for: provider)
        core.refresh()
        await core.queriesFinished()
        #expect(core.state.cards.first?.creditBalance == nil)
        #expect(core.state.cards.first?.cloudCredit == nil)
    }

    @Test(arguments: [#"{"billingMode":0,"eligible":true,"availableCents":"725"}"#, #"{"billingMode":"PREPAID_BILLING_MODE_UNSPECIFIED","eligible":true,"availableCents":"725"}"#, #"{"billingMode":"UNKNOWN","eligible":true,"availableCents":"725"}"#, #"{"billingMode":1,"eligible":"true","availableCents":"725"}"#, #"{"billingMode":1,"availableCents":"725"}"#, #"{"billingMode":1,"eligible":true,"availableCents":"7.25"}"#, #"{"billingMode":2,"eligible":true}"#, #"{"billingMode":2,"eligible":true,"availableCents":"0"}"#, #"{"billingMode":2,"eligible":false,"availableCents":"725"}"#, #"{"billingMode":999,"eligible":true,"availableCents":"725"}"#, #"{"billingMode":2,"eligible":true,"availableCents":725}"#, #"{"billingMode":2,"eligible":true,"availableCents":"9223372036854775808"}"#, "{}"])
    func cursorZeroIneligibleAndIncompatibleResponsesHaveNoBalance(_ response: String) async {
        await transport.answerCredits(with: .json(response), for: .cursor)
        let core = core(.cursor)
        await open(core)
        #expect(core.state.cards.first?.creditBalance == nil)
        guard case .quotas = core.state.cards.first?.content else { Issue.record("Expected valid quotas"); return }
    }

    @Test func disabledProvidersReadNoSessionsOrOptionalEndpoints() async {
        let core = core(.claude)
        core.setEnabled(false, for: .claude)
        await open(core)
        #expect(await session.reads == 0)
        #expect(await transport.requests.isEmpty)
    }

    @Test func aSlowOptionalEndpointDoesNotDelaySuccessfulQuotas() async {
        await transport.holdCredits(for: .cursor)
        let core = core(.cursor)
        core.panelOpened()
        await transport.waitForRequests(3)
        guard case .quotas = core.state.cards.first?.content else {
            Issue.record("Fresh quotas must be visible while the optional request is held")
            await transport.release()
            await core.queriesFinished()
            return
        }
        #expect(core.state.isQuerying)
        await transport.release()
        await core.queriesFinished()
    }

    @Test(arguments: [false, true])
    func refreshingQuotasKeepsTheOriginalCreditReadingUntilItsEndpointAnswers(_ fails: Bool) async {
        await transport.answerCredits(with: .json(#"{"billingMode":2,"eligible":true,"availableCents":"725"}"#), for: .cursor)
        let core = core(.cursor)
        await open(core)
        clock.advance(by: 60)
        await transport.holdCredits(for: .cursor)
        core.refresh()
        await transport.waitForRequests(6)
        let pending = core.state.cards.first
        #expect(core.state.isQuerying)
        #expect(pending?.creditBalance?.readAt == Samples.readingMoment)
        #expect(pending?.creditBalance?.isStale == false)
        #expect(pending?.creditBalance?.value == .money(Money(amount: Decimal(string: "7.25")!, currency: "USD")))
        if case .quotas(let quotas) = pending?.content {
            #expect(quotas.allSatisfy { !$0.isStale && $0.readAt == clock.now() })
        } else { Issue.record("Expected fresh quotas while only credits are held") }
        if fails { await transport.answerCredits(with: .timeout, for: .cursor) }
        await transport.release()
        await core.queriesFinished()
        #expect(core.state.cards.first?.creditBalance?.isStale == fails)
        #expect(core.state.cards.first?.creditBalance?.readAt == (fails ? Samples.readingMoment : clock.now()))
    }
    @Test func pendingOptionalRefreshPreservesAnAlreadyStaleReading() async {
        await transport.answerCredits(with: .json(#"{"billingMode":2,"eligible":true,"availableCents":"725"}"#), for: .cursor)
        let core = core(.cursor)
        await open(core)
        await transport.answerCredits(with: .timeout, for: .cursor)
        core.refresh()
        await core.queriesFinished()
        clock.advance(by: 60)
        await transport.holdCredits(for: .cursor)
        core.refresh()
        await transport.waitForRequests(9)
        #expect(core.state.cards.first?.creditBalance?.isStale == true)
        #expect(core.state.cards.first?.creditBalance?.readAt == Samples.readingMoment)
        await transport.answerCredits(with: .json(#"{"billingMode":2,"eligible":true,"availableCents":"725"}"#), for: .cursor)
        await transport.release()
        await core.queriesFinished()
        #expect(core.state.cards.first?.creditBalance?.isStale == false)
        #expect(core.state.cards.first?.creditBalance?.readAt == clock.now())
    }
    @Test func aValidCursorResponseWithOmittedBalanceConfirmsProtobufZero() async {
        await transport.answerCredits(with: .json(#"{"billingMode":1,"eligible":true,"availableCents":"725"}"#), for: .cursor)
        let core = core(.cursor)
        await open(core)
        clock.advance(by: 60)
        await transport.answerCredits(with: .json(#"{"billingMode":1,"eligible":true}"#), for: .cursor)
        core.refresh()
        await core.queriesFinished()
        #expect(core.state.cards.first?.creditBalance == nil)
        guard case .quotas = core.state.cards.first?.content else { Issue.record("Expected fresh quotas"); return }
    }
}
