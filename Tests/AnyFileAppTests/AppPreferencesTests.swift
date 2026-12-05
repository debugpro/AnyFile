import XCTest
import Foundation
@testable import AnyFileApp

final class AppPreferencesTests: XCTestCase {
    private func fixture(_ body: (UserDefaults, String) throws -> Void) rethrows {
        let current = "local.anyfile.test." + UUID().uuidString
        let legacy = current + ".legacy"
        let defaults = UserDefaults(suiteName: current)!
        defer {
            defaults.removePersistentDomain(forName: current)
            defaults.removePersistentDomain(forName: legacy)
        }
        try body(defaults, legacy)
    }

    func testSearchScopeSurvivesTheBundleIdentityChange() {
        fixture { defaults, legacy in
            defaults.setPersistentDomain(["searchScopeV2": "/Users/test/文件"], forName: legacy)
            AppPreferences.migrateSearchScope(defaults: defaults, legacyDomain: legacy)
            XCTAssertEqual(defaults.string(forKey: "searchScopeV2"), "/Users/test/文件")
        }
    }

    func testCurrentChoiceWinsAndRepeatedMigrationDoesNotResetIt() {
        fixture { defaults, legacy in
            defaults.setPersistentDomain(["searchScopeV2": "/old"], forName: legacy)
            defaults.set("/new", forKey: "searchScopeV2")
            for _ in 0..<2 { AppPreferences.migrateSearchScope(defaults: defaults, legacyDomain: legacy) }
            XCTAssertEqual(defaults.string(forKey: "searchScopeV2"), "/new")
        }
    }

    func testSetupAcknowledgementAndOtherLegacyKeysAreNotImported() {
        fixture { defaults, legacy in
            defaults.setPersistentDomain(["searchScopeV2": "/", "wholeDiskSetupAcknowledgement.v1": "old-identity",
                                          "unrelated": true], forName: legacy)
            AppPreferences.migrateSearchScope(defaults: defaults, legacyDomain: legacy)
            XCTAssertEqual(defaults.string(forKey: "searchScopeV2"), "/")
            XCTAssertNil(defaults.object(forKey: "wholeDiskSetupAcknowledgement.v1"))
            XCTAssertNil(defaults.object(forKey: "unrelated"))
        }
    }

    func testMissingOrMalformedLegacyScopeDoesNotReplaceTheDefault() {
        fixture { defaults, legacy in
            for domain: [String: Any] in [[:], ["searchScopeV2": 42], ["searchScopeV2": "relative"],
                                         ["searchScopeV2": "/bad\0path"]] {
                defaults.setPersistentDomain(domain, forName: legacy)
                AppPreferences.migrateSearchScope(defaults: defaults, legacyDomain: legacy)
                XCTAssertNil(defaults.object(forKey: "searchScopeV2"))
            }
        }
    }
}
