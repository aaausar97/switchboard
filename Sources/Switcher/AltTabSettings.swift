import Foundation

class AltTabSettings {
    static let shared = AltTabSettings()

    private static let defaultExclusions: Set<String> = [
        "Stickies", "Window Server", "SystemUIServer",
        "ControlCenter", "Spotlight", "loginwindow",
        "Notification Centre", "NotificationCenter", "Notification Center",
        "Widgets", "WidgetBoard", "widgetsimulator",
    ]
    private let key = "SwitchboardExcludedApps"

    // didSet writes to UserDefaults so exclusions survive relaunch.
    // Swift calls didSet for in-place Set mutations (insert/remove) too.
    var excludedAppNames: Set<String> {
        didSet { UserDefaults.standard.set(Array(excludedAppNames), forKey: key) }
    }

    private init() {
        if let saved = UserDefaults.standard.array(forKey: key) as? [String] {
            excludedAppNames = Set(saved)
        } else {
            excludedAppNames = Self.defaultExclusions
        }
    }
}
