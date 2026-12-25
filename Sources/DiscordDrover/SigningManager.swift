import CryptoKit
import Foundation

struct CommandOutput: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var combinedOutput: String {
        let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !err.isEmpty && !out.isEmpty {
            return "\(err)\n\(out)"
        }
        return !err.isEmpty ? err : out
    }
}

/// Thread-safe data box for concurrent pipe reads without Swift 6 concurrency warnings.
private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        let copy = storage
        lock.unlock()
        return copy
    }
}

enum SigningManager {
    static let localCertificateName = "Discord Drover Local Signing"
    static let currentInstallFormat = "2"
    static let launcherMarker = "discord-drover-macos-launcher-v1"
    static let tccPermissionServices: [String] = [
        "ScreenCapture",
        "AudioCapture",
        "ListenEvent",
        "Accessibility",
        "Microphone",
        "Camera"
    ]
    private static let launcherMarkerNeedle = Data("discord-drover-macos-launcher-v1".utf8)
    private static let dyldEntitlementNeedle = Data("<key>com.apple.security.cs.allow-dyld-environment-variables</key>".utf8)
    private static let disableLibraryValidationNeedle = Data("<key>com.apple.security.cs.disable-library-validation</key>".utf8)

    static var currentMacOSVersion: OperatingSystemVersion {
        ProcessInfo.processInfo.operatingSystemVersion
    }

    static var currentMacOSVersionString: String {
        let v = currentMacOSVersion
        if v.patchVersion > 0 {
            return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        }
        return "\(v.majorVersion).\(v.minorVersion)"
    }

    /// macOS 26+ (Tahoe / macOS 27+) refuses to launch or crashes the renderer on ad-hoc signed Discord copies.
    static func requiresCertificateByDefault(for version: OperatingSystemVersion = currentMacOSVersion) -> Bool {
        version.majorVersion >= 26
    }

    // MARK: - Subprocess Execution (Deadlock-Free Pipe Draining)

    @discardableResult
    static func runTool(
        _ executablePath: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        allowFailure: Bool = false
    ) throws -> CommandOutput {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        // Drain stdout and stderr concurrently BEFORE waitUntilExit() so large outputs never deadlock on 64KB pipe buffers.
        let stdoutBox = LockedDataBox()
        let stderrBox = LockedDataBox()
        let group = DispatchGroup()
        let readQueue = DispatchQueue.global(qos: .userInitiated)

        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading

        group.enter()
        readQueue.async {
            let data = (try? outHandle.readToEnd()) ?? Data()
            stdoutBox.set(data)
            try? outHandle.close()
            group.leave()
        }

        group.enter()
        readQueue.async {
            let data = (try? errHandle.readToEnd()) ?? Data()
            stderrBox.set(data)
            try? errHandle.close()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()

        let stdoutString = String(data: stdoutBox.get(), encoding: .utf8) ?? ""
        let stderrString = String(data: stderrBox.get(), encoding: .utf8) ?? ""
        let result = CommandOutput(
            exitCode: process.terminationStatus,
            stdout: stdoutString,
            stderr: stderrString
        )

        if !allowFailure && result.exitCode != 0 {
            let detail = result.combinedOutput.isEmpty
                ? "\(URL(fileURLWithPath: executablePath).lastPathComponent) exited with status \(result.exitCode)."
                : result.combinedOutput
            throw DroverError.message(detail)
        }

        return result
    }

    /// Runs a shell script with macOS administrator authorization via `osascript` argv (handles multi-line scripts
    /// and arbitrary paths without AppleScript string-escaping pitfalls).
    static func runElevatedShellScript(_ shellCommand: String) throws {
        let output = try runTool(
            "/usr/bin/osascript",
            [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with administrator privileges",
                "-e", "end run",
                "--",
                shellCommand
            ],
            allowFailure: true
        )
        guard output.exitCode == 0 else {
            if isUserCanceledOutput(output.combinedOutput) {
                throw DroverError.message("Administrator authorization was canceled.")
            }
            throw DroverError.message(
                "Could not update the application with administrator privileges: \(output.combinedOutput)"
            )
        }
    }

    static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Identity Discovery & Cascade

    static func discoverIdentities() -> [SigningIdentity] {
        guard let output = try? runTool(
            "/usr/bin/security",
            ["find-identity", "-v", "-p", "codesigning"],
            allowFailure: true
        ) else {
            return []
        }
        return parseIdentities(from: output.stdout)
    }

    static func parseIdentities(from securityOutput: String) -> [SigningIdentity] {
        var seenHashes = Set<String>()
        var found: [SigningIdentity] = []

        for rawLine in securityOutput.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let upperLine = line.uppercased()
            // Skip invalid, untrusted, expired, or revoked identities.
            if upperLine.contains("CSSMERR") || upperLine.contains("REVOKED") {
                continue
            }

            guard let firstQuote = line.firstIndex(of: "\""),
                  let lastQuote = line.lastIndex(of: "\""),
                  firstQuote < lastQuote else {
                continue
            }

            // Valid lines from `security find-identity -v -p codesigning` have nothing trailing after the closing quote.
            let trailing = line[line.index(after: lastQuote)...].trimmingCharacters(in: .whitespaces)
            if !trailing.isEmpty {
                continue
            }

            let prefix = line[..<firstQuote]
            guard let hashToken = prefix
                .split(whereSeparator: \.isWhitespace)
                .last(where: { token in
                    token.count == 40 && token.allSatisfy(\.isHexDigit)
                }) else {
                continue
            }

            let hash = String(hashToken).uppercased()
            guard seenHashes.insert(hash).inserted else { continue }

            let name = String(line[line.index(after: firstQuote)..<lastQuote])
            let kind = classifyIdentity(name: name)
            found.append(SigningIdentity(hash: hash, name: name, kind: kind))
        }

        return found.sorted { lhs, rhs in
            if lhs.kind != rhs.kind {
                return lhs.kind < rhs.kind
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func classifyIdentity(name: String) -> SigningIdentityKind {
        if name.hasPrefix("Apple Development:") {
            return .appleDevelopment
        }
        if name.hasPrefix("Developer ID Application:") {
            return .developerID
        }
        if name.hasPrefix("Apple Distribution:") {
            return .appleDistribution
        }
        if name == localCertificateName {
            return .localSelfSigned
        }
        return .otherCertificate
    }

    static func resolveIdentity(
        preference: SigningPreference,
        availableIdentities: [SigningIdentity]? = nil,
        macOSVersion: OperatingSystemVersion = currentMacOSVersion
    ) throws -> SigningResolution {
        let identities = availableIdentities ?? discoverIdentities()
        let needsCert = requiresCertificateByDefault(for: macOSVersion)

        switch preference {
        case .adHoc:
            let warning = needsCert
                ? "Ad-hoc signing is selected on macOS \(macOSVersion.majorVersion). Ad-hoc signing blocks macOS Keybinds (Input Monitoring / Accessibility) and Screen Sharing, and Discord may fail to open or crash on macOS \(macOSVersion.majorVersion)+. Create a Local Signing Certificate or switch Code Signing to Automatic."
                : "Ad-hoc signing is selected. Ad-hoc signing blocks macOS Keybinds (Input Monitoring / Accessibility) and Screen Sharing because macOS cannot match the launcher and Discord binary. Create a Local Signing Certificate and switch Code Signing to Automatic."
            return SigningResolution(identity: .adHoc, isFallbackAdHoc: false, warning: warning)

        case .specific(let hash):
            let targetHash = hash.uppercased()
            if let match = identities.first(where: { $0.hash == targetHash }) {
                return SigningResolution(identity: match, isFallbackAdHoc: false, warning: nil)
            }
            throw DroverError.message(
                "The selected code-signing certificate is no longer available in your Keychain. " +
                "Open Advanced & Troubleshooting and set Code Signing back to Automatic."
            )

        case .automatic:
            let preferredKinds: [SigningIdentityKind] = [
                .appleDevelopment,
                .developerID,
                .appleDistribution,
                .localSelfSigned
            ]
            for kind in preferredKinds {
                if let match = identities.first(where: { $0.kind == kind }) {
                    return SigningResolution(identity: match, isFallbackAdHoc: false, warning: nil)
                }
            }

            if !needsCert {
                return SigningResolution(
                    identity: .adHoc,
                    isFallbackAdHoc: true,
                    warning: "Using ad-hoc signing on macOS \(macOSVersion.majorVersion). Ad-hoc signing blocks macOS Keybinds (Input Monitoring / Accessibility) and Screen Sharing. Create a Local Signing Certificate so macOS permissions work and stay remembered across updates."
                )
            }

            throw DroverError.signingCertificateRequired(
                "macOS \(macOSVersion.majorVersion) requires a code-signing certificate for patched Discord apps (ad-hoc builds are blocked or crash). " +
                "Click \"Create Local Certificate\" for an instant 1-click setup (no Xcode needed), or install a free Apple Development certificate via Xcode if your macOS build requires an Apple-issued certificate."
            )
        }
    }

    // MARK: - 1-Click Local Self-Signed Certificate Creation (macOS LibreSSL Compatible)

    static func loginKeychainPath() -> String {
        if let output = try? runTool("/usr/bin/security", ["login-keychain"], allowFailure: true),
           output.exitCode == 0 {
            let trimmed = output.stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed) {
                return trimmed
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let modernPath = home.appendingPathComponent("Library/Keychains/login.keychain-db").path
        if FileManager.default.fileExists(atPath: modernPath) {
            return modernPath
        }
        return home.appendingPathComponent("Library/Keychains/login.keychain").path
    }

    /// Generates a self-signed code-signing certificate using macOS system `/usr/bin/openssl` (LibreSSL-safe config file,
    /// no `-addext` and no `-legacy`), imports it into the user's login keychain, and requests user trust for Code Signing.
    /// If an existing untrusted `"Discord Drover Local Signing"` identity already exists in the login keychain (for example
    /// after canceling a previous trust prompt), it exports and trusts that existing certificate instead of minting duplicates.
    static func createLocalSigningCertificate() throws -> SigningIdentity {
        if let existing = discoverIdentities().first(where: { $0.kind == .localSelfSigned }) {
            return existing
        }

        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("discord-drover-cert-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer {
            try? fileManager.removeItem(at: tempDir)
        }

        let keychainPath = loginKeychainPath()
        let certURL = tempDir.appendingPathComponent("local.crt")

        // Reuse an existing untrusted local identity instead of creating duplicate cert/key pairs on retry.
        if let existingPEM = exportReusableUntrustedLocalCertificatePEM(in: keychainPath) {
            try existingPEM.write(to: certURL, atomically: true, encoding: .utf8)
            return try trustLocalCertificate(certURL: certURL, keychainPath: keychainPath)
        }

        let configURL = tempDir.appendingPathComponent("codesign.cnf")
        let keyURL = tempDir.appendingPathComponent("local.key")
        let p12URL = tempDir.appendingPathComponent("local.p12")

        // Use an OpenSSL config file rather than `-addext` because macOS ships LibreSSL.
        let openSSLConfig = """
        [req]
        distinguished_name = req_distinguished_name
        x509_extensions = v3_codesign
        prompt = no

        [req_distinguished_name]
        CN = \(localCertificateName)
        O = Discord Drover

        [v3_codesign]
        basicConstraints = critical, CA:FALSE
        keyUsage = critical, digitalSignature
        extendedKeyUsage = critical, codeSigning
        subjectKeyIdentifier = hash
        """
        try openSSLConfig.write(to: configURL, atomically: true, encoding: .utf8)

        _ = try runTool("/usr/bin/openssl", [
            "req",
            "-x509",
            "-newkey", "rsa:2048",
            "-nodes",
            "-sha256",
            "-days", "3650",
            "-keyout", keyURL.path,
            "-out", certURL.path,
            "-config", configURL.path,
            "-extensions", "v3_codesign"
        ])

        let passphrase = UUID().uuidString.replacingOccurrences(of: "-", with: "")

        // Explicit 3DES/SHA1 PBE works with both macOS system LibreSSL and OpenSSL 3 without `-legacy`.
        _ = try runTool("/usr/bin/openssl", [
            "pkcs12",
            "-export",
            "-in", certURL.path,
            "-inkey", keyURL.path,
            "-out", p12URL.path,
            "-name", localCertificateName,
            "-certpbe", "PBE-SHA1-3DES",
            "-keypbe", "PBE-SHA1-3DES",
            "-macalg", "sha1",
            "-passout", "pass:\(passphrase)"
        ])

        _ = try runTool("/usr/bin/security", [
            "import", p12URL.path,
            "-k", keychainPath,
            "-P", passphrase,
            "-T", "/usr/bin/codesign",
            "-T", "/usr/bin/security"
        ])

        return try trustLocalCertificate(certURL: certURL, keychainPath: keychainPath)
    }

    private static func exportReusableUntrustedLocalCertificatePEM(in keychainPath: String) -> String? {
        guard let output = try? runTool(
            "/usr/bin/security",
            ["find-identity", "-p", "codesigning", keychainPath],
            allowFailure: true
        ), output.exitCode == 0 else {
            return nil
        }

        let quotedName = "\"\(localCertificateName)\""
        var targetHash: String?

        for rawLine in output.stdout.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.contains(quotedName) else { continue }
            let upper = line.uppercased()
            // Reuse untrusted identities, but never reuse expired or revoked ones.
            if upper.contains("EXPIRED") || upper.contains("REVOKED") {
                continue
            }
            guard let firstQuote = line.firstIndex(of: "\"") else { continue }
            let prefix = line[..<firstQuote]
            if let hashToken = prefix
                .split(whereSeparator: \.isWhitespace)
                .last(where: { $0.count == 40 && $0.allSatisfy(\.isHexDigit) }) {
                targetHash = String(hashToken).uppercased()
                break
            }
        }

        guard let targetHash else { return nil }

        guard let exported = try? runTool(
            "/usr/bin/security",
            ["find-certificate", "-a", "-Z", "-c", localCertificateName, "-p", keychainPath],
            allowFailure: true
        ), exported.exitCode == 0 else {
            return nil
        }

        return extractPEM(matchingSHA1: targetHash, from: exported.stdout)
    }

    private static func extractPEM(matchingSHA1 targetHash: String, from securityOutput: String) -> String? {
        let normalizedTarget = targetHash.uppercased()
        var currentHash: String?
        var collectingPEM = false
        var pemLines: [String] = []

        for rawLine in securityOutput.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("SHA-1 hash:") {
                let value = trimmed.dropFirst("SHA-1 hash:".count)
                    .trimmingCharacters(in: .whitespaces)
                    .uppercased()
                currentHash = value
                collectingPEM = false
                pemLines.removeAll(keepingCapacity: true)
                continue
            }

            if trimmed == "-----BEGIN CERTIFICATE-----" {
                if currentHash == normalizedTarget {
                    collectingPEM = true
                    pemLines = [trimmed]
                }
                continue
            }

            if collectingPEM {
                pemLines.append(trimmed)
                if trimmed == "-----END CERTIFICATE-----" {
                    return pemLines.joined(separator: "\n") + "\n"
                }
            }
        }

        return nil
    }

    private static func trustLocalCertificate(certURL: URL, keychainPath: String) throws -> SigningIdentity {
        // Trust for Code Signing in the user trust domain (prompts macOS Touch ID / password, no sudo required).
        let trustPrimary = try runTool(
            "/usr/bin/security",
            ["add-trusted-cert", "-r", "trustRoot", "-p", "codeSign", "-k", keychainPath, certURL.path],
            allowFailure: true
        )

        if trustPrimary.exitCode == 0 {
            if let valid = discoverIdentities().first(where: { $0.kind == .localSelfSigned }) {
                return valid
            }
            // Some macOS builds exit 0 for `trustRoot` yet still require `trustAsRoot` for CA:FALSE leaf certs.
            let trustLeaf = try runTool(
                "/usr/bin/security",
                ["add-trusted-cert", "-r", "trustAsRoot", "-p", "codeSign", "-k", keychainPath, certURL.path],
                allowFailure: true
            )
            if trustLeaf.exitCode != 0 && isUserCanceledOutput(trustLeaf.combinedOutput) {
                throw DroverError.message(
                    "Trust confirmation was canceled. Click \"Create Local Certificate\" again and confirm with Touch ID or your Mac password, " +
                    "or set \"\(localCertificateName)\" to \"Always Trust\" for Code Signing in Keychain Access."
                )
            }
            if let valid = discoverIdentities().first(where: { $0.kind == .localSelfSigned }) {
                return valid
            }
        } else {
            if isUserCanceledOutput(trustPrimary.combinedOutput) {
                throw DroverError.message(
                    "Trust confirmation was canceled. Click \"Create Local Certificate\" again and confirm with Touch ID or your Mac password, " +
                    "or set \"\(localCertificateName)\" to \"Always Trust\" for Code Signing in Keychain Access."
                )
            }

            // Retry with trustAsRoot in case this macOS version requires it for CA:FALSE leaf certs.
            let trustFallback = try runTool(
                "/usr/bin/security",
                ["add-trusted-cert", "-r", "trustAsRoot", "-p", "codeSign", "-k", keychainPath, certURL.path],
                allowFailure: true
            )
            if trustFallback.exitCode != 0 {
                if isUserCanceledOutput(trustFallback.combinedOutput) {
                    throw DroverError.message(
                        "Trust confirmation was canceled. Click \"Create Local Certificate\" again and confirm with Touch ID or your Mac password, " +
                        "or set \"\(localCertificateName)\" to \"Always Trust\" for Code Signing in Keychain Access."
                    )
                }
                throw DroverError.message(
                    "The certificate \"\(localCertificateName)\" is in your login Keychain, but macOS did not finish trusting it: \(trustFallback.combinedOutput)\n\n" +
                    "Open Keychain Access -> login -> My Certificates, double-click \"\(localCertificateName)\", expand Trust, set Code Signing to \"Always Trust\", and try again."
                )
            }
            if let valid = discoverIdentities().first(where: { $0.kind == .localSelfSigned }) {
                return valid
            }
        }

        throw DroverError.message(
            "\"\(localCertificateName)\" is in your Keychain, but is not yet marked as a valid code-signing identity. " +
            "Open Keychain Access -> login -> My Certificates -> \"\(localCertificateName)\" -> Trust -> set Code Signing to \"Always Trust\"."
        )
    }

    private static func isUserCanceledOutput(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("cancel") || lower.contains("user interaction")
    }

    // MARK: - macOS TCC Permission Helpers

    /// Best-effort cleanup of stale macOS TCC entries for a bundle identifier (for example when
    /// transitioning from stock Discord Inc. or ad-hoc signing to a Local Signing Certificate,
    /// or when restoring stock Discord). Never throws.
    static func resetTCCPermissions(bundleIdentifier: String?) {
        guard let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return
        }
        for service in tccPermissionServices {
            _ = try? runTool(
                "/usr/bin/tccutil",
                ["reset", service, trimmed],
                allowFailure: true
            )
        }
    }

    static func lastSigningIdentityURL(for profileKey: String, in supportDirectory: URL) -> URL {
        supportDirectory
            .appendingPathComponent("SigningState", isDirectory: true)
            .appendingPathComponent("\(profileKey).identity")
    }

    static func readLastSigningIdentity(for profileKey: String, in supportDirectory: URL) -> String? {
        let stateURL = lastSigningIdentityURL(for: profileKey, in: supportDirectory)
        if let text = try? String(contentsOf: stateURL, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        let legacyStampURL = supportDirectory
            .appendingPathComponent("UserData", isDirectory: true)
            .appendingPathComponent(profileKey, isDirectory: true)
            .appendingPathComponent(".drover-signing-id")
        if let text = try? String(contentsOf: legacyStampURL, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    static func writeLastSigningIdentity(_ identityHash: String, for profileKey: String, in supportDirectory: URL) {
        let stateURL = lastSigningIdentityURL(for: profileKey, in: supportDirectory)
        try? FileManager.default.createDirectory(
            at: stateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? identityHash.write(to: stateURL, atomically: true, encoding: .utf8)
    }

    static func clearLastSigningIdentity(for profileKey: String, in supportDirectory: URL) {
        let stateURL = lastSigningIdentityURL(for: profileKey, in: supportDirectory)
        try? FileManager.default.removeItem(at: stateURL)
        let legacyStampURL = supportDirectory
            .appendingPathComponent("UserData", isDirectory: true)
            .appendingPathComponent(profileKey, isDirectory: true)
            .appendingPathComponent(".drover-signing-id")
        try? FileManager.default.removeItem(at: legacyStampURL)
    }

    /// Returns `true` when patching should reset stale TCC entries (e.g. first-time install over
    /// stock Discord or switching signing identities), and `false` when re-patching with the exact
    /// same non-ad-hoc certificate (including after a Discord Squirrel auto-update).
    static func shouldResetTCCAfterPatch(
        targetWasStock: Bool,
        previousBundleIdentity: String?,
        previousRecordedIdentity: String?,
        newIdentity: SigningIdentity
    ) -> Bool {
        if let prev = previousBundleIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prev.isEmpty {
            return prev.caseInsensitiveCompare(newIdentity.hash) != .orderedSame
        }
        if targetWasStock {
            if !newIdentity.isAdHoc,
               let recorded = previousRecordedIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
               !recorded.isEmpty,
               recorded.caseInsensitiveCompare(newIdentity.hash) == .orderedSame {
                return false
            }
            return true
        }
        if let recorded = previousRecordedIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !recorded.isEmpty {
            return recorded.caseInsensitiveCompare(newIdentity.hash) != .orderedSame
        }
        return true
    }

    // MARK: - In-Place Bundle Inspection & Backup Helpers

    static func installConfigURL(in application: URL) -> URL {
        application
            .appendingPathComponent("Contents/Resources", isDirectory: true)
            .appendingPathComponent("drover-install.conf")
    }

    static func installedShimURL(in application: URL) -> URL {
        application
            .appendingPathComponent("Contents/Frameworks", isDirectory: true)
            .appendingPathComponent("libdrover.dylib")
    }

    static func readInstallConfig(in application: URL) -> [String: String] {
        let url = installConfigURL(in: application)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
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

    static func isDroverLauncherBinary(_ fileURL: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path),
              let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber,
              size.uint64Value > 0,
              size.uint64Value <= 4 * 1024 * 1024,
              let data = try? Data(contentsOf: fileURL) else {
            return false
        }
        return data.range(of: launcherMarkerNeedle) != nil
    }

    static func inspectInstallState(
        for application: DiscordApplication,
        bundledShim: URL?,
        bundledLauncher: URL?,
        expectedIdentity: SigningIdentity?,
        supportDirectory: URL
    ) -> DroverInstallState {
        let fileManager = FileManager.default
        guard let executableName = readInfoPlist(of: application.url)?["CFBundleExecutable"] as? String,
              !executableName.isEmpty else {
            return .notInstalled
        }

        let macOSDir = application.url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let exeURL = macOSDir.appendingPathComponent(executableName)
        let origURL = macOSDir.appendingPathComponent(executableName + "_orig")

        guard isDroverLauncherBinary(exeURL) else {
            return .notInstalled
        }

        let config = readInstallConfig(in: application.url)
        let installedIdentity = config["signing_identity"] ?? ""
        let installedProfile = config["profile_key"] ?? ""
        let installedConfigDir = config["config_dir"] ?? ""
        let installedFormat = config["install_format"] ?? ""
        let installedShim = installedShimURL(in: application.url)

        var needsReinstall = false
        if !fileManager.isExecutableFile(atPath: origURL.path) || isDroverLauncherBinary(origURL) {
            needsReinstall = true
        }
        if !fileManager.fileExists(atPath: installedShim.path) {
            needsReinstall = true
        }
        if installedProfile != application.profileKey || installedConfigDir != supportDirectory.path {
            needsReinstall = true
        }
        if installedFormat != currentInstallFormat {
            needsReinstall = true
        }
        if let expectedIdentity, installedIdentity != expectedIdentity.hash {
            needsReinstall = true
        }
        if !needsReinstall, let bundledShim {
            guard let recordedShimHash = config["shim_sha256"],
                  !recordedShimHash.isEmpty,
                  let bundledShimHash = try? sha256Hex(of: bundledShim),
                  bundledShimHash == recordedShimHash else {
                return .installed(identity: installedIdentity, needsReinstall: true)
            }
        }
        if !needsReinstall, let bundledLauncher {
            guard let recordedLauncherHash = config["launcher_sha256"],
                  !recordedLauncherHash.isEmpty,
                  let bundledLauncherHash = try? sha256Hex(of: bundledLauncher),
                  bundledLauncherHash == recordedLauncherHash else {
                return .installed(identity: installedIdentity, needsReinstall: true)
            }
        }

        return .installed(identity: installedIdentity, needsReinstall: needsReinstall)
    }

    /// Clones a bundle using zero-cost APFS copy-on-write (`/bin/cp -cR`) with fallback to `/usr/bin/ditto`.
    static func cloneBundle(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

        let staged = parent.appendingPathComponent(".\(destination.lastPathComponent).stage-\(UUID().uuidString)", isDirectory: true)
        defer {
            if fileManager.fileExists(atPath: staged.path) {
                try? fileManager.removeItem(at: staged)
            }
        }

        let cpResult = try runTool("/bin/cp", ["-cRp", source.path, staged.path], allowFailure: true)
        if cpResult.exitCode != 0 {
            if fileManager.fileExists(atPath: staged.path) {
                try? fileManager.removeItem(at: staged)
            }
            _ = try runTool("/usr/bin/ditto", [source.path, staged.path])
        }

        if fileManager.fileExists(atPath: destination.path) {
            let old = parent.appendingPathComponent(".\(destination.lastPathComponent).old-\(UUID().uuidString)", isDirectory: true)
            try fileManager.moveItem(at: destination, to: old)
            do {
                try fileManager.moveItem(at: staged, to: destination)
                try? fileManager.removeItem(at: old)
            } catch {
                try? fileManager.moveItem(at: old, to: destination)
                throw error
            }
        } else {
            try fileManager.moveItem(at: staged, to: destination)
        }
    }

    static func isBundleDirectlyWritable(_ application: URL) -> Bool {
        let fileManager = FileManager.default
        let contentsDir = application.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contentsDir.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesDir = contentsDir.appendingPathComponent("Resources", isDirectory: true)
        let frameworksDir = contentsDir.appendingPathComponent("Frameworks", isDirectory: true)
        var writable =
            fileManager.isWritableFile(atPath: application.path) &&
            fileManager.isWritableFile(atPath: contentsDir.path) &&
            fileManager.isWritableFile(atPath: macOSDir.path)
        if fileManager.fileExists(atPath: resourcesDir.path) {
            writable = writable && fileManager.isWritableFile(atPath: resourcesDir.path)
        }
        if fileManager.fileExists(atPath: frameworksDir.path) {
            writable = writable && fileManager.isWritableFile(atPath: frameworksDir.path)
        }
        return writable
    }

    // MARK: - Inside-Out Signing (Never `--deep`)

    enum SigningEntitlementProfile: Sendable {
        case droverInjection
        case cleanRestore
    }

    private static let fullEntitlementsPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.security.automation.apple-events</key>
        <true/>
        <key>com.apple.security.cs.allow-jit</key>
        <true/>
        <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
        <true/>
        <key>com.apple.security.cs.disable-library-validation</key>
        <true/>
        <key>com.apple.security.cs.allow-dyld-environment-variables</key>
        <true/>
        <key>com.apple.security.device.audio-input</key>
        <true/>
        <key>com.apple.security.device.camera</key>
        <true/>
        <key>com.apple.security.network.client</key>
        <true/>
        <key>com.apple.security.network.server</key>
        <true/>
    </dict>
    </plist>
    """

    private static let gpuEntitlementsPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
        <true/>
        <key>com.apple.security.cs.disable-library-validation</key>
        <true/>
        <key>com.apple.security.cs.allow-dyld-environment-variables</key>
        <true/>
        <key>com.apple.security.device.audio-input</key>
        <true/>
        <key>com.apple.security.device.camera</key>
        <true/>
        <key>com.apple.security.network.client</key>
        <true/>
        <key>com.apple.security.network.server</key>
        <true/>
    </dict>
    </plist>
    """

    /// Clean restore entitlements for no-backup uninstall (NO `allow-dyld-environment-variables`).
    private static let restoreFullEntitlementsPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.security.automation.apple-events</key>
        <true/>
        <key>com.apple.security.cs.allow-jit</key>
        <true/>
        <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
        <true/>
        <key>com.apple.security.cs.disable-library-validation</key>
        <true/>
        <key>com.apple.security.device.audio-input</key>
        <true/>
        <key>com.apple.security.device.camera</key>
        <true/>
        <key>com.apple.security.network.client</key>
        <true/>
        <key>com.apple.security.network.server</key>
        <true/>
    </dict>
    </plist>
    """

    private static let restoreGpuEntitlementsPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
        <true/>
        <key>com.apple.security.cs.disable-library-validation</key>
        <true/>
        <key>com.apple.security.device.audio-input</key>
        <true/>
        <key>com.apple.security.device.camera</key>
        <true/>
        <key>com.apple.security.network.client</key>
        <true/>
        <key>com.apple.security.network.server</key>
        <true/>
    </dict>
    </plist>
    """

    static func fullEntitlementsURL(in directory: URL) -> URL {
        directory.appendingPathComponent("drover-full.plist")
    }

    static func gpuEntitlementsURL(in directory: URL) -> URL {
        directory.appendingPathComponent("drover-gpu.plist")
    }

    @discardableResult
    static func ensureEntitlementsFiles(in directory: URL) throws -> (full: URL, gpu: URL) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fullURL = fullEntitlementsURL(in: directory)
        let gpuURL = gpuEntitlementsURL(in: directory)
        try fullEntitlementsPlist.write(to: fullURL, atomically: true, encoding: .utf8)
        try gpuEntitlementsPlist.write(to: gpuURL, atomically: true, encoding: .utf8)
        return (fullURL, gpuURL)
    }

    @discardableResult
    static func ensureRestoreEntitlementsFiles(in directory: URL) throws -> (full: URL, gpu: URL) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fullURL = directory.appendingPathComponent("restore-full.plist")
        let gpuURL = directory.appendingPathComponent("restore-gpu.plist")
        try restoreFullEntitlementsPlist.write(to: fullURL, atomically: true, encoding: .utf8)
        try restoreGpuEntitlementsPlist.write(to: gpuURL, atomically: true, encoding: .utf8)
        return (fullURL, gpuURL)
    }

    static func resignApplicationInsideOut(
        _ application: URL,
        identity: SigningIdentity,
        entitlementsDirectory: URL,
        entitlementProfile: SigningEntitlementProfile = .droverInjection,
        progress: (@Sendable (String) -> Void)? = nil
    ) throws {
        let fileManager = FileManager.default
        let entitlements: (full: URL, gpu: URL)
        switch entitlementProfile {
        case .droverInjection:
            entitlements = try ensureEntitlementsFiles(in: entitlementsDirectory)
        case .cleanRestore:
            entitlements = try ensureRestoreEntitlementsFiles(in: entitlementsDirectory)
        }
        let fullEntitlementsURL = entitlements.full
        let gpuEntitlementsURL = entitlements.gpu

        let contentsURL = application.appendingPathComponent("Contents", isDirectory: true)
        let resolvedContentsPrefix = contentsURL.resolvingSymlinksInPath().path + "/"
        let rootInfoPlist = readInfoPlist(of: application)
        let rootExecutableName = rootInfoPlist?["CFBundleExecutable"] as? String
        let rootBundleIdentifier: String? = {
            guard let raw = rootInfoPlist?["CFBundleIdentifier"] as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        let rootMainExecutableResolved = rootExecutableName.map {
            contentsURL
                .appendingPathComponent("MacOS", isDirectory: true)
                .appendingPathComponent($0)
                .resolvingSymlinksInPath()
                .path
        }
        let rootOrigExecutableResolved = rootExecutableName.map {
            contentsURL
                .appendingPathComponent("MacOS", isDirectory: true)
                .appendingPathComponent($0 + "_orig")
                .resolvingSymlinksInPath()
                .path
        }

        let libraryExtensions: Set<String> = ["dylib", "so", "node"]
        var libraries: [URL] = []
        var standaloneExecutables: [(url: URL, insideFramework: Bool)] = []
        var nestedBundles: [(url: URL, isApp: Bool)] = []
        var seenResolvedPaths = Set<String>()

        let resourceKeys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        if let walker = fileManager.enumerator(at: contentsURL, includingPropertiesForKeys: Array(resourceKeys)) {
            for case let url as URL in walker {
                guard let values = try? url.resourceValues(forKeys: resourceKeys),
                      values.isSymbolicLink != true else {
                    continue
                }

                let resolved = url.resolvingSymlinksInPath().path
                let ext = url.pathExtension.lowercased()

                if values.isDirectory == true {
                    if ext == "framework" {
                        if seenResolvedPaths.insert(resolved).inserted {
                            nestedBundles.append((url: url, isApp: false))
                        }
                    } else if ext == "app" {
                        if seenResolvedPaths.insert(resolved).inserted {
                            nestedBundles.append((url: url, isApp: true))
                        }
                    }
                    continue
                }

                guard values.isRegularFile == true else { continue }

                if libraryExtensions.contains(ext) {
                    if seenResolvedPaths.insert(resolved).inserted {
                        libraries.append(url)
                    }
                    continue
                }

                guard resolved.hasPrefix(resolvedContentsPrefix) else { continue }
                let relativeInsideContents = String(resolved.dropFirst(resolvedContentsPrefix.count))

                // Detect standalone Mach-O executables anywhere inside Contents/ (including `<exe>_orig`,
                // Phoenix's `discord_media`, `updater_bootstrap`, `Contents/Helpers/*`, `chrome_crashpad_handler`,
                // `ShipIt`), excluding the root main executable and nested `.app` main executables.
                if resolved != rootMainExecutableResolved,
                   !relativeInsideContents.contains(".app/Contents/MacOS/"),
                   fileManager.isExecutableFile(atPath: url.path),
                   !isMainFrameworkBinary(relativePath: relativeInsideContents, fileName: url.lastPathComponent),
                   isMachOFile(url) {
                    if seenResolvedPaths.insert(resolved).inserted {
                        let insideFramework = relativeInsideContents.contains(".framework/")
                        standaloneExecutables.append((url: url, insideFramework: insideFramework))
                    }
                }
            }
        }

        let deepestFirst: (URL, URL) -> Bool = { lhs, rhs in
            let lDepth = lhs.pathComponents.count
            let rDepth = rhs.pathComponents.count
            if lDepth != rDepth {
                return lDepth > rDepth
            }
            if lhs.path.count != rhs.path.count {
                return lhs.path.count > rhs.path.count
            }
            return lhs.path < rhs.path
        }

        libraries.sort(by: deepestFirst)
        standaloneExecutables.sort { deepestFirst($0.url, $1.url) }
        nestedBundles.sort { lhs, rhs in
            let lDepth = lhs.url.pathComponents.count
            let rDepth = rhs.url.pathComponents.count
            if lDepth != rDepth {
                return lDepth > rDepth
            }
            // At equal depth (e.g. direct children of Contents/Frameworks), sign .framework before .app.
            if lhs.isApp != rhs.isApp {
                return !lhs.isApp
            }
            if lhs.url.path.count != rhs.url.path.count {
                return lhs.url.path.count > rhs.url.path.count
            }
            return lhs.url.path < rhs.url.path
        }

        progress?("Signing native libraries (\(libraries.count))...")
        for lib in libraries {
            try codesign(target: lib, identity: identity, entitlementsURL: nil, useHardenedRuntime: false)
        }

        if !standaloneExecutables.isEmpty {
            progress?("Signing helper binaries (\(standaloneExecutables.count))...")
            for exe in standaloneExecutables {
                // Non-framework standalone executables (including `<exe>_orig`, `discord_media`, `updater_bootstrap`)
                // receive Drover's full entitlements so dyld injection, JIT, mic, camera, and Metal GPU work.
                // Stamp `<exe>_orig` with the app's CFBundleIdentifier so its Designated Requirement matches
                // the main `.app` bundle for macOS TCC (Input Monitoring, Accessibility, Screen Recording).
                let exeEntitlements = exe.insideFramework ? nil : fullEntitlementsURL
                let exeIdentifier: String? =
                    (rootOrigExecutableResolved != nil &&
                     exe.url.resolvingSymlinksInPath().path == rootOrigExecutableResolved)
                    ? rootBundleIdentifier
                    : nil
                try codesign(
                    target: exe.url,
                    identity: identity,
                    entitlementsURL: exeEntitlements,
                    useHardenedRuntime: true,
                    identifier: exeIdentifier
                )
            }
        }

        if !nestedBundles.isEmpty {
            progress?("Signing frameworks and helper apps (\(nestedBundles.count))...")
            for bundle in nestedBundles {
                if bundle.isApp {
                    let helperName = bundle.url.lastPathComponent.lowercased()
                    let bundleEntitlements = helperName.contains("(gpu)") ? gpuEntitlementsURL : fullEntitlementsURL
                    try codesign(target: bundle.url, identity: identity, entitlementsURL: bundleEntitlements, useHardenedRuntime: true)
                } else {
                    // Sign Electron Framework.framework and sibling frameworks with the exact same identity so Team IDs match.
                    try codesign(target: bundle.url, identity: identity, entitlementsURL: nil, useHardenedRuntime: true)
                }
            }
        }

        progress?("Signing main Discord bundle...")
        try codesign(target: application, identity: identity, entitlementsURL: fullEntitlementsURL, useHardenedRuntime: true)
    }

    static func verifyDeepStrictSignature(of application: URL) -> Bool {
        guard let output = try? runTool(
            "/usr/bin/codesign",
            ["--verify", "--deep", "--strict", application.path],
            allowFailure: true
        ) else {
            return false
        }
        return output.exitCode == 0
    }

    static func assertDeepStrictSignature(of application: URL) throws {
        let output = try runTool(
            "/usr/bin/codesign",
            ["--verify", "--deep", "--strict", application.path],
            allowFailure: true
        )
        guard output.exitCode == 0 else {
            throw DroverError.message(
                "Code signature verification failed for \(application.lastPathComponent): \(output.combinedOutput)"
            )
        }
    }

    /// Scans `UserData/<profileKey>/` for downloaded Mach-O executables or nested `.app` bundles (such as in-app
    /// Phoenix updates, `discord_media`, or `updater_bootstrap`) and signs any that do not yet carry Drover's
    /// dyld-injection entitlements (or all of them when the signing identity changes).
    static func resignDownloadedBinariesIfNeeded(
        in userDataDirectory: URL,
        identity: SigningIdentity,
        entitlementsURL: URL,
        progress: (@Sendable (String) -> Void)? = nil
    ) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: userDataDirectory.path) else {
            return
        }

        let signingStampURL = userDataDirectory.appendingPathComponent(".drover-signing-id")
        let previousStamp = try? String(contentsOf: signingStampURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let forceResignAll = (previousStamp != identity.hash)

        let skippedDirectoryNames: Set<String> = [
            "Cache",
            "Code Cache",
            "GPUCache",
            "DawnCache",
            "DawnWebGPUCache",
            "DawnGraphiteCache",
            "GrShaderCache",
            "ShaderCache",
            "IndexedDB",
            "Local Storage",
            "Session Storage",
            "Service Worker",
            "blob_storage",
            "WebStorage",
            "shared_proto_db",
            "Crashpad"
        ]

        let resolvedRootPrefix = userDataDirectory.resolvingSymlinksInPath().path + "/"
        let libraryExtensions: Set<String> = ["dylib", "so", "node"]
        var nestedApps: [URL] = []
        var standaloneExecutables: [URL] = []
        var seenResolved = Set<String>()

        let resourceKeys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        if let walker = fileManager.enumerator(at: userDataDirectory, includingPropertiesForKeys: Array(resourceKeys)) {
            for case let url as URL in walker {
                guard let values = try? url.resourceValues(forKeys: resourceKeys),
                      values.isSymbolicLink != true else {
                    continue
                }

                let resolved = url.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(resolvedRootPrefix) else { continue }
                let relative = String(resolved.dropFirst(resolvedRootPrefix.count))

                if values.isDirectory == true {
                    if skippedDirectoryNames.contains(url.lastPathComponent) {
                        walker.skipDescendants()
                        continue
                    }
                    if url.pathExtension.lowercased() == "app" {
                        if seenResolved.insert(resolved).inserted {
                            nestedApps.append(url)
                        }
                        walker.skipDescendants()
                    }
                    continue
                }

                guard values.isRegularFile == true else { continue }
                let ext = url.pathExtension.lowercased()
                if libraryExtensions.contains(ext) {
                    continue
                }
                if relative.contains(".app/") || relative.contains(".framework/") {
                    continue
                }
                if fileManager.isExecutableFile(atPath: url.path),
                   isMachOFile(url),
                   seenResolved.insert(resolved).inserted {
                    standaloneExecutables.append(url)
                }
            }
        }

        let entitlementsDir = entitlementsURL.deletingLastPathComponent()
        var resignedCount = 0

        for appURL in nestedApps {
            let mainExeName = readInfoPlist(of: appURL)?["CFBundleExecutable"] as? String
            let mainExeURL = mainExeName.map {
                appURL.appendingPathComponent("Contents/MacOS", isDirectory: true).appendingPathComponent($0)
            }
            let alreadySigned = !forceResignAll && (mainExeURL.map { binaryContainsDroverEntitlement($0) } ?? false)
            if !alreadySigned {
                resignedCount += 1
                progress?("Signing downloaded \(appURL.lastPathComponent)...")
                clearQuarantine(from: appURL)
                try resignApplicationInsideOut(
                    appURL,
                    identity: identity,
                    entitlementsDirectory: entitlementsDir,
                    progress: nil
                )
            }
        }

        for exeURL in standaloneExecutables {
            let alreadySigned = !forceResignAll && binaryContainsDroverEntitlement(exeURL)
            if !alreadySigned {
                resignedCount += 1
                progress?("Signing downloaded \(exeURL.lastPathComponent)...")
                clearQuarantine(from: exeURL)
                try codesign(
                    target: exeURL,
                    identity: identity,
                    entitlementsURL: entitlementsURL,
                    useHardenedRuntime: true
                )
            }
        }

        if resignedCount > 0 || previousStamp != identity.hash {
            try? identity.hash.write(to: signingStampURL, atomically: true, encoding: .utf8)
        }
    }

    static func binaryContainsDroverEntitlement(_ fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return false
        }
        defer { try? handle.close() }

        let maxTailBytes: UInt64 = 2 * 1024 * 1024
        guard let fileSize = try? handle.seekToEnd() else {
            return false
        }
        let offset: UInt64 = fileSize > maxTailBytes ? (fileSize - maxTailBytes) : 0
        do {
            try handle.seek(toOffset: offset)
        } catch {
            return false
        }
        guard let tailData = try? handle.readToEnd(), !tailData.isEmpty else {
            return false
        }
        return tailData.range(of: dyldEntitlementNeedle) != nil &&
            tailData.range(of: disableLibraryValidationNeedle) != nil
    }

    private static func codesign(
        target: URL,
        identity: SigningIdentity,
        entitlementsURL: URL?,
        useHardenedRuntime: Bool,
        identifier: String? = nil
    ) throws {
        var arguments = ["--force", "--sign", identity.hash, "--timestamp=none"]
        if useHardenedRuntime && !identity.isAdHoc {
            arguments += ["--options", "runtime"]
        }
        if let identifier, !identifier.isEmpty {
            arguments += ["--identifier", identifier]
        }
        if let entitlementsURL {
            arguments += ["--entitlements", entitlementsURL.path]
        }
        arguments.append(target.path)

        do {
            _ = try runTool("/usr/bin/codesign", arguments)
        } catch DroverError.message(let detail) {
            throw DroverError.message("Could not code-sign \(target.lastPathComponent): \(detail)")
        }
    }

    static func clearQuarantine(from url: URL) {
        _ = try? runTool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", url.path], allowFailure: true)
    }

    // MARK: - Info.plist & Hashing Helpers

    static func sha256Hex(of fileURL: URL) throws -> String {
        let data = try Data(contentsOf: fileURL)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func readInfoPlist(of bundleURL: URL) -> [String: Any]? {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return plist
    }

    // MARK: - Mach-O Inspection Helpers

    private static func isMainFrameworkBinary(relativePath: String, fileName: String) -> Bool {
        let components = relativePath.split(separator: "/").map(String.init)
        guard let fwIndex = components.lastIndex(where: { $0.hasSuffix(".framework") }) else {
            return false
        }
        let frameworkBaseName = String(components[fwIndex].dropLast(".framework".count))
        return fileName == frameworkBaseName
    }

    private static func isMachOFile(_ fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return false
        }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else {
            return false
        }
        let magic =
            (UInt32(header[0]) << 24) |
            (UInt32(header[1]) << 16) |
            (UInt32(header[2]) << 8) |
            UInt32(header[3])
        // Mach-O 32/64 & Fat universal headers (both endiannesses).
        switch magic {
        case 0xFEEDFACE, 0xCEFAEDFE,
             0xFEEDFACF, 0xCFFAEDFE,
             0xCAFEBABE, 0xBEBAFECA,
             0xCAFEBABF, 0xBFBAFECA:
            return true
        default:
            return false
        }
    }
}
