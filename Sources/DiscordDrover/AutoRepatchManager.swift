import Darwin
import Foundation

struct AutoRepatchStatus: Equatable, Sendable {
    let isEnabled: Bool
    let watchedAppPath: String?
    let executablePath: String?
    let summary: String
}

enum AutoRepatchManager {
    static let agentLabel = "com.discorddrover.macos.autorepatch"
    private static let maxLogBytes: UInt64 = 256 * 1024
    private static let retainedLogBytesAfterRotation = 128 * 1024
    private static let signingPreferenceDefaultsKey = "drover.signingPreference"
    private static let packetEnabledDefaultsKey = "drover.packetEnabled"
    private static let debugLoggingDefaultsKey = "drover.debugLogging"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(agentLabel).plist")
    }

    static var logURL: URL {
        DroverRuntime.supportDirectory.appendingPathComponent("auto-repatch.log")
    }

    // MARK: - LaunchAgent Status / Enable / Disable

    static func currentStatus(for application: DiscordApplication?) -> AutoRepatchStatus {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: plistURL.path),
              let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
              ) as? [String: Any] else {
            return AutoRepatchStatus(
                isEnabled: false,
                watchedAppPath: nil,
                executablePath: nil,
                summary: "Off. Uses macOS WatchPaths — zero CPU while idle."
            )
        }

        let programArgs = plist["ProgramArguments"] as? [String] ?? []
        let watchPaths = plist["WatchPaths"] as? [String] ?? []

        let rawExecPath = programArgs.first.flatMap { $0.isEmpty ? nil : $0 }
        let executablePath = rawExecPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }

        var rawWatchedPath: String?
        if let flagIndex = programArgs.firstIndex(of: "--auto-repatch"),
           programArgs.index(after: flagIndex) < programArgs.endIndex {
            let candidate = programArgs[programArgs.index(after: flagIndex)]
            if !candidate.isEmpty {
                rawWatchedPath = candidate
            }
        }
        if rawWatchedPath == nil, let firstWatch = watchPaths.first, !firstWatch.isEmpty {
            rawWatchedPath = firstWatch
        }

        let watchedPath = rawWatchedPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let watchedName = watchedPath.map { appDisplayName(forPath: $0) } ?? "Discord"
        let executableExists = executablePath.map { fileManager.isExecutableFile(atPath: $0) } ?? false

        if let application {
            let targetPath = application.url.standardizedFileURL.path
            if watchedPath == targetPath {
                if !executableExists {
                    return AutoRepatchStatus(
                        isEnabled: true,
                        watchedAppPath: watchedPath,
                        executablePath: executablePath,
                        summary: "Enabled for \(application.name), but Discord Drover moved — toggle off and on to refresh."
                    )
                }
                return AutoRepatchStatus(
                    isEnabled: true,
                    watchedAppPath: watchedPath,
                    executablePath: executablePath,
                    summary: "Watching \(application.name) via macOS WatchPaths — zero CPU while idle."
                )
            } else {
                return AutoRepatchStatus(
                    isEnabled: false,
                    watchedAppPath: watchedPath,
                    executablePath: executablePath,
                    summary: "Currently watching \(watchedName). Toggle on to watch \(application.name) instead."
                )
            }
        }

        if !executableExists {
            return AutoRepatchStatus(
                isEnabled: true,
                watchedAppPath: watchedPath,
                executablePath: executablePath,
                summary: "Enabled for \(watchedName), but Discord Drover moved — toggle off and on to refresh."
            )
        }

        return AutoRepatchStatus(
            isEnabled: true,
            watchedAppPath: watchedPath,
            executablePath: executablePath,
            summary: "Watching \(watchedName) via macOS WatchPaths — zero CPU while idle."
        )
    }

    static func enable(for application: DiscordApplication) throws {
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        if Bundle.main.bundleURL.path.hasPrefix("/Volumes/") || bundlePath.hasPrefix("/Volumes/") {
            throw DroverError.message(
                "Copy Discord Drover to /Applications first before enabling Auto-Repatch so the LaunchAgent keeps working after you eject the disk image."
            )
        }

        guard let rawExecutablePath = Bundle.main.executablePath, !rawExecutablePath.isEmpty else {
            throw DroverError.message("Could not determine the Discord Drover executable path.")
        }
        let executablePath = URL(fileURLWithPath: rawExecutablePath).standardizedFileURL.path
        if executablePath.hasPrefix("/Volumes/") {
            throw DroverError.message(
                "Copy Discord Drover to /Applications first before enabling Auto-Repatch so the LaunchAgent keeps working after you eject the disk image."
            )
        }

        let appPath = application.url.standardizedFileURL.path
        let fileManager = FileManager.default
        let launchAgentsDir = plistURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)

        let plistDict: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": [
                executablePath,
                "--auto-repatch",
                appPath
            ],
            "WatchPaths": [
                appPath,
                appPath + "/Contents/Info.plist",
                appPath + "/Contents/MacOS"
            ],
            "ThrottleInterval": 15,
            "RunAtLoad": true,
            "ProcessType": "Background",
            "LowPriorityIO": true
        ]

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plistDict,
            format: .xml,
            options: 0
        )
        try plistData.write(to: plistURL, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plistURL.path)

        let domain = "gui/\(Darwin.getuid())"

        // Unload any prior agent instance before registering the updated plist.
        _ = try? SigningManager.runTool(
            "/bin/launchctl",
            ["bootout", domain, plistURL.path],
            allowFailure: true
        )
        _ = try? SigningManager.runTool(
            "/bin/launchctl",
            ["bootout", "\(domain)/\(agentLabel)"],
            allowFailure: true
        )

        let bootstrap = try SigningManager.runTool(
            "/bin/launchctl",
            ["bootstrap", domain, plistURL.path],
            allowFailure: true
        )
        if bootstrap.exitCode != 0 {
            let loadFallback = try SigningManager.runTool(
                "/bin/launchctl",
                ["load", "-w", plistURL.path],
                allowFailure: true
            )
            if loadFallback.exitCode != 0 {
                try? fileManager.removeItem(at: plistURL)
                let detail = loadFallback.combinedOutput.isEmpty
                    ? bootstrap.combinedOutput
                    : loadFallback.combinedOutput
                throw DroverError.message(
                    "Could not register the Auto-Repatch LaunchAgent with launchd: \(detail)"
                )
            }
        }

        appendLog("Enabled LaunchAgent for \(application.name) at \(appPath).")
    }

    static func disable() throws {
        let domain = "gui/\(Darwin.getuid())"
        let plistPath = plistURL.path

        _ = try? SigningManager.runTool(
            "/bin/launchctl",
            ["bootout", domain, plistPath],
            allowFailure: true
        )
        _ = try? SigningManager.runTool(
            "/bin/launchctl",
            ["bootout", "\(domain)/\(agentLabel)"],
            allowFailure: true
        )
        if FileManager.default.fileExists(atPath: plistPath) {
            _ = try? SigningManager.runTool(
                "/bin/launchctl",
                ["unload", "-w", plistPath],
                allowFailure: true
            )
            try FileManager.default.removeItem(at: plistURL)
        }

        if FileManager.default.fileExists(atPath: logURL.path) {
            appendLog("Disabled LaunchAgent.")
        }
    }

    // MARK: - Headless Auto-Repatch Entrypoint

    private struct HeadlessCLIOptions {
        var appPath: String?
        var shimPath: String?
        var launcherPath: String?
        var packetPath: String?
        var noDebounce: Bool = false
    }

    static func runHeadlessAutoRepatch(arguments: [String]) -> Int32 {
        let options: HeadlessCLIOptions
        do {
            options = try parseCLIOptions(arguments)
        } catch {
            let message = sanitizeForLog(error.localizedDescription)
            appendLog("Argument error: \(message)")
            writeStderr("auto-repatch: \(message)\n")
            return 1
        }

        guard let rawAppPath = options.appPath, !rawAppPath.isEmpty else {
            let message = "Missing required <appPath> after --auto-repatch."
            appendLog(message)
            writeStderr("auto-repatch: \(message)\n")
            return 1
        }

        let fileManager = FileManager.default
        let appURL = URL(fileURLWithPath: rawAppPath, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: appURL.path, isDirectory: &isDir), isDir.boolValue else {
            // App was uninstalled or moved — exit 0 quietly so launchd does not treat this as a crash loop.
            appendLog("Watched app not found at \(appURL.path); skipping.")
            return 0
        }

        var infoPlist = SigningManager.readInfoPlist(of: appURL)
        if infoPlist == nil && !options.noDebounce {
            Thread.sleep(forTimeInterval: 1.5)
            guard fileManager.fileExists(atPath: appURL.path, isDirectory: &isDir), isDir.boolValue else {
                appendLog("Watched app disappeared during debounce at \(appURL.path); skipping.")
                return 0
            }
            infoPlist = SigningManager.readInfoPlist(of: appURL)
        }

        guard let info = infoPlist,
              let executableName = info["CFBundleExecutable"] as? String,
              !executableName.isEmpty else {
            appendLog("Watched app at \(appURL.path) is missing Contents/Info.plist or CFBundleExecutable; skipping.")
            return 0
        }

        var app = makeDiscordApplication(at: appURL, info: info)

        let bundledShim: URL
        if let explicitShim = options.shimPath {
            bundledShim = URL(fileURLWithPath: explicitShim).standardizedFileURL
        } else if let resourceShim = Bundle.main.url(forResource: "libdrover", withExtension: "dylib") {
            bundledShim = resourceShim
        } else {
            let message = "Bundled libdrover.dylib not found."
            appendLog(message)
            writeStderr("auto-repatch: \(message)\n")
            return 1
        }

        let bundledLauncher: URL
        if let explicitLauncher = options.launcherPath {
            bundledLauncher = URL(fileURLWithPath: explicitLauncher).standardizedFileURL
        } else if let resourceLauncher = Bundle.main.url(forResource: "drover-launcher", withExtension: nil) {
            bundledLauncher = resourceLauncher
        } else {
            let message = "Bundled drover-launcher not found."
            appendLog(message)
            writeStderr("auto-repatch: \(message)\n")
            return 1
        }

        let bundledPacket: URL?
        if let explicitPacket = options.packetPath {
            bundledPacket = URL(fileURLWithPath: explicitPacket).standardizedFileURL
        } else {
            bundledPacket = Bundle.main.url(forResource: "drover-packet", withExtension: "bin")
        }

        guard fileManager.fileExists(atPath: bundledShim.path) else {
            let message = "Shim not found at \(bundledShim.path)."
            appendLog(message)
            writeStderr("auto-repatch: \(message)\n")
            return 1
        }
        guard fileManager.fileExists(atPath: bundledLauncher.path) else {
            let message = "Launcher not found at \(bundledLauncher.path)."
            appendLog(message)
            writeStderr("auto-repatch: \(message)\n")
            return 1
        }

        let savedProxy = readProxyConfigFromINI()
        let savedSecret = savedProxy.password.isEmpty ? nil : savedProxy.password
        let prefs = DroverRuntime.readPrefsConf()
        let defaults = UserDefaults.standard

        let packetEnabled: Bool
        if let rawPacket = prefs["packet_enabled"] {
            packetEnabled = (rawPacket != "0")
        } else if defaults.object(forKey: packetEnabledDefaultsKey) != nil {
            packetEnabled = defaults.bool(forKey: packetEnabledDefaultsKey)
        } else {
            packetEnabled = true
        }

        let debugLogging: Bool
        if let rawDebug = prefs["debug"] {
            debugLogging = (rawDebug == "1")
        } else if defaults.object(forKey: debugLoggingDefaultsKey) != nil {
            debugLogging = defaults.bool(forKey: debugLoggingDefaultsKey)
        } else {
            debugLogging = false
        }

        let signingPreference = SigningPreference(
            storageValue: defaults.string(forKey: signingPreferenceDefaultsKey)
        )

        let settings = LaunchSettings(
            mode: savedProxy.mode,
            host: savedProxy.host,
            port: savedProxy.port,
            authentication: savedProxy.authentication,
            login: savedProxy.login,
            password: savedProxy.password,
            packetEnabled: packetEnabled,
            debugLogging: debugLogging,
            signingPreference: signingPreference
        )

        let resolution: SigningResolution
        do {
            resolution = try SigningManager.resolveIdentity(preference: signingPreference)
        } catch let error as DroverError {
            let clean = sanitizeForLog(error.localizedDescription, secret: savedSecret)
            appendLog("Signing resolution failed for \(app.name): \(clean)")
            writeStderr("auto-repatch: \(clean)\n")
            if error.isSigningCertificateRequired {
                postNotification(
                    body: "Auto-repatch needs a code-signing certificate for \(app.name). Open Discord Drover to set one up."
                )
            } else {
                postNotification(
                    body: "Could not auto-repatch \(app.name). Open Discord Drover to check code signing."
                )
            }
            return 1
        } catch {
            let clean = sanitizeForLog(error.localizedDescription, secret: savedSecret)
            appendLog("Signing resolution failed for \(app.name): \(clean)")
            writeStderr("auto-repatch: \(clean)\n")
            postNotification(
                body: "Could not auto-repatch \(app.name). Open Discord Drover for details."
            )
            return 1
        }

        // Fast zero-work path: already patched with current shim/launcher/identity and valid signature.
        let initialState = SigningManager.inspectInstallState(
            for: app,
            bundledShim: bundledShim,
            bundledLauncher: bundledLauncher,
            expectedIdentity: resolution.identity,
            supportDirectory: DroverRuntime.supportDirectory
        )
        if case .installed(_, let needsReinstall) = initialState,
           !needsReinstall,
           SigningManager.verifyDeepStrictSignature(of: app.url) {
            return 0
        }

        // Brief stability wait so we do not race a mid-Squirrel atomic bundle swap.
        if !options.noDebounce {
            Thread.sleep(forTimeInterval: 1.5)
            guard let postInfo = SigningManager.readInfoPlist(of: app.url),
                  let postExeName = postInfo["CFBundleExecutable"] as? String,
                  !postExeName.isEmpty else {
                appendLog("Bundle Info.plist missing after stability check for \(app.name); deferring.")
                return 0
            }
            let postExeURL = app.url
                .appendingPathComponent("Contents/MacOS", isDirectory: true)
                .appendingPathComponent(postExeName)
            guard fileManager.isExecutableFile(atPath: postExeURL.path) else {
                appendLog("Executable \(postExeName) missing after stability check for \(app.name); deferring.")
                return 0
            }
            app = makeDiscordApplication(at: app.url, info: postInfo)

            // Re-check fast path in case another run completed during debounce.
            let postState = SigningManager.inspectInstallState(
                for: app,
                bundledShim: bundledShim,
                bundledLauncher: bundledLauncher,
                expectedIdentity: resolution.identity,
                supportDirectory: DroverRuntime.supportDirectory
            )
            if case .installed(_, let needsReinstall) = postState,
               !needsReinstall,
               SigningManager.verifyDeepStrictSignature(of: app.url) {
                return 0
            }
        } else {
            let exeURL = app.url
                .appendingPathComponent("Contents/MacOS", isDirectory: true)
                .appendingPathComponent(executableName)
            guard fileManager.isExecutableFile(atPath: exeURL.path) else {
                appendLog("Executable \(executableName) missing inside \(app.path); skipping.")
                return 0
            }
        }

        // NEVER kill a user's active Discord session or voice call.
        let runningPIDs = DroverRuntime.matchingProcessIDs(for: app)
        if !runningPIDs.isEmpty {
            appendLog(
                "\(app.name) needs re-patching, but \(runningPIDs.count) process(es) are running; deferring without quitting."
            )
            postNotification(
                body: "\(app.name) updated and needs re-patching. Quit \(app.name) or open Discord Drover to finish."
            )
            return 0
        }

        do {
            let result = try DroverRuntime.install(
                application: app,
                settings: settings,
                bundledShim: bundledShim,
                bundledLauncher: bundledLauncher,
                bundledPacket: bundledPacket,
                forceReinstall: false,
                allowFullPatch: true,
                canRemoveLegacyManaged: false,
                progress: { _ in }
            )
            appendLog(
                "Auto-repatched \(app.name) (\(app.version ?? "unknown")) with \(resolution.identity.shortDisplayName), mode=\(settings.redactedSummary), fastPath=\(result.wasFastPath)."
            )
            postNotification(
                body: "\(app.name) updated and was automatically re-patched."
            )
            return 0
        } catch let error as DroverError {
            let clean = sanitizeForLog(error.localizedDescription, secret: savedSecret)
            appendLog("Auto-repatch failed for \(app.name): \(clean)")
            writeStderr("auto-repatch: \(clean)\n")
            if error.isSigningCertificateRequired {
                postNotification(
                    body: "Auto-repatch needs a code-signing certificate for \(app.name). Open Discord Drover to set one up."
                )
            } else {
                postNotification(
                    body: "Auto-repatch failed for \(app.name). Open Discord Drover for details."
                )
            }
            return 1
        } catch {
            let clean = sanitizeForLog(error.localizedDescription, secret: savedSecret)
            appendLog("Auto-repatch failed for \(app.name): \(clean)")
            writeStderr("auto-repatch: \(clean)\n")
            postNotification(
                body: "Auto-repatch failed for \(app.name). Open Discord Drover for details."
            )
            return 1
        }
    }

    // MARK: - Private Helpers

    private static func parseCLIOptions(_ arguments: [String]) throws -> HeadlessCLIOptions {
        var options = HeadlessCLIOptions()
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--auto-repatch":
                let next = index + 1
                guard next < arguments.count, !arguments[next].hasPrefix("--") else {
                    throw DroverError.message("--auto-repatch requires a path to a Discord .app bundle.")
                }
                options.appPath = arguments[next]
                index += 2
            case "--shim":
                let next = index + 1
                guard next < arguments.count else {
                    throw DroverError.message("--shim requires a file path.")
                }
                options.shimPath = arguments[next]
                index += 2
            case "--launcher":
                let next = index + 1
                guard next < arguments.count else {
                    throw DroverError.message("--launcher requires a file path.")
                }
                options.launcherPath = arguments[next]
                index += 2
            case "--packet":
                let next = index + 1
                guard next < arguments.count else {
                    throw DroverError.message("--packet requires a file path.")
                }
                options.packetPath = arguments[next]
                index += 2
            case "--no-debounce":
                options.noDebounce = true
                index += 1
            default:
                index += 1
            }
        }
        return options
    }

    private static func makeDiscordApplication(at url: URL, info: [String: Any]) -> DiscordApplication {
        let standardized = url.standardizedFileURL.path
        let homeAppsPrefix = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .standardizedFileURL.path + "/"
        let isUserApp = standardized.hasPrefix(homeAppsPrefix)
        let isStandardApp = standardized.hasPrefix("/Applications/") || isUserApp

        return DiscordApplication(
            name: appDisplayName(forPath: standardized),
            path: standardized,
            bundleIdentifier: info["CFBundleIdentifier"] as? String,
            version: info["CFBundleShortVersionString"] as? String,
            engine: DiscordClientEngine.detect(in: url),
            isInUserApplications: isUserApp,
            isCustom: !isStandardApp
        )
    }

    private static func appDisplayName(forPath path: String) -> String {
        let last = URL(fileURLWithPath: path).lastPathComponent
        if last.lowercased().hasSuffix(".app") {
            return String(last.dropLast(4))
        }
        return last.isEmpty ? "Discord" : last
    }

    private static func readProxyConfigFromINI() -> ParsedProxyConfig {
        guard let contents = try? String(contentsOf: DroverRuntime.configurationFileURL, encoding: .utf8) else {
            return .direct
        }

        var inDroverSection = false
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
                    let rawValue = trimmed[trimmed.index(after: eq)...]
                        .trimmingCharacters(in: .whitespaces)
                    return ParsedProxyConfig.parse(rawValue)
                }
            }
        }

        return .direct
    }

    private static func postNotification(title: String = "Discord Drover", body: String) {
        let cleanTitle = title
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let cleanBody = sanitizeForLog(body)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")

        _ = try? SigningManager.runTool(
            "/usr/bin/osascript",
            [
                "-e", "on run argv",
                "-e", "display notification (item 1 of argv) with title (item 2 of argv)",
                "-e", "end run",
                "--",
                cleanBody,
                cleanTitle
            ],
            allowFailure: true
        )
    }

    private static func appendLog(_ message: String) {
        let fileManager = FileManager.default
        let supportDir = DroverRuntime.supportDirectory
        try? fileManager.createDirectory(at: supportDir, withIntermediateDirectories: true)

        let formatter = ISO8601DateFormatter()
        let timestamp = formatter.string(from: Date())
        let cleanMessage = sanitizeForLog(message)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let entryData = Data("[\(timestamp)] \(cleanMessage)\n".utf8)

        let url = logURL
        let existingSize = ((try? fileManager.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0

        if fileManager.fileExists(atPath: url.path) {
            if existingSize + UInt64(entryData.count) > maxLogBytes {
                var rotated = Data()
                if let current = try? Data(contentsOf: url), !current.isEmpty {
                    let keepCount = min(current.count, retainedLogBytesAfterRotation)
                    let tailSlice = current.suffix(keepCount)
                    if let newlineIndex = tailSlice.firstIndex(of: 0x0A),
                       tailSlice.index(after: newlineIndex) < tailSlice.endIndex {
                        rotated.append(contentsOf: tailSlice[tailSlice.index(after: newlineIndex)...])
                    }
                }
                rotated.append(entryData)
                try? rotated.write(to: url, options: .atomic)
                try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } else if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: entryData)
            }
        } else {
            try? entryData.write(to: url, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private static func sanitizeForLog(_ text: String, secret: String? = nil) -> String {
        var result = text
        if let secret, !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        if let authRegex = try? NSRegularExpression(
            pattern: "(?i)(proxy-authorization\\s*:\\s*)[^\\r\\n]+",
            options: []
        ) {
            let range = NSRange(result.startIndex..., in: result)
            result = authRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "$1[REDACTED]"
            )
        }
        if let urlCredsRegex = try? NSRegularExpression(
            pattern: "://[^/\\s@:]+:[^/\\s]+@",
            options: []
        ) {
            let range = NSRange(result.startIndex..., in: result)
            result = urlCredsRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "://[REDACTED]@"
            )
        }
        return result
    }

    private static func writeStderr(_ message: String) {
        if let data = message.data(using: .utf8) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
    }
}
