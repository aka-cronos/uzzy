import AppKit
import SwiftUI
import UzzyCore

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, AppCommands {
    private var statusItem: NSStatusItem?
    /// Released on quit so AppKit does not `-close` the popover window.
    private var popover: NSPopover?
    private var eventMonitors: [Any] = []
    private let panelBounds = PanelBounds()
    /// Shared by Cursor's session reader and the core, which withdraws it
    /// when Cursor is turned off.
    private static let cursorAccess = DefaultsAccessConsent(key: "cursorKeychainAccess")
    /// Finds the official CLIs some providers are asked through.
    private static let cliLocator = ExecutableLocator()
    /// Queries over the web, or through a provider's official CLI.
    private static let transport = ProviderTransport(
        web: URLSessionTransport(),
        cli: CLITransport(locator: AppDelegate.cliLocator)
    )
    private let realCore = UsageCore(
        claudeSessionReader: CLISessionReader(executableName: "claude", locator: AppDelegate.cliLocator),
        codexSessionReader: CLISessionReader(executableName: "codex", locator: AppDelegate.cliLocator),
        cursorSessionReader: CursorSessionReader(consent: AppDelegate.cursorAccess),
        antigravitySessionReader: CLISessionReader(executableName: "agy", locator: AppDelegate.cliLocator),
        cursorAccess: AppDelegate.cursorAccess,
        cliLocator: AppDelegate.cliLocator,
        transport: AppDelegate.transport,
        clock: SystemClock(),
        initialMagnitude: QuotaMagnitude(
            rawValue: UserDefaults.standard.string(forKey: "displayMagnitude") ?? ""
        ) ?? .used,
        initialEnabledProviders: ProviderPreferences.enabledProviders(in: .standard),
        initialOrder: ProviderPreferences.order(in: .standard),
        initialBackgroundRefresh: NotificationPreferences.backgroundRefresh(in: .standard),
        initialAlerts: NotificationPreferences.alerts(in: .standard)
    )
    private let providerActions = ProviderActionHandler(locator: AppDelegate.cliLocator)
    /// Created at launch so a click on a notification reaches it, but it
    /// asks for permission only when an alert is turned on in Settings.
    private let notifier = Notifier()
    #if DEBUG
    /// A Debug build never asks GitHub. `-update <version>` offers that
    /// version instead, e.g. `-update 9.9.9`.
    private let updates = UpdateChecker(
        currentVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        transport: SingleAnswerTransport(
            UserDefaults.standard.string(forKey: "update").map { .latestRelease(tag: "v\($0)") } ?? .networkError
        ),
        clock: SystemClock(),
        isEnabled: UpdatePreferences.checksForUpdates(in: .standard)
    )
    #else
    private let updates = UpdateChecker(
        currentVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        transport: URLSessionTransport(),
        clock: SystemClock(),
        isEnabled: UpdatePreferences.checksForUpdates(in: .standard)
    )
    #endif
    /// Created on first use and kept after closing, so a reopened Settings
    /// shows the tab it was closed on.
    private var settingsWindow: SettingsWindowController?
    /// Created on first use for first-run onboarding and Settings -> Setup guide.
    private var onboardingWindow: OnboardingWindowController?
    #if DEBUG
    private lazy var scenarios = ScenarioSwitch(realCore: realCore)
    #endif

    /// The core the panel shows.
    private var core: UsageCore {
        #if DEBUG
        scenarios.core
        #else
        realCore
        #endif
    }

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make()
        let popover = NSPopover()
        self.popover = popover
        #if DEBUG
        let content = PanelHostingController(rootView: ScenarioPanel(
            scenarios: scenarios,
            updates: updates,
            bounds: panelBounds,
            openSettings: { [weak self] in
                self?.showSettings(nil)
            },
            openOnboarding: { [weak self] in
                self?.showOnboarding()
            },
            downloadUpdate: { [weak self] in
                self?.downloadUpdate()
            },
            installProvider: { [weak self] provider in
                self?.installProvider(provider)
            },
            signInProvider: { [weak self] provider in
                self?.signInProvider(provider)
            },
            turnOffProvider: { [weak self] provider in
                self?.turnOffProvider(provider)
            }
        ) { [weak self] scenario in
            guard let self else { return }
            Task { await self.scenarios.show(scenario, panelIsOpen: self.popover?.isShown == true) }
        })
        #else
        let content = PanelHostingController(rootView: PanelView(
            core: realCore,
            updates: updates,
            bounds: panelBounds,
            openSettings: { [weak self] in
                self?.showSettings(nil)
            },
            openOnboarding: { [weak self] in
                self?.showOnboarding()
            },
            downloadUpdate: { [weak self] in
                self?.downloadUpdate()
            },
            installProvider: { [weak self] provider in
                self?.installProvider(provider)
            },
            signInProvider: { [weak self] provider in
                self?.signInProvider(provider)
            },
            turnOffProvider: { [weak self] provider in
                self?.turnOffProvider(provider)
            }
        ))
        #endif
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        // The app closes the panel itself: `.transient` misses clicks in other
        // apps for an accessory app, and races with the icon's own toggle.
        popover.behavior = .applicationDefined
        popover.delegate = self
        // Unset, a popover stays on vibrantLight: light mode never picks up
        // Aqua's glass, and dark mode never applies.
        adoptSystemAppearance()
        DistributedNotificationCenter.default.addObserver(
            self,
            selector: #selector(systemAppearanceChanged),
            name: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemAppearanceChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // A template image from the asset catalog, so it follows the menu bar's
        // appearance and highlight like the system's own items.
        let icon = NSImage(resource: .menuBarIcon)
        icon.accessibilityDescription = Format.appName
        item.button?.image = icon
        #if DEBUG
        // Tells a Debug build apart from an installed Release copy in the menu bar.
        // The menu bar ignores `contentTintColor`, so the icon is drawn in color.
        let debugIcon = NSImage(size: icon.size, flipped: false) { rect in
            icon.draw(in: rect)
            NSColor.systemOrange.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        debugIcon.isTemplate = false
        debugIcon.accessibilityDescription = Format.appName
        item.button?.image = debugIcon
        #endif
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        statusItem = item

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil
        )
        // A display's resolution or scaling can change while the panel is open.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fitPanelToScreen),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        updates.start()

        // Only the real accounts fire alerts, never a debug scenario.
        realCore.alertFired = { [weak self] alert in self?.notify(alert) }
        notifier.openPanel = { [weak self] in
            guard let self, self.popover?.isShown != true else { return }
            openPanel()
        }

        var launchedWithScenario = false
        #if DEBUG
        // `-scenario <id>` opens the panel on that scenario, e.g. `-scenario stale`.
        // The icon waits for it, so the real accounts are never read.
        if let id = UserDefaults.standard.string(forKey: "scenario"),
           let scenario = Scenario.all.first(where: { $0.id == id }) {
            launchedWithScenario = true
            item.button?.isEnabled = false
            Task {
                await scenarios.show(scenario, panelIsOpen: false)
                item.button?.isEnabled = true
                await statusItemPlaced()
                if !popover.isShown {
                    openPanel()
                }
            }
        }
        #endif

        let forceOnboarding: Bool
        #if DEBUG
        forceOnboarding = UserDefaults.standard.bool(forKey: "onboarding")
        #else
        forceOnboarding = false
        #endif

        if !launchedWithScenario, forceOnboarding || !OnboardingPreferences.isCompleted(in: .standard) {
            showOnboarding()
        }
    }

    /// The menu bar places the icon over the first moments after launch. Until
    /// then its window is empty or off screen, and a popover shown from it
    /// never appears, or appears in a corner of the screen. Placed means on a
    /// screen and still for a tenth of a second. Gives up after two seconds.
    private func statusItemPlaced() async {
        var lastFrame: NSRect?
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            guard let window = statusItem?.button?.window else { return }
            let frame = window.frame
            if !frame.isEmpty, window.screen != nil, frame == lastFrame { return }
            lastFrame = frame
        }
    }

    /// The real accounts may refresh in the background while a debug
    /// scenario is shown, so both learn of the wake.
    @objc private func systemDidWake() {
        realCore.systemWoke()
        #if DEBUG
        if scenarios.core !== realCore {
            scenarios.core.systemWoke()
        }
        #endif
    }

    /// In the panel's magnitude and countdown, as Settings saves them.
    private func notify(_ alert: UsageAlert) {
        let defaults = UserDefaults.standard
        let magnitude = QuotaMagnitude(rawValue: defaults.string(forKey: "displayMagnitude") ?? "") ?? .used
        let countdown = CountdownStyle(rawValue: defaults.string(forKey: CountdownStyle.key) ?? "") ?? .simple
        let format = Format.current
        notifier.deliver(
            title: format.alertTitle(alert, provider: alert.provider.name, magnitude: magnitude),
            body: format.alertBody(alert, now: realCore.now(), countdown: countdown)
        )
    }

    /// The person may have changed Uzzy's notifications in System Settings.
    func applicationDidBecomeActive(_ notification: Notification) {
        notifier.refreshAuthorization()
    }

    @objc private func togglePanel() {
        if popover?.isShown == true {
            closePanel()
        } else {
            openPanel()
        }
    }

    private func openPanel() {
        guard let popover, let button = statusItem?.button else { return }
        fitPanelToScreen()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate()
        watchWhileOpen()
        core.panelOpened()
    }

    /// Keeps the panel within the screen whose menu bar holds the icon, which
    /// changes when the icon is clicked on another display.
    @objc private func fitPanelToScreen() {
        guard let screen = statusItem?.button?.window?.screen ?? NSScreen.main else { return }
        panelBounds.maxHeight = screen.visibleFrame.height - PanelLayout.screenMargin
    }

    /// Closes the panel like a macOS menu: on Escape or on a click in another app.
    /// ⌘Q, ⌘, and ⌘W come from the main menu, in the panel as in Settings.
    private func watchWhileOpen() {
        let escapeKeyCode: UInt16 = 53
        if let keyDown = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == escapeKeyCode else { return event }
            self?.closePanel()
            return nil
        }) {
            eventMonitors.append(keyDown)
        }
        // Clicks on the status item also arrive as global events; the icon
        // toggles the panel itself, so they are left to `togglePanel`.
        if let outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            guard let self, !isOnStatusItem(NSEvent.mouseLocation) else { return }
            closePanel()
        }) {
            eventMonitors.append(outsideClick)
        }
    }

    private func isOnStatusItem(_ screenPoint: NSPoint) -> Bool {
        guard let button = statusItem?.button, let window = button.window else { return false }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(screenPoint)
    }

    /// Closes instantly, like a menu. While a close animation runs the popover
    /// still reports `isShown`, so a quick click on the icon would be lost.
    /// `close()` is required: `performClose` ends up sending `-close` to the
    /// popover's window, which the app does not own.
    private func closePanel() {
        guard let popover, popover.isShown else { return }
        popover.animates = false
        popover.close()
        popover.animates = true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        releasePopover()
        return .terminateNow
    }

    /// `close()` hides the panel but leaves its window in `NSApp.windows`.
    /// Quitting then sends that window `-close`. `_NSPopoverWindow` overrides
    /// `close` only to log that the app does not own it. `NSWindow`'s own
    /// implementation unregisters the window, so the sweep never reaches it.
    private func releasePopover() {
        guard let popover else { return }
        popover.animates = false
        let window = popover.contentViewController?.view.window
        if popover.isShown {
            popover.close()
        }
        if let window {
            closeSkippingPopoverOverride(window)
        }
        popover.contentViewController = nil
        self.popover = nil
    }

    private func closeSkippingPopoverOverride(_ window: NSWindow) {
        let sel = #selector(NSWindow.close)
        guard let method = class_getInstanceMethod(NSWindow.self, sel) else { return }
        typealias CloseIMP = @convention(c) (NSWindow, Selector) -> Void
        let close = unsafeBitCast(method_getImplementation(method), to: CloseIMP.self)
        close(window, sel)
    }

    /// Brings the one Settings window forward, creating it the first time.
    /// Opened from the menu bar, the app is not active and macOS declines the
    /// cooperative `activate()`, so an open Settings window stays behind the
    /// frontmost app without focus; activation is forced instead. The panel
    /// closes only after Settings is key, so the app never lacks a key window.
    @objc func showSettings(_ sender: Any?) {
        core.panelClosed()
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController { navigation, heightChanged in
                SettingsView(
                    core: realCore,
                    notifier: notifier,
                    setProviderEnabled: { [weak self] provider, enabled in self?.setProviderEnabled(enabled, for: provider) },
                    setProviderOrder: { [weak self] order in self?.setProviderOrder(order) },
                    setUpdateChecks: { [weak self] enabled in self?.updates.setEnabled(enabled) },
                    openOnboarding: { [weak self] in self?.showOnboarding() },
                    navigation: navigation,
                    heightChanged: heightChanged
                )
            }
        } else {
            // A reopened window keeps its SwiftUI views, which may not
            // appear again, so the permission is read here too.
            notifier.refreshAuthorization()
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
        closePanel()
    }

    /// Opens the two-step onboarding window, creating it on first use.
    private func showOnboarding() {
        if onboardingWindow == nil {
            let model = OnboardingModel(
                core: realCore,
                actions: providerActions,
                defaults: .standard,
                applyEnabledProviders: { [weak self] enabled in
                    self?.applyEnabledProviders(enabled)
                },
                onComplete: { [weak self] alreadyClosing in
                    guard let self else { return }
                    if !alreadyClosing, self.onboardingWindow?.window?.isVisible == true {
                        self.onboardingWindow?.window?.close()
                    }
                    Task { @MainActor in
                        await self.statusItemPlaced()
                        if self.popover?.isShown != true {
                            self.openPanel()
                        }
                    }
                }
            )
            onboardingWindow = OnboardingWindowController(model: model)
        }
        onboardingWindow?.present()
        closePanel()
    }

    private func installProvider(_ provider: Provider) {
        providerActions.install(provider)
        closePanel()
    }

    private func signInProvider(_ provider: Provider) {
        closePanel()
        Task {
            let outcome = await providerActions.signIn(provider)
            if outcome == .failed {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Couldn't open \(provider.officialApp)")
                alert.informativeText = String(localized: "Open \(provider.officialApp) manually to sign in, then click Refresh.")
                alert.runModal()
            }
        }
    }

    private func turnOffProvider(_ provider: Provider) {
        ProviderPreferences.setEnabled(false, for: provider, in: .standard)
        setProviderEnabled(false, for: provider)
    }

    private func applyEnabledProviders(_ enabled: Set<Provider>) {
        for provider in Provider.allCases {
            setProviderEnabled(enabled.contains(provider), for: provider)
        }
    }

    /// Hands the latest `Uzzy.dmg` to the browser, which downloads it, and
    /// gets the panel out of its way.
    private func downloadUpdate() {
        NSWorkspace.shared.open(UpdateChecker.download)
        closePanel()
    }

    /// ⌘W closes the panel like Escape, or else the key window, such as
    /// Settings, through its own close button's action.
    @objc func closeWindow(_ sender: Any?) {
        if popover?.isShown == true {
            closePanel()
        } else {
            NSApp.keyWindow?.performClose(sender)
        }
    }

    private func setProviderEnabled(_ enabled: Bool, for provider: Provider) {
        realCore.setEnabled(enabled, for: provider)
        #if DEBUG
        if scenarios.core !== realCore {
            scenarios.core.setEnabled(enabled, for: provider)
        }
        #endif
    }

    private func setProviderOrder(_ order: [Provider]) {
        realCore.setOrder(order)
        #if DEBUG
        if scenarios.core !== realCore {
            scenarios.core.setOrder(order)
        }
        #endif
    }

    func popoverWillShow(_ notification: Notification) {
        adoptSystemAppearance()
    }

    func popoverDidClose(_ notification: Notification) {
        core.panelClosed()
        eventMonitors.forEach(NSEvent.removeMonitor)
        eventMonitors.removeAll()
    }

    /// Aqua or Dark Aqua, including their high-contrast variants. `vibrantLight`
    /// is the popover default and does not follow the system.
    private func adoptSystemAppearance() {
        let names: [NSAppearance.Name] = [
            .aqua,
            .darkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
        ]
        if let name = NSApp.effectiveAppearance.bestMatch(from: names) {
            popover?.appearance = NSAppearance(named: name)
        } else {
            popover?.appearance = NSApp.effectiveAppearance
        }
    }

    @objc private func systemAppearanceChanged() {
        adoptSystemAppearance()
    }
}

/// Hosts the panel without painting over the Liquid Glass the popover draws
/// behind it. The default hosting view is opaque, so light mode reads as a
/// flat gray slab and the desktop never shows through.
private final class PanelHostingController<Content: View>: NSHostingController<Content> {
    override func viewDidLoad() {
        super.viewDidLoad()
        // SwiftUI fills the hosting view. Clearing that fill is what lets the
        // popover's own glass show through; the layer is left alone so the
        // system highlight is not blown out.
        view.wantsLayer = true
        view.layer?.backgroundColor = .clear
    }
}
