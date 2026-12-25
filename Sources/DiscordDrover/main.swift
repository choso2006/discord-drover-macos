import Darwin
import Foundation
import SwiftUI

let launchArguments = CommandLine.arguments

if launchArguments.contains("--auto-repatch") {
    Darwin.exit(AutoRepatchManager.runHeadlessAutoRepatch(arguments: launchArguments))
} else if launchArguments.contains("--test-connection") {
    Darwin.exit(ConnectionTester.runCLI(arguments: launchArguments))
} else {
    DiscordDroverApp.main()
}
