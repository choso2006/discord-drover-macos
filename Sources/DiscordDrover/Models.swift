import Foundation

enum ProxyMode: String, CaseIterable, Identifiable, Sendable {
    case direct
    case http
    case socks5

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .direct: return "Direct"
        case .http: return "HTTP"
        case .socks5: return "SOCKS5"
        }
    }

    var fullDisplayName: String {
        switch self {
        case .direct: return "Direct mode"
        case .http: return "HTTP proxy"
        case .socks5: return "SOCKS5 proxy"
        }
    }
}

enum DiscordClientEngine: String, Sendable {
    case electron
    case phoenixOrNative

    var displayName: String {
        switch self {
        case .electron: return "Electron"
        case .phoenixOrNative: return "Phoenix / Native"
        }
    }

    static func detect(in bundleURL: URL) -> DiscordClientEngine {
        let electronFramework = bundleURL
            .appendingPathComponent("Contents/Frameworks/Electron Framework.framework", isDirectory: true)
        if FileManager.default.fileExists(atPath: electronFramework.path) {
            return .electron
        }
        return .phoenixOrNative
    }
}

enum DroverInstallState: Equatable, Sendable {
    case notInstalled
    case installed(identity: String, needsReinstall: Bool)

    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    var needsReinstall: Bool {
        if case .installed(_, let needs) = self { return needs }
        return false
    }

    var installedIdentity: String? {
        if case .installed(let identity, _) = self { return identity }
        return nil
    }

    var badgeText: String {
        switch self {
        case .notInstalled:
            return "Not Installed"
        case .installed(_, let needsReinstall):
            return needsReinstall ? "Reinstall Needed" : "Installed"
        }
    }
}

enum PendingDiscordAction: Equatable, Sendable {
    case install(forceReinstall: Bool)
    case uninstall

    var buttonLabel: String {
        switch self {
        case .install(let force):
            return force ? "Reinstall" : "Install"
        case .uninstall:
            return "Uninstall"
        }
    }
}

struct DiscordApplication: Identifiable, Hashable, Sendable {
    let name: String
    let path: String
    let bundleIdentifier: String?
    let version: String?
    let engine: DiscordClientEngine
    let isInUserApplications: Bool
    let isCustom: Bool

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    /// Stable, space-free profile folder name under `UserData/<profileKey>/` and `Backups/<profileKey>.app`.
    var profileKey: String {
        let stripped = name.replacingOccurrences(of: " ", with: "")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = stripped.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let trimmed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
        return trimmed.isEmpty ? "Discord" : trimmed
    }

    func displayLabel(disambiguateLocation: Bool) -> String {
        var label = name
        if disambiguateLocation {
            if isCustom {
                let parent = url.deletingLastPathComponent().lastPathComponent
                label += parent.isEmpty ? " (Custom)" : " (\(parent))"
            } else {
                label += isInUserApplications ? " (~/Applications)" : " (/Applications)"
            }
        } else if isCustom {
            label += " (Custom)"
        }
        if let version, !version.isEmpty {
            label += " \(version)"
        }
        return label
    }
}

enum SigningIdentityKind: Int, Comparable, Sendable {
    case appleDevelopment = 0
    case developerID = 1
    case appleDistribution = 2
    case localSelfSigned = 3
    case otherCertificate = 4
    case adHoc = 5

    static func < (lhs: SigningIdentityKind, rhs: SigningIdentityKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var categoryLabel: String {
        switch self {
        case .appleDevelopment: return "Apple Development"
        case .developerID: return "Developer ID"
        case .appleDistribution: return "Apple Distribution"
        case .localSelfSigned: return "Local Certificate"
        case .otherCertificate: return "Certificate"
        case .adHoc: return "Ad-Hoc"
        }
    }
}

struct SigningIdentity: Identifiable, Hashable, Sendable {
    let hash: String
    let name: String
    let kind: SigningIdentityKind

    static let adHoc = SigningIdentity(hash: "-", name: "Ad-Hoc (No Certificate)", kind: .adHoc)

    var id: String { hash }
    var isAdHoc: Bool { hash == "-" || kind == .adHoc }

    var shortDisplayName: String {
        if isAdHoc {
            return "Ad-Hoc (-)"
        }
        return name
    }
}

enum SigningPreference: Hashable, Sendable {
    case automatic
    case specific(hash: String)
    case adHoc

    var storageValue: String {
        switch self {
        case .automatic: return "auto"
        case .specific(let hash): return hash.uppercased()
        case .adHoc: return "-"
        }
    }

    init(storageValue: String?) {
        guard let raw = storageValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            self = .automatic
            return
        }
        if raw == "auto" {
            self = .automatic
        } else if raw == "-" {
            self = .adHoc
        } else {
            self = .specific(hash: raw.uppercased())
        }
    }
}

struct SigningResolution: Sendable {
    let identity: SigningIdentity
    let isFallbackAdHoc: Bool
    let warning: String?
}

enum PacketStatus: Equatable, Sendable {
    case builtInActive(byteCount: Int)
    case customActive(byteCount: Int)
    case disabled
    case missing

    var summaryText: String {
        switch self {
        case .builtInActive(let bytes):
            return "Built-in packet active (\(bytes) bytes)"
        case .customActive(let bytes):
            return "Custom packet active (\(bytes) bytes)"
        case .disabled:
            return "Disabled (DROVER_PACKET_PATH=NONE)"
        case .missing:
            return "Not installed"
        }
    }

    var isActive: Bool {
        switch self {
        case .builtInActive, .customActive:
            return true
        case .disabled, .missing:
            return false
        }
    }
}

struct ParsedProxyConfig: Equatable, Sendable {
    let mode: ProxyMode
    let host: String
    let port: Int?
    let authentication: Bool
    let login: String
    let password: String

    static let direct = ParsedProxyConfig(
        mode: .direct,
        host: "",
        port: nil,
        authentication: false,
        login: "",
        password: ""
    )

    /// Parses `drover.ini` proxy string with parity to hdrover v0.10 (`Options.pas`) and `DroverShim.c`:
    /// - Supports `http://`, `https://` (normalized to `.http`), `socks5://`, or bare `host:port` (`.http`).
    /// - Splits userinfo on the LAST `@` and FIRST `:` so passwords may contain `:` or `@`.
    /// - Supports bracketed IPv6 hosts such as `[::1]:1080`.
    static func parse(_ rawValue: String) -> ParsedProxyConfig {
        var text = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") {
            text.removeLast()
        }
        guard !text.isEmpty else {
            return .direct
        }

        let mode: ProxyMode
        let remainder: String
        if let schemeRange = text.range(of: "://") {
            let scheme = text[..<schemeRange.lowerBound].lowercased()
            switch scheme {
            case "http", "https":
                mode = .http
            case "socks5":
                mode = .socks5
            default:
                return .direct
            }
            remainder = String(text[schemeRange.upperBound...])
        } else {
            mode = .http
            remainder = text
        }

        var login = ""
        var password = ""
        let hostPort: String
        if let atIndex = remainder.lastIndex(of: "@") {
            let userInfo = String(remainder[..<atIndex])
            hostPort = String(remainder[remainder.index(after: atIndex)...])
            if let colonIndex = userInfo.firstIndex(of: ":") {
                login = String(userInfo[..<colonIndex])
                password = String(userInfo[userInfo.index(after: colonIndex)...])
            } else {
                return .direct
            }
        } else {
            hostPort = remainder
        }

        guard let (parsedHost, parsedPort) = splitHostAndPort(hostPort) else {
            return .direct
        }

        let hasAuth = !login.isEmpty && !password.isEmpty
        return ParsedProxyConfig(
            mode: mode,
            host: parsedHost,
            port: parsedPort,
            authentication: hasAuth,
            login: hasAuth ? login : "",
            password: hasAuth ? password : ""
        )
    }

    private static func splitHostAndPort(_ hostPort: String) -> (String, Int)? {
        let trimmed = hostPort.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        let host: String
        let portString: String
        if trimmed.hasPrefix("[") {
            guard let closingBracket = trimmed.firstIndex(of: "]"),
                  closingBracket > trimmed.index(after: trimmed.startIndex) else {
                return nil
            }
            let afterBracket = trimmed.index(after: closingBracket)
            guard afterBracket < trimmed.endIndex, trimmed[afterBracket] == ":" else { return nil }
            host = String(trimmed[...closingBracket])
            portString = String(trimmed[trimmed.index(after: afterBracket)...])
        } else {
            guard let lastColon = trimmed.lastIndex(of: ":") else { return nil }
            host = String(trimmed[..<lastColon])
            portString = String(trimmed[trimmed.index(after: lastColon)...])
            if host.contains(":") {
                return nil
            }
        }

        guard !host.isEmpty,
              let port = Int(portString),
              (1...65535).contains(port) else {
            return nil
        }
        return (host, port)
    }
}

struct LaunchSettings: Sendable {
    let mode: ProxyMode
    let host: String
    let port: Int?
    let authentication: Bool
    let login: String
    let password: String
    let packetEnabled: Bool
    let debugLogging: Bool
    let signingPreference: SigningPreference

    /// Value written to `drover.ini` (`proxy = ...`). Uses raw credentials matching hdrover v0.10 & `DroverShim.c`.
    var iniProxyValue: String {
        guard mode != .direct, let port else { return "" }
        var value = "\(mode.rawValue)://"
        if authentication && !login.isEmpty && !password.isEmpty {
            value += "\(login):\(password)@"
        }
        return value + "\(host):\(port)"
    }

    /// Privacy-safe summary for diagnostic logs (never includes proxy passwords).
    var redactedSummary: String {
        guard mode != .direct, let port else {
            return "direct"
        }
        let authTag = authentication ? " (auth enabled)" : ""
        return "\(mode.rawValue)://\(host):\(port)\(authTag)"
    }
}

enum ProxyFormatting {
    /// RFC 3986 unreserved byte percent-encoder matching `Options.pas` (`PercentEncodeUserInfo`).
    static func percentEncodeUserInfo(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            let isUnreserved =
                (byte >= 0x61 && byte <= 0x7A) || // a-z
                (byte >= 0x41 && byte <= 0x5A) || // A-Z
                (byte >= 0x30 && byte <= 0x39) || // 0-9
                byte == 0x2D || // -
                byte == 0x2E || // .
                byte == 0x5F || // _
                byte == 0x7E    // ~
            if isUnreserved {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    static func validateProxyHost(_ rawHost: String) throws -> String {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw DroverError.message("Enter a proxy host (for example 127.0.0.1 or [::1]).")
        }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/@"))
        if host.rangeOfCharacter(from: forbidden) != nil {
            throw DroverError.message("Proxy host cannot contain spaces, '/', or '@'.")
        }
        if host.contains(":") || host.contains("[") || host.contains("]") {
            guard host.hasPrefix("[") && host.hasSuffix("]") else {
                throw DroverError.message("Wrap IPv6 addresses in brackets (for example [::1]) and put the port in the Port field.")
            }
            let inner = String(host.dropFirst().dropLast())
            guard !inner.isEmpty, !inner.contains("["), !inner.contains("]"), inner.contains(":") else {
                throw DroverError.message("Enter a valid bracketed IPv6 address such as [::1].")
            }
        }
        return host
    }

    static func validateProxyPort(_ rawPort: String) throws -> Int {
        let trimmed = rawPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let numericPort = Int(trimmed), (1...65535).contains(numericPort) else {
            throw DroverError.message("Enter a proxy port between 1 and 65535.")
        }
        return numericPort
    }

    static func validateCredentials(mode: ProxyMode, login: String, password: String) throws -> (String, String) {
        let cleanLogin = login.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLogin.isEmpty, !password.isEmpty else {
            throw DroverError.message("Enter both a proxy username and password, or turn off proxy authentication.")
        }
        if cleanLogin.contains(":") {
            throw DroverError.message("Proxy username cannot contain the ':' character.")
        }
        let newlines = CharacterSet.newlines
        if cleanLogin.rangeOfCharacter(from: newlines) != nil || password.rangeOfCharacter(from: newlines) != nil {
            throw DroverError.message("Proxy credentials cannot contain line breaks.")
        }
        if mode == .socks5 {
            if cleanLogin.utf8.count > 255 || password.utf8.count > 255 {
                throw DroverError.message("SOCKS5 username and password must each be 255 bytes or fewer.")
            }
        }
        return (cleanLogin, password)
    }
}

enum DroverError: LocalizedError, Sendable {
    case message(String)
    case signingCertificateRequired(String)
    case runningApplicationRequiresQuit(String)

    var errorDescription: String? {
        switch self {
        case .message(let text):
            return text
        case .signingCertificateRequired(let text):
            return text
        case .runningApplicationRequiresQuit(let text):
            return text
        }
    }

    var isSigningCertificateRequired: Bool {
        if case .signingCertificateRequired = self {
            return true
        }
        return false
    }

    var isRunningApplicationRequiresQuit: Bool {
        if case .runningApplicationRequiresQuit = self {
            return true
        }
        return false
    }
}
