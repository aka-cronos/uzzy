import Foundation

/// Persists whether the user has completed or dismissed the onboarding guide
/// for the current onboarding version. Once completed or dismissed, future
/// updates do not reopen it automatically unless `currentVersion` is bumped.
enum OnboardingPreferences {
    static let currentVersion = 1
    static let completedVersionKey = "onboardingCompletedVersion"

    static func isCompleted(in defaults: UserDefaults) -> Bool {
        defaults.integer(forKey: completedVersionKey) >= currentVersion
    }

    static func markCompleted(in defaults: UserDefaults) {
        defaults.set(currentVersion, forKey: completedVersionKey)
    }
}
