import Foundation

struct BrowserTabSnapshot: Equatable, Sendable {
    let title: String
    let url: String
}

protocol BrowserTabSnapshotProviding: Sendable {
    func snapshots(for browser: BrowserKind) async -> [BrowserTabSnapshot]
}

struct BrowserTabSnapshotProvider: BrowserTabSnapshotProviding {
    let scriptExecutor: any AppleScriptExecuting

    init(scriptExecutor: any AppleScriptExecuting = AppleScriptExecutor()) {
        self.scriptExecutor = scriptExecutor
    }

    func snapshots(for browser: BrowserKind) async -> [BrowserTabSnapshot] {
        guard let output = try? await scriptExecutor.execute(Self.script(for: browser)) else { return [] }
        return output.split(separator: "\u{1E}").compactMap { row in
            let fields = row.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 2, !fields[0].isEmpty else { return nil }
            return BrowserTabSnapshot(title: fields[1].isEmpty ? fields[0] : fields[1], url: fields[0])
        }
    }

    /// Two Apple events in all, one for every tab's URL and one for every
    /// tab's title, instead of two per tab. The script runs on the main thread,
    /// so the number of events is what bounds how long the app can stall.
    static func script(for browser: BrowserKind) -> String {
        // Safari calls a tab's title its name.
        let titleProperty = browser == .safari ? "name" : "title"
        return """
        with timeout of \(requestTimeout) seconds
        tell application "\(browser.applicationName)"
            set tabURLs to URL of every tab of every window
            set tabTitles to \(titleProperty) of every tab of every window
        end tell
        end timeout
        \(rowFormatting)
        """
    }

    /// Pairs `tabURLs` with `tabTitles` (a list per window) into rows of
    /// `URL, title`. Runs inside the script without sending any Apple event.
    /// A tab opened or closed between the two events can leave the lists
    /// uneven; a URL without a title is kept with an empty one.
    static let rowFormatting = """
        set outputRows to {}
        repeat with windowIndex from 1 to (count of tabURLs)
            set windowURLs to item windowIndex of tabURLs
            if class of windowURLs is not list then set windowURLs to {windowURLs}
            set windowTitles to {}
            if windowIndex <= (count of tabTitles) then set windowTitles to item windowIndex of tabTitles
            if class of windowTitles is not list then set windowTitles to {windowTitles}
            repeat with tabIndex from 1 to (count of windowURLs)
                set tabURL to item tabIndex of windowURLs
                if tabURL is missing value then set tabURL to ""
                set tabTitle to ""
                if tabIndex <= (count of windowTitles) then set tabTitle to item tabIndex of windowTitles
                if tabTitle is missing value then set tabTitle to ""
                set end of outputRows to (tabURL as text) & character id 31 & (tabTitle as text)
            end repeat
        end repeat
        set AppleScript's text item delimiters to character id 30
        return outputRows as text
        """

    /// Seconds one request to the browser may take. The script runs on the
    /// main thread, where AppleScript's default of two minutes per request
    /// would freeze the app behind a browser that has stopped responding.
    private static let requestTimeout = 10
}
