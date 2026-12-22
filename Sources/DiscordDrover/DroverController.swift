import AppKit
import Combine
import Darwin
import Foundation
import UniformTypeIdentifiers

enum StatusKind: Equatable, Sendable {
    case neutral
    case success
    case warning
    case error
}

struct LaunchResult: Sendable {
    let message: String
    let warning: String?
    let signingIdentityName: String
}

@MainActor
final class DroverController: ObservableObject {
    @Published var applications: [DiscordApplication] = []
    @Published var selectedApplicationPath: String = "" {
        didSet {
            guard !isInitializing else { return }
            defaults.set(selectedApplicationPath, forKey: DefaultsKey.selectedAppPath)
            showRunningDiscordPrompt = false
            refreshAuxiliaryStatus()
        }
    }

    @Published var mode: ProxyMode = .direct
    @Published var host: String = ""
    @Published var port: String = ""
    @Published var authentication: Bool = false
    @Published var login: String = ""
    @Published var password: String = ""

    @Published var packetEnabled: Bool = true {
        didSet {
            guard !isInitializing else { return }
            defaults.set(packetEnabled, forKey: DefaultsKey.packetEnabled)
            if packetEnabled {
                seedDefaultPacketIfNeeded()
            }
            updatePacketStatus()
        }
    }
    @Published var packetStatus: PacketStatus = .missing

    @Published var debugLogging: Bool = true {
        didSet {
            guard !isInitializing else { return }
            defaults.set(debugLogging, forKey: DefaultsKey.debugLogging)
        }
    }

    @Published var disableGPU: Bool = false {
        didSet {
            guard !isInitializing else { return }
            defaults.set(disableGPU, forKey: DefaultsKey.disableGPU)
        }
    }

    @Published var signingIdentities: [SigningIdentity] = []
    @Published var signingPreference: SigningPreference = .automatic {
        didSet {
            guard !isInitializing else { return }
            defaults.set(signingPreference.storageValue, forKey: DefaultsKey.signingPreference)
            updateSigningSummary()
        }
    }
    @Published var resolvedSigningSummary: String = ""
    @Published var needsSigningCertificate: Bool = false

    @Published var status: String = ""
    @Published var statusKind: StatusKind = .neutral
    @Published var busy: Bool = false
    @Published var busyMessage: String = ""
    @Published var showRunningDiscordPrompt: Bool = false
    @Published var runningDiscordName: String = ""

    @Published var canRevealManagedCopy: Bool = false
    @Published var hasLaunchLog: Bool = false
    @Published var hasSeparateProfile: Bool = false
    @Published var hasBundledDefaultPacket: Bool = false

    private let defaults = UserDefaults.standard
    private let supportDirectory = DroverRuntime.supportDirectory
    private var isInitializing = true

    private enum DefaultsKey {
        static let selectedAppPath = "drover.selectedAppPath"
        static let customDiscordAppPaths = "customDiscordAppPaths"
        static let packetEnabled = "drover.packetEnabled"
        static let debugLogging = "drover.debugLogging"
        static let disableGPU = "drover.disableGPU"
        static let signingPreference = "drover.signingPreference"
    }

    init() {
        hasBundledDefaultPacket = Bundle.main.url(forResource: "drover-packet", withExtension: "bin") != nil

        if defaults.object(forKey: DefaultsKey.packetEnabled) != nil {
            packetEnabled = defaults.bool(forKey: DefaultsKey.packetEnabled)
        } else {
            packetEnabled = true
        }

        if defaults.object(forKey: DefaultsKey.debugLogging) != nil {
            debugLogging = defaults.bool(forKey: DefaultsKey.debugLogging)
        } else {
            debugLogging = true
        }

        disableGPU = defaults.bool(forKey: DefaultsKey.disableGPU)
        signingPreference = SigningPreference(storageValue: defaults.string(forKey: DefaultsKey.signingPreference))

        if let savedApp = defaults.string(forKey: DefaultsKey.selectedAppPath) {
            selectedApplicationPath = savedApp
        }

        refreshApplications()
        loadProxySettingsFromINI()
        if packetEnabled {
            seedDefaultPacketIfNeeded()
        }
        updatePacketStatus()
        refreshSigningIdentities()
        refreshAuxiliaryStatus()
        isInitializing = false
    }

    var selectedApplication: DiscordApplication? {
        applications.first(where: { $0.path == selectedApplicationPath })
    }

    var hasDuplicateAppNames: Bool {
        let names = applications.map(\.name)
        return Set(names).count != names.count
    }

    var isMacOS26OrNewer: Bool {
        SigningManager.requiresCertificateByDefault()
    }

    // MARK: - Discovery & Status Refresh

    func refreshApplications() {
        let fileManager = FileManager.default
        let homeApps = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        let roots: [(URL, Bool)] = [
            (URL(fileURLWithPath: "/Applications", isDirectory: true), false),
            (homeApps, true)
        ]
        let knownOfficialNames = [
            "Discord.app",
            "Discord Canary.app",
            "Discord PTB.app",
            "Discord Development.app",
            "Discord Phoenix.app"
        ]
        let knownThirdPartyBundleIDs: Set<String> = [
            "dev.vencord.vesktop",
            "org.equicord.equibop",
            "app.legcord.legcord"
        ]
        let selfAppPath = Bundle.main.bundleURL.standardizedFileURL.path
        let selfBundleID = (Bundle.main.bundleIdentifier ?? "com.discorddrover.macos").lowercased()

        var found: [DiscordApplication] = []
        var seenPaths = Set<String>()

        func makeApplication(at url: URL, isUserRoot: Bool, isCustom: Bool) -> DiscordApplication? {
            let standardized = url.standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: standardized, isDirectory: &isDir),
                  isDir.boolValue,
                  standardized != selfAppPath,
                  seenPaths.insert(standardized).inserted else {
                return nil
            }
            let info = SigningManager.readInfoPlist(of: url)
            let bundleID = info?["CFBundleIdentifier"] as? String
            if let lowerID = bundleID?.lowercased(),
               lowerID == selfBundleID || lowerID.hasPrefix("com.discorddrover.") {
                return nil
            }
            let version = info?["CFBundleShortVersionString"] as? String
            let displayName = url.lastPathComponent.lowercased().hasSuffix(".app")
                ? String(url.lastPathComponent.dropLast(4))
                : url.lastPathComponent
            let engine = DiscordClientEngine.detect(in: url)
            return DiscordApplication(
                name: displayName,
                path: standardized,
                bundleIdentifier: bundleID,
                version: version,
                engine: engine,
                isInUserApplications: isUserRoot,
                isCustom: isCustom
            )
        }

        // 1. Official Discord bundles in canonical order.
        for (root, isUserRoot) in roots {
            for bundleName in knownOfficialNames {
                let url = root.appendingPathComponent(bundleName, isDirectory: true)
                if let app = makeApplication(at: url, isUserRoot: isUserRoot, isCustom: false) {
                    found.append(app)
                }
            }
        }

        // 2. Depth-1 scan of /Applications and ~/Applications for other Discord / Phoenix / third-party clients.
        var extraDiscovered: [DiscordApplication] = []
        for (root, isUserRoot) in roots {
            guard let children = try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for url in children where url.pathExtension.lowercased() == "app" {
                let fileNameLower = url.lastPathComponent.lowercased()
                if fileNameLower == "discord drover.app" {
                    continue
                }
                let info = SigningManager.readInfoPlist(of: url)
                let bundleIDLower = (info?["CFBundleIdentifier"] as? String)?.lowercased() ?? ""
                let matchesBundleID =
                    bundleIDLower.hasPrefix("com.hnc.discord") ||
                    bundleIDLower.hasPrefix("com.discord.") ||
                    knownThirdPartyBundleIDs.contains(bundleIDLower)
                let matchesName = fileNameLower.hasPrefix("discord")

                guard matchesBundleID || matchesName else { continue }
                if let app = makeApplication(at: url, isUserRoot: isUserRoot, isCustom: false) {
                    extraDiscovered.append(app)
                }
            }
        }
        extraDiscovered.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        found.append(contentsOf: extraDiscovered)

        // 3. User-added custom .app bundles persisted in UserDefaults.
        let savedCustomPaths = defaults.stringArray(forKey: DefaultsKey.customDiscordAppPaths) ?? []
        var validCustomPaths: [String] = []
        for customPath in savedCustomPaths {
            let url = URL(fileURLWithPath: customPath, isDirectory: true)
            let standardized = url.standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: standardized, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            validCustomPaths.append(standardized)
            let isUserRoot = standardized.hasPrefix(homeApps.standardizedFileURL.path + "/")
            if let app = makeApplication(at: url, isUserRoot: isUserRoot, isCustom: true) {
                found.append(app)
            }
        }
        if validCustomPaths != savedCustomPaths {
            defaults.set(validCustomPaths, forKey: DefaultsKey.customDiscordAppPaths)
        }

        applications = found
        if !applications.contains(where: { $0.path == selectedApplicationPath }) {
            selectedApplicationPath = applications.first?.path ?? ""
        }
        refreshAuxiliaryStatus()
    }

    func chooseCustomApplication() {
        guard !busy else { return }

        let panel = NSOpenPanel()
        panel.title = "Choose a Discord Application"
        panel.message = "Select any Discord, Phoenix, Canary, PTB, Development, Vesktop, Equibop, or Legcord .app bundle."
        panel.prompt = "Choose App"
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let standardized = url.standardizedFileURL.path
        let selfAppPath = Bundle.main.bundleURL.standardizedFileURL.path
        guard standardized != selfAppPath else {
            setStatus("Select a Discord client application, not Discord Drover itself.", kind: .error)
            return
        }

        guard let info = SigningManager.readInfoPlist(of: url),
              let executableName = info["CFBundleExecutable"] as? String,
              !executableName.isEmpty else {
            setStatus("The selected bundle is missing Contents/Info.plist or CFBundleExecutable.", kind: .error)
            return
        }

        let bundleIDLower = (info["CFBundleIdentifier"] as? String)?.lowercased() ?? ""
        if bundleIDLower == "com.discorddrover.macos" || bundleIDLower.hasPrefix("com.discorddrover.") {
            setStatus("Select a Discord client application, not Discord Drover itself.", kind: .error)
            return
        }

        let alreadyAutoDiscovered = applications.contains(where: { $0.path == standardized && !$0.isCustom })
        if !alreadyAutoDiscovered {
            var customPaths = defaults.stringArray(forKey: DefaultsKey.customDiscordAppPaths) ?? []
            if !customPaths.contains(standardized) {
                customPaths.append(standardized)
                defaults.set(customPaths, forKey: DefaultsKey.customDiscordAppPaths)
            }
        }

        refreshApplications()
        selectedApplicationPath = standardized
        if let app = selectedApplication {
            setStatus("Selected \(app.name) (\(app.engine.displayName)).", kind: .success)
        }
    }

    func removeSelectedCustomApplication() {
        guard !busy, let app = selectedApplication, app.isCustom else { return }
        var customPaths = defaults.stringArray(forKey: DefaultsKey.customDiscordAppPaths) ?? []
        customPaths.removeAll { URL(fileURLWithPath: $0).standardizedFileURL.path == app.path }
        defaults.set(customPaths, forKey: DefaultsKey.customDiscordAppPaths)
        refreshApplications()
        setStatus("Removed \(app.name) from the custom app list.", kind: .neutral)
    }

    func refreshSigningIdentities() {
        let discovered = SigningManager.discoverIdentities()
        signingIdentities = discovered
        updateSigningSummary()
    }

    func updateSigningSummary() {
        do {
            let resolution = try SigningManager.resolveIdentity(
                preference: signingPreference,
                availableIdentities: signingIdentities
            )
            needsSigningCertificate = false
            switch signingPreference {
            case .automatic:
                if resolution.isFallbackAdHoc {
                    resolvedSigningSummary = "Automatic -> Ad-Hoc (macOS \(SigningManager.currentMacOSVersionString))"
                } else {
                    resolvedSigningSummary = "Automatic -> \(resolution.identity.shortDisplayName)"
                }
            case .specific:
                resolvedSigningSummary = resolution.identity.shortDisplayName
            case .adHoc:
                resolvedSigningSummary = "Ad-Hoc (-)"
            }
        } catch let error as DroverError {
            needsSigningCertificate = error.isSigningCertificateRequired
            if error.isSigningCertificateRequired {
                resolvedSigningSummary = "No certificate found (required on macOS \(SigningManager.currentMacOSVersionString))"
            } else {
                resolvedSigningSummary = "Selected certificate missing from Keychain"
            }
        } catch {
            needsSigningCertificate = false
            resolvedSigningSummary = error.localizedDescription
        }
    }

    func refreshAuxiliaryStatus() {
        if let app = selectedApplication {
            canRevealManagedCopy = DroverRuntime.hasManagedCopy(for: app)
            hasSeparateProfile = DroverRuntime.hasUserDataDirectory(for: app)
        } else {
            canRevealManagedCopy = false
            hasSeparateProfile = false
        }
        hasLaunchLog = FileManager.default.fileExists(atPath: DroverRuntime.launchLogURL.path)
    }

    // MARK: - Launch Flow (With 1-Click Quit & Launch)

    func prepareAndLaunch(quitRunningIfNeeded: Bool = false) {
        guard !busy else { return }

        guard let application = selectedApplication else {
            setStatus("Install Discord from discord.com/download, then click Refresh.", kind: .error)
            return
        }

        let settings: LaunchSettings
        do {
            settings = try validatedSettings()
        } catch {
            setStatus(error.localizedDescription, kind: .error)
            return
        }

        guard let bundledShim = Bundle.main.url(forResource: "libdrover", withExtension: "dylib") else {
            setStatus("The bundled network shim (libdrover.dylib) is missing. Rebuild Discord Drover with Scripts/build-app.sh.", kind: .error)
            return
        }
        let bundledPacket = Bundle.main.url(forResource: "drover-packet", withExtension: "bin")

        let runningApps = matchingRunningApplications(for: application)
        if !runningApps.isEmpty && !quitRunningIfNeeded {
            runningDiscordName = application.name
            showRunningDiscordPrompt = true
            setStatus(
                "\(application.name) is already open. Click \"Quit \(application.name) & Launch\" to restart it with Drover.",
                kind: .warning
            )
            return
        }

        showRunningDiscordPrompt = false
        busy = true
        status = ""
        statusKind = .neutral

        Task {
            if !runningApps.isEmpty {
                busyMessage = "Quitting \(application.name)..."
                let terminated = await terminateRunningApplications(for: application)
                guard terminated else {
                    busy = false
                    busyMessage = ""
                    setStatus(
                        "\(application.name) did not quit automatically. Please press Cmd+Q in \(application.name) and try again.",
                        kind: .error
                    )
                    return
                }
            }

            busyMessage = "Preparing \(application.name)..."
            let updateProgress: @Sendable (String) -> Void = { [weak self] step in
                Task { @MainActor in
                    if self?.busy == true {
                        self?.busyMessage = step
                    }
                }
            }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try DroverRuntime.prepareAndLaunch(
                        application: application,
                        settings: settings,
                        bundledShim: bundledShim,
                        bundledPacket: bundledPacket,
                        progress: updateProgress
                    )
                }.value

                refreshSigningIdentities()
                updatePacketStatus()
                refreshAuxiliaryStatus()
                if let warning = result.warning {
                    setStatus("\(result.message)\n\(warning)", kind: .success)
                } else {
                    setStatus(result.message, kind: .success)
                }
            } catch let error as DroverError {
                refreshSigningIdentities()
                refreshAuxiliaryStatus()
                if error.isSigningCertificateRequired {
                    needsSigningCertificate = true
                }
                setStatus(error.localizedDescription, kind: .error)
            } catch {
                refreshAuxiliaryStatus()
                setStatus(error.localizedDescription, kind: .error)
            }

            busy = false
            busyMessage = ""
        }
    }

    func dismissRunningDiscordPrompt() {
        showRunningDiscordPrompt = false
        if statusKind == .warning {
            status = ""
            statusKind = .neutral
        }
    }

    // MARK: - Local Certificate Creation

    func createLocalCertificate() {
        guard !busy else { return }

        busy = true
        busyMessage = "Creating local signing certificate (approve the Keychain prompt if asked)..."
        status = ""
        statusKind = .neutral

        Task {
            do {
                let identity = try await Task.detached(priority: .userInitiated) {
                    try SigningManager.createLocalSigningCertificate()
                }.value

                refreshSigningIdentities()
                if signingPreference == .adHoc {
                    signingPreference = .automatic
                }
                updateSigningSummary()
                setStatus(
                    "Created and trusted \"\(identity.name)\". Click Launch Discord to continue.",
                    kind: .success
                )
            } catch {
                refreshSigningIdentities()
                setStatus(error.localizedDescription, kind: .error)
            }
            busy = false
            busyMessage = ""
        }
    }

    // MARK: - UDP Packet Management

    func importPacket(_ result: Result<[URL], Error>) {
        do {
            guard let source = try result.get().first else { return }
            let accessing = source.startAccessingSecurityScopedResource()
            defer {
                if accessing { source.stopAccessingSecurityScopedResource() }
            }

            let data = try Data(contentsOf: source)
            guard !data.isEmpty else {
                setStatus("The selected packet file is empty.", kind: .error)
                return
            }
            guard data.count <= 65507 else {
                setStatus("The selected packet file is larger than the 65,507-byte UDP datagram limit.", kind: .error)
                return
            }

            try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
            let destination = DroverRuntime.packetFileURL
            try data.write(to: destination, options: .atomic)
            packetEnabled = true
            updatePacketStatus()
            setStatus("Imported custom UDP packet (\(data.count) bytes). It is read live on every new voice connection.", kind: .success)
        } catch {
            setStatus("Could not import the packet file: \(error.localizedDescription)", kind: .error)
        }
    }

    func restoreBuiltInPacket() {
        guard let bundledPacket = Bundle.main.url(forResource: "drover-packet", withExtension: "bin") else {
            setStatus("The built-in drover-packet.bin is missing from the app bundle.", kind: .error)
            return
        }
        do {
            try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
            let destination = DroverRuntime.packetFileURL
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: bundledPacket, to: destination)
            packetEnabled = true
            updatePacketStatus()
            setStatus("Restored the built-in UDP voice packet.", kind: .success)
        } catch {
            setStatus("Could not restore the built-in packet: \(error.localizedDescription)", kind: .error)
        }
    }

    func removeCustomPacket() {
        try? FileManager.default.removeItem(at: DroverRuntime.packetFileURL)
        packetEnabled = false
        updatePacketStatus()
        setStatus("Disabled and removed the UDP packet file.", kind: .neutral)
    }

    // MARK: - Maintenance & Diagnostics

    func showManagedCopyInFinder() {
        guard let app = selectedApplication,
              let managedURL = DroverRuntime.managedApplicationURL(for: app) else {
            setStatus("No prepared Discord copy exists yet. Click Launch Discord first.", kind: .error)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([managedURL])
        setStatus("Selected the prepared \(app.name) copy in Finder.", kind: .neutral)
    }

    func openLaunchLog() {
        let logURL = DroverRuntime.launchLogURL
        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.open(logURL)
        } else if FileManager.default.fileExists(atPath: supportDirectory.path) {
            NSWorkspace.shared.activateFileViewerSelecting([supportDirectory])
            setStatus("No launch log exists yet. Launch Discord once to generate it.", kind: .neutral)
        } else {
            setStatus("No launch log exists yet. Launch Discord once to generate it.", kind: .neutral)
        }
    }

    func copyDiagnostics() {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let arch: String
        #if arch(arm64)
        arch = "arm64 (Apple Silicon)"
        #elseif arch(x86_64)
        arch = "x86_64 (Intel)"
        #else
        arch = "unknown"
        #endif

        let selectedSummary: String
        if let app = selectedApplication {
            selectedSummary = "\(app.name) (\(app.version ?? "unknown"), \(app.engine.displayName), profile=\(app.profileKey)) at \(app.path)"
        } else {
            selectedSummary = "None detected"
        }

        let proxySummary: String
        if let validated = try? validatedSettings() {
            proxySummary = validated.redactedSummary
        } else {
            proxySummary = "\(mode.rawValue) (incomplete/invalid input)"
        }

        let identitiesText = signingIdentities.isEmpty
            ? "None"
            : signingIdentities.map { "  - [\($0.kind.categoryLabel)] \($0.name) (\($0.hash.prefix(8))...)" }.joined(separator: "\n")

        let logTail = DroverRuntime.readLogTail(maxLines: 40) ?? "(no launch log yet)"

        let report = """
        === Discord Drover macOS Diagnostics ===
        App Version: \(appVersion) (\(appBuild))
        macOS Version: \(SigningManager.currentMacOSVersionString)
        Architecture: \(arch)
        Selected Discord: \(selectedSummary)
        Mode: \(proxySummary)
        UDP Packet: \(packetStatus.summaryText)
        Signing Preference: \(signingPreference.storageValue)
        Resolved Signing: \(resolvedSigningSummary)
        Disable GPU: \(disableGPU)
        Debug Logging: \(debugLogging)
        Managed Copy Present: \(canRevealManagedCopy)
        Separate Profile Present: \(hasSeparateProfile)
        Available Code-Signing Identities:
        \(identitiesText)

        --- Recent discord-launch.log ---
        \(logTail)
        """

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        setStatus("Copied privacy-safe diagnostics to clipboard (proxy passwords redacted).", kind: .success)
    }

    func removeManagedCopy() {
        guard !busy else { return }
        if let app = selectedApplication, !matchingRunningApplications(for: app).isEmpty {
            setStatus("Quit \(app.name) before removing the managed copy.", kind: .warning)
            return
        }
        do {
            try DroverRuntime.removeManagedCopies()
            refreshAuxiliaryStatus()
            setStatus("Removed the managed Discord copy. Your original app in /Applications was untouched.", kind: .success)
        } catch {
            setStatus("Could not remove the managed copy: \(error.localizedDescription)", kind: .error)
        }
    }

    func resetSeparateProfile() {
        guard !busy else { return }
        guard let app = selectedApplication else {
            setStatus("Select a Discord application first.", kind: .error)
            return
        }
        if !matchingRunningApplications(for: app).isEmpty {
            setStatus("Quit \(app.name) before resetting its separate profile.", kind: .warning)
            return
        }
        do {
            try DroverRuntime.removeUserDataDirectory(for: app)
            refreshAuxiliaryStatus()
            setStatus("Reset the separate Drover profile for \(app.name). You will sign in to Discord again on next launch.", kind: .success)
        } catch {
            setStatus("Could not reset the separate profile: \(error.localizedDescription)", kind: .error)
        }
    }

    // MARK: - Private Helpers

    private func matchingRunningApplications(for application: DiscordApplication) -> [NSRunningApplication] {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let sourcePath = application.url.standardizedFileURL.path
        let managedURL = DroverRuntime.expectedManagedApplicationURL(for: application)
        let managedPath = managedURL.standardizedFileURL.path
        let userDataURL = DroverRuntime.userDataDirectoryURL(for: application)

        let sourceResolvedPrefix = application.url.resolvingSymlinksInPath().path + "/"
        let managedResolvedPrefix = managedURL.resolvingSymlinksInPath().path + "/"
        let userDataResolvedPrefix = userDataURL.resolvingSymlinksInPath().path + "/"

        return NSWorkspace.shared.runningApplications.filter { running in
            guard running.processIdentifier != currentPID, !running.isTerminated else { return false }
            if let targetBundleID = application.bundleIdentifier,
               let runningBundleID = running.bundleIdentifier,
               runningBundleID == targetBundleID {
                return true
            }
            if let runningPath = running.bundleURL?.standardizedFileURL.path,
               runningPath == sourcePath || runningPath == managedPath {
                return true
            }
            if let exePath = running.executableURL?.resolvingSymlinksInPath().path {
                if exePath.hasPrefix(sourceResolvedPrefix) ||
                    exePath.hasPrefix(managedResolvedPrefix) ||
                    exePath.hasPrefix(userDataResolvedPrefix) {
                    return true
                }
            }
            return false
        }
    }

    private func terminateRunningApplications(for application: DiscordApplication) async -> Bool {
        for app in matchingRunningApplications(for: application) {
            app.terminate()
        }

        // Wait up to 4 seconds for graceful quit.
        for _ in 0..<20 {
            if matchingRunningApplications(for: application).isEmpty {
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        // Force-terminate any stubborn lingering instance and wait 1 second.
        for app in matchingRunningApplications(for: application) {
            app.forceTerminate()
        }
        for _ in 0..<5 {
            if matchingRunningApplications(for: application).isEmpty {
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        return matchingRunningApplications(for: application).isEmpty
    }

    private func validatedSettings() throws -> LaunchSettings {
        if mode == .direct {
            return LaunchSettings(
                mode: .direct,
                host: "",
                port: nil,
                authentication: false,
                login: "",
                password: "",
                packetEnabled: packetEnabled,
                debugLogging: debugLogging,
                disableGPU: disableGPU,
                signingPreference: signingPreference
            )
        }

        let validHost = try ProxyFormatting.validateProxyHost(host)
        let validPort = try ProxyFormatting.validateProxyPort(port)

        var validLogin = ""
        var validPassword = ""
        if authentication {
            (validLogin, validPassword) = try ProxyFormatting.validateCredentials(
                mode: mode,
                login: login,
                password: password
            )
        }

        return LaunchSettings(
            mode: mode,
            host: validHost,
            port: validPort,
            authentication: authentication,
            login: validLogin,
            password: validPassword,
            packetEnabled: packetEnabled,
            debugLogging: debugLogging,
            disableGPU: disableGPU,
            signingPreference: signingPreference
        )
    }

    private func loadProxySettingsFromINI() {
        let iniURL = DroverRuntime.configurationFileURL
        guard let contents = try? String(contentsOf: iniURL, encoding: .utf8) else {
            return
        }

        var inDroverSection = false
        var rawProxyValue: String?

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
                continue
            }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let section = String(trimmed.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                inDroverSection = (section == "drover")
                continue
            }
            if inDroverSection, let eq = trimmed.firstIndex(of: "=") {
                let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "proxy" {
                    rawProxyValue = trimmed[trimmed.index(after: eq)...]
                        .trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        guard let rawProxyValue else { return }
        let parsed = ParsedProxyConfig.parse(rawProxyValue)
        mode = parsed.mode
        host = parsed.host
        port = parsed.port.map(String.init) ?? ""
        authentication = parsed.authentication
        login = parsed.login
        password = parsed.password
    }

    private func seedDefaultPacketIfNeeded() {
        let destination = DroverRuntime.packetFileURL
        guard !FileManager.default.fileExists(atPath: destination.path),
              let bundled = Bundle.main.url(forResource: "drover-packet", withExtension: "bin") else {
            return
        }
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(at: bundled, to: destination)
    }

    private func updatePacketStatus() {
        if !packetEnabled {
            packetStatus = .disabled
            return
        }
        let packetURL = DroverRuntime.packetFileURL
        guard let data = try? Data(contentsOf: packetURL), !data.isEmpty else {
            packetStatus = .missing
            return
        }
        if let bundled = Bundle.main.url(forResource: "drover-packet", withExtension: "bin"),
           let bundledHash = try? SigningManager.sha256Hex(of: bundled),
           let installedHash = try? SigningManager.sha256Hex(of: packetURL),
           bundledHash == installedHash {
            packetStatus = .builtInActive(byteCount: data.count)
        } else {
            packetStatus = .customActive(byteCount: data.count)
        }
    }

    private func setStatus(_ message: String, kind: StatusKind) {
        status = message
        statusKind = kind
    }
}

// MARK: - Background Runtime Operations

enum DroverRuntime {
    static let supportDirectory: URL = FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
    )[0].appendingPathComponent("Discord Drover", isDirectory: true)

    static var configurationFileURL: URL {
        supportDirectory.appendingPathComponent("drover.ini")
    }

    static var packetFileURL: URL {
        supportDirectory.appendingPathComponent("drover-packet.bin")
    }

    static var launchLogURL: URL {
        supportDirectory.appendingPathComponent("discord-launch.log")
    }

    static var managedRootURL: URL {
        supportDirectory.appendingPathComponent("Managed", isDirectory: true)
    }

    static var userDataRootURL: URL {
        supportDirectory.appendingPathComponent("UserData", isDirectory: true)
    }

    static func expectedManagedApplicationURL(for application: DiscordApplication) -> URL {
        managedRootURL.appendingPathComponent(application.managedBundleName, isDirectory: true)
    }

    static func managedApplicationURL(for application: DiscordApplication) -> URL? {
        let managed = expectedManagedApplicationURL(for: application)
        return FileManager.default.fileExists(atPath: managed.path) ? managed : nil
    }

    static func hasManagedCopy(for application: DiscordApplication) -> Bool {
        managedApplicationURL(for: application) != nil
    }

    static func userDataDirectoryURL(for application: DiscordApplication) -> URL {
        userDataRootURL.appendingPathComponent(application.profileKey, isDirectory: true)
    }

    static func hasUserDataDirectory(for application: DiscordApplication) -> Bool {
        FileManager.default.fileExists(atPath: userDataDirectoryURL(for: application).path)
    }

    static func removeManagedCopies() throws {
        if FileManager.default.fileExists(atPath: managedRootURL.path) {
            try FileManager.default.removeItem(at: managedRootURL)
        }
    }

    static func removeUserDataDirectory(for application: DiscordApplication) throws {
        let dir = userDataDirectoryURL(for: application)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    static func readLogTail(maxLines: Int) -> String? {
        guard let contents = try? String(contentsOf: launchLogURL, encoding: .utf8) else {
            return nil
        }
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lines = trimmed.split(whereSeparator: \.isNewline).map(String.init)
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    static func prepareAndLaunch(
        application: DiscordApplication,
        settings: LaunchSettings,
        bundledShim: URL,
        bundledPacket: URL?,
        progress: @escaping @Sendable (String) -> Void
    ) throws -> LaunchResult {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        // 1. Write drover.ini
        let iniContents = "[drover]\nproxy = \(settings.iniProxyValue)\n"
        try iniContents.write(to: configurationFileURL, atomically: true, encoding: .utf8)

        // 2. Ensure bundled default packet is seeded when enabled and not yet on disk
        if settings.packetEnabled,
           !fileManager.fileExists(atPath: packetFileURL.path),
           let bundledPacket {
            try fileManager.copyItem(at: bundledPacket, to: packetFileURL)
        }

        // 3. Resolve code-signing identity
        progress("Checking code-signing certificate...")
        let resolution = try SigningManager.resolveIdentity(preference: settings.signingPreference)

        // 4. Install and sign libdrover.dylib with the EXACT SAME identity as the managed Discord bundle
        progress("Signing network shim...")
        let installedShim = supportDirectory.appendingPathComponent("libdrover.dylib")
        if fileManager.fileExists(atPath: installedShim.path) {
            try fileManager.removeItem(at: installedShim)
        }
        try fileManager.copyItem(at: bundledShim, to: installedShim)
        SigningManager.clearQuarantine(from: installedShim)
        try SigningManager.signShim(installedShim, identity: resolution.identity)

        // 5. Ensure entitlements plists exist on disk (also passed to shim for runtime Phoenix child re-signing)
        let entitlementsDir = supportDirectory.appendingPathComponent("Entitlements", isDirectory: true)
        let entitlements = try SigningManager.ensureEntitlementsFiles(in: entitlementsDir)

        // 6. Prepare or reuse Managed/<AppName>.app based on full rebuild marker
        try fileManager.createDirectory(at: managedRootURL, withIntermediateDirectories: true)
        let managedApp = expectedManagedApplicationURL(for: application)
        let markerURL = managedRootURL.appendingPathComponent(application.managedBundleName + ".drover-marker")
        let expectedMarker = try SigningManager.rebuildMarker(
            for: application.url,
            identity: resolution.identity,
            bundledShim: bundledShim
        )
        let installedMarker = try? String(contentsOf: markerURL, encoding: .utf8)

        let managedExecutableName = SigningManager.readInfoPlist(of: managedApp)?["CFBundleExecutable"] as? String
        let managedExecutableExists = managedExecutableName.map {
            fileManager.isExecutableFile(
                atPath: managedApp
                    .appendingPathComponent("Contents/MacOS", isDirectory: true)
                    .appendingPathComponent($0)
                    .path
            )
        } ?? false

        if installedMarker != expectedMarker || !fileManager.fileExists(atPath: managedApp.path) || !managedExecutableExists {
            // Remove marker first so a canceled or interrupted build never looks complete.
            try? fileManager.removeItem(at: markerURL)
            if fileManager.fileExists(atPath: managedApp.path) {
                try fileManager.removeItem(at: managedApp)
            }

            progress("Copying \(application.name) to private managed folder...")
            try SigningManager.copyBundleUsingDitto(from: application.url, to: managedApp)
            SigningManager.clearQuarantine(from: managedApp)

            try SigningManager.resignApplicationInsideOut(
                managedApp,
                identity: resolution.identity,
                entitlementsDirectory: entitlementsDir,
                progress: progress
            )

            try expectedMarker.write(to: markerURL, atomically: true, encoding: .utf8)
        }

        SigningManager.clearQuarantine(from: managedApp)

        // 7. Locate managed executable
        guard let executableName = SigningManager.readInfoPlist(of: managedApp)?["CFBundleExecutable"] as? String else {
            throw DroverError.message("The selected \(application.name) bundle does not declare CFBundleExecutable.")
        }
        let executableURL = managedApp
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executableName)
        guard fileManager.isExecutableFile(atPath: executableURL.path) else {
            throw DroverError.message("The \(application.name) executable is missing or cannot be run.")
        }

        // 8. Create separate per-version UserData directory and re-sign any downloaded Phoenix/media binaries inside it
        let userDataURL = userDataDirectoryURL(for: application)
        try fileManager.createDirectory(at: userDataURL, withIntermediateDirectories: true)
        try SigningManager.resignDownloadedBinariesIfNeeded(
            in: userDataURL,
            identity: resolution.identity,
            entitlementsURL: entitlements.full,
            progress: progress
        )

        // 9. Build launch environment (including propagation vars for Phoenix / child binaries)
        var environment = ProcessInfo.processInfo.environment
        environment["DYLD_INSERT_LIBRARIES"] = installedShim.path
        environment["DROVER_CONFIG_DIR"] = supportDirectory.path
        environment["DISCORD_USER_DATA_DIR"] = userDataURL.path
        environment["DROVER_MANAGED_ROOT"] = managedApp.path
        environment["DROVER_SIGNING_IDENTITY"] = resolution.identity.hash
        environment["DROVER_ENTITLEMENTS_PATH"] = entitlements.full.path

        if !settings.packetEnabled {
            environment["DROVER_PACKET_PATH"] = "NONE"
        } else {
            environment.removeValue(forKey: "DROVER_PACKET_PATH")
        }

        if settings.debugLogging {
            environment["DROVER_DEBUG"] = "1"
        } else {
            environment.removeValue(forKey: "DROVER_DEBUG")
        }

        if let proxy = settings.environmentProxy {
            environment["http_proxy"] = proxy
            environment["https_proxy"] = proxy
            environment["HTTP_PROXY"] = proxy
            environment["HTTPS_PROXY"] = proxy
            environment.removeValue(forKey: "no_proxy")
            environment.removeValue(forKey: "NO_PROXY")
        } else {
            environment.removeValue(forKey: "http_proxy")
            environment.removeValue(forKey: "https_proxy")
            environment.removeValue(forKey: "HTTP_PROXY")
            environment.removeValue(forKey: "HTTPS_PROXY")
        }

        // 10. Build CLI arguments (Chromium flags only for Electron bundles; Phoenix/Native uses env + system proxy hooks)
        var arguments: [String] = []
        if application.engine == .electron {
            arguments.append("--user-data-dir=\(userDataURL.path)")
            if let chromeProxy = settings.chromeProxyArgument {
                arguments.append("--proxy-server=\(chromeProxy)")
            }
            if settings.disableGPU {
                arguments.append("--disable-gpu")
            }
        }

        // 11. Prepare launch log & start Discord
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let logHeader = """
        [Discord Drover] Launch at \(timestamp)
        [Discord Drover] App: \(application.name) (\(application.version ?? "unknown"))
        [Discord Drover] Engine: \(application.engine.displayName)
        [Discord Drover] Profile: \(application.profileKey)
        [Discord Drover] Mode: \(settings.redactedSummary)
        [Discord Drover] Signing: \(resolution.identity.shortDisplayName)
        [Discord Drover] UserData: \(userDataURL.path)
        [Discord Drover] ManagedRoot: \(managedApp.path)
        [Discord Drover] Packet: \(settings.packetEnabled ? packetFileURL.path : "NONE")
        [Discord Drover] Args: \(arguments.isEmpty ? "(none)" : arguments.joined(separator: " "))
        ---
        """
        try (logHeader + "\n").write(to: launchLogURL, atomically: true, encoding: .utf8)

        let logHandle = try FileHandle(forWritingTo: launchLogURL)
        defer { try? logHandle.close() }
        try logHandle.seekToEnd()

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = managedApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle

        progress("Launching \(application.name)...")
        try process.run()

        // Monitor briefly to detect immediate startup / code-signing / Gatekeeper failures.
        for _ in 0..<20 {
            if !process.isRunning {
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        try? logHandle.synchronize()

        guard process.isRunning else {
            let reasonDetail: String
            if process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL {
                reasonDetail =
                    "\(application.name) was stopped by macOS security (SIGKILL / code signature check). " +
                    "Make sure your signing certificate is trusted for Code Signing, or open Advanced & Troubleshooting -> Create Local Certificate (or install an Apple Development certificate)."
            } else {
                reasonDetail =
                    "\(application.name) exited immediately (status \(process.terminationStatus)). " +
                    "Open Advanced & Troubleshooting -> Show Prepared Discord in Finder; if macOS blocked it, Control-click it, choose Open, quit Discord, and launch here again."
            }
            let tail = readLogTail(maxLines: 12)
            let logSnippet = tail.map { "\n\nRecent log:\n\($0)" } ?? ""
            throw DroverError.message(reasonDetail + logSnippet)
        }

        let successMessage: String
        if settings.mode == .direct {
            successMessage = "\(application.name) launched in Direct mode with UDP voice handling active."
        } else {
            successMessage = "\(application.name) launched through \(settings.mode.fullDisplayName) with UDP voice handling active."
        }

        return LaunchResult(
            message: successMessage,
            warning: resolution.warning,
            signingIdentityName: resolution.identity.shortDisplayName
        )
    }
}
