import Foundation

/// A hash that is the same in every process launch, unlike `Hasher`.
/// Used for sync fingerprints that are persisted between runs.
struct StableHasher: Sendable {
    private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func combine(_ string: String) {
        for byte in string.utf8 { mix(byte) }
        // Terminator, so ("ab", "c") and ("a", "bc") hash differently.
        mix(0xFF)
    }

    mutating func combine(_ integer: Int64) {
        var remaining = UInt64(bitPattern: integer)
        for _ in 0..<8 {
            mix(UInt8(truncatingIfNeeded: remaining))
            remaining >>= 8
        }
    }

    private mutating func mix(_ byte: UInt8) {
        value ^= UInt64(byte)
        value = value &* 0x0000_0100_0000_01B3
    }

    static func hash(_ string: String) -> UInt64 {
        var hasher = StableHasher()
        hasher.combine(string)
        return hasher.value
    }
}

/// What a library connector (Mail, Messages) remembers about the items it has
/// already indexed, so the next sync rebuilds only what changed and can still
/// tell which items disappeared.
///
/// Each item keeps a 30-bit content fingerprint and two flags. The state
/// is persisted through `SourceConnectorConfiguration.fileFingerprints`, which
/// the coordinator saves together with the verified generation, so the state
/// never runs ahead of the committed index. It is packed into one string
/// because connector records are decoded on every question.
///
/// When the stored state was written by another format version, its keys are
/// kept as presence-only entries: they never match a fingerprint, so every
/// document is rebuilt, but a document that a budgeted scan has not reached
/// yet stays in the index instead of disappearing until a later sync. State
/// that is lost altogether cannot do that: the index then holds only what
/// each scan has rebuilt so far, and catches up over the following syncs.
struct LibrarySyncState: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        /// Fingerprint of the item's content, truncated to 30 bits.
        let fingerprint: UInt32
        /// The item was indexed from a fallback because its content could not
        /// be read; the next sync tries again without re-indexing it meanwhile.
        let needsRetry: Bool
        /// Carried over from another format version: proves the item is in
        /// the index, and never matches a fingerprint.
        let isPresenceOnly: Bool

        init(fingerprint: UInt64, needsRetry: Bool = false) {
            self.fingerprint = UInt32(truncatingIfNeeded: fingerprint) & 0x3FFF_FFFF
            self.needsRetry = needsRetry
            isPresenceOnly = false
        }

        fileprivate init(packed: UInt32, forcePresenceOnly: Bool) {
            fingerprint = packed >> 2
            needsRetry = packed & 0b01 != 0
            isPresenceOnly = forcePresenceOnly || packed & 0b10 != 0
        }

        fileprivate var packed: UInt32 {
            fingerprint << 2 | (isPresenceOnly ? 0b10 : 0) | (needsRetry ? 0b01 : 0)
        }

        func matches(fingerprint other: UInt64) -> Bool {
            !isPresenceOnly && fingerprint == UInt32(truncatingIfNeeded: other) & 0x3FFF_FFFF
        }
    }

    static let storageKey = "library-sync-state"
    private static let attributePrefix = "attribute:"
    private static let itemsPrefix = "items:"

    /// Bumped by a connector when its document format changes; entries stored
    /// under another version become presence-only, which rebuilds every document.
    let formatVersion: Int
    var attributes: [String: String] = [:]
    private(set) var entries: [UInt64: Entry] = [:]

    init(formatVersion: Int) {
        self.formatVersion = formatVersion
    }

    /// Restores the state saved by an earlier sync. Anything malformed reads
    /// as empty state, which costs a rebuild rather than risking stale documents.
    init(fileFingerprints: [String: FileFingerprint], formatVersion: Int) {
        self.init(formatVersion: formatVersion)
        guard let stored = fileFingerprints[Self.storageKey] else { return }
        let isOtherVersion = stored.byteCount != Int64(formatVersion)

        for line in stored.documentExternalIDs {
            if line.hasPrefix(Self.attributePrefix) {
                let pair = line.dropFirst(Self.attributePrefix.count)
                guard let separator = pair.firstIndex(of: "=") else { continue }
                attributes[String(pair[..<separator])] = String(pair[pair.index(after: separator)...])
            } else if line.hasPrefix(Self.itemsPrefix),
                      let packed = Data(base64Encoded: String(line.dropFirst(Self.itemsPrefix.count))),
                      packed.count % 12 == 0
            {
                let bytes = [UInt8](packed)
                entries.reserveCapacity(bytes.count / 12)
                for offset in stride(from: 0, to: bytes.count, by: 12) {
                    var key: UInt64 = 0
                    for index in 0..<8 { key |= UInt64(bytes[offset + index]) << (8 * UInt64(index)) }
                    var value: UInt32 = 0
                    for index in 0..<4 { value |= UInt32(bytes[offset + 8 + index]) << (8 * UInt32(index)) }
                    entries[key] = Entry(packed: value, forcePresenceOnly: isOtherVersion)
                }
            }
        }
    }

    var count: Int { entries.count }

    func entry(forKey key: String) -> Entry? {
        entries[StableHasher.hash(key)]
    }

    mutating func setEntry(_ entry: Entry, forKey key: String) {
        entries[StableHasher.hash(key)] = entry
    }

    /// The persisted form. Encoding is deterministic, so an unchanged library
    /// leaves the connector record byte-for-byte unchanged.
    var fileFingerprints: [String: FileFingerprint] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(entries.count * 12)
        for key in entries.keys.sorted() {
            guard let entry = entries[key] else { continue }
            for index in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: key >> (8 * UInt64(index)))) }
            let packed = entry.packed
            for index in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: packed >> (8 * UInt32(index)))) }
        }
        var lines = attributes.keys.sorted().map { "\(Self.attributePrefix)\($0)=\(attributes[$0] ?? "")" }
        lines.append(Self.itemsPrefix + Data(bytes).base64EncodedString())
        return [
            Self.storageKey: FileFingerprint(
                byteCount: Int64(formatVersion),
                modifiedAt: nil,
                documentExternalIDs: lines
            )
        ]
    }
}

/// Calendar fields of an instant in a fixed time zone, computed arithmetically
/// so that formatting hundreds of thousands of message dates stays cheap and
/// does not depend on the user's locale.
struct ZonedDateParts: Equatable, Sendable {
    let year: Int
    let month: Int
    let day: Int
    let hour: Int
    let minute: Int
    let second: Int
    /// 0 is Sunday.
    let weekday: Int
    let offsetSeconds: Int
    /// Days since 1970-01-01 in the zone's local time.
    let dayNumber: Int

    private static let weekdayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    private static let monthNames = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
    ]

    init(date: Date, timeZone: TimeZone) {
        // A corrupt stored date must not trap: keep it within years 1...9999.
        let interval = date.timeIntervalSince1970
        let clamped = interval.isFinite ? min(max(interval, -62_135_596_800), 253_402_300_799) : 0
        let instant = Date(timeIntervalSince1970: clamped)
        let offset = timeZone.secondsFromGMT(for: instant)
        let local = Int(clamped.rounded(.down)) + offset
        let dayNumber = Self.floorDivide(local, 86_400)
        let secondOfDay = local - dayNumber * 86_400
        let civil = Self.civil(fromDayNumber: dayNumber)
        year = civil.year
        month = civil.month
        day = civil.day
        hour = secondOfDay / 3_600
        minute = secondOfDay % 3_600 / 60
        second = secondOfDay % 60
        weekday = Self.weekday(ofDayNumber: dayNumber)
        offsetSeconds = offset
        self.dayNumber = dayNumber
    }

    /// `2026-08-24`
    var isoDate: String { Self.isoDate(year: year, month: month, day: day) }

    /// `17:05`
    var clockTime: String { "\(Self.pad(hour)):\(Self.pad(minute))" }

    /// `2026-08-24T11:35:09Z`: the form stored in document metadata. One fixed
    /// UTC format, the same one Calendar documents use, so that stored dates
    /// compare correctly as text.
    ///
    /// TODO: after the merge with lane/c2, call `ConnectorMetadataDate.instantString`
    /// instead; it produces the same text and is not on this branch's base.
    static func utcInstant(_ date: Date) -> String {
        date.ISO8601Format()
    }

    /// `2026-08-24T17:05:09+05:30`, ISO 8601 with the zone's offset. For text
    /// shown to the reader; metadata uses `utcInstant`.
    var iso8601: String {
        let sign = offsetSeconds < 0 ? "-" : "+"
        let magnitude = abs(offsetSeconds)
        return "\(isoDate)T\(Self.pad(hour)):\(Self.pad(minute)):\(Self.pad(second))"
            + "\(sign)\(Self.pad(magnitude / 3_600)):\(Self.pad(magnitude % 3_600 / 60))"
    }

    /// `Monday, 24 August 2026`
    var longDate: String { Self.longDate(year: year, month: month, day: day, weekday: weekday) }

    static func isoDate(year: Int, month: Int, day: Int) -> String {
        let yearText = String(year)
        return "\(String(repeating: "0", count: max(0, 4 - yearText.count)))\(yearText)-\(pad(month))-\(pad(day))"
    }

    static func longDate(year: Int, month: Int, day: Int, weekday: Int) -> String {
        "\(weekdayNames[weekday]), \(day) \(monthNames[month - 1]) \(year)"
    }

    static func isoDate(forDayNumber dayNumber: Int) -> String {
        let civil = civil(fromDayNumber: dayNumber)
        return isoDate(year: civil.year, month: civil.month, day: civil.day)
    }

    static func longDate(forDayNumber dayNumber: Int) -> String {
        let civil = civil(fromDayNumber: dayNumber)
        return longDate(year: civil.year, month: civil.month, day: civil.day, weekday: weekday(ofDayNumber: dayNumber))
    }

    static func weekday(ofDayNumber dayNumber: Int) -> Int {
        // 1970-01-01 was a Thursday.
        let shifted = (dayNumber + 4) % 7
        return shifted < 0 ? shifted + 7 : shifted
    }

    /// Proleptic Gregorian date for a day count from 1970-01-01.
    static func civil(fromDayNumber dayNumber: Int) -> (year: Int, month: Int, day: Int) {
        let shifted = dayNumber + 719_468
        let era = floorDivide(shifted, 146_097)
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return (year, month, day)
    }

    private static func floorDivide(_ value: Int, _ divisor: Int) -> Int {
        let quotient = value / divisor
        return value % divisor < 0 ? quotient - 1 : quotient
    }

    private static func pad(_ value: Int) -> String {
        value < 10 ? "0\(value)" : String(value)
    }
}

/// Bounded, permission-aware reads of files inside another app's library.
enum LocalLibraryFileReader {
    /// The first `maximumBytes` bytes of a file. Throws `LocalLibraryReadFailure`.
    static func prefix(ofFileAtPath path: String, maximumBytes: Int) throws -> Data {
        // Non-blocking, so opening something that is not a regular file (a
        // FIFO left in the store) returns at once and is rejected below.
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw failure(forErrno: errno) }
        defer { close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw failure(forErrno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw LocalLibraryReadFailure.unreadable }
        let capacity = max(0, min(Int(info.st_size), maximumBytes))
        guard capacity > 0 else { return Data() }

        var data = Data(count: capacity)
        var filled = 0
        var readError: Int32 = 0
        data.withUnsafeMutableBytes { buffer in
            while filled < capacity {
                let received = read(descriptor, buffer.baseAddress! + filled, capacity - filled)
                if received < 0 {
                    if errno == EINTR { continue }
                    readError = errno
                    return
                }
                if received == 0 { return }
                filled += received
            }
        }
        guard readError == 0 else { throw failure(forErrno: readError) }
        if filled < capacity { data.removeSubrange(filled..<capacity) }
        return data
    }

    enum Presence: Equatable, Sendable {
        case present
        case missing
        /// macOS refused the lookup, so the path may or may not exist.
        case permissionDenied
    }

    static func presence(atPath path: String) -> Presence {
        var info = stat()
        if lstat(path, &info) == 0 { return .present }
        return failure(forErrno: errno) == .permissionDenied ? .permissionDenied : .missing
    }

    static func failure(forErrno code: Int32) -> LocalLibraryReadFailure {
        switch code {
        case EPERM, EACCES: .permissionDenied
        case ENOENT, ENOTDIR: .missing
        default: .unreadable
        }
    }
}
