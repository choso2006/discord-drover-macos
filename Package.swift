// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DiscordDroverMac",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "DiscordDrover", targets: ["DiscordDrover"]),
        .executable(name: "DroverLauncher", targets: ["DroverLauncher"]),
        .library(name: "DroverShim", type: .dynamic, targets: ["DroverShim"])
    ],
    targets: [
        .executableTarget(
            name: "DiscordDrover",
            path: "Sources/DiscordDrover"
        ),
        .executableTarget(
            name: "DroverLauncher",
            path: "Sources/DroverLauncher",
            cSettings: [
                .unsafeFlags(["-Wall", "-Wextra", "-Werror"])
            ]
        ),
        .target(
            name: "DroverShim",
            path: "Sources/DroverShim",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-Wall", "-Wextra", "-Werror"])
            ],
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CFNetwork"),
                .linkedFramework("SystemConfiguration")
            ]
        )
    ],
    cLanguageStandard: .c11
)
