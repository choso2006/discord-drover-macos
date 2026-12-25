import Darwin
import Foundation

struct ConnectionTestStep: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let kind: StatusKind
    let detail: String

    init(id: UUID = UUID(), name: String, kind: StatusKind, detail: String) {
        self.id = id
        self.name = name
        self.kind = kind
        self.detail = detail
    }
}

struct ConnectionTestReport: Equatable, Sendable {
    let overallKind: StatusKind
    let summary: String
    let steps: [ConnectionTestStep]
}

enum ConnectionTester {
    private enum Outcome<Value, Failure> {
        case success(Value)
        case failure(Failure)
    }

    private static let tcpTimeoutSeconds: TimeInterval = 3.5
    private static let udpTimeoutSeconds: TimeInterval = 2.0
    private static let maxUDPPacketBytes: Int = 65507
    private static let maxHTTPHeaderBytes: Int = 8192

    static func run(
        settings: LaunchSettings,
        packetFileURL: URL = DroverRuntime.packetFileURL,
        tcpTargetHost: String = "discord.com",
        tcpTargetPort: UInt16 = 443,
        stunHost: String = "stun.cloudflare.com",
        stunPort: UInt16 = 3478
    ) -> ConnectionTestReport {
        let tcpStep = runTCPStep(
            settings: settings,
            targetHost: tcpTargetHost,
            targetPort: tcpTargetPort
        )
        let udpStep = runUDPStep(
            packetEnabled: settings.packetEnabled,
            packetFileURL: packetFileURL,
            stunHost: stunHost,
            stunPort: stunPort
        )

        let steps = [tcpStep, udpStep]
        let overallKind: StatusKind
        let summary: String

        if steps.contains(where: { $0.kind == .error }) {
            overallKind = .error
            if tcpStep.kind == .error {
                summary = "Connection test failed: \(tcpStep.detail)"
            } else {
                summary = "Voice UDP check failed: \(udpStep.detail)"
            }
        } else if steps.contains(where: { $0.kind == .warning }) {
            overallKind = .warning
            summary = "TCP check passed; Voice UDP reported a warning."
        } else {
            overallKind = .success
            summary = "All connection checks passed (\(settings.redactedSummary))."
        }

        return ConnectionTestReport(
            overallKind: overallKind,
            summary: summary,
            steps: steps
        )
    }

    // MARK: - Headless CLI Entrypoint

    /// Headless CLI for CI and scripting:
    ///   --test-connection --mode direct|http|socks5
    ///   [--host H --port P --user U --pass PW]
    ///   [--tcp-host H --tcp-port P]
    ///   [--stun-host H --stun-port P]
    ///   [--packet-path PATH|NONE]
    ///   [--plain]
    ///
    /// Prints JSON (default) or concise plain text (`--plain`) to stdout.
    /// Exits 0 on `.success` / `.warning`, and 1 on `.error`.
    static func runCLI(arguments: [String]) -> Int32 {
        var modeRaw = "direct"
        var host = ""
        var portRaw = ""
        var user = ""
        var pass = ""
        var tcpHost = "discord.com"
        var tcpPort: UInt16 = 443
        var stunHost = "stun.cloudflare.com"
        var stunPort: UInt16 = 3478
        var packetEnabled = true
        var packetFileURL = DroverRuntime.packetFileURL
        var plainOutput = false

        var parseError: String?

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]

            func nextValue(for flag: String) -> String? {
                let nextIndex = index + 1
                guard nextIndex < arguments.count else {
                    parseError = "Missing value for \(flag)."
                    return nil
                }
                index = nextIndex
                return arguments[nextIndex]
            }

            switch arg {
            case "--test-connection", "--json":
                break
            case "--plain":
                plainOutput = true
            case "--mode":
                if let value = nextValue(for: arg) {
                    modeRaw = value.lowercased()
                }
            case "--host":
                if let value = nextValue(for: arg) {
                    host = value
                }
            case "--port":
                if let value = nextValue(for: arg) {
                    portRaw = value
                }
            case "--user", "--login":
                if let value = nextValue(for: arg) {
                    user = value
                }
            case "--pass", "--password":
                if let value = nextValue(for: arg) {
                    pass = value
                }
            case "--tcp-host":
                if let value = nextValue(for: arg) {
                    tcpHost = value
                }
            case "--tcp-port":
                if let value = nextValue(for: arg) {
                    if let parsed = UInt16(value), parsed >= 1 {
                        tcpPort = parsed
                    } else {
                        parseError = "Invalid --tcp-port value: \(value)."
                    }
                }
            case "--stun-host":
                if let value = nextValue(for: arg) {
                    stunHost = value
                }
            case "--stun-port":
                if let value = nextValue(for: arg) {
                    if let parsed = UInt16(value), parsed >= 1 {
                        stunPort = parsed
                    } else {
                        parseError = "Invalid --stun-port value: \(value)."
                    }
                }
            case "--packet-path":
                if let value = nextValue(for: arg) {
                    if value.caseInsensitiveCompare("NONE") == .orderedSame {
                        packetEnabled = false
                    } else {
                        packetEnabled = true
                        packetFileURL = URL(fileURLWithPath: value)
                    }
                }
            default:
                parseError = "Unknown argument: \(arg)"
            }

            if parseError != nil {
                break
            }
            index += 1
        }

        if let parseError {
            let report = ConnectionTestReport(
                overallKind: .error,
                summary: parseError,
                steps: [
                    ConnectionTestStep(name: "Arguments", kind: .error, detail: parseError)
                ]
            )
            emitCLIReport(report, plainOutput: plainOutput)
            return 1
        }

        guard let mode = ProxyMode(rawValue: modeRaw) else {
            let msg = "Invalid --mode '\(modeRaw)'. Expected direct, http, or socks5."
            let report = ConnectionTestReport(
                overallKind: .error,
                summary: msg,
                steps: [
                    ConnectionTestStep(name: "Arguments", kind: .error, detail: msg)
                ]
            )
            emitCLIReport(report, plainOutput: plainOutput)
            return 1
        }

        let settings: LaunchSettings
        if mode == .direct {
            settings = LaunchSettings(
                mode: .direct,
                host: "",
                port: nil,
                authentication: false,
                login: "",
                password: "",
                packetEnabled: packetEnabled,
                debugLogging: false,
                signingPreference: .automatic
            )
        } else {
            do {
                let validHost = try ProxyFormatting.validateProxyHost(host)
                let validPort = try ProxyFormatting.validateProxyPort(portRaw)
                let useAuth = !user.isEmpty || !pass.isEmpty
                var validUser = ""
                var validPass = ""
                if useAuth {
                    (validUser, validPass) = try ProxyFormatting.validateCredentials(
                        mode: mode,
                        login: user,
                        password: pass
                    )
                }
                settings = LaunchSettings(
                    mode: mode,
                    host: validHost,
                    port: validPort,
                    authentication: useAuth,
                    login: validUser,
                    password: validPass,
                    packetEnabled: packetEnabled,
                    debugLogging: false,
                    signingPreference: .automatic
                )
            } catch {
                let msg = redactSecret(in: error.localizedDescription, secret: pass, user: user)
                let report = ConnectionTestReport(
                    overallKind: .error,
                    summary: msg,
                    steps: [
                        ConnectionTestStep(name: "Configuration", kind: .error, detail: msg)
                    ]
                )
                emitCLIReport(report, plainOutput: plainOutput)
                return 1
            }
        }

        let report = run(
            settings: settings,
            packetFileURL: packetFileURL,
            tcpTargetHost: tcpHost,
            tcpTargetPort: tcpPort,
            stunHost: stunHost,
            stunPort: stunPort
        )
        emitCLIReport(report, plainOutput: plainOutput)
        return report.overallKind == .error ? 1 : 0
    }

    // MARK: - Step 1: TCP / Proxy Check

    private static func runTCPStep(
        settings: LaunchSettings,
        targetHost: String,
        targetPort: UInt16
    ) -> ConnectionTestStep {
        switch settings.mode {
        case .direct:
            return runDirectTCPCheck(targetHost: targetHost, targetPort: targetPort)
        case .http:
            return runHTTPProxyCheck(settings: settings, targetHost: targetHost, targetPort: targetPort)
        case .socks5:
            return runSOCKS5ProxyCheck(settings: settings, targetHost: targetHost, targetPort: targetPort)
        }
    }

    private static func runDirectTCPCheck(
        targetHost: String,
        targetPort: UInt16
    ) -> ConnectionTestStep {
        let stepName = "TCP / Direct"
        let start = ProcessInfo.processInfo.systemUptime

        switch connectTCP(host: targetHost, port: targetPort, timeoutSeconds: tcpTimeoutSeconds) {
        case .success(let fd):
            defer { _ = Darwin.close(fd) }
            let elapsedMs = elapsedMilliseconds(since: start)
            return ConnectionTestStep(
                name: stepName,
                kind: .success,
                detail: "Connected to \(targetHost):\(targetPort) (\(elapsedMs) ms)."
            )
        case .failure(let message):
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Could not reach \(targetHost):\(targetPort): \(message)."
            )
        }
    }

    private static func runHTTPProxyCheck(
        settings: LaunchSettings,
        targetHost: String,
        targetPort: UInt16
    ) -> ConnectionTestStep {
        let stepName = "TCP / HTTP Proxy"
        guard !settings.host.isEmpty,
              let rawPort = settings.port,
              (1...65535).contains(rawPort) else {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "HTTP proxy host or port is missing or invalid."
            )
        }
        let proxyPort = UInt16(rawPort)
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + tcpTimeoutSeconds

        let fd: Int32
        switch connectTCP(host: settings.host, port: proxyPort, timeoutSeconds: tcpTimeoutSeconds) {
        case .success(let connectedFD):
            fd = connectedFD
        case .failure(let message):
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Could not connect to HTTP proxy \(settings.host):\(proxyPort): \(message)."
            )
        }
        defer { _ = Darwin.close(fd) }

        let targetAuthority = formatHostPortForHTTP(host: targetHost, port: targetPort)
        var requestText = "CONNECT \(targetAuthority) HTTP/1.1\r\n"
        requestText += "Host: \(targetAuthority)\r\n"
        if settings.authentication && !settings.login.isEmpty && !settings.password.isEmpty {
            let credentials = "\(settings.login):\(settings.password)"
            let encoded = Data(credentials.utf8).base64EncodedString()
            requestText += "Proxy-Authorization: Basic \(encoded)\r\n"
        }
        requestText += "\r\n"

        let sendErr = sendAll(fd: fd, bytes: Array(requestText.utf8), deadline: deadline)
        if sendErr != 0 {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Failed sending HTTP CONNECT to \(settings.host):\(proxyPort): \(posixErrorString(sendErr))."
            )
        }

        let responseData: Data
        switch recvHTTPHeaders(fd: fd, maxBytes: maxHTTPHeaderBytes, deadline: deadline) {
        case .success(let data):
            responseData = data
        case .failure(let err):
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Failed reading HTTP proxy response: \(posixErrorString(err))."
            )
        }

        let responseString = String(decoding: responseData, as: UTF8.self)
        let firstLineRaw = responseString
            .split(whereSeparator: { $0 == "\r" || $0 == "\n" })
            .first
            .map(String.init) ?? ""
        let firstLine = sanitizeExternalLine(
            firstLineRaw,
            secret: settings.password,
            user: settings.login
        )

        let tokens = firstLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard tokens.count >= 2,
              tokens[0].uppercased().hasPrefix("HTTP/"),
              let statusCode = Int(tokens[1]) else {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: firstLine.isEmpty
                    ? "HTTP proxy closed connection without a status line."
                    : "Unexpected HTTP proxy response: \(firstLine)."
            )
        }

        if statusCode == 200 {
            let elapsedMs = elapsedMilliseconds(since: start)
            return ConnectionTestStep(
                name: stepName,
                kind: .success,
                detail: "HTTP proxy \(settings.host):\(proxyPort) connected to \(targetHost):\(targetPort) (\(elapsedMs) ms)."
            )
        }
        if statusCode == 407 {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Proxy rejected credentials (HTTP 407)."
            )
        }
        return ConnectionTestStep(
            name: stepName,
            kind: .error,
            detail: "HTTP proxy rejected CONNECT: \(firstLine)."
        )
    }

    private static func runSOCKS5ProxyCheck(
        settings: LaunchSettings,
        targetHost: String,
        targetPort: UInt16
    ) -> ConnectionTestStep {
        let stepName = "TCP / SOCKS5 Proxy"
        guard !settings.host.isEmpty,
              let rawPort = settings.port,
              (1...65535).contains(rawPort) else {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "SOCKS5 proxy host or port is missing or invalid."
            )
        }

        let cleanTarget = stripIPv6Brackets(targetHost)
        let targetBytes = Array(cleanTarget.utf8)
        guard !targetBytes.isEmpty, targetBytes.count <= 255 else {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Invalid target host for SOCKS5 CONNECT."
            )
        }

        let wantAuth = settings.authentication && !settings.login.isEmpty && !settings.password.isEmpty
        let userBytes = Array(settings.login.utf8)
        let passBytes = Array(settings.password.utf8)
        if wantAuth && (userBytes.count > 255 || passBytes.count > 255) {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "SOCKS5 username and password must each be 255 bytes or fewer."
            )
        }

        let proxyPort = UInt16(rawPort)
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + tcpTimeoutSeconds

        let fd: Int32
        switch connectTCP(host: settings.host, port: proxyPort, timeoutSeconds: tcpTimeoutSeconds) {
        case .success(let connectedFD):
            fd = connectedFD
        case .failure(let message):
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Could not connect to SOCKS5 proxy \(settings.host):\(proxyPort): \(message)."
            )
        }
        defer { _ = Darwin.close(fd) }

        // 1. RFC 1928 method greeting
        let greeting: [UInt8] = wantAuth ? [0x05, 0x02, 0x00, 0x02] : [0x05, 0x01, 0x00]
        let greetSendErr = sendAll(fd: fd, bytes: greeting, deadline: deadline)
        if greetSendErr != 0 {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Failed sending SOCKS5 greeting: \(posixErrorString(greetSendErr))."
            )
        }

        let methodReply: [UInt8]
        switch recvExact(fd: fd, count: 2, deadline: deadline) {
        case .success(let bytes):
            methodReply = bytes
        case .failure(let err):
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Failed reading SOCKS5 greeting reply: \(posixErrorString(err))."
            )
        }

        guard methodReply[0] == 0x05 else {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: String(format: "Unexpected SOCKS version in greeting reply (0x%02X).", methodReply[0])
            )
        }

        let chosenMethod = methodReply[1]
        if chosenMethod == 0xFF {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: wantAuth
                    ? "SOCKS5 proxy rejected offered authentication methods (0xFF)."
                    : "SOCKS5 proxy requires authentication (no acceptable methods, 0xFF)."
            )
        } else if chosenMethod == 0x02 {
            guard wantAuth else {
                return ConnectionTestStep(
                    name: stepName,
                    kind: .error,
                    detail: "SOCKS5 proxy requested username/password authentication, but authentication is disabled."
                )
            }

            // 2. RFC 1929 username/password subnegotiation
            var authPacket = [UInt8]()
            authPacket.reserveCapacity(3 + userBytes.count + passBytes.count)
            authPacket.append(0x01)
            authPacket.append(UInt8(userBytes.count))
            authPacket.append(contentsOf: userBytes)
            authPacket.append(UInt8(passBytes.count))
            authPacket.append(contentsOf: passBytes)

            let authSendErr = sendAll(fd: fd, bytes: authPacket, deadline: deadline)
            if authSendErr != 0 {
                return ConnectionTestStep(
                    name: stepName,
                    kind: .error,
                    detail: "Failed sending SOCKS5 credentials: \(posixErrorString(authSendErr))."
                )
            }

            let authReply: [UInt8]
            switch recvExact(fd: fd, count: 2, deadline: deadline) {
            case .success(let bytes):
                authReply = bytes
            case .failure(let err):
                return ConnectionTestStep(
                    name: stepName,
                    kind: .error,
                    detail: "Failed reading SOCKS5 authentication reply: \(posixErrorString(err))."
                )
            }

            if authReply[0] != 0x01 || authReply[1] != 0x00 {
                return ConnectionTestStep(
                    name: stepName,
                    kind: .error,
                    detail: "SOCKS5 proxy rejected username/password credentials."
                )
            }
        } else if chosenMethod != 0x00 {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: String(format: "SOCKS5 proxy selected unsupported authentication method (0x%02X).", chosenMethod)
            )
        }

        // 3. RFC 1928 CONNECT request (ATYP = 0x03 domain name)
        var connectPacket = [UInt8]()
        connectPacket.reserveCapacity(7 + targetBytes.count)
        connectPacket.append(0x05)
        connectPacket.append(0x01)
        connectPacket.append(0x00)
        connectPacket.append(0x03)
        connectPacket.append(UInt8(targetBytes.count))
        connectPacket.append(contentsOf: targetBytes)
        connectPacket.append(UInt8((targetPort >> 8) & 0xFF))
        connectPacket.append(UInt8(targetPort & 0xFF))

        let connectSendErr = sendAll(fd: fd, bytes: connectPacket, deadline: deadline)
        if connectSendErr != 0 {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Failed sending SOCKS5 CONNECT request: \(posixErrorString(connectSendErr))."
            )
        }

        let replyHeader: [UInt8]
        switch recvExact(fd: fd, count: 4, deadline: deadline) {
        case .success(let bytes):
            replyHeader = bytes
        case .failure(let err):
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: "Failed reading SOCKS5 CONNECT reply: \(posixErrorString(err))."
            )
        }

        guard replyHeader[0] == 0x05 else {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: String(format: "Unexpected SOCKS version in CONNECT reply (0x%02X).", replyHeader[0])
            )
        }

        let rep = replyHeader[1]
        let atyp = replyHeader[3]

        let drainDeadline = (rep == 0x00)
            ? deadline
            : min(deadline, ProcessInfo.processInfo.systemUptime + 0.25)
        let drainResult = drainSOCKS5BoundAddress(fd: fd, atyp: atyp, deadline: drainDeadline)
        if rep != 0x00 {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: socks5ReplyDescription(rep) + "."
            )
        }
        if case .failure(let drainMessage) = drainResult {
            return ConnectionTestStep(
                name: stepName,
                kind: .error,
                detail: drainMessage
            )
        }

        let elapsedMs = elapsedMilliseconds(since: start)
        return ConnectionTestStep(
            name: stepName,
            kind: .success,
            detail: "SOCKS5 proxy \(settings.host):\(proxyPort) connected to \(targetHost):\(targetPort) (\(elapsedMs) ms)."
        )
    }

    private static func drainSOCKS5BoundAddress(
        fd: Int32,
        atyp: UInt8,
        deadline: TimeInterval
    ) -> Outcome<Void, String> {
        switch atyp {
        case 0x01: // IPv4 (4 bytes) + port (2 bytes)
            switch recvExact(fd: fd, count: 6, deadline: deadline) {
            case .success:
                return .success(())
            case .failure(let err):
                return .failure("Incomplete SOCKS5 IPv4 bound address: \(posixErrorString(err)).")
            }
        case 0x03: // 1-byte length + domain + port (2 bytes)
            switch recvExact(fd: fd, count: 1, deadline: deadline) {
            case .success(let lenBytes):
                let remaining = Int(lenBytes[0]) + 2
                switch recvExact(fd: fd, count: remaining, deadline: deadline) {
                case .success:
                    return .success(())
                case .failure(let err):
                    return .failure("Incomplete SOCKS5 domain bound address: \(posixErrorString(err)).")
                }
            case .failure(let err):
                return .failure("Incomplete SOCKS5 domain length: \(posixErrorString(err)).")
            }
        case 0x04: // IPv6 (16 bytes) + port (2 bytes)
            switch recvExact(fd: fd, count: 18, deadline: deadline) {
            case .success:
                return .success(())
            case .failure(let err):
                return .failure("Incomplete SOCKS5 IPv6 bound address: \(posixErrorString(err)).")
            }
        default:
            return .failure(String(format: "SOCKS5 proxy returned unsupported address type (0x%02X).", atyp))
        }
    }

    private static func socks5ReplyDescription(_ rep: UInt8) -> String {
        switch rep {
        case 0x01: return "SOCKS5 general server failure (0x01)"
        case 0x02: return "SOCKS5 connection not allowed by ruleset (0x02)"
        case 0x03: return "SOCKS5 network unreachable (0x03)"
        case 0x04: return "SOCKS5 host unreachable (0x04)"
        case 0x05: return "SOCKS5 connection refused by destination (0x05)"
        case 0x06: return "SOCKS5 TTL expired (0x06)"
        case 0x07: return "SOCKS5 command not supported (0x07)"
        case 0x08: return "SOCKS5 address type not supported (0x08)"
        default: return String(format: "SOCKS5 CONNECT failed (reply 0x%02X)", rep)
        }
    }

    // MARK: - Step 2: Voice UDP Prelude Check

    private static func runUDPStep(
        packetEnabled: Bool,
        packetFileURL: URL,
        stunHost: String,
        stunPort: UInt16
    ) -> ConnectionTestStep {
        let stepName = "Voice UDP"

        var packetBytes: [UInt8]?
        var missingPacketWarning = false
        let packetLabel: String

        if packetEnabled {
            if FileManager.default.fileExists(atPath: packetFileURL.path) {
                do {
                    let data = try Data(contentsOf: packetFileURL)
                    guard !data.isEmpty else {
                        return ConnectionTestStep(
                            name: stepName,
                            kind: .error,
                            detail: "UDP packet file is empty (0 bytes)."
                        )
                    }
                    guard data.count <= maxUDPPacketBytes else {
                        return ConnectionTestStep(
                            name: stepName,
                            kind: .error,
                            detail: "UDP packet file exceeds the \(maxUDPPacketBytes)-byte UDP datagram limit (\(data.count) bytes)."
                        )
                    }
                    packetBytes = Array(data)
                    packetLabel = "\(data.count) B packet + 0x00/0x01"
                } catch {
                    return ConnectionTestStep(
                        name: stepName,
                        kind: .error,
                        detail: "UDP packet file could not be read: \(error.localizedDescription)."
                    )
                }
            } else {
                missingPacketWarning = true
                packetLabel = "packet file missing, 0x00/0x01 only"
            }
        } else {
            packetLabel = "packet disabled, 0x00/0x01 only"
        }

        let cleanStunHost = stripIPv6Brackets(stunHost)
        guard !cleanStunHost.isEmpty, stunPort > 0 else {
            return ConnectionTestStep(
                name: stepName,
                kind: .warning,
                detail: "UDP prelude ready (\(packetLabel)), STUN probe skipped (no STUN endpoint configured)."
            )
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let gaiCode = getaddrinfo(cleanStunHost, String(stunPort), &hints, &resultPtr)
        guard gaiCode == 0, let firstInfo = resultPtr else {
            return ConnectionTestStep(
                name: stepName,
                kind: .warning,
                detail: "UDP prelude ready (\(packetLabel)), could not resolve \(stunHost): \(gaiErrorString(gaiCode))."
            )
        }
        defer { freeaddrinfo(firstInfo) }

        var candidates: [UnsafeMutablePointer<addrinfo>] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = firstInfo
        while let current = cursor, candidates.count < 6 {
            candidates.append(current)
            cursor = current.pointee.ai_next
        }

        var lastSendError: Int32 = EHOSTUNREACH

        for candidate in candidates {
            let ai = candidate.pointee
            guard let addr = ai.ai_addr else { continue }
            let destAddr = UnsafePointer(addr)
            let destLen = ai.ai_addrlen

            let fd = Darwin.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol)
            if fd < 0 {
                lastSendError = errno
                continue
            }
            defer { _ = Darwin.close(fd) }

            setSocketTimeouts(fd: fd, milliseconds: Int(udpTimeoutSeconds * 1000.0))

            // 1. Send Voice UDP prelude matching DroverShim.c: [drover-packet.bin], [0x00], [0x01]
            if let payload = packetBytes {
                let err = sendUDPDatagram(fd: fd, bytes: payload, to: destAddr, addressLength: destLen)
                if err != 0 {
                    lastSendError = err
                    continue
                }
            }

            let zeroErr = sendUDPDatagram(fd: fd, bytes: [0x00], to: destAddr, addressLength: destLen)
            if zeroErr != 0 {
                lastSendError = zeroErr
                continue
            }

            let oneErr = sendUDPDatagram(fd: fd, bytes: [0x01], to: destAddr, addressLength: destLen)
            if oneErr != 0 {
                lastSendError = oneErr
                continue
            }

            // 2. Send 20-byte RFC 5389 STUN Binding Request
            var txID = [UInt8](repeating: 0, count: 12)
            txID.withUnsafeMutableBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    arc4random_buf(base, rawBuf.count)
                }
            }

            var stunRequest = [UInt8](repeating: 0, count: 20)
            stunRequest[0] = 0x00
            stunRequest[1] = 0x01
            stunRequest[2] = 0x00
            stunRequest[3] = 0x00
            stunRequest[4] = 0x21
            stunRequest[5] = 0x12
            stunRequest[6] = 0xA4
            stunRequest[7] = 0x42
            for i in 0..<12 {
                stunRequest[8 + i] = txID[i]
            }

            let stunStart = ProcessInfo.processInfo.systemUptime
            let stunSendErr = sendUDPDatagram(fd: fd, bytes: stunRequest, to: destAddr, addressLength: destLen)
            if stunSendErr != 0 {
                lastSendError = stunSendErr
                continue
            }

            // 3. Wait up to 2.0s for a matching STUN Binding Success Response (0x0101 + magic cookie + txID)
            let deadline = stunStart + udpTimeoutSeconds
            var recvBuffer = [UInt8](repeating: 0, count: 512)

            while true {
                let remainingMs = remainingMilliseconds(until: deadline)
                if remainingMs <= 0 {
                    break
                }
                let pollErr = waitReady(fd: fd, events: POLLIN, timeoutMs: remainingMs)
                if pollErr != 0 {
                    break
                }

                let received: Int = recvBuffer.withUnsafeMutableBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return Darwin.recvfrom(fd, base, rawBuf.count, 0, nil, nil)
                }
                if received < 0 {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                        continue
                    }
                    break
                }

                if received >= 20,
                   recvBuffer[0] == 0x01,
                   recvBuffer[1] == 0x01,
                   recvBuffer[4] == 0x21,
                   recvBuffer[5] == 0x12,
                   recvBuffer[6] == 0xA4,
                   recvBuffer[7] == 0x42 {
                    var txMatches = true
                    for i in 0..<12 where recvBuffer[8 + i] != txID[i] {
                        txMatches = false
                        break
                    }
                    if txMatches {
                        let rttMs = elapsedMilliseconds(since: stunStart)
                        if missingPacketWarning {
                            return ConnectionTestStep(
                                name: stepName,
                                kind: .warning,
                                detail: "UDP packet file is missing (click Restore Built-in or Install), but outbound UDP is reachable (\(rttMs) ms)."
                            )
                        }
                        return ConnectionTestStep(
                            name: stepName,
                            kind: .success,
                            detail: "UDP prelude ready (\(packetLabel)) and outbound UDP reachable (\(rttMs) ms)."
                        )
                    }
                }
            }

            // sendto() succeeded, but no STUN response arrived before timeout
            if missingPacketWarning {
                return ConnectionTestStep(
                    name: stepName,
                    kind: .warning,
                    detail: "UDP packet file is missing (click Restore Built-in or Install); outbound UDP sent (no STUN reply — normal if your network filters generic STUN)."
                )
            }
            return ConnectionTestStep(
                name: stepName,
                kind: .warning,
                detail: "UDP prelude ready (\(packetLabel)), outbound UDP sent (no STUN reply — normal if your network filters generic STUN)."
            )
        }

        return ConnectionTestStep(
            name: stepName,
            kind: .error,
            detail: "Outbound UDP send failed: \(posixErrorString(lastSendError))."
        )
    }

    // MARK: - POSIX Socket Helpers

    private static func connectTCP(
        host: String,
        port: UInt16,
        timeoutSeconds: TimeInterval
    ) -> Outcome<Int32, String> {
        let cleanHost = stripIPv6Brackets(host)
        guard !cleanHost.isEmpty, port > 0 else {
            return .failure("Host or port is invalid")
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let gaiCode = getaddrinfo(cleanHost, String(port), &hints, &resultPtr)
        guard gaiCode == 0, let firstInfo = resultPtr else {
            return .failure("DNS lookup failed (\(gaiErrorString(gaiCode)))")
        }
        defer { freeaddrinfo(firstInfo) }

        var candidates: [UnsafeMutablePointer<addrinfo>] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = firstInfo
        while let current = cursor, candidates.count < 8 {
            candidates.append(current)
            cursor = current.pointee.ai_next
        }

        let overallDeadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        var lastError: Int32 = ETIMEDOUT

        for (idx, candidate) in candidates.enumerated() {
            let ai = candidate.pointee
            guard let addr = ai.ai_addr else { continue }

            let totalRemainingMs = remainingMilliseconds(until: overallDeadline)
            if totalRemainingMs <= 0 {
                lastError = ETIMEDOUT
                break
            }

            let remainingCount = candidates.count - idx
            let attemptTimeoutMs: Int32
            if remainingCount > 1 {
                attemptTimeoutMs = min(totalRemainingMs, max(1000, totalRemainingMs / Int32(remainingCount)))
            } else {
                attemptTimeoutMs = totalRemainingMs
            }

            let fd = Darwin.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol)
            if fd < 0 {
                lastError = errno
                continue
            }

            var one: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            let origFlags = Darwin.fcntl(fd, F_GETFL, 0)
            if origFlags < 0 {
                lastError = errno
                _ = Darwin.close(fd)
                continue
            }
            if Darwin.fcntl(fd, F_SETFL, origFlags | O_NONBLOCK) < 0 {
                lastError = errno
                _ = Darwin.close(fd)
                continue
            }

            let rc = Darwin.connect(fd, UnsafePointer(addr), ai.ai_addrlen)
            var connected = false

            if rc == 0 {
                connected = true
            } else {
                let err = errno
                if err == EINPROGRESS {
                    let pollErr = waitReady(fd: fd, events: POLLOUT, timeoutMs: attemptTimeoutMs)
                    if pollErr == 0 {
                        var socketError: Int32 = 0
                        var errLen = socklen_t(MemoryLayout<Int32>.size)
                        if Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errLen) != 0 {
                            socketError = errno
                        }
                        if socketError == 0 {
                            connected = true
                        } else {
                            lastError = socketError
                        }
                    } else {
                        lastError = pollErr
                    }
                } else {
                    lastError = err
                }
            }

            if connected {
                _ = Darwin.fcntl(fd, F_SETFL, origFlags)
                setSocketTimeouts(fd: fd, milliseconds: Int(timeoutSeconds * 1000.0))
                return .success(fd)
            }

            _ = Darwin.close(fd)
        }

        return .failure(posixErrorString(lastError))
    }

    private static func setSocketTimeouts(fd: Int32, milliseconds: Int) {
        let clamped = max(100, milliseconds)
        var tv = timeval(
            tv_sec: clamped / 1000,
            tv_usec: Int32((clamped % 1000) * 1000)
        )
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func waitReady(fd: Int32, events: Int32, timeoutMs: Int32) -> Int32 {
        let deadline = ProcessInfo.processInfo.systemUptime + (Double(timeoutMs) / 1000.0)
        while true {
            let remaining = remainingMilliseconds(until: deadline)
            if remaining <= 0 {
                return ETIMEDOUT
            }
            var pfd = pollfd(fd: fd, events: Int16(events), revents: 0)
            let rc = Darwin.poll(&pfd, 1, remaining)
            if rc > 0 {
                if (Int32(pfd.revents) & POLLNVAL) != 0 {
                    return EBADF
                }
                return 0
            }
            if rc == 0 {
                return ETIMEDOUT
            }
            let err = errno
            if err == EINTR {
                continue
            }
            return err
        }
    }

    private static func sendAll(fd: Int32, bytes: [UInt8], deadline: TimeInterval) -> Int32 {
        var totalSent = 0
        while totalSent < bytes.count {
            let remainingMs = remainingMilliseconds(until: deadline)
            if remainingMs <= 0 {
                return ETIMEDOUT
            }
            let pollErr = waitReady(fd: fd, events: POLLOUT, timeoutMs: remainingMs)
            if pollErr != 0 {
                return pollErr
            }

            let sent: Int = bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: totalSent), bytes.count - totalSent, 0)
            }
            if sent > 0 {
                totalSent += sent
                continue
            }
            if sent == 0 {
                return ECONNABORTED
            }
            let err = errno
            if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                continue
            }
            return err
        }
        return 0
    }

    private static func recvExact(fd: Int32, count: Int, deadline: TimeInterval) -> Outcome<[UInt8], Int32> {
        var buffer = [UInt8](repeating: 0, count: count)
        var totalRead = 0
        while totalRead < count {
            let remainingMs = remainingMilliseconds(until: deadline)
            if remainingMs <= 0 {
                return .failure(ETIMEDOUT)
            }
            let pollErr = waitReady(fd: fd, events: POLLIN, timeoutMs: remainingMs)
            if pollErr != 0 {
                return .failure(pollErr)
            }

            let received: Int = buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: totalRead), count - totalRead, 0)
            }
            if received > 0 {
                totalRead += received
                continue
            }
            if received == 0 {
                return .failure(ECONNRESET)
            }
            let err = errno
            if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                continue
            }
            return .failure(err)
        }
        return .success(buffer)
    }

    private static func recvHTTPHeaders(
        fd: Int32,
        maxBytes: Int,
        deadline: TimeInterval
    ) -> Outcome<Data, Int32> {
        var collected = Data()
        collected.reserveCapacity(512)
        var chunk = [UInt8](repeating: 0, count: 1024)
        let headerTerminatorCRLF = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let headerTerminatorLF = Data([0x0A, 0x0A])

        while collected.count < maxBytes {
            let remainingMs = remainingMilliseconds(until: deadline)
            if remainingMs <= 0 {
                if collected.contains(0x0A) {
                    return .success(collected)
                }
                return .failure(ETIMEDOUT)
            }
            let pollErr = waitReady(fd: fd, events: POLLIN, timeoutMs: remainingMs)
            if pollErr != 0 {
                if collected.contains(0x0A) {
                    return .success(collected)
                }
                return .failure(pollErr)
            }

            let maxRead = min(chunk.count, maxBytes - collected.count)
            let received: Int = chunk.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.recv(fd, base, maxRead, 0)
            }
            if received > 0 {
                collected.append(contentsOf: chunk[0..<received])
                if collected.range(of: headerTerminatorCRLF) != nil ||
                   collected.range(of: headerTerminatorLF) != nil {
                    return .success(collected)
                }
                continue
            }
            if received == 0 {
                if collected.contains(0x0A) {
                    return .success(collected)
                }
                return .failure(ECONNRESET)
            }
            let err = errno
            if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                continue
            }
            return .failure(err)
        }

        return .success(collected)
    }

    private static func sendUDPDatagram(
        fd: Int32,
        bytes: [UInt8],
        to address: UnsafePointer<sockaddr>,
        addressLength: socklen_t
    ) -> Int32 {
        while true {
            let sent: Int = bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.sendto(fd, base, bytes.count, 0, address, addressLength)
            }
            if sent >= 0 {
                return 0
            }
            let err = errno
            if err == EINTR {
                continue
            }
            return err
        }
    }

    // MARK: - Formatting, Timing & Privacy Helpers

    private static func stripIPv6Brackets(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 3 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func formatHostPortForHTTP(host: String, port: UInt16) -> String {
        let stripped = stripIPv6Brackets(host)
        if stripped.contains(":") {
            return "[\(stripped)]:\(port)"
        }
        return "\(stripped):\(port)"
    }

    private static func remainingMilliseconds(until deadline: TimeInterval) -> Int32 {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 {
            return 0
        }
        let ms = Int64((remaining * 1000.0).rounded(.up))
        return Int32(min(Int64(Int32.max), max(1, ms)))
    }

    private static func elapsedMilliseconds(since start: TimeInterval) -> Int {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        return max(0, Int((elapsed * 1000.0).rounded()))
    }

    private static func posixErrorString(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        if strerror_r(code, &buffer, buffer.count) == 0 {
            return String(cString: buffer)
        }
        return "POSIX error (\(code))"
    }

    private static func gaiErrorString(_ code: Int32) -> String {
        if let cStr = gai_strerror(code) {
            return String(cString: cStr)
        }
        return "DNS error (\(code))"
    }

    private static func redactSecret(in text: String, secret: String, user: String) -> String {
        var result = text
        if !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "[REDACTED]")
            if !user.isEmpty {
                let basicToken = Data("\(user):\(secret)".utf8).base64EncodedString()
                if !basicToken.isEmpty {
                    result = result.replacingOccurrences(of: basicToken, with: "[REDACTED]")
                }
            }
        }
        return result
    }

    private static func sanitizeExternalLine(_ line: String, secret: String, user: String) -> String {
        let filteredScalars = line.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let redacted = redactSecret(in: cleaned, secret: secret, user: user)
        if redacted.count > 140 {
            return String(redacted.prefix(140)) + "..."
        }
        return redacted
    }

    private static func statusKindName(_ kind: StatusKind) -> String {
        switch kind {
        case .neutral: return "neutral"
        case .success: return "success"
        case .warning: return "warning"
        case .error: return "error"
        }
    }

    private struct CLIReportPayload: Encodable {
        struct Step: Encodable {
            let name: String
            let kind: String
            let detail: String
        }
        let overallKind: String
        let summary: String
        let steps: [Step]
    }

    private static func emitCLIReport(_ report: ConnectionTestReport, plainOutput: Bool) {
        if plainOutput {
            print("[\(statusKindName(report.overallKind).uppercased())] \(report.summary)")
            for step in report.steps {
                print("- \(step.name) [\(statusKindName(step.kind))]: \(step.detail)")
            }
            _ = Darwin.fflush(nil)
            return
        }

        let payload = CLIReportPayload(
            overallKind: statusKindName(report.overallKind),
            summary: report.summary,
            steps: report.steps.map { step in
                CLIReportPayload.Step(
                    name: step.name,
                    kind: statusKindName(step.kind),
                    detail: step.detail
                )
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload),
           let json = String(data: data, encoding: .utf8) {
            print(json)
        } else {
            print("{\"overallKind\":\"\(statusKindName(report.overallKind))\",\"summary\":\"Connection test finished.\"}")
        }
        _ = Darwin.fflush(nil)
    }
}
