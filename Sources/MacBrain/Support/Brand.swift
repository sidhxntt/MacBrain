import SwiftUI

/// The look MacBrain shares with its website: flat yellow and white on black,
/// a tall serif for titles and a narrow capital face for labels.
///
/// The fonts are in the app bundle (`Resources/Fonts`). Without the bundle, as
/// in tests, macOS draws the same text in the system font.
enum Brand {
    static let black = Color(red: 11 / 255, green: 11 / 255, blue: 10 / 255)
    /// Cards, chips and the message field, which stand on black.
    static let raised = Color(red: 28 / 255, green: 27 / 255, blue: 25 / 255)
    static let paper = Color(red: 243 / 255, green: 241 / 255, blue: 236 / 255)
    /// Text on yellow.
    static let ink = Color(red: 20 / 255, green: 18 / 255, blue: 16 / 255)
    static let saffron = Color(red: 242 / 255, green: 178 / 255, blue: 27 / 255)
    /// Fills the button that deletes something.
    static let red = Color(red: 198 / 255, green: 58 / 255, blue: 34 / 255)
    /// The same red, light enough to read as text on black.
    static let redText = Color(red: 240 / 255, green: 112 / 255, blue: 88 / 255)
    /// Behind the last setup screen.
    static let night = Color(red: 22 / 255, green: 32 / 255, blue: 66 / 255)

    static func title(_ size: CGFloat) -> Font { .custom("InstrumentSerif-Regular", size: size) }
    static func titleItalic(_ size: CGFloat) -> Font { .custom("InstrumentSerif-Italic", size: size) }
    static func label(_ size: CGFloat) -> Font { .custom("ArchivoNarrow-SemiBold", size: size) }
}
