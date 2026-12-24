import AppKit
import SwiftUI

@MainActor
final class DroverAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct DiscordDroverApp: App {
    @NSApplicationDelegateAdaptor(DroverAppDelegate.self) private var appDelegate
    @StateObject private var controller = DroverController()

    var body: some Scene {
        WindowGroup("Discord Drover") {
            ContentView(controller: controller)
        }
        .defaultSize(width: 560, height: 490)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Refresh Discord Apps") {
                    controller.refreshApplications()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(controller.busy)

                Button("Open Debug Log") {
                    controller.openDebugLog()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                Button("Open Support Folder") {
                    controller.openSupportFolder()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                Button("Copy Diagnostics") {
                    controller.copyDiagnostics()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
    }
}
