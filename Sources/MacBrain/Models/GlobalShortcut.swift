import AppKit
import Carbon.HIToolbox

/// A key combination that opens MacBrain from any app.
struct GlobalShortcut: Codable, Equatable, Sendable {
    let keyCode: UInt32
    /// `NSEvent.ModifierFlags`, without the ones that say nothing about the
    /// combination (caps lock, the side of a key).
    let modifiers: UInt
    /// The key as it is written on the keyboard.
    let key: String

    static let standard = GlobalShortcut(
        keyCode: UInt32(kVK_ANSI_M), modifiers: NSEvent.ModifierFlags([.control, .option]).rawValue, key: "M"
    )

    private static let relevantModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    init(keyCode: UInt32, modifiers: UInt, key: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = key
    }

    /// `nil` for a key that would be taken away from typing: one without
    /// Command, Control or Option.
    init?(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, characters: String?) {
        let modifiers = modifierFlags.intersection(Self.relevantModifiers)
        guard !modifiers.isDisjoint(with: [.control, .option, .command]) else { return nil }
        let key: String
        if Int(keyCode) == kVK_Space {
            key = "Space"
        } else {
            guard let character = characters?.first, character.isLetter || character.isNumber || character.isPunctuation || character.isSymbol
            else { return nil }
            key = String(character).uppercased()
        }
        self.init(keyCode: UInt32(keyCode), modifiers: modifiers.rawValue, key: key)
    }

    var title: String {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return symbols.filter { flags.contains($0.0) }.map(\.1).joined() + key
    }

    var carbonModifiers: UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        let masks: [(NSEvent.ModifierFlags, Int)] = [
            (.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey),
        ]
        return UInt32(masks.filter { flags.contains($0.0) }.reduce(0) { $0 | $1.1 })
    }
}
