import Foundation
import Security

/// Records the person's setup acknowledgement, NOT macOS authorization status.
/// No protected files are opened to probe permission and no TCC settings change.
final class DiskAccessSetup {
    private static let preference = "wholeDiskSetupAcknowledgement.v1"
    private let identity: String?
    private let read: () -> String?
    private let write: (String) -> Void
    private let needsAccess: (String) -> Bool
    private var confirmedThisSession = false

    init(codeIdentity: String? = DiskAccessSetup.currentCodeIdentity(),
         read: @escaping () -> String? = { UserDefaults.standard.string(forKey: DiskAccessSetup.preference) },
         write: @escaping (String) -> Void = { UserDefaults.standard.set($0, forKey: DiskAccessSetup.preference) },
         needsAccess: @escaping (String) -> Bool = { $0 == "/" }) {
        identity = codeIdentity; self.read = read; self.write = write; self.needsAccess = needsAccess
    }

    func requiresSetup(for root: String) -> Bool {
        guard needsAccess(root), !confirmedThisSession else { return false }
        guard let identity else { return true }
        return read() != identity
    }

    func acknowledge() {
        confirmedThisSession = true
        if let identity { write(identity) }
    }

    /// A stable signing requirement survives normal signed updates. Ad hoc
    /// requirements include the cdhash, so a new build gets a new setup reminder.
    static func currentCodeIdentity() -> String? {
        var code: SecCode?, staticCode: SecStaticCode?, requirement: SecRequirement?, text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        return text as String
    }
}
