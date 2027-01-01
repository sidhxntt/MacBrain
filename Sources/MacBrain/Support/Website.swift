import Foundation

/// The pages in the website's footer (`web/src/content.ts`), which About opens.
enum Website {
    /// Where the website is. While this is `nil` it is not online, and About
    /// says so instead of opening a page that is not there.
    static let address: URL? = nil

    enum Page: String, CaseIterable, Identifiable {
        case help = "faq.html"
        case privacy = "privacy.html"
        case terms = "terms.html"
        case legal = "legal.html"

        var id: Self { self }

        var title: String {
            switch self {
            case .help: "Help and FAQ"
            case .privacy: "Privacy"
            case .terms: "Terms of service"
            case .legal: "Legal"
            }
        }

        var detail: String {
            switch self {
            case .help: "Answers to common questions."
            case .privacy: "What stays on your Mac, and what the website keeps."
            case .terms: "The conditions for using MacBrain and its website."
            case .legal: "Who runs it, trademarks, licences and credits."
            }
        }

        func url(on address: URL) -> URL { address.appending(path: rawValue) }
    }
}
