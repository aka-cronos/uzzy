import SwiftUI
import UzzyCore

enum PanelLayout {
    /// Shared by the panel and the debug scenario bar, so the bar cannot
    /// widen the popover past the cards.
    static let width: CGFloat = 360
    /// Room below the screen's visible frame for the popover's arrow and a
    /// gap above the Dock or the bottom edge.
    static let screenMargin: CGFloat = 40
}

/// How tall the panel may grow: the visible frame of the screen its icon is
/// on, less a margin. The app updates it before each opening and when the
/// screens change.
@Observable
final class PanelBounds {
    var maxHeight: CGFloat = .infinity
}

struct PanelView: View {
    let core: UsageCore
    let updates: UpdateChecker
    let bounds: PanelBounds
    /// Taken by views above the panel in the same popover.
    var heightAbove: CGFloat = 0
    let openSettings: () -> Void
    let openOnboarding: () -> Void
    /// Opens the download of the latest version in the browser.
    let downloadUpdate: () -> Void
    let installProvider: (Provider) -> Void
    let signInProvider: (Provider) -> Void
    let turnOffProvider: (Provider) -> Void
    @AppStorage("displayMagnitude") private var selectedMagnitude: QuotaMagnitude = .used
    @State private var headerHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var cardsHeight: CGFloat = 0

    /// The cards keep their own height until the panel would outgrow the
    /// screen; past that they scroll, and the header and footer stay put.
    private var cardsViewportHeight: CGFloat {
        let available = bounds.maxHeight - heightAbove - headerHeight - footerHeight
        return max(0, min(cardsHeight, available))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(Format.appName).font(.headline)
                if let version = updates.availableVersion {
                    UpdateButton(version: version, action: downloadUpdate)
                }
            }
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 10)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }

            if core.state.cards.isEmpty {
                VStack(spacing: 10) {
                    Text("No active providers").font(.headline)
                    Text("Turn on a provider in Settings or use the setup guide to get started.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        Button("Setup guide", action: openOnboarding)
                            .buttonStyle(.borderedProminent)
                        Button("Open Settings", action: openSettings)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 32)
            } else {
                ScrollView {
                    // Recomputes the time left until each reset every minute.
                    TimelineView(.everyMinute) { _ in
                        VStack(spacing: 0) {
                            ForEach(core.state.cards, id: \.provider) { card in
                                CardView(
                                    card: card,
                                    magnitude: core.state.magnitude,
                                    now: core.now(),
                                    allowCursorAccess: core.allowCursorAccess,
                                    install: { installProvider(card.provider) },
                                    signIn: { signInProvider(card.provider) },
                                    turnOff: { turnOffProvider(card.provider) }
                                )
                                if card.provider != core.state.cards.last?.provider {
                                    Divider()
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    }
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { cardsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: cardsViewportHeight)
            }

            VStack(spacing: 0) {
                Divider()
                HStack {
                    // Quotas live only in memory, so quitting has nothing to save.
                    Button("Quit") { NSApp.terminate(nil) }
                        .accessibilityLabel(Format.current.quitApp)
                        .accessibilityInputLabels([String(localized: "Quit"), Format.current.quitApp])
                        .help(Format.current.quitApp + " (⌘Q)")
                    Spacer()
                    Button(action: openSettings) {
                        Image(systemName: "gearshape")
                            .frame(width: 18, height: 18)
                    }
                    .accessibilityLabel(Format.current.settings)
                    .help("Open Settings (⌘,)")
                    if !core.state.cards.isEmpty {
                        Button(action: core.refresh) {
                            Group {
                                if core.state.isQuerying {
                                    ProgressView()
                                        .controlSize(.small)
                                        .accessibilityHidden(true)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                            .frame(width: 18, height: 18)
                        }
                        .accessibilityLabel("Refresh")
                        .accessibilityValue(core.state.isQuerying ? Text("Query in progress") : Text(verbatim: ""))
                        .help("Check usage limits now")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { footerHeight = $0 }
        }
        .frame(width: PanelLayout.width)
        // The popover draws the system's Liquid Glass behind this view. An
        // opaque fill would cover it, so it would ignore the Appearance setting.
        .containerBackground(.clear, for: .window)
        .onAppear { core.show(selectedMagnitude) }
        .onChange(of: selectedMagnitude) { _, magnitude in core.show(magnitude) }
    }
}

/// Next to the app's name while a newer version is published: a pill that
/// opens its download. Installing it stays by hand.
private struct UpdateButton: View {
    let version: String
    let action: () -> Void

    var body: some View {
        Button("Update", action: action)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .accessibilityLabel(Format.current.downloadUpdate(version))
            .accessibilityInputLabels([String(localized: "Update"), Format.current.downloadUpdate(version)])
            .help(Format.current.downloadUpdate(version))
    }
}

private struct CardView: View {
    let card: Card
    let magnitude: QuotaMagnitude
    let now: Date
    let allowCursorAccess: () -> Void
    let install: () -> Void
    let signIn: () -> Void
    let turnOff: () -> Void
    @AppStorage("showBankedResets") private var showBankedResets = true

    private var lastReadAt: Date? {
        let quotas: [Quota]
        switch card.content {
        case .quotas(let values), .stale(let values, _): quotas = values
        default: return nil
        }
        // A missing or uninterpretable figure has no valid reading to date.
        return quotas.compactMap { quota -> Date? in
            switch quota.value {
            case .percent, .spend: quota.readAt
            case .uninterpretable, .unavailable: nil
            }
        }.min()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                CardTitle(provider: card.provider, plan: card.plan)
                if showBankedResets, let bankedResets = card.bankedResets {
                    BankedResetsButton(count: bankedResets, provider: card.provider)
                }
                Spacer()
                if let lastReadAt {
                    Text("Last reading: \(Format.current.timeAgo(lastReadAt, now: now))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        // The exact moment, which the relative time leaves out.
                        .help(Format.current.dayAndTime(lastReadAt, now: now))
                }
            }

            switch card.content {
            case .loading:
                Message(title: "Checking usage limits…", detail: "No valid data yet.")
            case .loadingNewAccount:
                Message(
                    title: "Checking new account…",
                    detail: "The \(card.provider.officialApp) session belongs to another account. The previous account's figures were cleared."
                )
            case .failed(.sessionNeedsAccess):
                AccessRequest(allow: allowCursorAccess, turnOff: turnOff)
            case .failed(let failure):
                FailureMessage(
                    failure: failure,
                    provider: card.provider,
                    now: now,
                    install: install,
                    signIn: signIn,
                    turnOff: turnOff
                )
            case .quotas(let quotas):
                QuotasView(quotas: quotas, magnitude: magnitude, now: now)
            case .stale(let quotas, let failure):
                // Why the figures below could not be refreshed.
                FailureMessage(
                    failure: failure,
                    provider: card.provider,
                    now: now,
                    install: install,
                    signIn: signIn,
                    turnOff: turnOff
                )
                QuotasView(quotas: quotas, magnitude: magnitude, now: now)
            }
            if let credit = card.creditBalance {
                CreditRow(reading: credit, isCloud: false, providerReadAt: lastReadAt, now: now)
            }
            if let credit = card.cloudCredit {
                CreditRow(reading: credit, isCloud: true, providerReadAt: lastReadAt, now: now)
            }
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct CreditRow: View {
    let reading: CreditReading
    let isCloud: Bool
    let providerReadAt: Date?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(isCloud ? LocalizedStringKey("Cloud session credits") : LocalizedStringKey("Credit balance"))
                if reading.isStale {
                    Text("Out of date").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                }
                Spacer(minLength: 6)
                Text(amount)
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .foregroundStyle(reading.isStale ? .secondary : .primary)
            }
            if let expiry = reading.expiresAt {
                Text(Format.current.creditExpiry(expiry))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if reading.isStale || providerReadAt.map({ reading.readAt < $0 }) == true {
                Text("Last reading: \(Format.current.timeAgo(reading.readAt, now: now))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(Format.current.dayAndTime(reading.readAt, now: now))
            }
        }
        .padding(.top, 14)
        .accessibilityElement(children: .combine)
    }

    private var amount: String {
        if isCloud, case .money(let remaining) = reading.value {
            return Format.current.cloudCredit(remaining, total: reading.total)
        }
        return Format.current.creditBalance(reading.value)
    }
}

/// The provider's logo, its name and, when the provider reports it, the
/// account's plan: «Claude · Max». A plan that does not fit is cut before the
/// name is.
private struct CardTitle: View {
    let provider: Provider
    let plan: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            ProviderLogo(provider: provider)
            Text(provider.name)
                .fontWeight(.semibold)
                .layoutPriority(1)
            if let plan {
                Text(verbatim: "· \(plan)")
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Format.current.cardTitle(provider.name, plan: plan))
    }
}

/// The account's banked resets, next to the provider's name: a pill with the
/// count that opens a popover spelling it out. It is not a quota: no bar, no
/// percentage and no reset date.
private struct BankedResetsButton: View {
    let count: Int
    let provider: Provider
    @State private var isShowingDetail = false

    /// A gauge with a backward arrow: a limit set back.
    static let symbol = "gauge.open.righthalf.dotted.with.needle.and.arrow.trianglehead.backward"

    var body: some View {
        Button { isShowingDetail.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: Self.symbol)
                    .font(.caption2)
                Text(count, format: .number)
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(.fill.secondary, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Format.current.bankedResets(count))
        .help(Format.current.bankedResets(count))
        .popover(isPresented: $isShowingDetail, arrowEdge: .bottom) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: Self.symbol)
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(Format.current.bankedResets(count)).font(.headline)
                    Text(Format.current.bankedResetsNote(count, provider: provider))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .fixedSize()
        }
    }
}

private struct QuotasView: View {
    let quotas: [Quota]
    let magnitude: QuotaMagnitude
    let now: Date

    var body: some View {
        ForEach(quotas, id: \.period) { quota in
            QuotaView(quota: quota, magnitude: magnitude, now: now)
        }
    }
}

private struct QuotaView: View {
    let quota: Quota
    let magnitude: QuotaMagnitude
    let now: Date
    @AppStorage(CountdownStyle.key) private var countdownStyle: CountdownStyle = .simple

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch quota.value {
            // Every remaining figure is calculated as 100 − used, so the card
            // does not mark it: the chosen magnitude already says so.
            case .percent(let percent, _):
                // The label and the bar come from the same value, so they
                // always show the same magnitude.
                HStack(alignment: .firstTextBaseline) {
                    QuotaName(quota: quota)
                    Spacer()
                    Text(Format.current.percent(percent))
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(quota.isStale ? .secondary : .primary)
                    Text(Format.current.name(of: magnitude)).font(.caption).foregroundStyle(.secondary)
                }
                Bar(fraction: percent / 100)
                    .opacity(quota.isStale ? 0.5 : 1)
                if let reset = quota.reset {
                    Text(Format.current.reset(reset, now: now, countdown: countdownStyle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            // Money, not a quota figure: no magnitude, no bar and no reset.
            case .spend(let spent, let limit):
                HStack(alignment: .firstTextBaseline) {
                    QuotaName(quota: quota)
                    Spacer()
                    Text(Format.current.usageCredits(spent, limit: limit))
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .foregroundStyle(quota.isStale ? .secondary : .primary)
                }
            // No valid reading of this quota, so no reset or reading time to vouch for.
            case .uninterpretable:
                QuotaNotice(period: quota.period, notice: "Unreadable data")
            case .unavailable:
                QuotaNotice(period: quota.period, notice: "Usage limit unavailable")
            }
        }
        .padding(.top, 14)
        .accessibilityElement(children: .combine)
    }
}

/// A quota's name, marked when its figure is stale. A limit the provider
/// names shows its period in secondary color, so the names stand out.
private struct QuotaName: View {
    let quota: Quota

    var body: some View {
        switch quota.period {
        case .limit(let name, let period) where period != .billingCycle:
            Text(Self.name(name, period: period))
        default:
            Text(Format.current.name(of: quota.period))
        }
        if quota.isStale {
            Text("Out of date").font(.caption.weight(.semibold)).foregroundStyle(.orange)
        }
    }

    /// «Gemini · Weekly», the period in secondary color. Built from the same
    /// text as `Format.name(of:)`, which VoiceOver reads.
    private static func name(_ name: String, period: QuotaPeriod) -> AttributedString {
        var periodText = AttributedString("· \(Format.current.name(of: period))")
        periodText.foregroundColor = .secondary
        return AttributedString("\(name) ") + periodText
    }
}

/// A quota without a percentage to show: no figure and no bar.
private struct QuotaNotice: View {
    let period: QuotaPeriod
    let notice: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(Format.current.name(of: period))
            Spacer()
            Text(notice).fontWeight(.semibold).foregroundStyle(.orange)
        }
    }
}

private struct Bar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(.tint).frame(width: geometry.size.width * fraction)
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

private struct Message: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.semibold)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 12)
    }
}

/// Cursor encrypts its session with a key in the keychain that also protects
/// its other secrets, so the card asks before Uzzy reads it. Nothing is read
/// until the user allows it.
private struct AccessRequest: View {
    let allow: () -> Void
    let turnOff: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Message(
                title: "Allow access to the Cursor session",
                detail: "Cursor encrypts its session with a key in your keychain. The same key protects Cursor's other secrets, such as its MCP sign-ins. \(Format.appName) uses it only to read the session, and macOS may ask you to allow it."
            )
            HStack(spacing: 8) {
                Button("Allow Access", action: allow)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("Lets \(Format.appName) read the key Cursor encrypts its session with. You can revoke it in Settings.")
                Button("Turn off", action: turnOff)
                    .controlSize(.small)
            }
        }
    }
}

/// Why the card has no quotas, and what to do about it.
private struct FailureMessage: View {
    let failure: Failure
    let provider: Provider
    let now: Date
    let install: () -> Void
    let signIn: () -> Void
    let turnOff: () -> Void

    var body: some View {
        switch failure {
        case .noSession:
            VStack(alignment: .leading, spacing: 10) {
                if provider.asksItsCLI {
                    Message(
                        title: "Sign in to \(provider.officialApp)",
                        detail: "\(Format.appName) reads your \(provider.name) usage limits through \(provider.officialApp). Sign in there and click Refresh."
                    )
                } else {
                    Message(
                        title: "Sign in to \(provider.officialApp)",
                        detail: "Sign in to \(provider.officialApp) on this Mac and click Refresh."
                    )
                }
                HStack(spacing: 8) {
                    Button("Sign in", action: signIn)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("Turn off", action: turnOff)
                        .controlSize(.small)
                }
            }
        case .sessionWithoutSubscriptionQuotas:
            VStack(alignment: .leading, spacing: 10) {
                Message(
                    title: "Sign in with a \(provider.name) subscription",
                    detail: "The \(provider.officialApp) session isn't from a subscription (for example, it uses an API key). Sign in with your subscription and click Refresh."
                )
                Button("Sign in", action: signIn)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        case .sessionAccessDenied:
            Message(
                title: "No access to the session",
                detail: "Access to the \(provider.officialApp) session in the keychain was denied. Click Refresh to ask again."
            )
        case .sessionNeedsAccess:
            // The card shows `AccessRequest` instead; a session that needs
            // access keeps no figures, so this is never shown next to them.
            Message(
                title: "Allow access to the Cursor session",
                detail: "Cursor encrypts its session with a key in your keychain. Click Refresh, then Allow Access."
            )
        case .sessionStoreUnavailable:
            if provider == .cursor {
                Message(
                    title: "Couldn't read the session",
                    detail: "Couldn't open the Cursor session or its key in the keychain. Check that Cursor works and the keychain is unlocked, then click Refresh."
                )
            } else {
                Message(
                    title: "Couldn't read the session",
                    detail: "Couldn't open the \(provider.officialApp) session. Check that the official app works and click Refresh."
                )
            }
        case .sessionStoreBusy:
            Message(
                title: "Session busy",
                detail: "The \(provider.officialApp) database is busy. Wait a moment and click Refresh."
            )
        case .incompatibleSession:
            Message(
                title: "Incompatible session",
                detail: "The \(provider.officialApp) session is in a format \(Format.appName) doesn't recognize."
            )
        case .sessionExpired:
            VStack(alignment: .leading, spacing: 10) {
                Message(
                    title: "Sign in to \(provider.officialApp) again",
                    detail: "Your \(provider.officialApp) session expired. Sign in again and click Refresh."
                )
                Button("Sign in", action: signIn)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        case .accessRefused:
            Message(
                title: "Access refused",
                detail: "\(provider.name) refused the query. It may be an account restriction; check it in \(provider.officialApp) and click Refresh."
            )
        case .reusedSessionRejected:
            Message(
                title: "Unconfirmed",
                detail: "\(provider.name) didn't accept the saved session. Click Refresh to check it again."
            )
        case .offline:
            Message(title: "Offline", detail: "Couldn't connect to \(provider.name). Click Refresh to try again.")
        case .timedOut:
            Message(title: "Timed out", detail: "\(provider.name) didn't respond in time. Click Refresh to try again.")
        case .serverError(let status):
            Message(title: "Server error", detail: "\(provider.name) responded with an error (\(status)). Click Refresh to try again.")
        case .rateLimited(let until):
            if let until {
                Message(
                    title: "Too many queries",
                    detail: "\(provider.name) asked to wait. It will be checked again from \(Format.current.dayAndTime(until, now: now))."
                )
            } else {
                Message(title: "Too many queries", detail: "\(provider.name) asked to wait. It will be checked again shortly.")
            }
        case .incompatibleResponse, .responseTooLarge:
            Message(
                title: "Incompatible response",
                detail: "\(provider.name) responded in a format \(Format.appName) doesn't recognize. Its service may have changed."
            )
        case .cliNotFound:
            VStack(alignment: .leading, spacing: 10) {
                Message(
                    title: "Install \(provider.officialApp)",
                    detail: "\(Format.appName) reads your \(provider.name) usage limits through \(provider.officialApp). Install it and click Refresh."
                )
                HStack(spacing: 8) {
                    Button("Install", action: install)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button("Turn off", action: turnOff)
                        .controlSize(.small)
                }
            }
        case .cliFailed:
            Message(
                title: "Couldn't read \(provider.officialApp)",
                detail: "\(provider.officialApp) didn't report the usage limits. Check that it works in Terminal and click Refresh."
            )
        case .incompatibleResetFormat:
            Message(
                title: "Incompatible Cursor reset",
                detail: "Cursor sent the reset date in a format \(Format.appName) doesn't recognize. Click Refresh; if it continues, the integration needs an update."
            )
        }
    }
}

/// The provider's mark. Claude's keeps its own orange, as its owner draws it;
/// the others are tinted like the text beside them, so they hold their
/// contrast in light and dark. Decorative: the name next to it is the label.
struct ProviderLogo: View {
    let provider: Provider
    var size: CGFloat = 14

    var body: some View {
        Image(provider.logo)
            .resizable()
            .scaledToFit()
            // A square box, so the names line up whatever the mark's shape.
            .frame(width: size, height: size)
            // Sits on the text's descender line, centered on its lowercase.
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2.5 }
            .accessibilityHidden(true)
    }
}

extension Provider {
    var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        }
    }

    var logo: ImageResource {
        switch self {
        case .claude: .providerLogoClaude
        case .codex: .providerLogoCodex
        case .cursor: .providerLogoCursor
        case .antigravity: .providerLogoAntigravity
        }
    }

    /// Uzzy asks the provider's official CLI for the usage limits, rather
    /// than reusing its session.
    var asksItsCLI: Bool {
        self != .cursor
    }

    /// The app whose session the card reuses, or the official CLI Uzzy asks
    /// for the usage limits.
    var officialApp: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex CLI"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity CLI"
        }
    }
}
