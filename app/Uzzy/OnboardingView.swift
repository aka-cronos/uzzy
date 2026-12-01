import AppKit
import Observation
import SwiftUI
import UzzyCore

/// The two steps of the onboarding flow.
enum OnboardingStep: Int, CaseIterable {
    case pickTools = 0
    case connectProviders = 1
}

/// Holds the live state for the onboarding window across Step 1 and Step 2.
@MainActor
@Observable
final class OnboardingModel {
    var step: OnboardingStep = .pickTools
    var selectedProviders: Set<Provider> = []
    var detectedProviders: Set<Provider> = []
    var isDetecting = false
    /// Set once Skip or Done starts completing, so no further interaction can
    /// race with an in-flight detection task.
    private(set) var isFinishing = false
    /// Providers currently launching their sign-in flow, to prevent double-clicks.
    var signingInProviders: Set<Provider> = []
    /// Per-provider single-line inline feedback shown underneath that row.
    var rowFeedback: [Provider: String] = [:]

    let core: UsageCore
    let actions: ProviderActionHandler
    private let defaults: UserDefaults
    private let applyEnabledProviders: @MainActor (Set<Provider>) -> Void
    private let onComplete: @MainActor (_ alreadyClosing: Bool) -> Void

    private var hadSavedPreferences = false
    private var savedEnabledSnapshot: Set<Provider> = []
    private var userModifiedSelection = false
    private var detectionRunID = UUID()
    private var detectionTask: Task<Set<Provider>, Never>?
    private var skipTask: Task<Void, Never>?

    init(
        core: UsageCore,
        actions: ProviderActionHandler,
        defaults: UserDefaults = .standard,
        applyEnabledProviders: @escaping @MainActor (Set<Provider>) -> Void,
        onComplete: @escaping @MainActor (_ alreadyClosing: Bool) -> Void
    ) {
        self.core = core
        self.actions = actions
        self.defaults = defaults
        self.applyEnabledProviders = applyEnabledProviders
        self.onComplete = onComplete
    }

    /// Resets the flow to Step 1 and scans this Mac for installed providers.
    func start() {
        detectionTask?.cancel()
        skipTask?.cancel()
        skipTask = nil
        step = .pickTools
        rowFeedback = [:]
        signingInProviders = []
        userModifiedSelection = false
        isFinishing = false
        hadSavedPreferences = ProviderPreferences.hasSavedPreferences(in: defaults)
        savedEnabledSnapshot = ProviderPreferences.enabledProviders(in: defaults)
        selectedProviders = hadSavedPreferences ? savedEnabledSnapshot : []
        isDetecting = true
        let runID = UUID()
        detectionRunID = runID
        detectionTask = Task {
            actions.locator.invalidateCache()
            var detected = await ProviderSetup.detectedProviders(locator: actions.locator)
            if actions.isCursorInstalled() {
                detected.insert(.cursor)
            }
            guard !Task.isCancelled, detectionRunID == runID else { return detected }
            detectedProviders = detected
            if !userModifiedSelection {
                selectedProviders = OnboardingSelection.initialSelection(
                    hasSavedPreferences: hadSavedPreferences,
                    savedEnabled: savedEnabledSnapshot,
                    detected: detected
                )
            }
            isDetecting = false
            detectionTask = nil
            return detected
        }
    }

    func toggle(_ provider: Provider) {
        guard !isFinishing else { return }
        userModifiedSelection = true
        if selectedProviders.contains(provider) {
            selectedProviders.remove(provider)
        } else {
            selectedProviders.insert(provider)
        }
    }

    /// Saves the Step 1 selection (turning unselected providers off), moves to
    /// Step 2, and kicks off live verification for the selected providers.
    func continueToStep2() {
        guard !isFinishing, !selectedProviders.isEmpty else { return }
        detectionTask?.cancel()
        detectionTask = nil
        isDetecting = false
        if actions.isCursorInstalled() {
            detectedProviders.insert(.cursor)
        } else {
            detectedProviders.remove(.cursor)
        }
        hadSavedPreferences = true
        savedEnabledSnapshot = selectedProviders
        rowFeedback = [:]
        persistSelection(selectedProviders)
        step = .connectProviders
        core.refresh(selectedProviders)
    }

    func backToStep1() {
        guard !isFinishing else { return }
        step = .pickTools
    }

    /// Re-checks only the selected providers that are not yet Ready,
    /// invalidating the CLI locator cache once via `core.refresh(_:)`.
    func recheckPendingProviders() {
        guard !isFinishing, step == .connectProviders else { return }
        if actions.isCursorInstalled() {
            detectedProviders.insert(.cursor)
        } else {
            detectedProviders.remove(.cursor)
        }
        let pending = pendingSelectedProviders()
        guard !pending.isEmpty else { return }
        core.refresh(pending)
    }

    /// Called when the onboarding window regains focus (key status).
    func windowBecameKey() {
        guard !isFinishing, step == .connectProviders else { return }
        recheckPendingProviders()
    }

    /// Step 1 Skip or Step 1 window close.
    func skipFromStep1(alreadyClosing: Bool = false) {
        guard !isFinishing else { return }
        isFinishing = true
        if !hadSavedPreferences, let task = detectionTask {
            let runID = detectionRunID
            skipTask = Task {
                let detected = await task.value
                guard !Task.isCancelled, detectionRunID == runID else { return }
                let finalSelection = OnboardingSelection.skipSelection(
                    hasSavedPreferences: false,
                    savedEnabled: savedEnabledSnapshot,
                    detected: detected
                )
                persistSelection(finalSelection)
                OnboardingPreferences.markCompleted(in: defaults)
                skipTask = nil
                onComplete(alreadyClosing)
            }
            return
        }
        let finalSelection = OnboardingSelection.skipSelection(
            hasSavedPreferences: hadSavedPreferences,
            savedEnabled: savedEnabledSnapshot,
            detected: detectedProviders
        )
        persistSelection(finalSelection)
        OnboardingPreferences.markCompleted(in: defaults)
        onComplete(alreadyClosing)
    }

    /// Step 2 Done or Step 2 window close.
    func finishFromStep2(alreadyClosing: Bool = false) {
        guard !isFinishing else { return }
        isFinishing = true
        persistSelection(selectedProviders)
        OnboardingPreferences.markCompleted(in: defaults)
        onComplete(alreadyClosing)
    }

    /// Called if the user closes the window via the traffic light or ⌘W.
    func handleWindowDismissed() {
        guard !isFinishing else { return }
        switch step {
        case .pickTools:
            skipFromStep1(alreadyClosing: true)
        case .connectProviders:
            finishFromStep2(alreadyClosing: true)
        }
    }

    /// Ordered list of selected providers for Step 2, following the user's
    /// configured provider order.
    var orderedSelectedProviders: [Provider] {
        core.order.filter { selectedProviders.contains($0) }
    }

    /// Live status of a provider row in Step 2, derived from `UsageCore`.
    func rowState(for provider: Provider) -> OnboardingRowState {
        let content = core.state.cards.first(where: { $0.provider == provider })?.content
        return OnboardingRowState.resolve(
            for: provider,
            content: content,
            isQuerying: core.isQuerying(provider),
            isCursorInstalled: detectedProviders.contains(.cursor)
        )
    }

    /// Inline feedback for a row, automatically cleared once Ready.
    func feedback(for provider: Provider) -> String? {
        guard rowState(for: provider) != .ready else { return nil }
        return rowFeedback[provider]
    }

    /// Performs the primary setup action for a pending row and sets that row's
    /// single-line inline feedback.
    func performRowAction(for provider: Provider) {
        guard !isFinishing else { return }
        switch rowState(for: provider) {
        case .needsInstall:
            actions.install(provider)
            rowFeedback[provider] = String(localized: "Opened the official download page in your browser.")
        case .needsSignIn:
            guard !signingInProviders.contains(provider) else { return }
            signingInProviders.insert(provider)
            Task {
                defer { signingInProviders.remove(provider) }
                let outcome = await actions.signIn(provider)
                switch outcome {
                case .openedTerminal:
                    rowFeedback[provider] = String(localized: "Opened Terminal to sign in to \(provider.officialApp).")
                case .openedCursor:
                    rowFeedback[provider] = String(localized: "Opened Cursor. Sign in there, then come back here.")
                case .openedInstallPage:
                    rowFeedback[provider] = String(localized: "Opened the official download page in your browser.")
                case .failed:
                    rowFeedback[provider] = String(localized: "Couldn't open \(provider.officialApp). Open it manually to sign in.")
                }
            }
        case .needsCursorAccess:
            rowFeedback[provider] = nil
            core.allowCursorAccess()
        case .failedToCheck:
            rowFeedback[provider] = nil
            core.refresh([provider])
        case .checking, .ready:
            break
        }
    }

    private func pendingSelectedProviders() -> Set<Provider> {
        Set(selectedProviders.filter { rowState(for: $0) != .ready })
    }

    private func persistSelection(_ selection: Set<Provider>) {
        ProviderPreferences.saveEnabledProviders(selection, in: defaults)
        applyEnabledProviders(selection)
    }
}

/// The native onboarding window's SwiftUI content.
struct OnboardingView: View {
    static let width: CGFloat = 480

    let model: OnboardingModel
    let heightChanged: @MainActor (OnboardingStep, CGFloat) -> Void

    /// All four providers in a fixed symmetrical 2x2 order for Step 1.
    private static let gridRows: [[Provider]] = [
        [.claude, .codex],
        [.cursor, .antigravity],
    ]

    var body: some View {
        VStack(spacing: 0) {
            stepDots
                .padding(.top, 14)
                .padding(.bottom, 16)

            heroHeader
                .padding(.horizontal, 28)
                .padding(.bottom, 22)

            switch model.step {
            case .pickTools:
                step1Content
            case .connectProviders:
                step2Content
            }
        }
        .padding(.bottom, 24)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: StepHeight.self) { [step = model.step] in
            StepHeight(step: step, height: $0.size.height)
        } action: { size in
            heightChanged(size.step, size.height)
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Subtle 2-step indicator dots aligned in the transparent titlebar area.
    private var stepDots: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingStep.allCases, id: \.self) { step in
                Circle()
                    .fill(step == model.step ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 6, height: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Step \(model.step.rawValue + 1) of \(OnboardingStep.allCases.count)"))
    }

    private var heroHeader: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)

            switch model.step {
            case .pickTools:
                Text("Pick your AI tools")
                    .font(.title2.weight(.semibold))
                Text("\(Format.appName) reads your usage limits through each provider's official tool on this Mac. Choose the ones you use.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            case .connectProviders:
                Text("Connect your providers")
                    .font(.title2.weight(.semibold))
                Text("Install or sign in to each tool below. \(Format.appName) checks again automatically when you return to this window.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Step 1: Pick your AI tools

    private var step1Content: some View {
        VStack(spacing: 16) {
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                ForEach(Self.gridRows.indices, id: \.self) { rowIndex in
                    GridRow {
                        ForEach(Self.gridRows[rowIndex], id: \.self) { provider in
                            ProviderCardButton(
                                provider: provider,
                                isSelected: model.selectedProviders.contains(provider),
                                isDetected: model.detectedProviders.contains(provider),
                                isDetecting: model.isDetecting
                            ) {
                                model.toggle(provider)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 28)

            VStack(spacing: 10) {
                Button(action: model.continueToStep2) {
                    Text("Continue")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.selectedProviders.isEmpty || model.isFinishing)
                .keyboardShortcut(.defaultAction)

                Text("You can change this anytime in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("Skip") { model.skipFromStep1() }
                    .buttonStyle(.plain)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .disabled(model.isFinishing)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 28)
            .padding(.top, 4)
        }
    }

    // MARK: - Step 2: Connect your providers

    private var step2Content: some View {
        VStack(spacing: 20) {
            VStack(spacing: 0) {
                ForEach(model.orderedSelectedProviders, id: \.self) { provider in
                    ProviderSetupRow(
                        provider: provider,
                        state: model.rowState(for: provider),
                        isBusy: model.signingInProviders.contains(provider),
                        feedback: model.feedback(for: provider)
                    ) {
                        model.performRowAction(for: provider)
                    }
                    if provider != model.orderedSelectedProviders.last {
                        Divider()
                            .padding(.leading, 14)
                    }
                }
            }
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .padding(.horizontal, 28)

            HStack(spacing: 10) {
                Button("Back", action: model.backToStep1)
                    .controlSize(.regular)

                Spacer()

                Button(action: model.recheckPendingProviders) {
                    Text("Check again")
                        .frame(minWidth: 112)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Button { model.finishFromStep2() } label: {
                    Text("Done")
                        .frame(minWidth: 112)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 28)
        }
    }
}

/// Symmetrical selectable card in Step 1's 2x2 grid.
private struct ProviderCardButton: View {
    let provider: Provider
    let isSelected: Bool
    let isDetected: Bool
    let isDetecting: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center) {
                    ProviderLogo(provider: provider, size: 22)
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                    } else {
                        Color.clear
                            .frame(width: 16, height: 16)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text(provider.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    StatusPill(isDetected: isDetected, isDetecting: isDetecting)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 98, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.09) : Color(nsColor: .controlBackgroundColor).opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct StatusPill: View {
    let isDetected: Bool
    let isDetecting: Bool

    var body: some View {
        if isDetecting {
            Text("Checking…")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.12), in: Capsule())
        } else if isDetected {
            Text("Detected")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.green)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.green.opacity(0.14), in: Capsule())
        } else {
            Text("Not installed")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.12), in: Capsule())
        }
    }
}

/// One provider row in Step 2's grouped list, with a uniform compact trailing
/// action button and optional full-width single-line inline feedback underneath.
private struct ProviderSetupRow: View {
    /// Shared compact width for all row action buttons so Install, Sign in,
    /// and Allow Access match in both English and Spanish.
    private static let actionButtonWidth: CGFloat = 110

    let provider: Provider
    let state: OnboardingRowState
    let isBusy: Bool
    let feedback: String?
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ProviderLogo(provider: provider, size: 18)
                Text(provider.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 12)
                trailingControl
            }
            if let feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var trailingControl: some View {
        switch state {
        case .ready:
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("Ready")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.green)
            }
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .needsInstall:
            rowButton(title: "Install")
        case .needsSignIn:
            rowButton(title: "Sign in")
        case .needsCursorAccess:
            rowButton(title: "Allow Access")
        case .failedToCheck:
            rowButton(title: "Try again")
        }
    }

    private func rowButton(title: LocalizedStringKey) -> some View {
        Button(action: action) {
            Text(title)
                .lineLimit(1)
                .frame(width: Self.actionButtonWidth)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(isBusy)
    }
}

nonisolated private struct StepHeight: Equatable, Sendable {
    let step: OnboardingStep
    let height: CGFloat
}
