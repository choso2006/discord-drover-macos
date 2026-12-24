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

                if controller.needsSigningCertificate {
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

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.accentColor.opacity(0.72)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 44, height: 44)
                Image(systemName: "waveform")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Discord Drover")
                    .font(.title2.bold())
                Text("Install once into Discord, then open Discord normally from your Dock or Applications.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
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

                    Button {
                        controller.refreshApplications()
                    } label: {
                        Image(systemName: "arrow.clockwise")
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
                    .frame(width: 110, alignment: .leading)

                Picker("", selection: $controller.mode) {
                    ForEach(ProxyMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(controller.busy)
            }

            if controller.mode == .direct {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .padding(.top, 1)
                    Text(
                        controller.packetEnabled
                            ? "Direct mode handles Discord voice traffic with the built-in UDP prelude. No proxy needed."
                            : "Direct mode will run with minimal UDP prelude (optional packet is currently disabled in Advanced)."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("Proxy Host")
                            .frame(width: 110, alignment: .leading)
                        TextField("127.0.0.1 or [::1]", text: $controller.host)
                            .textFieldStyle(.roundedBorder)
                            .disabled(controller.busy)
                    }

                    HStack(spacing: 10) {
                        Text("Proxy Port")
                            .frame(width: 110, alignment: .leading)
                        TextField(controller.mode == .socks5 ? "1080" : "8080", text: $controller.port)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 140)
                            .disabled(controller.busy)
                        Spacer()
                    }

                    HStack(spacing: 10) {
                        Spacer()
                            .frame(width: 110)
                        Toggle("Proxy requires username & password", isOn: $controller.authentication)
                            .disabled(controller.busy)
                    }

                    if controller.authentication {
                        HStack(spacing: 10) {
                            Text("Username")
                                .frame(width: 110, alignment: .leading)
                            TextField("Username", text: $controller.login)
                                .textFieldStyle(.roundedBorder)
                                .disabled(controller.busy)
                        }

                        HStack(spacing: 10) {
                            Text("Password")
                                .frame(width: 110, alignment: .leading)
                            SecureField("Password", text: $controller.password)
                                .textFieldStyle(.roundedBorder)
                                .disabled(controller.busy)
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

    // MARK: - Contextual Banners

    private func runningDiscordBanner(for action: PendingDiscordAction) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(controller.runningDiscordName) is currently running")
                        .font(.headline)
                    Text("Close \(controller.runningDiscordName) first so Drover can safely update the application bundle.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "key.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("One-Time Signing Certificate Needed")
                        .font(.headline)
                    Text(
                        "macOS \(SigningManager.currentMacOSVersionString) requires a trusted code-signing certificate for patched Discord apps. " +
                        "Create a local certificate in one click (no Xcode needed), or use a free Apple Development certificate."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 10) {
                Button("Create Local Certificate") {
                    controller.createLocalCertificate()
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

        let iconName: String = {
            switch controller.statusKind {
            case .neutral: return "info.circle"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.circle.fill"
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(color)
                    .padding(.top, 1)
                Text(controller.status)
                    .font(.callout)
                    .foregroundStyle(controller.statusKind == .error ? Color.red : Color.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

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
                Button {
                    controller.openDiscord()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                        Text("Open Discord")
                    }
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

                // Signing Controls
                VStack(alignment: .leading, spacing: 8) {
                    Text("Code Signing")
                        .font(.subheadline.weight(.semibold))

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
                            Text("Ad-Hoc (-)\(controller.isMacOS26OrNewer ? " — Not recommended on macOS 26+" : "")")
                                .tag(SigningPreference.adHoc)
                        }
                        .disabled(controller.busy)

                        Button {
                            controller.refreshSigningIdentities()
                        } label: {
                            Image(systemName: "arrow.clockwise")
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

                // Diagnostics
                VStack(alignment: .leading, spacing: 8) {
                    Text("Diagnostics")
                        .font(.subheadline.weight(.semibold))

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
                        Button {
                            controller.openDebugLog()
                        } label: {
                            Label("Open Debug Log", systemImage: "doc.text")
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

                    HStack(spacing: 8) {
                        Button {
                            controller.openSupportFolder()
                        } label: {
                            Label("Open Support Folder", systemImage: "folder")
                        }
                        .controlSize(.small)
                        .disabled(controller.busy)

                        Button {
                            controller.copyDiagnostics()
                        } label: {
                            Label("Copy Diagnostics", systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                        .disabled(controller.busy)

                        if controller.installState.isInstalled {
                            Button {
                                controller.installOrUpdate(forceReinstall: true)
                            } label: {
                                Label("Force Reinstall", systemImage: "arrow.clockwise")
                            }
                            .controlSize(.small)
                            .disabled(controller.busy)
                        }
                    }

                    HStack(spacing: 8) {
                        Button(role: .destructive) {
                            confirmResetProfile = true
                        } label: {
                            Label("Reset Separate Profile...", systemImage: "arrow.counterclockwise")
                        }
                        .controlSize(.small)
                        .disabled(controller.busy || !controller.hasSeparateProfile)
                    }
                }
            }
            .padding(.top, 10)
        } label: {
            Label("Advanced & Troubleshooting", systemImage: "gearshape")
                .font(.headline)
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
            HStack {
                Image(systemName: "checkmark.shield.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                Text("Code-Signing Certificate Options")
                    .font(.title3.bold())
                Spacer()
            }

            Text(
                "When Discord Drover installs into your Discord app, it saves an instant APFS backup of the unmodified app and re-signs the patched bundle. " +
                "macOS 26+ requires a trusted certificate instead of ad-hoc signing."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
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
