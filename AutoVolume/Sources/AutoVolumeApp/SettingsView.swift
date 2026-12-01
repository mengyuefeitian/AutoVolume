import SwiftUI
import AppKit
import AutoVolumeShared

struct SettingsView: View {
    let viewModel: AppViewModel
    let updateService: UpdateService

    @State private var logLevel: LogLevel
    @State private var openFinderAfterMount: Bool
    @State private var autoMountNTFSReadWrite: Bool
    @State private var macFUSEReady = NTFSDriverInstaller().isMacFUSELocalAvailable()
    @State private var preparingMacFUSE = false
    @State private var macFUSEError: String?

    private var supportsLocalFSKit: Bool {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion > 15 || (version.majorVersion == 15 && version.minorVersion >= 4)
    }

    init(viewModel: AppViewModel, updateService: UpdateService) {
        self.viewModel = viewModel
        self.updateService = updateService
        _logLevel = State(initialValue: viewModel.settings.logLevel)
        _openFinderAfterMount = State(initialValue: viewModel.settings.openFinderAfterMount)
        _autoMountNTFSReadWrite = State(initialValue: viewModel.settings.autoMountNTFSReadWrite)
    }

    /// A direct binding onto `viewModel.language` rather than local `@State`. `viewModel.language`'s
    /// setter reverts both `L10n` and `settings` if persisting fails (see `AppViewModel.language`);
    /// a local `@State` seeded once at `init` would keep showing the unsaved selection after such a
    /// revert, since nothing would write the reverted value back into it. Binding straight to the
    /// view model means the Picker always reflects whatever `viewModel.settings.language` actually
    /// is, including after a revert.
    private var languageBinding: Binding<AppLanguage> {
        Binding(
            get: { viewModel.language },
            set: { viewModel.language = $0 }
        )
    }

    var body: some View {
        let _ = viewModel.languageRevision
        TabView {
            generalTab
                .tabItem { Text(L10n.t(.settingsTabGeneral)) }
            ntfsTab
                .tabItem { Text(L10n.t(.settingsTabNTFS)) }
            AboutTabView(viewModel: viewModel, updateService: updateService)
                .tabItem { Text(L10n.t(.settingsTabAbout)) }
        }
        .frame(width: 480, height: 420 + GlassWindow.titleBarInset)
        .onChange(of: logLevel) { _, newValue in
            viewModel.updateSettings(viewModel.settings.updating(logLevel: newValue))
        }
        .onChange(of: openFinderAfterMount) { _, newValue in
            viewModel.updateSettings(viewModel.settings.updating(openFinderAfterMount: newValue))
        }
        .onChange(of: autoMountNTFSReadWrite) { _, newValue in
            viewModel.updateSettings(viewModel.settings.updating(autoMountNTFSReadWrite: newValue))
        }
    }

    private var generalTab: some View {
        Form {
            Section(L10n.t(.settingsLanguage)) {
                Picker(L10n.t(.settingsLanguage), selection: languageBinding) {
                    ForEach(AppLanguage.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .labelsHidden()
            }

            Section(L10n.t(.settingsSectionLogging)) {
                Picker(L10n.t(.settingsLogLevel), selection: $logLevel) {
                    Text(L10n.t(.settingsLogLevelAll)).tag(LogLevel.info)
                    Text(L10n.t(.settingsLogLevelWarning)).tag(LogLevel.warning)
                    Text(L10n.t(.settingsLogLevelError)).tag(LogLevel.error)
                }
                Text(L10n.t(.settingsLogLevelHelp))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L10n.t(.settingsSectionMounting)) {
                Toggle(L10n.t(.settingsOpenFinderAfterMount), isOn: $openFinderAfterMount)
                Text(L10n.t(.settingsOpenFinderAfterMountHelp))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var ntfsTab: some View {
        Form {
            Section(L10n.t(.settingsSectionNTFS)) {
                Toggle(L10n.t(.settingsNtfsAutoMount), isOn: $autoMountNTFSReadWrite)
                Text(L10n.t(.settingsNtfsAutoMountHelp))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if supportsLocalFSKit { Section(L10n.t(.settingsMacFUSETitle)) {
                Label(macFUSEReady ? L10n.t(.settingsMacFUSEInstalled) : L10n.t(.settingsMacFUSEMissing),
                      systemImage: macFUSEReady ? "checkmark.circle.fill" : "externaldrive.badge.exclamationmark")
                    .foregroundStyle(macFUSEReady ? Color.green : Color.orange)
                if !macFUSEReady {
                    Button {
                        preparingMacFUSE = true
                        macFUSEError = nil
                        Task {
                            do { try await MacFUSEInstallation.start() }
                            catch { macFUSEError = error.localizedDescription }
                            preparingMacFUSE = false
                            macFUSEReady = NTFSDriverInstaller().isMacFUSELocalAvailable()
                        }
                    } label: {
                        if preparingMacFUSE { ProgressView() }
                        else { Text(L10n.t(.settingsMacFUSEInstall)) }
                    }
                    .disabled(preparingMacFUSE)
                    if preparingMacFUSE { Text(L10n.t(.settingsMacFUSEWorking)).font(.caption) }
                }
                if let macFUSEError { Text(macFUSEError).font(.caption).foregroundStyle(.red) }
                Text(L10n.t(.settingsMacFUSEHelp)).font(.caption).foregroundStyle(.secondary)
            } }

            Section(L10n.t(.settingsSectionPermissions)) {
                PermissionStatusRow(
                    title: L10n.t(.settingsFullDiskAccessTitle),
                    status: viewModel.fullDiskAccessStatus,
                    systemSettingsURL: FullDiskAccessChecker.systemSettingsURL
                )
                Text(L10n.t(.settingsFullDiskAccessHelp))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task {
            await viewModel.refreshFullDiskAccessStatusAsync()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            macFUSEReady = NTFSDriverInstaller().isMacFUSELocalAvailable()
        }
    }
}

/// A single permission's status row: an icon + label reflecting `status`, plus a fix-it button
/// that deep-links to the relevant System Settings pane whenever the permission is denied.
/// Deliberately generic over `status`/`systemSettingsURL` rather than hardcoded to Full Disk
/// Access, so a future permission this app needs can reuse it instead of growing a near-copy.
private struct PermissionStatusRow: View {
    let title: String
    let status: PermissionStatus
    let systemSettingsURL: URL

    var body: some View {
        HStack {
            Label(title, systemImage: iconName)
                .foregroundStyle(iconColor)
            Spacer()
            Text(statusText)
                .foregroundStyle(.secondary)
            if case .denied(let message) = status {
                Button(L10n.t(.settingsFullDiskAccessOpenSettings)) {
                    NSWorkspace.shared.open(systemSettingsURL)
                }
                .help(message)
            }
        }
    }

    private var iconName: String {
        switch status {
        case .granted: "checkmark.circle.fill"
        case .denied: "xmark.circle.fill"
        case .notInstalled: "circle.dashed"
        }
    }

    private var iconColor: Color {
        switch status {
        case .granted: .green
        case .denied: .red
        case .notInstalled: .secondary
        }
    }

    private var statusText: String {
        switch status {
        case .granted: L10n.t(.settingsFullDiskAccessGranted)
        case .denied: L10n.t(.settingsFullDiskAccessDenied)
        case .notInstalled: L10n.t(.settingsFullDiskAccessNotInstalled)
        }
    }
}

private struct AboutTabView: View {
    let viewModel: AppViewModel
    let updateService: UpdateService

    private static let githubURL = URL(string: "https://github.com/mengyuefeitian/AutoVolume")!
    private static let websiteURL = URL(string: "https://www.xiaoanhome.xyz/autovolume")!

    private var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "-"
        let build = info["CFBundleVersion"] as? String ?? "-"
        return L10n.t(.aboutVersion, version, build)
    }

    var body: some View {
        // `viewModel` is read here (rather than this view taking no observable state) purely to
        // register a SwiftUI dependency on `languageRevision` — see the doc comment on that
        // property in AppViewModel — so a live language switch re-renders this tab's strings
        // instead of only the tabs already visible when the window was displayed.
        let _ = viewModel.languageRevision
        // Wrapped in a ScrollView so long captions (e.g. ru/ja translations of the update
        // button, or a narrow window) can scroll instead of clipping the icon/title/version/
        // links/button stack against the fixed 480×420 Settings window.
        ScrollView {
            VStack(spacing: 16) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 64, height: 64)
                }

                Text(L10n.t(.aboutProductName))
                    .font(.title2)
                    .fontWeight(.semibold)

                Text(versionText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                VStack(spacing: 4) {
                    Link("GitHub", destination: Self.githubURL)
                    Text(Self.githubURL.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 4) {
                    Link(L10n.t(.aboutWebsite), destination: Self.websiteURL)
                    Text(Self.websiteURL.absoluteString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button(L10n.t(.menuCheckForUpdates)) {
                    updateService.checkForUpdates()
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .padding(.horizontal)
        }
    }
}
