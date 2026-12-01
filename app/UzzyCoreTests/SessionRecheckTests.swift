import Foundation
import Testing
import UzzyCore

/// After a provider rejects a session, the card waits for the user: it never
/// reads the session again on its own.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SessionRecheckTests {
    let clock = ManualClock(Samples.readingMoment)
    let readers: [Provider: ControlledSessionReader] = [
        .claude: ControlledSessionReader(),
        .codex: ControlledSessionReader(),
        .cursor: ControlledSessionReader(),
        .antigravity: ControlledSessionReader(),
    ]
    let transport = ControlledTransport()
    let core: UsageCore
    static let recheck: TimeInterval = 30

    init() {
        core = UsageCore(
            claudeSessionReader: readers[.claude]!,
            codexSessionReader: readers[.codex]!,
            cursorSessionReader: readers[.cursor]!,
            antigravitySessionReader: readers[.antigravity]!,
            transport: transport,
            clock: clock,
            log: RecordingLog()
        )
    }

    func content(of provider: Provider) -> CardContent? {
        core.state.cards.first { $0.provider == provider }?.content
    }

    func openPanelWithARejectedSession(of provider: Provider) async {
        await transport.answer(with: .status(401), for: provider)
        core.panelOpened()
        await core.queriesFinished()
    }

    /// Cursor's session is encrypted with a Keychain key that is read only
    /// when the user opens the panel or clicks Refresh, and the CLIs renew
    /// their own sign-in: no card reads its session again on its own.
    @Test(arguments: Provider.allCases)
    func aRejectedSessionWaitsForTheUser(provider: Provider) async {
        await openPanelWithARejectedSession(of: provider)
        let reads = await readers[provider]!.reads

        clock.advance(by: Self.recheck * 3)
        await core.queriesFinished()

        #expect(await readers[provider]!.reads == reads)
        #expect(content(of: provider) == .failed(.sessionExpired))
    }
}
