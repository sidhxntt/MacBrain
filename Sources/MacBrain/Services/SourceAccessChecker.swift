import Contacts
import EventKit
import Foundation
import Photos

/// Asks macOS, without prompting, whether a connected source may still be
/// read. Used when a question is asked, so a permission revoked since the
/// last sync stops the source's use at once.
protocol SourceAccessChecking: Sendable {
    /// True only when macOS says access is refused. A missing file, an
    /// unmounted volume or any doubt is false: the sync judges those.
    func isAccessRefused(for record: ConnectorRecord) -> Bool
}

struct UncheckedSourceAccess: SourceAccessChecking {
    func isAccessRefused(for record: ConnectorRecord) -> Bool { false }
}

/// Reads authorization states and tries the protected folder of each
/// file-backed source. Apple Notes is left to its sync: asking about
/// Automation access sends an Apple event, which can block.
struct SystemSourceAccessChecker: SourceAccessChecking {
    var homeDirectory = FileManager.default.homeDirectoryForCurrentUser

    func isAccessRefused(for record: ConnectorRecord) -> Bool {
        switch record.kind {
        case .calendar:
            let status = EKEventStore.authorizationStatus(for: .event)
            return status == .denied || status == .restricted || status == .writeOnly
        case .reminders:
            let status = EKEventStore.authorizationStatus(for: .reminder)
            return status == .denied || status == .restricted
        case .contacts:
            let status = CNContactStore.authorizationStatus(for: .contacts)
            return status == .denied || status == .restricted
        case .photos:
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            return status == .denied || status == .restricted
        case .messages:
            return Self.isRefused(path: homeDirectory.appending(path: "Library/Messages").path)
        case .appleMail:
            return Self.isRefused(path: homeDirectory.appending(path: "Library/Mail").path)
        case .folder, .gitRepository, .browserProfile:
            guard let access = try? SecurityScopedLocalAccess(configuration: record.configuration) else { return false }
            defer { access.stop() }
            return Self.isRefused(path: access.url.path)
        default:
            return false
        }
    }

    /// Whether opening the file or folder is refused, as opposed to failing.
    static func isRefused(path: String) -> Bool {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if descriptor >= 0 {
            close(descriptor)
            return false
        }
        return errno == EPERM || errno == EACCES
    }
}
