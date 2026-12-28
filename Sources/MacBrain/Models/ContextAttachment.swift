import Foundation

enum ContextAttachmentKind: String, CaseIterable, Identifiable, Sendable, Equatable {
    case selectedText
    case clipboard
    case activeWindow
    case repository

    var id: String { rawValue }
    var title: String {
        switch self {
        case .selectedText: "Selected text"
        case .clipboard: "Clipboard"
        case .activeWindow: "Active app"
        case .repository: "Repository"
        }
    }

    var expiresAfterRequest: Bool { self == .selectedText || self == .clipboard }
}

struct ContextAttachment: Identifiable, Sendable, Equatable {
    static let maximumCharacters = 2_000
    let kind: ContextAttachmentKind
    let value: String
    var id: ContextAttachmentKind { kind }

    var preview: String { String(value.prefix(Self.maximumCharacters)) }
    var promptLine: String { "\(kind.title): \(preview)" }
}
