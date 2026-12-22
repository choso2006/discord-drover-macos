import AppKit
import Combine
import Darwin
import Foundation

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
        let homeApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        let roots: [(URL, Bool)] = [
            (URL(fileURLWithPath: "/Applications", isDirectory: true), false),
            (homeApps, true)
        ]
        let candidates = ["Discord.app", "Discord Canary.app", "Discord PTB.app"]

        var found: [DiscordApplication] = []
        var seenPaths = Set<String>()

        for (root, isUserRoot) in roots {
            for bundleName in candidates {
                let url = root.appendingPathComponent(bundleName, isDirectory: true)
                let standardized = url.standardizedFileURL.path
                guard FileManager.default.fileExists(atPath: standardized),
                      seenPaths.insert(standardized).inserted else {
                    continue
                }
                let info = SigningManager.readInfoPlist(of: url)
                let version = info?["CFBundleShortVersionString"] as? String
                let bundleID = info?["CFBundleIdentifier"] as? String
                let app = DiscordApplication(
                    name: bundleName.replacingOccurrences(of: ".app", with: ""),
                    path: standardized,
                    bundleIdentifier: bundleID,
                    version: version,
                    isInUserApplications: isUserRoot
                )
                found.append(app)
            }
        }

        applications = found
        if !applications.contains(where: { $0.path == selectedApplicationPath }) {
            selectedApplicationPath = applications.first?.path ?? ""
        }
        refreshAuxiliaryStatus()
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
            canRevealManagedCopy = DroverRuntime.hasManagedCopy(for: app.url)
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
              let managedURL = DroverRuntime.managedApplicationURL(for: app.url) else {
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
            selectedSummary = "\(app.name) (\(app.version ?? "unknown")) at \(app.path)"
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
        let managedPath = DroverRuntime.expectedManagedApplicationURL(for: application.url).standardizedFileURL.path

        return NSWorkspace.shared.runningApplications.filter { running in
            guard running.processIdentifier != currentPID, !running.isTerminated else { return false }
            if let targetBundleID = application.bundleIdentifier,
               let runningBundleID = running.bundleIdentifier,
               runningBundleID == targetBundleID {
                return true
            }
            if let runningPath = running.bundleURL?.standardizedFileURL.path {
                return runningPath == sourcePath || runningPath == managedPath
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

    static func expectedManagedApplicationURL(for sourceApplication: URL) -> URL {
        managedRootURL.appendingPathComponent(sourceApplication.lastPathComponent, isDirectory: true)
    }

    static func managedApplicationURL(for sourceApplication: URL) -> URL? {
        let managed = expectedManagedApplicationURL(for: sourceApplication)
        return FileManager.default.fileExists(atPath: managed.path) ? managed : nil
    }

    static func hasManagedCopy(for sourceApplication: URL) -> Bool {
        managedApplicationURL(for: sourceApplication) != nil
    }

    static func userDataDirectoryURL(for application: DiscordApplication) -> URL {
        userDataRootURL.appendingPathComponent(application.channelFolderName, isDirectory: true)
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

        // 5. Prepare or reuse Managed/<AppName>.app based on full rebuild marker
        try fileManager.createDirectory(at: managedRootURL, withIntermediateDirectories: true)
        let managedApp = expectedManagedApplicationURL(for: application.url)
        let markerURL = managedRootURL.appendingPathComponent(application.url.lastPathComponent + ".drover-marker")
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

            let entitlementsDir = supportDirectory.appendingPathComponent("Entitlements", isDirectory: true)
            try SigningManager.resignApplicationInsideOut(
                managedApp,
                identity: resolution.identity,
                entitlementsDirectory: entitlementsDir,
                progress: progress
            )

            try expectedMarker.write(to: markerURL, atomically: true, encoding: .utf8)
        }

        SigningManager.clearQuarantine(from: managedApp)

        // 6. Locate managed executable
        guard let executableName = SigningManager.readInfoPlist(of: managedApp)?["CFBundleExecutable"] as? String else {
            throw DroverError.message("The selected \(application.name) bundle does not declare CFBundleExecutable.")
        }
        let executableURL = managedApp
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executableName)
        guard fileManager.isExecutableFile(atPath: executableURL.path) else {
            throw DroverError.message("The \(application.name) executable is missing or cannot be run.")
        }

        // 7. Create separate per-channel UserData directory (required for re-signed Discord on modern macOS)
        let userDataURL = userDataDirectoryURL(for: application)
        try fileManager.createDirectory(at: userDataURL, withIntermediateDirectories: true)

        // 8. Build launch environment
        var environment = ProcessInfo.processInfo.environment
        environment["DYLD_INSERT_LIBRARIES"] = installedShim.path
        environment["DROVER_CONFIG_DIR"] = supportDirectory.path
        environment["DISCORD_USER_DATA_DIR"] = userDataURL.path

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

        // 9. Build CLI arguments
        var arguments = ["--user-data-dir=\(userDataURL.path)"]
        if let chromeProxy = settings.chromeProxyArgument {
            arguments.append("--proxy-server=\(chromeProxy)")
        }
        if settings.disableGPU {
            arguments.append("--disable-gpu")
        }

        // 10. Prepare launch log & start Discord
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let logHeader = """
        [Discord Drover] Launch at \(timestamp)
        [Discord Drover] App: \(application.name) (\(application.version ?? "unknown"))
        [Discord Drover] Mode: \(settings.redactedSummary)
        [Discord Drover] Signing: \(resolution.identity.shortDisplayName)
        [Discord Drover] UserData: \(userDataURL.path)
        [Discord Drover] Packet: \(settings.packetEnabled ? packetFileURL.path : "NONE")
        [Discord Drover] Args: \(arguments.joined(separator: " "))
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
