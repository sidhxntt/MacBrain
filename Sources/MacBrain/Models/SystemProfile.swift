import Foundation

struct SystemProfile: Sendable, Equatable {
    let userDisplayName: String
    let computerName: String
    let hardwareModel: String
    let processor: String
    let memoryBytes: UInt64
    let operatingSystem: String
    let totalDiskBytes: Int64
    let availableDiskBytes: Int64
    let localeIdentifier: String
    let timeZoneIdentifier: String
    let memoryUsage: SystemMemoryUsage?
    let architecture: String
    let physicalCPUCount: Int?
    let logicalCPUCount: Int?
    let performanceCoreCount: Int?
    let efficiencyCoreCount: Int?
    /// The moment this profile was taken. `promptContext` tells the model the
    /// date and time from it.
    let currentDate: Date

    init(
        userDisplayName: String,
        computerName: String,
        hardwareModel: String,
        processor: String,
        memoryBytes: UInt64,
        operatingSystem: String,
        totalDiskBytes: Int64,
        availableDiskBytes: Int64,
        localeIdentifier: String,
        timeZoneIdentifier: String,
        memoryUsage: SystemMemoryUsage? = nil,
        architecture: String = "Unknown",
        physicalCPUCount: Int? = nil,
        logicalCPUCount: Int? = nil,
        performanceCoreCount: Int? = nil,
        efficiencyCoreCount: Int? = nil,
        currentDate: Date = .now
    ) {
        self.userDisplayName = userDisplayName
        self.computerName = computerName
        self.hardwareModel = hardwareModel
        self.processor = processor
        self.memoryBytes = memoryBytes
        self.operatingSystem = operatingSystem
        self.totalDiskBytes = totalDiskBytes
        self.availableDiskBytes = availableDiskBytes
        self.localeIdentifier = localeIdentifier
        self.timeZoneIdentifier = timeZoneIdentifier
        self.memoryUsage = memoryUsage
        self.architecture = architecture
        self.physicalCPUCount = physicalCPUCount
        self.logicalCPUCount = logicalCPUCount
        self.performanceCoreCount = performanceCoreCount
        self.efficiencyCoreCount = efficiencyCoreCount
        self.currentDate = currentDate
    }

    /// The time zone dates are shown in to the model.
    var timeZone: TimeZone { TimeZone(identifier: timeZoneIdentifier) ?? .autoupdatingCurrent }

    /// Starts with the date so that it survives any shortening of the context.
    var promptContext: String {
        """
        \(currentDateContext)
        Local Mac context, supplied by the user’s device: user display name: \(userDisplayName); computer: \(computerName) (\(hardwareModel)); processor: \(processor); architecture: \(architecture); memory: \(byteCount(memoryBytes)); operating system: \(operatingSystem); storage: \(byteCount(totalDiskBytes)) total, \(byteCount(availableDiskBytes)) available; locale: \(localeIdentifier); time zone: \(timeZoneIdentifier).
        \(memoryUsage?.promptContext ?? "")
        """
    }

    /// What instructions written for older Macs get wrong on this one. The
    /// local model knows the Intel steps far better and gives them for any
    /// Mac, even when told the processor; it follows a plain list of how
    /// each of these is done on this Mac. Empty for an Intel Mac.
    var hardwareNotes: String {
        guard processor.hasPrefix("Apple ") || architecture == "arm64" else { return "" }
        return """
        This Mac has Apple silicon, not an Intel processor. Steps for Intel Macs do not work on it. On this Mac:
        - Resetting the SMC: not possible and not needed, Apple silicon has none; a restart does the same.
        - Resetting NVRAM or PRAM: not possible with keys and not needed on Apple silicon; a restart does the same.
        - Safe mode: shut down, hold the power button until the startup options appear, select the disk, then hold Shift and click Continue in Safe Mode. Holding Shift while starting does nothing.
        - Recovery: shut down, hold the power button until the startup options appear, then choose Options. Command-R does nothing.
        - Boot Camp: not available; Windows runs only in a virtual machine.
        - Target Disk Mode: not available; Share Disk in recovery replaces it.
        """
    }

    /// Today's date, weekday and time in the profile's time zone, with the
    /// neighbouring days spelled out so the model does no date arithmetic for
    /// "yesterday" and "tomorrow".
    private var currentDateContext: String {
        let now = PromptDate(currentDate, timeZone: timeZone)
        let yesterday = PromptDate(
            PromptDate.date(currentDate, addingDays: -1, in: timeZone),
            timeZone: timeZone
        )
        let tomorrow = PromptDate(
            PromptDate.date(currentDate, addingDays: 1, in: timeZone),
            timeZone: timeZone
        )
        return "Current local date and time: \(now.longDate) (ISO \(now.isoDate)), \(now.time) in 24-hour time, \(now.utcOffset). Yesterday was \(yesterday.isoDate) (\(yesterday.weekday)); tomorrow is \(tomorrow.isoDate) (\(tomorrow.weekday))."
    }

    var liveMemoryResponse: String? {
        memoryUsage.map { $0.markdownBreakdown(totalMemoryBytes: memoryBytes) }
    }

    var markdownSummary: String {
        """
        ## Your Mac

        - **User:** \(userDisplayName)
        - **Computer:** \(computerName)
        - **Model:** \(hardwareModel)
        - **Processor:** \(processor)
        - **Architecture:** \(architecture)
        - **Memory:** \(byteCount(memoryBytes))
        - **macOS:** \(operatingSystem)
        - **Storage:** \(byteCount(totalDiskBytes)) total · \(byteCount(availableDiskBytes)) available
        - **Region:** \(localeIdentifier) · \(timeZoneIdentifier)
        """
    }

    private func byteCount(_ value: some BinaryInteger) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .decimal)
    }
}

struct SystemMemoryUsage: Sendable, Equatable {
    let pageSize: UInt64
    let freeBytes: UInt64
    let activeBytes: UInt64
    let inactiveBytes: UInt64
    let wiredBytes: UInt64
    let compressedBytes: UInt64
    let purgeableBytes: UInt64

    var reclaimableBytes: UInt64 { inactiveBytes }

    func markdownBreakdown(totalMemoryBytes: UInt64) -> String {
        let usedEstimate = totalMemoryBytes > freeBytes + reclaimableBytes
            ? totalMemoryBytes - freeBytes - reclaimableBytes
            : 0
        return """
        ## Memory now

        - Installed: \(byteCount(totalMemoryBytes))
        - In use estimate: \(byteCount(usedEstimate))
        - Free now: \(byteCount(freeBytes))
        - Reclaimable estimate: \(byteCount(reclaimableBytes))

        ### Breakdown

        - Active: \(byteCount(activeBytes))
        - Wired: \(byteCount(wiredBytes))
        - Compressed: \(byteCount(compressedBytes))
        - Inactive: \(byteCount(inactiveBytes))
        - Purgeable: \(byteCount(purgeableBytes))

        Values are sampled live from macOS virtual-memory counters. “Free now” is immediately unused memory; macOS can also reclaim inactive memory when apps need it.
        """
    }

    var promptContext: String {
        "Live memory snapshot: free now: \(byteCount(freeBytes)); reclaimable estimate: \(byteCount(reclaimableBytes)); active: \(byteCount(activeBytes)); wired: \(byteCount(wiredBytes)); compressed: \(byteCount(compressedBytes))."
    }

    private func byteCount(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .decimal)
    }
}

protocol SystemProfileProviding: Sendable {
    func currentProfile() -> SystemProfile
}
