import AppKit
import Foundation
import UzzyCore

/// The outcome of triggering a provider's sign-in action, used for per-row
/// inline feedback in onboarding.
enum SignInOutcome: Sendable, Equatable {
    case openedTerminal
    case openedCursor
    case openedInstallPage
    case failed
}

/// Runs ToS-compliant install and sign-in actions for providers.
/// Install always opens the official installation page in the default browser.
/// CLI sign-in creates a temporary self-cleaning `.command` script and opens
/// it in Terminal via `NSWorkspace` (no AppleScript or Automation prompt).
@MainActor
struct ProviderActionHandler {
    private static let terminalBundleID = "com.apple.Terminal"
    private static let cursorBundleID = "com.todesktop.230313mzl4w4u92"

    let locator: ExecutableLocator

    func install(_ provider: Provider) {
        NSWorkspace.shared.open(provider.installURL)
    }

    func isCursorInstalled() -> Bool {
        if ProviderSetup.isCursorInstalled() { return true }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.cursorBundleID) != nil
    }

    func signIn(_ provider: Provider) async -> SignInOutcome {
        if provider == .cursor {
            return await openCursorOrDownload()
        }
        guard let executableName = provider.cliExecutableName else { return .failed }

        var executable = await locator.locate(executableName)
        if executable == nil {
            locator.invalidateCache()
            executable = await locator.locate(executableName)
        }
        guard let executable else {
            install(provider)
            return .openedInstallPage
        }

        let searchPath = await locator.searchPath()
        guard let scriptURL = try? ProviderSetup.createSignInScriptFile(
            for: provider,
            executable: executable,
            searchPath: searchPath
        ) else {
            return .failed
        }

        if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.terminalBundleID) {
            do {
                _ = try await NSWorkspace.shared.open(
                    [scriptURL],
                    withApplicationAt: terminalURL,
                    configuration: NSWorkspace.OpenConfiguration()
                )
                return .openedTerminal
            } catch {
                // Fall back to default `.command` handler below.
            }
        }
        if NSWorkspace.shared.open(scriptURL) {
            return .openedTerminal
        }
        try? FileManager.default.removeItem(at: scriptURL)
        return .failed
    }

    private func openCursorOrDownload() async -> SignInOutcome {
        let appURL = ProviderSetup.cursorAppURL()
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.cursorBundleID)
        guard let appURL else {
            install(.cursor)
            return .openedInstallPage
        }
        do {
            _ = try await NSWorkspace.shared.openApplication(
                at: appURL,
                configuration: NSWorkspace.OpenConfiguration()
            )
            return .openedCursor
        } catch {
            return .failed
        }
    }
}
