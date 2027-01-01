import Foundation

/// The instant the answer pipeline treats as now: date phrases ("last
/// Tuesday"), the date in the prompt, typed date operations and the response
/// cache's day all read it.
///
/// The app never sets `pinned`, so it reads the system clock. An evaluation
/// pins it for the questions it asks, because an answer to "how many emails
/// did I get last Tuesday?" can only be checked against a fixed copy of the
/// index at a fixed time. It is task-local: the pin reaches the tasks started
/// for that question and nothing else.
enum PipelineClock {
    @TaskLocal static var pinned: Date?

    static var now: Date { pinned ?? Date() }
}
