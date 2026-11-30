import Foundation
import LxPilotCore

// MARK: - Language of the interface

extension AppState {
    /// What macOS reads at launch to pick the language of the parts it draws itself: file panels,
    /// the menus of text fields. It is also what System Settings → Language & Region → Apps edits,
    /// so the choice made here and the one made there are the same choice.
    private static let systemKey = "AppleLanguages"

    /// The chosen language, otherwise the first of the user's languages that the app speaks.
    static func resolveLanguage(_ choice: AppLanguage?) -> AppLanguage {
        #if DEBUG
        // Page snapshots in every language without touching the settings.
        if let forced = ProcessInfo.processInfo.environment["LXPILOT_LANG"].flatMap(AppLanguage.init(rawValue:)) { return forced }
        #endif
        return choice ?? AppLanguage.preferred(from: Locale.preferredLanguages)
    }

    /// nil follows the system.
    func setLanguage(_ choice: AppLanguage?) {
        guard choice != settings.language else { return }
        settings.language = choice
        if let choice {
            UserDefaults.standard.set([choice.rawValue], forKey: AppState.systemKey)
        } else {
            UserDefaults.standard.removeObject(forKey: AppState.systemKey)
        }
        applyLanguage()
    }

    /// Strings are looked up when a view is built, so a change takes a rebuild: the window is
    /// keyed by `language`, the menu and the popover are built on every opening, and the rest is
    /// dropped here.
    func applyLanguage() {
        let resolved = AppState.resolveLanguage(settings.language)
        L10n.language = resolved
        guard resolved != language else { return }
        language = resolved
        AboutWindow.languageChanged()
    }
}
