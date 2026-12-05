import Foundation

enum AppPreferences {
    /// Copy only the chosen scope. Setup acknowledgement belongs to the current
    /// signing identity and must never stand in for the new app's permission.
    static func migrateSearchScope(defaults: UserDefaults = .standard,
                                   legacyDomain: String = "local.everything-mac.app") {
        let key = "searchScopeV2"
        guard defaults.object(forKey: key) == nil,
              let root = defaults.persistentDomain(forName: legacyDomain)?[key] as? String,
              root.hasPrefix("/"), !root.contains("\0") else { return }
        defaults.set(root, forKey: key)
    }
}
