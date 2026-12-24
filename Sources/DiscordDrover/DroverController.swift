import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

enum StatusKind: Equatable, Sendable {
    case neutral
    case success
    case warning
    case error
}

struct InstallResult: Sendable {
    let message: String
    let warning: String?
    let wasFastPath: Bool
}

@MainActor
final class DroverController: ObservableObject {
    @Published var applications: [DiscordApplication] = []
    @Published var selectedApplicationPath: String = "" {
        didSet {
            guard !isInitializing else { return }
            defaults.set(selectedApplicationPath, forKey: DefaultsKey.selectedAppPath)
            pendingRunningAction = nil
            refreshInstallAndProfileStatus()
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
            persistPrefsConfIfInstalled()
        }
    }
    @Published var packetStatus: PacketStatus = .missing

    @Published var debugLogging: Bool = false {
        didSet {
            guard !isInitializing else { return }
            defaults.set(debugLogging, forKey: DefaultsKey.debugLogging)
            persistPrefsConfIfInstalled()
        }
    }

    @Published var signingIdentities: [SigningIdentity] = []
    @Published var signingPreference: SigningPreference = .automatic {
        didSet {
            guard !isInitializing else { return }
            defaults.set(signingPreference.storageValue, forKey: DefaultsKey.signingPreference)
            updateSigningSummary()
            refreshInstallAndProfileStatus()
        }
    }
    @Published var resolvedSigningSummary: String = ""
    @Published var needsSigningCertificate: Bool = false

    @Published var installState: DroverInstallState = .notInstalled
    @Published var status: String = ""
    @Published var statusKind: StatusKind = .neutral
    @Published var busy: Bool = false
    @Published var busyMessage: String = ""
    @Published var pendingRunningAction: PendingDiscordAction? = nil
    @Published var runningDiscordName: String = ""

    @Published var hasSeparateProfile: Bool = false
    @Published var hasBackup: Bool = false
    @Published var hasBundledDefaultPacket: Bool = false

    private let defaults = UserDefaults.standard
    private let supportDirectory = DroverRuntime.supportDirectory
    private var isInitializing = true

    private enum DefaultsKey {
        static let selectedAppPath = "drover.selectedAppPath"
        static let customDiscordAppPaths = "customDiscordAppPaths"
        static let packetEnabled = "drover.packetEnabled"
        static let debugLogging = "drover.debugLogging"
        static let signingPreference = "drover.signingPreference"
    }

    init() {
        hasBundledDefaultPacket = Bundle.main.url(forResource: "drover-packet", withExtension: "bin") != nil

        let prefs = DroverRuntime.readPrefsConf()
        if let rawPacket = prefs["packet_enabled"] {
            packetEnabled = (rawPacket != "0")
        } else if defaults.object(forKey: DefaultsKey.packetEnabled) != nil {
            packetEnabled = defaults.bool(forKey: DefaultsKey.packetEnabled)
        } else {
            packetEnabled = true
        }

        if let rawDebug = prefs["debug"] {
            debugLogging = (rawDebug == "1")
        } else if defaults.object(forKey: DefaultsKey.debugLogging) != nil {
            debugLogging = defaults.bool(forKey: DefaultsKey.debugLogging)
        } else {
            // OFF by default for zero logging overhead and maximum performance.
            debugLogging = false
        }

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
        refreshInstallAndProfileStatus()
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

    var primaryActionTitle: String {
        switch installState {
        case .notInstalled:
            return "Install"
        case .installed(_, let needsReinstall):
            return needsReinstall ? "Reinstall" : "Save Settings"
        }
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
        refreshInstallAndProfileStatus()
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
        refreshInstallAndProfileStatus()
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

    func refreshInstallAndProfileStatus() {
        guard let app = selectedApplication else {
            installState = .notInstalled
            hasSeparateProfile = false
            hasBackup = false
            return
        }

        let bundledShim = Bundle.main.url(forResource: "libdrover", withExtension: "dylib")
        let bundledLauncher = Bundle.main.url(forResource: "drover-launcher", withExtension: nil)
        let resolvedIdentity = (try? SigningManager.resolveIdentity(
            preference: signingPreference,
            availableIdentities: signingIdentities
        ))?.identity

        installState = SigningManager.inspectInstallState(
            for: app,
            bundledShim: bundledShim,
            bundledLauncher: bundledLauncher,
            expectedIdentity: resolvedIdentity,
            supportDirectory: supportDirectory
        )
        hasSeparateProfile = DroverRuntime.hasUserDataDirectory(for: app)
        hasBackup = DroverRuntime.hasBackup(for: app)
    }

    // MARK: - Install / Save Settings / Uninstall / Open Discord

    func installOrUpdate(forceReinstall: Bool = false, quitRunningIfNeeded: Bool = false) {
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
        guard let bundledLauncher = Bundle.main.url(forResource: "drover-launcher", withExtension: nil) else {
            setStatus("The bundled launcher (drover-launcher) is missing. Rebuild Discord Drover with Scripts/build-app.sh.", kind: .error)
            return
        }
        let bundledPacket = Bundle.main.url(forResource: "drover-packet", withExtension: "bin")

        refreshInstallAndProfileStatus()
        let needsFullPatch = forceReinstall || !installState.isInstalled || installState.needsReinstall
        let runningApps = matchingRunningApplications(for: application)

        if needsFullPatch && !runningApps.isEmpty && !quitRunningIfNeeded {
            let isReinstall = forceReinstall || installState.isInstalled
            runningDiscordName = application.name
            pendingRunningAction = .install(forceReinstall: isReinstall)
            setStatus(
                "\(application.name) is currently running. Click \"Quit \(application.name) & \(isReinstall ? "Reinstall" : "Install")\" to update it safely.",
                kind: .warning
            )
            return
        }

        pendingRunningAction = nil
        busy = true
        status = ""
        statusKind = .neutral

        let isDiscordCurrentlyRunning = !runningApps.isEmpty

        Task {
            if needsFullPatch && isDiscordCurrentlyRunning {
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

            if !needsFullPatch && isDiscordCurrentlyRunning {
                // Verify signature off the main thread before allowing the fast path while Discord is running.
                busyMessage = "Verifying existing installation..."
                let sigValid = await Task.detached(priority: .userInitiated) {
                    SigningManager.verifyDeepStrictSignature(of: application.url)
                }.value
                if !sigValid {
                    busy = false
                    busyMessage = ""
                    runningDiscordName = application.name
                    pendingRunningAction = .install(forceReinstall: true)
                    setStatus(
                        "\(application.name) needs a full reinstall, and is currently running. Click \"Quit \(application.name) & Reinstall\" to continue.",
                        kind: .warning
                    )
                    return
                }
            }

            let legacyManagedInUse = hasRunningProcessInsideLegacyManaged()
            busyMessage = needsFullPatch ? "Installing Drover into \(application.name)..." : "Saving settings..."

            let updateProgress: @Sendable (String) -> Void = { [weak self] step in
                Task { @MainActor in
                    if self?.busy == true {
                        self?.busyMessage = step
                    }
                }
            }

            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try DroverRuntime.install(
                        application: application,
                        settings: settings,
                        bundledShim: bundledShim,
                        bundledLauncher: bundledLauncher,
                        bundledPacket: bundledPacket,
                        forceReinstall: forceReinstall,
                        canRemoveLegacyManaged: !legacyManagedInUse,
                        progress: updateProgress
                    )
                }.value

                refreshSigningIdentities()
                updatePacketStatus()
                refreshInstallAndProfileStatus()

                var finalMessage = result.message
                if result.wasFastPath && !matchingRunningApplications(for: application).isEmpty {
                    finalMessage += " Restart \(application.name) if you changed proxy settings."
                }
                if let warning = result.warning {
                    finalMessage += "\n\(warning)"
                }
                setStatus(finalMessage, kind: .success)
            } catch let error as DroverError {
                refreshSigningIdentities()
                refreshInstallAndProfileStatus()
                if error.isSigningCertificateRequired {
                    needsSigningCertificate = true
                }
                setStatus(error.localizedDescription, kind: .error)
            } catch {
                refreshInstallAndProfileStatus()
                setStatus(error.localizedDescription, kind: .error)
            }

            busy = false
            busyMessage = ""
        }
    }

    func uninstall(quitRunningIfNeeded: Bool = false) {
        guard !busy else { return }

        guard let application = selectedApplication else {
            setStatus("Select a Discord application first.", kind: .error)
            return
        }

        let runningApps = matchingRunningApplications(for: application)
        if !runningApps.isEmpty && !quitRunningIfNeeded {
            runningDiscordName = application.name
            pendingRunningAction = .uninstall
            setStatus(
                "\(application.name) is currently running. Click \"Quit \(application.name) & Uninstall\" to restore the original app.",
                kind: .warning
            )
            return
        }

        pendingRunningAction = nil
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

            busyMessage = "Restoring original \(application.name)..."
            let updateProgress: @Sendable (String) -> Void = { [weak self] step in
                Task { @MainActor in
                    if self?.busy == true {
                        self?.busyMessage = step
                    }
                }
            }

            do {
                let message = try await Task.detached(priority: .userInitiated) {
                    try DroverRuntime.uninstall(application: application, progress: updateProgress)
                }.value

                refreshInstallAndProfileStatus()
                setStatus(message, kind: .success)
            } catch {
                refreshInstallAndProfileStatus()
                setStatus(error.localizedDescription, kind: .error)
            }

            busy = false
            busyMessage = ""
        }
    }

    func proceedWithPendingRunningAction() {
        guard let action = pendingRunningAction else { return }
        switch action {
        case .install(let forceReinstall):
            installOrUpdate(forceReinstall: forceReinstall, quitRunningIfNeeded: true)
        case .uninstall:
            uninstall(quitRunningIfNeeded: true)
        }
    }

    func dismissRunningDiscordPrompt() {
        pendingRunningAction = nil
        if statusKind == .warning {
            status = ""
            statusKind = .neutral
        }
    }

    func openDiscord() {
        guard let app = selectedApplication else {
            setStatus("Select a Discord application first.", kind: .error)
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.openApplication(at: app.url, configuration: configuration) { [weak self] _, error in
            let errorMessage = error?.localizedDescription
            Task { @MainActor in
                if let errorMessage {
                    self?.setStatus("Could not open \(app.name): \(errorMessage)", kind: .error)
                } else {
                    self?.setStatus("Opened \(app.name). You can close Discord Drover now.", kind: .success)
                }
            }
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
                refreshInstallAndProfileStatus()
                setStatus(
                    "Created and trusted \"\(identity.name)\". Click \(primaryActionTitle) to continue.",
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
            persistPrefsConfIfInstalled()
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
            persistPrefsConfIfInstalled()
            setStatus("Restored the built-in UDP voice packet.", kind: .success)
        } catch {
            setStatus("Could not restore the built-in packet: \(error.localizedDescription)", kind: .error)
        }
    }

    func removeCustomPacket() {
        try? FileManager.default.removeItem(at: DroverRuntime.packetFileURL)
        packetEnabled = false
        updatePacketStatus()
        persistPrefsConfIfInstalled()
        setStatus("Disabled and removed the UDP packet file.", kind: .neutral)
    }

    // MARK: - Maintenance & Diagnostics

    func openSupportFolder() {
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(supportDirectory)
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
        let installConfigSummary: String
        if let app = selectedApplication {
            selectedSummary = "\(app.name) (\(app.version ?? "unknown"), \(app.engine.displayName), profile=\(app.profileKey)) at \(app.path)"
            let conf = SigningManager.readInstallConfig(in: app.url)
            if conf.isEmpty {
                installConfigSummary = "None"
            } else {
                installConfigSummary = conf.keys.sorted().map { "\($0)=\(conf[$0] ?? "")" }.joined(separator: ", ")
            }
        } else {
            selectedSummary = "None detected"
            installConfigSummary = "None"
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

        let report = """
        === Discord Drover macOS Diagnostics ===
        App Version: \(appVersion) (\(appBuild))
        macOS Version: \(SigningManager.currentMacOSVersionString)
        Architecture: \(arch)
        Selected Discord: \(selectedSummary)
        Install State: \(installState.badgeText)
        Install Config: \(installConfigSummary)
        Stock Backup Present: \(hasBackup)
        Separate Profile Present: \(hasSeparateProfile)
        Mode: \(proxySummary)
        UDP Packet: \(packetStatus.summaryText)
        Debug Logging: \(debugLogging)
        Signing Preference: \(signingPreference.storageValue)
        Resolved Signing: \(resolvedSigningSummary)
        Support Directory: \(supportDirectory.path)
        Available Code-Signing Identities:
        \(identitiesText)
        """

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        setStatus("Copied privacy-safe diagnostics to clipboard (proxy passwords redacted).", kind: .success)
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
            refreshInstallAndProfileStatus()
            setStatus("Reset the separate Drover profile for \(app.name). You will sign in to Discord again on next open.", kind: .success)
        } catch {
            setStatus("Could not reset the separate profile: \(error.localizedDescription)", kind: .error)
        }
    }

    // MARK: - Private Helpers

    private func matchingRunningApplications(for application: DiscordApplication) -> [NSRunningApplication] {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let sourcePath = application.url.standardizedFileURL.path
        let userDataURL = DroverRuntime.userDataDirectoryURL(for: application)
        let sourceResolvedPrefix = application.url.resolvingSymlinksInPath().path + "/"
        let userDataResolvedPrefix = userDataURL.resolvingSymlinksInPath().path + "/"

        return NSWorkspace.shared.runningApplications.filter { running in
            guard running.processIdentifier != currentPID, !running.isTerminated else { return false }
            if let targetBundleID = application.bundleIdentifier,
               let runningBundleID = running.bundleIdentifier,
               runningBundleID == targetBundleID {
                return true
            }
            if let runningPath = running.bundleURL?.standardizedFileURL.path,
               runningPath == sourcePath {
                return true
            }
            if let exePath = running.executableURL?.resolvingSymlinksInPath().path {
                if exePath.hasPrefix(sourceResolvedPrefix) || exePath.hasPrefix(userDataResolvedPrefix) {
                    return true
                }
            }
            return false
        }
    }

    private func hasRunningProcessInsideLegacyManaged() -> Bool {
        let legacyManaged = DroverRuntime.legacyManagedRootURL
        guard FileManager.default.fileExists(atPath: legacyManaged.path) else {
            return false
        }
        let prefix = legacyManaged.resolvingSymlinksInPath().path + "/"
        return NSWorkspace.shared.runningApplications.contains { running in
            guard !running.isTerminated else { return false }
            if let bundlePath = running.bundleURL?.resolvingSymlinksInPath().path, bundlePath.hasPrefix(prefix) {
                return true
            }
            if let exePath = running.executableURL?.resolvingSymlinksInPath().path, exePath.hasPrefix(prefix) {
                return true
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
            signingPreference: signingPreference
        )
    }

    private func persistPrefsConfIfInstalled() {
        guard installState.isInstalled else { return }
        try? DroverRuntime.writePrefsConf(packetEnabled: packetEnabled, debugLogging: debugLogging)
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

// MARK: - Background In-Place Installer / Uninstaller Runtime

enum DroverRuntime {
    static let supportDirectory: URL = FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
    )[0].appendingPathComponent("Discord Drover", isDirectory: true)

    static var configurationFileURL: URL {
        supportDirectory.appendingPathComponent("drover.ini")
    }

    static var prefsConfURL: URL {
        supportDirectory.appendingPathComponent("drover-prefs.conf")
    }

    static var packetFileURL: URL {
        supportDirectory.appendingPathComponent("drover-packet.bin")
    }

    static var backupsRootURL: URL {
        supportDirectory.appendingPathComponent("Backups", isDirectory: true)
    }

    static var userDataRootURL: URL {
        supportDirectory.appendingPathComponent("UserData", isDirectory: true)
    }

    static var entitlementsDirectoryURL: URL {
        supportDirectory.appendingPathComponent("Entitlements", isDirectory: true)
    }

    static var stagingRootURL: URL {
        supportDirectory.appendingPathComponent("Staging", isDirectory: true)
    }

    /// Obsolete v1.x managed copy directory (cleaned up safely on v2 install while preserving `UserData/`).
    static var legacyManagedRootURL: URL {
        supportDirectory.appendingPathComponent("Managed", isDirectory: true)
    }

    static func backupApplicationURL(for application: DiscordApplication) -> URL {
        backupsRootURL.appendingPathComponent(application.profileKey + ".app", isDirectory: true)
    }

    static func hasBackup(for application: DiscordApplication) -> Bool {
        FileManager.default.fileExists(atPath: backupApplicationURL(for: application).path)
    }

    static func userDataDirectoryURL(for application: DiscordApplication) -> URL {
        userDataRootURL.appendingPathComponent(application.profileKey, isDirectory: true)
    }

    static func hasUserDataDirectory(for application: DiscordApplication) -> Bool {
        FileManager.default.fileExists(atPath: userDataDirectoryURL(for: application).path)
    }

    static func removeUserDataDirectory(for application: DiscordApplication) throws {
        let dir = userDataDirectoryURL(for: application)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    static func readPrefsConf() -> [String: String] {
        guard let text = try? String(contentsOf: prefsConfURL, encoding: .utf8) else {
            return [:]
        }
        var values: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") {
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                values[key] = value
            }
        }
        return values
    }

    static func writePrefsConf(packetEnabled: Bool, debugLogging: Bool) throws {
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let content = "packet_enabled=\(packetEnabled ? 1 : 0)\ndebug=\(debugLogging ? 1 : 0)\n"
        try content.write(to: prefsConfURL, atomically: true, encoding: .utf8)
    }

    // MARK: - In-Place Install / Settings Update

    static func install(
        application: DiscordApplication,
        settings: LaunchSettings,
        bundledShim: URL,
        bundledLauncher: URL,
        bundledPacket: URL?,
        forceReinstall: Bool,
        canRemoveLegacyManaged: Bool,
        progress: @escaping @Sendable (String) -> Void
    ) throws -> InstallResult {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)

        // 1. Write mutable user config outside the app bundle (so future settings changes need zero re-signing)
        let iniContents = "[drover]\nproxy = \(settings.iniProxyValue)\n"
        try iniContents.write(to: configurationFileURL, atomically: true, encoding: .utf8)
        try writePrefsConf(packetEnabled: settings.packetEnabled, debugLogging: settings.debugLogging)

        // 2. Seed built-in drover-packet.bin on first run when enabled
        if settings.packetEnabled,
           !fileManager.fileExists(atPath: packetFileURL.path),
           let bundledPacket {
            try fileManager.copyItem(at: bundledPacket, to: packetFileURL)
        }

        // 3. Ensure entitlements files exist (also used at runtime by DroverShim for downloaded Phoenix children)
        let entitlements = try SigningManager.ensureEntitlementsFiles(in: entitlementsDirectoryURL)

        // 4. Resolve signing identity
        progress("Checking code-signing certificate...")
        let resolution = try SigningManager.resolveIdentity(preference: settings.signingPreference)

        // 5. Check FAST PATH: already installed with matching shim/launcher hashes, matching identity, and valid signature
        if !forceReinstall {
            let state = SigningManager.inspectInstallState(
                for: application,
                bundledShim: bundledShim,
                bundledLauncher: bundledLauncher,
                expectedIdentity: resolution.identity,
                supportDirectory: supportDirectory
            )
            if case .installed(_, let needsReinstall) = state,
               !needsReinstall,
               SigningManager.verifyDeepStrictSignature(of: application.url) {
                let userDataURL = userDataDirectoryURL(for: application)
                try fileManager.createDirectory(at: userDataURL, withIntermediateDirectories: true)
                try SigningManager.resignDownloadedBinariesIfNeeded(
                    in: userDataURL,
                    identity: resolution.identity,
                    entitlementsURL: entitlements.full,
                    progress: progress
                )
                cleanupLegacyManagedIfSafe(canRemove: canRemoveLegacyManaged)
                return InstallResult(
                    message: "Settings saved for \(application.name) (\(settings.mode.fullDisplayName)).",
                    warning: resolution.warning,
                    wasFastPath: true
                )
            }
        }

        // 6. FULL IN-PLACE INSTALL / REINSTALL PATH
        guard let executableName = SigningManager.readInfoPlist(of: application.url)?["CFBundleExecutable"] as? String,
              !executableName.isEmpty else {
            throw DroverError.message("The selected \(application.name) bundle does not declare CFBundleExecutable.")
        }

        let targetExeURL = application.url
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executableName)
        guard fileManager.fileExists(atPath: targetExeURL.path) else {
            throw DroverError.message("The executable inside \(application.name) is missing.")
        }

        let targetIsStock = !SigningManager.isDroverLauncherBinary(targetExeURL)
        let backupURL = backupApplicationURL(for: application)

        // Save zero-cost APFS clone backup whenever installing over an unmodified stock Discord app
        if targetIsStock {
            progress("Saving instant backup of unmodified \(application.name)...")
            try SigningManager.cloneBundle(from: application.url, to: backupURL)

            let backupExeURL = backupURL
                .appendingPathComponent("Contents/MacOS", isDirectory: true)
                .appendingPathComponent(executableName)
            guard fileManager.isExecutableFile(atPath: backupExeURL.path),
                  !SigningManager.isDroverLauncherBinary(backupExeURL) else {
                throw DroverError.message("Backup verification failed before patching \(application.name). Your app was not modified.")
            }
        }

        let shimHash = try SigningManager.sha256Hex(of: bundledShim)
        let launcherHash = try SigningManager.sha256Hex(of: bundledLauncher)

        let parentDir = application.url.deletingLastPathComponent()
        let canStageAndSwapDirectly =
            fileManager.isWritableFile(atPath: parentDir.path) &&
            fileManager.isWritableFile(atPath: application.url.path)

        if canStageAndSwapDirectly {
            // Stage via zero-cost APFS clone next to target so canceled/failed codesign never corrupts Discord.app.
            let stagedApp = parentDir.appendingPathComponent(
                ".\(application.url.lastPathComponent).drover-stage-\(UUID().uuidString)",
                isDirectory: true
            )
            let oldApp = parentDir.appendingPathComponent(
                ".\(application.url.lastPathComponent).drover-old-\(UUID().uuidString)",
                isDirectory: true
            )
            defer {
                if fileManager.fileExists(atPath: stagedApp.path) {
                    try? fileManager.removeItem(at: stagedApp)
                }
            }

            progress("Preparing \(application.name)...")
            try SigningManager.cloneBundle(from: application.url, to: stagedApp)

            try patchAndSignBundleInPlace(
                bundleURL: stagedApp,
                executableName: executableName,
                profileKey: application.profileKey,
                identity: resolution.identity,
                bundledShim: bundledShim,
                bundledLauncher: bundledLauncher,
                shimHash: shimHash,
                launcherHash: launcherHash,
                progress: progress
            )

            try fileManager.moveItem(at: application.url, to: oldApp)
            do {
                try fileManager.moveItem(at: stagedApp, to: application.url)
            } catch {
                try? fileManager.moveItem(at: oldApp, to: application.url)
                throw DroverError.message("Could not update \(application.name): \(error.localizedDescription)")
            }
            try? fileManager.removeItem(at: oldApp)
        } else if SigningManager.isBundleDirectlyWritable(application.url) {
            try patchAndSignBundleInPlace(
                bundleURL: application.url,
                executableName: executableName,
                profileKey: application.profileKey,
                identity: resolution.identity,
                bundledShim: bundledShim,
                bundledLauncher: bundledLauncher,
                shimHash: shimHash,
                launcherHash: launcherHash,
                progress: progress
            )
        } else {
            // Target bundle is owned by another user / root (e.g. MDM /Applications):
            // Stage & sign under user ownership (so user's login.keychain-db is accessible to codesign),
            // then atomically swap into place with a single macOS administrator prompt.
            try fileManager.createDirectory(at: stagingRootURL, withIntermediateDirectories: true)
            let stagingDir = stagingRootURL.appendingPathComponent("install-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            defer {
                try? fileManager.removeItem(at: stagingDir)
            }

            let stagedApp = stagingDir.appendingPathComponent(application.url.lastPathComponent, isDirectory: true)
            progress("Preparing staged copy of \(application.name)...")
            try SigningManager.cloneBundle(from: application.url, to: stagedApp)

            try patchAndSignBundleInPlace(
                bundleURL: stagedApp,
                executableName: executableName,
                profileKey: application.profileKey,
                identity: resolution.identity,
                bundledShim: bundledShim,
                bundledLauncher: bundledLauncher,
                shimHash: shimHash,
                launcherHash: launcherHash,
                progress: progress
            )

            progress("Requesting administrator permission to update \(application.name)...")
            try swapBundleWithElevation(stagedBundle: stagedApp, targetBundle: application.url)
        }

        // 7. Create per-version UserData folder and re-sign any existing downloaded Phoenix/media binaries inside it
        let userDataURL = userDataDirectoryURL(for: application)
        try fileManager.createDirectory(at: userDataURL, withIntermediateDirectories: true)
        try SigningManager.resignDownloadedBinariesIfNeeded(
            in: userDataURL,
            identity: resolution.identity,
            entitlementsURL: entitlements.full,
            progress: progress
        )

        // 8. Remove obsolete v1.x Managed/ folder if unused
        cleanupLegacyManagedIfSafe(canRemove: canRemoveLegacyManaged)

        return InstallResult(
            message: "Installed! Open \(application.name) normally from your Dock or Applications — you can close Discord Drover now.",
            warning: resolution.warning,
            wasFastPath: false
        )
    }

    private static func patchAndSignBundleInPlace(
        bundleURL: URL,
        executableName: String,
        profileKey: String,
        identity: SigningIdentity,
        bundledShim: URL,
        bundledLauncher: URL,
        shimHash: String,
        launcherHash: String,
        progress: @escaping @Sendable (String) -> Void
    ) throws {
        let fileManager = FileManager.default
        let macOSDir = bundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let exeURL = macOSDir.appendingPathComponent(executableName)
        let origURL = macOSDir.appendingPathComponent(executableName + "_orig")

        progress("Installing launcher and network shim...")

        // SAFETY GUARD: NEVER overwrite `<exe>_orig` with our own launcher binary.
        if !SigningManager.isDroverLauncherBinary(exeURL) {
            if fileManager.fileExists(atPath: origURL.path) {
                try fileManager.removeItem(at: origURL)
            }
            try fileManager.moveItem(at: exeURL, to: origURL)
        } else {
            guard fileManager.isExecutableFile(atPath: origURL.path),
                  !SigningManager.isDroverLauncherBinary(origURL) else {
                throw DroverError.message(
                    "\(bundleURL.lastPathComponent) appears to have a damaged prior Drover install (missing original binary). " +
                    "Use Uninstall or reinstall Discord from discord.com/download."
                )
            }
            try fileManager.removeItem(at: exeURL)
        }

        try fileManager.copyItem(at: bundledLauncher, to: exeURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)

        let frameworksDir = bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        try fileManager.createDirectory(at: frameworksDir, withIntermediateDirectories: true)
        let destShim = frameworksDir.appendingPathComponent("libdrover.dylib")
        if fileManager.fileExists(atPath: destShim.path) {
            try fileManager.removeItem(at: destShim)
        }
        try fileManager.copyItem(at: bundledShim, to: destShim)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destShim.path)

        // Write drover-install.conf BEFORE code-signing so _CodeSignature/CodeResources seals it cleanly.
        let resourcesDir = bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fileManager.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        let installConfURL = SigningManager.installConfigURL(in: bundleURL)
        let installConf = """
        profile_key=\(profileKey)
        signing_identity=\(identity.hash)
        config_dir=\(supportDirectory.path)
        shim_sha256=\(shimHash)
        launcher_sha256=\(launcherHash)
        """
        try (installConf + "\n").write(to: installConfURL, atomically: true, encoding: .utf8)

        SigningManager.clearQuarantine(from: bundleURL)

        // Inside-out sign entire bundle: libdrover.dylib, `<exe>_orig` + helpers, frameworks, nested apps, and main bundle.
        try SigningManager.resignApplicationInsideOut(
            bundleURL,
            identity: identity,
            entitlementsDirectory: entitlementsDirectoryURL,
            progress: progress
        )

        SigningManager.clearQuarantine(from: bundleURL)

        progress("Verifying code signature...")
        try SigningManager.assertDeepStrictSignature(of: bundleURL)
    }

    // MARK: - Clean Atomic Uninstall

    static func uninstall(
        application: DiscordApplication,
        progress: @escaping @Sendable (String) -> Void
    ) throws -> String {
        let fileManager = FileManager.default
        let backupURL = backupApplicationURL(for: application)

        guard let executableName = SigningManager.readInfoPlist(of: application.url)?["CFBundleExecutable"] as? String,
              !executableName.isEmpty else {
            throw DroverError.message("The selected \(application.name) bundle does not declare CFBundleExecutable.")
        }

        // Preferred path: atomically restore unmodified stock Discord backup
        if fileManager.fileExists(atPath: backupURL.path) {
            let backupExe = backupURL
                .appendingPathComponent("Contents/MacOS", isDirectory: true)
                .appendingPathComponent(executableName)
            if fileManager.isExecutableFile(atPath: backupExe.path),
               !SigningManager.isDroverLauncherBinary(backupExe) {
                progress("Restoring original \(application.name) from backup...")

                let parentDir = application.url.deletingLastPathComponent()
                let canSwapDirectly =
                    fileManager.isWritableFile(atPath: parentDir.path) &&
                    fileManager.isWritableFile(atPath: application.url.path)

                if canSwapDirectly {
                    let staged = parentDir.appendingPathComponent(
                        ".\(application.url.lastPathComponent).drover-restore-\(UUID().uuidString)",
                        isDirectory: true
                    )
                    let old = parentDir.appendingPathComponent(
                        ".\(application.url.lastPathComponent).drover-old-\(UUID().uuidString)",
                        isDirectory: true
                    )
                    defer {
                        if fileManager.fileExists(atPath: staged.path) {
                            try? fileManager.removeItem(at: staged)
                        }
                    }

                    try SigningManager.cloneBundle(from: backupURL, to: staged)
                    try fileManager.moveItem(at: application.url, to: old)
                    do {
                        try fileManager.moveItem(at: staged, to: application.url)
                    } catch {
                        // Roll back so Discord is never left missing.
                        try? fileManager.moveItem(at: old, to: application.url)
                        throw DroverError.message("Could not restore \(application.name): \(error.localizedDescription)")
                    }
                    try? fileManager.removeItem(at: old)
                } else {
                    try fileManager.createDirectory(at: stagingRootURL, withIntermediateDirectories: true)
                    let stagingDir = stagingRootURL.appendingPathComponent("restore-\(UUID().uuidString)", isDirectory: true)
                    try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                    defer {
                        try? fileManager.removeItem(at: stagingDir)
                    }

                    let staged = stagingDir.appendingPathComponent(application.url.lastPathComponent, isDirectory: true)
                    try SigningManager.cloneBundle(from: backupURL, to: staged)
                    progress("Requesting administrator permission to restore \(application.name)...")
                    try swapBundleWithElevation(stagedBundle: staged, targetBundle: application.url)
                }

                // Remove backup only after original bundle is cleanly back in place.
                try? fileManager.removeItem(at: backupURL)
                return "Uninstalled Drover from \(application.name) and restored the original unmodified Discord app."
            }
        }

        // Fallback path when no backup exists: restore `<exe>_orig` and remove injected files.
        let macOSDir = application.url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let exeURL = macOSDir.appendingPathComponent(executableName)
        let origURL = macOSDir.appendingPathComponent(executableName + "_orig")
        let shimURL = SigningManager.installedShimURL(in: application.url)
        let installConfURL = SigningManager.installConfigURL(in: application.url)

        guard fileManager.isExecutableFile(atPath: origURL.path),
              !SigningManager.isDroverLauncherBinary(origURL) else {
            throw DroverError.message(
                "No backup or original executable (\(executableName)_orig) was found in \(application.name). " +
                "If Drover is already removed, no further action is needed; otherwise redownload Discord from discord.com/download."
            )
        }

        progress("Restoring original \(executableName) executable...")

        if SigningManager.isBundleDirectlyWritable(application.url) {
            if fileManager.fileExists(atPath: exeURL.path) {
                try fileManager.removeItem(at: exeURL)
            }
            try fileManager.moveItem(at: origURL, to: exeURL)
            try? fileManager.removeItem(at: shimURL)
            try? fileManager.removeItem(at: installConfURL)
        } else {
            let cmd = [
                "set -e",
                "mv -f \(SigningManager.shellSingleQuote(origURL.path)) \(SigningManager.shellSingleQuote(exeURL.path))",
                "rm -f \(SigningManager.shellSingleQuote(shimURL.path)) \(SigningManager.shellSingleQuote(installConfURL.path))"
            ].joined(separator: "; ")
            try SigningManager.runElevatedShellScript(cmd)
        }

        if SigningManager.verifyDeepStrictSignature(of: application.url) {
            return "Uninstalled Drover from \(application.name)."
        }
        return "Removed Drover files from \(application.name) (no stock backup was present). If macOS asks to verify Discord, redownload it from discord.com/download."
    }

    private static func swapBundleWithElevation(stagedBundle: URL, targetBundle: URL) throws {
        let parent = targetBundle.deletingLastPathComponent()
        let oldBundle = parent.appendingPathComponent(
            ".\(targetBundle.lastPathComponent).drover-old-\(UUID().uuidString)",
            isDirectory: true
        )

        let qTarget = SigningManager.shellSingleQuote(targetBundle.path)
        let qStaged = SigningManager.shellSingleQuote(stagedBundle.path)
        let qOld = SigningManager.shellSingleQuote(oldBundle.path)

        let shellCommand = """
        set -e
        mv \(qTarget) \(qOld)
        if ! mv \(qStaged) \(qTarget); then
            mv \(qOld) \(qTarget)
            exit 1
        fi
        rm -rf \(qOld)
        """
        try SigningManager.runElevatedShellScript(shellCommand)
    }

    private static func cleanupLegacyManagedIfSafe(canRemove: Bool) {
        guard canRemove else { return }
        let legacy = legacyManagedRootURL
        if FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.removeItem(at: legacy)
        }
    }
}
