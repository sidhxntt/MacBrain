import Foundation

/// How access to a source is allowed in System Settings, step by step.
struct AccessSteps: Equatable, Sendable {
    let title: String
    let steps: [String]
    /// macOS often applies the change only to an app started after it.
    let mayNeedRelaunch: Bool

    /// `appName` is the name macOS lists the app under.
    init(kind: SourceConnectorKind, appName: String) {
        title = "Let MacBrain read \(kind.shortName)"
        mayNeedRelaunch = kind.needsFullDiskAccess
        let find = "Find \(appName) in the list and switch it on."
        steps = switch kind {
        case .appleMail, .messages, .browserProfile, .books:
            [
                "Open System Settings. It shows “Full Disk Access”.",
                "Drag the MacBrain icon below into the list, or find \(appName) there, and switch it on.",
                "macOS offers to quit and reopen MacBrain. Choose “Quit & Reopen”.",
            ]
        case .calendar:
            ["Open System Settings. It shows “Calendars”.", "Find \(appName) in the list and choose “Full Access”."]
        case .photos:
            ["Open System Settings. It shows “Photos”.", "Find \(appName) in the list and choose “Full Access”."]
        case .reminders:
            ["Open System Settings. It shows “Reminders”.", find]
        case .contacts:
            ["Open System Settings. It shows “Contacts”.", find]
        case .appleNotes:
            ["Open System Settings. It shows “Automation”.", "Find \(appName) in the list and switch on “Notes” below it."]
        case .folder, .gitRepository:
            ["Open System Settings. It shows “Files & Folders”.", "Find \(appName) in the list and switch on the folder below it."]
        }
    }
}
