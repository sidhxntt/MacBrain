// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NotchBrain",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "NotchBrain", targets: ["NotchBrain"])
    ],
    targets: [
        .executableTarget(
            name: "NotchBrain",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("EventKit"),
                .linkedFramework("Contacts"),
                .linkedFramework("Photos"),
                .linkedFramework("PDFKit"),
                .linkedFramework("IOKit")
            ]
        ),
        .testTarget(name: "NotchBrainTests", dependencies: ["NotchBrain"])
    ]
)
