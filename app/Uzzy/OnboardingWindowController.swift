import AppKit
import SwiftUI

/// Dedicated native window for the two-step onboarding guide. Uses a
/// transparent titlebar with traffic lights and stays open side-by-side while
/// the user switches to a browser, Terminal, or Keychain.
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let model: OnboardingModel
    private var sizedStep: OnboardingStep

    init(model: OnboardingModel) {
        self.model = model
        self.sizedStep = model.step

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: OnboardingView.width, height: 480),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = Format.appName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let relay = OnboardingHeightRelay()
        let hostingView = NSHostingView(rootView: OnboardingView(model: model) { step, height in
            relay.report(step: step, height: height)
        })
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = false

        let background = FlippedVisualEffectView()
        background.material = .windowBackground
        background.blendingMode = .behindWindow
        background.state = .followsWindowActiveState
        background.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: background.topAnchor),
            hostingView.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            hostingView.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        window.contentView = background

        window.setContentSize(NSSize(width: OnboardingView.width, height: max(hostingView.fittingSize.height, 420)))
        relay.action = { [weak self] step, height in self?.fit(height: height, for: step) }
        if let latest = relay.latest {
            fit(height: latest.height, for: latest.step)
        }
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Presents the onboarding window. If it is already visible, brings it to
    /// the front without resetting the user's current step or feedback.
    func present() {
        NSApp.activate(ignoringOtherApps: true)
        if window?.isVisible == true {
            window?.makeKeyAndOrderFront(nil)
            return
        }
        model.start()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    private func fit(height: CGFloat, for step: OnboardingStep) {
        defer { sizedStep = step }
        guard let window, height > 0 else { return }
        let size = NSSize(width: OnboardingView.width, height: height)
        let current = window.frame
        guard abs(current.height - size.height) >= 0.5 || abs(current.width - size.width) >= 0.5 else { return }
        let frame = NSRect(x: current.minX, y: current.maxY - size.height, width: size.width, height: size.height)
        let animate = step != sizedStep
            && window.isVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.allowsImplicitAnimation = true
                window.animator().setFrame(frame, display: true)
            }
        } else {
            window.setFrame(frame, display: true, animate: false)
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        model.windowBecameKey()
    }

    func windowWillClose(_ notification: Notification) {
        model.handleWindowDismissed()
    }
}

@MainActor
private final class OnboardingHeightRelay {
    var latest: (step: OnboardingStep, height: CGFloat)?
    var action: ((OnboardingStep, CGFloat) -> Void)?

    func report(step: OnboardingStep, height: CGFloat) {
        latest = (step, height)
        action?(step, height)
    }
}

/// Top-left origin visual effect container so resizing the window from its
/// bottom edge keeps SwiftUI content anchored cleanly beneath the transparent
/// titlebar.
private final class FlippedVisualEffectView: NSVisualEffectView {
    override var isFlipped: Bool { true }
}
