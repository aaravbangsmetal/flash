import Design
import Shared
import SwiftUI

/// Every page in Settings › sidebar, in the order of docs/design.md › Settings.
public enum SettingsSection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general
    case brains
    case voice
    case look
    case control
    case permissions
    case privacy
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "General"
        case .brains: "Brains"
        case .voice: "Voice"
        case .look: "Look"
        case .control: "Control"
        case .permissions: "Permissions"
        case .privacy: "Privacy"
        case .about: "About"
        }
    }

    public var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .brains: "brain.head.profile"
        case .voice: "waveform"
        case .look: "paintbrush"
        case .control: "cursorarrow.click.2"
        case .permissions: "lock.shield"
        case .privacy: "hand.raised"
        case .about: "info.circle"
        }
    }
}

/// The Settings window: a native sidebar of sections and a grouped form for
/// the selected one.
@MainActor
public struct SettingsView: View {
    @State private var model: SettingsModel
    @State private var brain: BrainSetupModel
    @State private var selection: SettingsSection? = .general

    private let voiceProvider: VoiceProviderModel
    private let coreVersion: String
    private let permissionService: any PermissionService
    private let voiceCatalog: any VoiceCatalog
    private let launch: any LaunchAtLoginControlling
    private let history: any HistoryClearing
    private let appInfo: AppInfo
    private let sectionRequest: SettingsSection?
    private let sectionRequestGeneration: Int

    public init(
        coreVersion: String = "",
        sectionRequest: SettingsSection? = nil,
        sectionRequestGeneration: Int = 0,
        brainProbe: (any BrainModelProbing)? = nil,
        onSettingsChanged: @escaping @MainActor () -> Void = {}
    ) {
        self.init(
            model: SettingsModel(onChange: onSettingsChanged),
            brain: BrainSetupModel(probe: brainProbe, onChange: onSettingsChanged),
            coreVersion: coreVersion,
            permissionService: SystemPermissionService(),
            voiceCatalog: SystemVoiceCatalog(),
            launch: SystemLaunchAtLogin(),
            history: SystemHistoryClearer(),
            appInfo: .current,
            sectionRequest: sectionRequest,
            sectionRequestGeneration: sectionRequestGeneration,
            voiceProvider: VoiceProviderModel(onChange: onSettingsChanged)
        )
    }

    public init(
        model: SettingsModel,
        brain: BrainSetupModel,
        coreVersion: String = "0.0.0",
        permissionService: any PermissionService,
        voiceCatalog: any VoiceCatalog,
        launch: any LaunchAtLoginControlling,
        history: any HistoryClearing,
        appInfo: AppInfo,
        sectionRequest: SettingsSection? = nil,
        sectionRequestGeneration: Int = 0,
        voiceProvider: VoiceProviderModel? = nil
    ) {
        _model = State(initialValue: model)
        _brain = State(initialValue: brain)
        self.voiceProvider = voiceProvider ?? VoiceProviderModel()
        self.coreVersion = coreVersion
        self.permissionService = permissionService
        self.voiceCatalog = voiceCatalog
        self.launch = launch
        self.history = history
        self.appInfo = appInfo
        self.sectionRequest = sectionRequest
        self.sectionRequestGeneration = sectionRequestGeneration
        _selection = State(initialValue: sectionRequest ?? .general)
    }

    public var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $selection) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(
                min: Tokens.Settings.sidebarMinWidth,
                ideal: Tokens.Settings.sidebarIdealWidth,
                max: Tokens.Settings.sidebarMaxWidth
            )
        } detail: {
            let section = selection ?? .general
            detail(for: section)
                .navigationTitle(section.title)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: Tokens.Settings.windowMinWidth, minHeight: Tokens.Settings.windowMinHeight)
        .onChange(of: sectionRequestGeneration) { _, _ in
            if let sectionRequest { selection = sectionRequest }
        }
    }

    @ViewBuilder
    private func detail(for section: SettingsSection) -> some View {
        switch section {
        case .general:
            GeneralSettingsPage(model: model, launch: launch)
        case .brains:
            BrainSetupPanel(model: brain)
        case .voice:
            VoiceSettingsPage(model: model, catalog: voiceCatalog, provider: voiceProvider)
        case .look:
            LookSettingsPage(model: model)
        case .control:
            ControlSettingsPage(model: model)
        case .permissions:
            PermissionsPanel(service: permissionService)
        case .privacy:
            PrivacySettingsPage(model: model, history: history)
        case .about:
            AboutSettingsPage(appInfo: appInfo, coreVersion: coreVersion)
        }
    }
}
