import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var controller: DroverController

    @State private var choosingPacket = false
    @State private var showAdvanced = false
    @State private var showCertificateGuide = false
    @State private var confirmResetProfile = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection
                mainSettingsCard

                if let pendingAction = controller.pendingRunningAction {
                    runningDiscordBanner(for: pendingAction)
                }

                if controller.needsSigningCertificate ||
                    controller.isInstalledAdHoc ||
                    (!controller.hasValidSigningCertificate && controller.signingPreference == .automatic) {
                    certificateNeededBanner
                }

                if controller.busy {
                    busyBanner
                } else if !controller.status.isEmpty {
                    statusBanner
                }

                primaryActionRow

                advancedSection
            }
            .padding(22)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !controller.busy {
                controller.refreshInstallAndProfileStatus()
            }
        }
        .fileImporter(
            isPresented: $choosingPacket,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            controller.importPacket(result)
        }
        .sheet(isPresented: $showCertificateGuide) {
            CertificateGuideSheet(
                onCreateLocal: {
                    showCertificateGuide = false
                    controller.createLocalCertificate()
                },
                onClose: {
                    showCertificateGuide = false
                }
            )
        }
        .alert(
            "Reset Separate Discord Profile?",
            isPresented: $confirmResetProfile
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Reset Profile", role: .destructive) {
                controller.resetSeparateProfile()
            }
        } message: {
            Text(
                "This clears Drover's separate login/cache folder for \(controller.selectedApplication?.name ?? "Discord"). " +
                "You will need to sign in to Discord again on next launch."
            )
        }
    }

    // MARK: - Frutiger Aero Gradients

    private var aeroBlueGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.61, green: 0.92, blue: 1.00),
                Color(red: 0.10, green: 0.76, blue: 1.00),
                Color(red: 0.00, green: 0.45, blue: 0.92),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var aeroGreenGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.72, green: 1.00, blue: 0.43),
                Color(red: 0.23, green: 0.88, blue: 0.35),
                Color(red: 0.05, green: 0.62, blue: 0.34),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Discord Drover")
                    .font(.title2.bold())
                    .foregroundStyle(aeroBlueGradient)
                Text("Install once into Discord, then open Discord normally from your Dock or Applications.")
                    .font(.callout)
                    .foregroundStyle(aeroGreenGradient)
            }

            Spacer(minLength: 8)
            readinessBadge
        }
    }

    @ViewBuilder
    private var readinessBadge: some View {
        if controller.busy {
            badgeView(text: "Working", color: .blue)
        } else if controller.applications.isEmpty {
            badgeView(text: "No Discord", color: .orange)
        } else if controller.needsSigningCertificate {
            badgeView(text: "Cert Needed", color: .orange)
        } else if controller.installState.needsReinstall {
            badgeView(text: "Reinstall Needed", color: .orange)
        } else if controller.installState.isInstalled {
            badgeView(text: "Installed", color: .green)
        } else {
            badgeView(text: "Not Installed", color: .secondary)
        }
    }

    private func badgeView(text: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
    }

    // MARK: - Main Settings Card

    private var mainSettingsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Text("Discord App")
                        .font(.headline)
                        .foregroundStyle(aeroBlueGradient)
                        .frame(width: 110, alignment: .leading)

                    if controller.applications.isEmpty {
                        HStack(spacing: 8) {
                            Text("Discord not found")
                                .foregroundStyle(.secondary)
                            Link("Download Discord", destination: URL(string: "https://discord.com/download")!)
                                .font(.callout)
                        }
                    } else {
                        Picker("", selection: $controller.selectedApplicationPath) {
                            ForEach(controller.applications) { app in
                                Text(app.displayLabel(disambiguateLocation: controller.hasDuplicateAppNames))
                                    .tag(app.path)
                            }
                        }
                        .labelsHidden()
                        .disabled(controller.busy)
                    }

                    Spacer(minLength: 0)

                    Button("Choose App...") {
                        controller.chooseCustomApplication()
                    }
                    .controlSize(.small)
                    .help("Pick any Discord, Phoenix, Canary, PTB, Development, or custom .app bundle")
                    .disabled(controller.busy)

                    Button("Refresh") {
                        controller.refreshApplications()
                    }
                    .controlSize(.small)
                    .help("Rescan /Applications and ~/Applications for Discord apps")
                    .disabled(controller.busy)
                }

                if let selectedApp = controller.selectedApplication {
                    HStack(spacing: 8) {
                        Spacer()
                            .frame(width: 110)

                        installStatusPill

                        Text(selectedApp.engine.displayName)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(
                                (selectedApp.engine == .phoenixOrNative ? Color.accentColor : Color.secondary)
                                    .opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(
                                selectedApp.engine == .phoenixOrNative ? Color.accentColor : Color.secondary
                            )

                        if selectedApp.isCustom {
                            Button("Remove Custom") {
                                controller.removeSelectedCustomApplication()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .disabled(controller.busy)
                        }

                        Spacer(minLength: 0)
                    }
                }
            }

            Divider()

            HStack(alignment: .center, spacing: 10) {
                Text("Mode")
                    .font(.headline)
                    .foregroundStyle(aeroBlueGradient)
                    .frame(width: 110, alignment: .leading)

                Picker("", selection: $controller.mode) {
                    ForEach(ProxyMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(controller.busy || controller.testingConnection)
            }

            if controller.mode == .direct {
                Text(
                    controller.packetEnabled
                        ? "Direct mode handles Discord voice traffic with the built-in UDP prelude. No proxy needed."
                        : "Direct mode will run with minimal UDP prelude (optional packet is currently disabled in Advanced)."
                )
                .font(.callout)
                .foregroundStyle(aeroGreenGradient)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("Proxy Host")
                            .frame(width: 110, alignment: .leading)
                        TextField("127.0.0.1 or [::1]", text: $controller.host)
                            .textFieldStyle(.roundedBorder)
                            .disabled(controller.busy || controller.testingConnection)
                    }

                    HStack(spacing: 10) {
                        Text("Proxy Port")
                            .frame(width: 110, alignment: .leading)
                        TextField(controller.mode == .socks5 ? "1080" : "8080", text: $controller.port)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 140)
                            .disabled(controller.busy || controller.testingConnection)
                        Spacer()
                    }

                    HStack(spacing: 10) {
                        Spacer()
                            .frame(width: 110)
                        Toggle("Proxy requires username & password", isOn: $controller.authentication)
                            .disabled(controller.busy || controller.testingConnection)
                    }

                    if controller.authentication {
                        HStack(spacing: 10) {
                            Text("Username")
                                .frame(width: 110, alignment: .leading)
                            TextField("Username", text: $controller.login)
                                .textFieldStyle(.roundedBorder)
                                .disabled(controller.busy || controller.testingConnection)
                        }

                        HStack(spacing: 10) {
                            Text("Password")
                                .frame(width: 110, alignment: .leading)
                            SecureField("Password", text: $controller.password)
                                .textFieldStyle(.roundedBorder)
                                .disabled(controller.busy || controller.testingConnection)
                        }
                    }

                    Text(
                        controller.mode == .socks5
                            ? "SOCKS5 mode translates Discord's proxy requests automatically (supports optional RFC 1929 authentication) with UDP voice handling active."
                            : "HTTP mode routes Discord through your HTTP proxy (with optional Basic Auth) with UDP voice handling active."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            HStack(alignment: .center, spacing: 10) {
                if controller.testingConnection {
                    ProgressView()
                        .controlSize(.small)
                    Text("Testing connection...")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Verify TCP / proxy connectivity and Voice UDP prelude.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Button("Test Connection") {
                    controller.testConnection()
                }
                .controlSize(.small)
                .help("Test TCP / proxy reachability and Voice UDP prelude (Cmd+T)")
                .disabled(controller.busy || controller.testingConnection)
            }

            if let report = controller.connectionTestReport {
                connectionTestReportView(report)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var installStatusPill: some View {
        let color: Color = {
            switch controller.installState {
            case .notInstalled:
                return .secondary
            case .installed(_, let needsReinstall):
                return needsReinstall ? .orange : .green
            }
        }()

        return Text(controller.installState.badgeText)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private func statusColor(for kind: StatusKind) -> Color {
        switch kind {
        case .neutral: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func connectionTestStatusLabel(for kind: StatusKind) -> String {
        switch kind {
        case .neutral: return "Info"
        case .success: return "Passed"
        case .warning: return "Warning"
        case .error: return "Failed"
        }
    }

    private func connectionTestReportView(_ report: ConnectionTestReport) -> some View {
        let overallColor = statusColor(for: report.overallKind)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                badgeView(
                    text: connectionTestStatusLabel(for: report.overallKind),
                    color: overallColor
                )

                Text(report.summary)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(report.overallKind == .error ? Color.red : Color.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 6)

                Button("Dismiss") {
                    controller.dismissConnectionTestReport()
                }
                .buttonStyle(.link)
                .font(.caption)
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(report.steps) { step in
                    let stepColor = statusColor(for: step.kind)
                    HStack(alignment: .top, spacing: 7) {
                        Circle()
                            .fill(stepColor)
                            .frame(width: 6, height: 6)
                            .padding(.top, 4)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(step.name)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(step.kind == .error ? Color.red : Color.primary)
                            Text(step.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(overallColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(overallColor.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: - Contextual Banners

    private func runningDiscordBanner(for action: PendingDiscordAction) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(controller.runningDiscordName) is currently running")
                    .font(.headline)
                    .foregroundStyle(aeroBlueGradient)
                Text("Close \(controller.runningDiscordName) first so Drover can safely update the application bundle.")
                    .font(.callout)
                    .foregroundStyle(aeroGreenGradient)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Quit \(controller.runningDiscordName) & \(action.buttonLabel)") {
                    controller.proceedWithPendingRunningAction()
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.busy)

                Button("Cancel") {
                    controller.dismissRunningDiscordPrompt()
                }
                .disabled(controller.busy)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private var certificateNeededBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    controller.isMacOS26OrNewer
                        ? "One-Time Signing Certificate Needed"
                        : "Signing Certificate Needed for Keybinds & Screen Sharing"
                )
                .font(.headline)
                .foregroundStyle(aeroBlueGradient)
                Text(
                    controller.isMacOS26OrNewer
                        ? "macOS \(SigningManager.currentMacOSVersionString) requires a trusted code-signing certificate so patched Discord launches cleanly and keeps Keybinds (Input Monitoring / Accessibility) and Screen Sharing working. Create a local certificate in one click (no Xcode needed), or use a free Apple Development certificate."
                        : (controller.isInstalledAdHoc
                            ? "This Discord install is currently ad-hoc signed, which blocks macOS Keybinds (Input Monitoring / Accessibility) and Screen Sharing. Create a trusted local certificate in one click (no Xcode needed) and reinstall so macOS permissions work reliably."
                            : "A trusted local code-signing certificate lets macOS Keybinds (Input Monitoring / Accessibility), Screen Sharing, and Microphone permissions work cleanly with patched Discord and stay remembered across updates. Create one in one click (no Xcode needed), or click Install to set it up automatically.")
                )
                .font(.callout)
                .foregroundStyle(aeroGreenGradient)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button(
                    controller.installState.isInstalled
                        ? "Create Certificate & Reinstall"
                        : "Create Local Certificate"
                ) {
                    if controller.installState.isInstalled {
                        controller.createCertificateAndReinstall()
                    } else {
                        controller.createLocalCertificate()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.busy)

                Button("Apple ID Guide...") {
                    showCertificateGuide = true
                }
                .disabled(controller.busy)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private var busyBanner: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(controller.busyMessage.isEmpty ? "Working..." : controller.busyMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var statusBanner: some View {
        let color: Color = {
            switch controller.statusKind {
            case .neutral: return .secondary
            case .success: return .green
            case .warning: return .orange
            case .error: return .red
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            Text(controller.status)
                .font(.callout)
                .foregroundStyle(controller.statusKind == .error ? Color.red : Color.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if controller.statusKind == .error {
                HStack(spacing: 10) {
                    if controller.hasDebugLog {
                        Button("Open Debug Log") {
                            controller.openDebugLog()
                        }
                        .controlSize(.small)
                    }

                    Button("Open Support Folder") {
                        controller.openSupportFolder()
                    }
                    .controlSize(.small)

                    Button("Copy Diagnostics") {
                        controller.copyDiagnostics()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(color.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: - Primary Action Row

    private var primaryActionRow: some View {
        HStack(spacing: 10) {
            Button("Uninstall") {
                controller.uninstall()
            }
            .controlSize(.large)
            .disabled(controller.busy || !controller.installState.isInstalled)

            if controller.installState.isInstalled {
                Button("Open Discord") {
                    controller.openDiscord()
                }
                .controlSize(.large)
                .disabled(controller.busy || controller.selectedApplicationPath.isEmpty)
            }

            Spacer(minLength: 10)

            Button {
                controller.installOrUpdate()
            } label: {
                Text(controller.primaryActionTitle)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 10)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(controller.busy || controller.selectedApplicationPath.isEmpty)
        }
    }

    // MARK: - Collapsible Advanced & Troubleshooting

    private var advancedSection: some View {
        DisclosureGroup(isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 14) {
                // UDP Packet Controls
                VStack(alignment: .leading, spacing: 8) {
                    Text("UDP Voice Packet")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(aeroGreenGradient)

                    Toggle("Send optional UDP voice packet before IP Discovery", isOn: $controller.packetEnabled)
                        .disabled(controller.busy)

                    HStack {
                        Text(controller.packetStatus.summaryText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Import .bin...") {
                            choosingPacket = true
                        }
                        .controlSize(.small)
                        .disabled(controller.busy)

                        if controller.hasBundledDefaultPacket {
                            Button("Restore Built-in") {
                                controller.restoreBuiltInPacket()
                            }
                            .controlSize(.small)
                            .disabled(controller.busy)
                        }

                        if case .customActive = controller.packetStatus {
                            Button("Remove") {
                                controller.removeCustomPacket()
                            }
                            .controlSize(.small)
                            .disabled(controller.busy)
                        }
                    }
                }

                Divider()

                // Automatic Updates (LaunchAgent Auto-Repatch)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Automatic Updates")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(aeroGreenGradient)

                    Toggle(
                        "Auto-repatch after Discord updates (LaunchAgent)",
                        isOn: Binding(
                            get: { controller.autoRepatchEnabled },
                            set: { controller.setAutoRepatchEnabled($0) }
                        )
                    )
                    .disabled(controller.busy || (controller.selectedApplication == nil && !controller.autoRepatchEnabled))

                    Text(
                        controller.autoRepatchSummary.isEmpty
                            ? "Uses macOS WatchPaths — zero CPU while idle."
                            : controller.autoRepatchSummary
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                // Signing Controls
                VStack(alignment: .leading, spacing: 8) {
                    Text("Code Signing")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(aeroGreenGradient)

                    Text(controller.resolvedSigningSummary)
                        .font(.caption)
                        .foregroundStyle(controller.needsSigningCertificate ? Color.orange : Color.secondary)

                    HStack(spacing: 8) {
                        Picker("Identity", selection: $controller.signingPreference) {
                            Text("Automatic (Recommended)").tag(SigningPreference.automatic)
                            if case .specific(let savedHash) = controller.signingPreference,
                               !controller.signingIdentities.contains(where: { $0.hash == savedHash }) {
                                Text("Missing Certificate (\(savedHash.prefix(8))...)")
                                    .tag(SigningPreference.specific(hash: savedHash))
                            }
                            if !controller.signingIdentities.isEmpty {
                                Divider()
                                ForEach(controller.signingIdentities) { identity in
                                    Text("\(identity.name) [\(identity.kind.categoryLabel)]")
                                        .tag(SigningPreference.specific(hash: identity.hash))
                                }
                            }
                            Divider()
                            Text("Ad-Hoc (-)\(controller.isMacOS26OrNewer ? " — Blocked on macOS 26+" : " — Breaks Keybinds & Screen Sharing")")
                                .tag(SigningPreference.adHoc)
                        }
                        .disabled(controller.busy)

                        Button("Refresh") {
                            controller.refreshSigningIdentities()
                        }
                        .controlSize(.small)
                        .help("Rescan Keychain code-signing certificates")
                        .disabled(controller.busy)
                    }

                    HStack(spacing: 8) {
                        Button("Create Local Certificate") {
                            controller.createLocalCertificate()
                        }
                        .controlSize(.small)
                        .disabled(controller.busy)

                        Button("Certificate Guide...") {
                            showCertificateGuide = true
                        }
                        .controlSize(.small)
                    }
                }

                Divider()

                // Permissions (Keybinds & Screen Sharing)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Permissions (Keybinds & Screen Sharing)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(aeroGreenGradient)

                    Text("If global keybinds or screen sharing stop working, reset macOS permissions for Discord, reopen Discord, and check macOS Privacy & Security.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("Reset Permissions") {
                            controller.resetSelectedAppPermissions()
                        }
                        .controlSize(.small)
                        .disabled(controller.busy || controller.selectedApplication == nil)

                        Button("Input Monitoring") {
                            controller.openPrivacySettings(pane: "Privacy_ListenEvent")
                        }
                        .controlSize(.small)

                        Button("Accessibility") {
                            controller.openPrivacySettings(pane: "Privacy_Accessibility")
                        }
                        .controlSize(.small)

                        Button("Screen Recording") {
                            controller.openPrivacySettings(pane: "Privacy_ScreenCapture")
                        }
                        .controlSize(.small)
                    }
                }

                Divider()

                // Diagnostics
                VStack(alignment: .leading, spacing: 8) {
                    Text("Diagnostics")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(aeroGreenGradient)

                    Toggle(
                        "Enable diagnostic logging (debug=1 in drover-prefs.conf)",
                        isOn: $controller.debugLogging
                    )
                    .disabled(controller.busy)

                    HStack(spacing: 8) {
                        Text("Writes to drover-shim.log when enabled. Leave off during normal use for zero overhead.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Open Debug Log") {
                            controller.openDebugLog()
                        }
                        .controlSize(.small)
                        .disabled(controller.busy || !controller.hasDebugLog)
                    }
                }

                Divider()

                // Tools & Maintenance
                VStack(alignment: .leading, spacing: 8) {
                    Text("Maintenance")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(aeroGreenGradient)

                    HStack(spacing: 8) {
                        Button("Open Support Folder") {
                            controller.openSupportFolder()
                        }
                        .controlSize(.small)
                        .disabled(controller.busy)

                        Button("Copy Diagnostics") {
                            controller.copyDiagnostics()
                        }
                        .controlSize(.small)
                        .disabled(controller.busy)

                        if controller.installState.isInstalled {
                            Button("Force Reinstall") {
                                controller.installOrUpdate(forceReinstall: true)
                            }
                            .controlSize(.small)
                            .disabled(controller.busy)
                        }
                    }

                    HStack(spacing: 8) {
                        Button("Reset Separate Profile...", role: .destructive) {
                            confirmResetProfile = true
                        }
                        .controlSize(.small)
                        .disabled(controller.busy || !controller.hasSeparateProfile)
                    }
                }
            }
            .padding(.top, 10)
        } label: {
            Text("Advanced & Troubleshooting")
                .font(.headline)
                .foregroundStyle(aeroBlueGradient)
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

// MARK: - Certificate Guide Sheet

private struct CertificateGuideSheet: View {
    let onCreateLocal: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Code-Signing Certificate Options")
                .font(.title3.bold())
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            Color(red: 0.61, green: 0.92, blue: 1.00),
                            Color(red: 0.10, green: 0.76, blue: 1.00),
                            Color(red: 0.00, green: 0.45, blue: 0.92),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            Text(
                "When Discord Drover installs into your Discord app, it saves an instant APFS backup of the unmodified app and re-signs the patched bundle. " +
                "A trusted certificate is needed on all macOS versions so Keybinds (Input Monitoring / Accessibility) and Screen Sharing work reliably, and is required for launch on macOS 26+."
            )
            .font(.callout)
            .foregroundStyle(
                LinearGradient(
                    colors: [
                        Color(red: 0.72, green: 1.00, blue: 0.43),
                        Color(red: 0.23, green: 0.88, blue: 0.35),
                        Color(red: 0.05, green: 0.62, blue: 0.34),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .fixedSize(horizontal: false, vertical: true)

            GroupBox("Option 1 — Instant Local Certificate (Recommended, No Xcode Needed)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(
                        "Creates a self-signed certificate named \"\(SigningManager.localCertificateName)\" directly in your Mac's login Keychain and asks Touch ID / your Mac password once to trust it for Code Signing."
                    )
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)

                    Button("Create Local Certificate Now") {
                        onCreateLocal()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Option 2 — Free Apple Development Certificate (If Your macOS Requires an Apple-Issued Cert)") {
                VStack(alignment: .leading, spacing: 5) {
                    Text("No $99 developer membership is required — any free Apple ID works:")
                        .font(.callout)
                    Text("1. Open Xcode -> Settings -> Accounts and sign in with your Apple ID.")
                        .font(.callout)
                    Text("2. Select your account -> click Manage Certificates -> click + -> Apple Development.")
                        .font(.callout)
                    Text("3. Return to Discord Drover and click Install. When macOS asks if codesign may use the key, choose Always Allow.")
                        .font(.callout)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("Done") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
