import Foundation

/// The switches the live tests and the real-data eval read are named
/// `MACBRAIN_*`. Before the product was renamed they were `NOTCHBRAIN_*`, so a
/// variable with the old prefix still works whenever its `MACBRAIN_*` twin is
/// not set. The new name always wins when both are present.
enum MacBrainEnvironment {
    static let prefix = "MACBRAIN_"
    static let legacyPrefix = "NOTCHBRAIN_"

    /// The process environment with each legacy variable also available
    /// under its new name.
    static var current: [String: String] {
        resolved(ProcessInfo.processInfo.environment)
    }

    /// `environment` with each `NOTCHBRAIN_*` value copied to its `MACBRAIN_*`
    /// name when that name is not already set.
    static func resolved(_ environment: [String: String]) -> [String: String] {
        var result = environment
        for (key, value) in environment where key.hasPrefix(legacyPrefix) {
            let name = prefix + key.dropFirst(legacyPrefix.count)
            if result[name] == nil {
                result[name] = value
            }
        }
        return result
    }
}
