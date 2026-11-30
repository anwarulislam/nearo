import NearoAPI
import SwiftUI

enum DeviceSection: String, CaseIterable, Identifiable {
    case overview, messages, calls, photos, contacts, notifications, files, commands

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var searchPrompt: String? {
        switch self {
        case .contacts: "Search contacts"
        case .photos: "Search photos"
        case .messages: "Search conversations"
        case .calls: "Search calls"
        default: nil
        }
    }

    var icon: WorkspaceIcon {
        switch self {
        case .overview: .home
        case .messages: .message
        case .calls: .call
        case .photos: .image
        case .contacts: .users
        case .notifications: .bell
        case .files: .folder
        case .commands: .terminal
        }
    }

    func isAvailable(for device: DeviceViewModel) -> Bool {
        device.isConnected || self == .overview ||
            (self == .calls && device.status == .offline && (device.onSyncCalls != nil || !device.calls.isEmpty)) ||
            (self == .photos && !device.photos.isEmpty) ||
            (self == .contacts && !device.contacts.isEmpty)
    }
}

@Observable final class WorkspaceNavigation {
    var section: DeviceSection
    var searchText = ""

    init(section: DeviceSection) { self.section = section }

    func visibleSection(for device: DeviceViewModel?) -> DeviceSection {
        guard let device, section.isAvailable(for: device) else { return .overview }
        return section
    }
}

// Keep the toolbar declaration independent of the current section. The title and
// search field observe navigation inside their existing toolbar items.
struct WorkspaceWindowControls: ToolbarContent {
    let appModel: NearoAppModel
    let navigation: WorkspaceNavigation
    let showsSidebar: Bool
    let columnLeading: CGFloat
    let sidebarAnimation: Animation?
    let clipboard: (DeviceViewModel) -> Void
    let settings: () -> Void
    let toggleSidebar: () -> Void

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button(action: toggleSidebar) {
                Label { Text(showsSidebar ? "Hide sidebar" : "Show sidebar") } icon: { WorkspaceIcon.sidebar.view(17) }
            }
            .help(showsSidebar ? "Hide sidebar" : "Show sidebar")
            if appModel.settingsTab != nil {
                Button("Back", systemImage: "chevron.backward") { appModel.settingsTab = nil }
                    .help("Back")
            }
        }
        if #available(macOS 26, *) {
            titleItem.sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .primaryAction)
            actionsItem.sharedBackgroundVisibility(.hidden)
        } else {
            titleItem
            actionsItem
        }
    }

    private var titleItem: some ToolbarContent {
        ToolbarItem(id: "workspace-title", placement: .navigation) {
            GeometryReader { geometry in
                let itemLeading = geometry.frame(in: .global).minX
                WorkspaceSectionLabel(appModel: appModel, navigation: navigation)
                    .padding(.leading, max(4, columnLeading + WorkspaceSplitMetrics.listInset - itemLeading))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .animation(sidebarAnimation, value: columnLeading)
            }
            .frame(width: 222, height: 36)
        }
    }

    private var actionsItem: some ToolbarContent {
        ToolbarItem(id: "workspace-actions", placement: .primaryAction) {
            WorkspaceToolbarActions(appModel: appModel, navigation: navigation, clipboard: clipboard, settings: settings)
        }
    }
}

private struct WorkspaceSectionLabel: View {
    let appModel: NearoAppModel
    let navigation: WorkspaceNavigation

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(appModel.settingsTab != nil ? "Settings" : appModel.selectedDevice == nil ? "Devices" :
                    navigation.visibleSection(for: appModel.selectedDevice).title)
                .font(.headline)
            if appModel.settingsTab == nil, let device = appModel.selectedDevice {
                HStack(spacing: 5) {
                    ConnectionDot(connected: device.isConnected)
                    Text(device.name)
                }
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityLabel("\(device.name), \(device.status.rawValue)")
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct WorkspaceToolbarActions: View {
    let appModel: NearoAppModel
    @Bindable var navigation: WorkspaceNavigation
    let clipboard: (DeviceViewModel) -> Void
    let settings: () -> Void

    var body: some View {
        let device = appModel.selectedDevice
        let inSettings = appModel.settingsTab != nil
        let prompt = inSettings ? nil : navigation.visibleSection(for: device).searchPrompt
        HStack(spacing: 8) {
            ZStack {
                if let prompt {
                    WorkspaceSearch(placeholder: prompt, query: $navigation.searchText)
                }
            }
            .frame(width: 180, height: WorkspaceSearch.toolbarHeight)
            HStack(spacing: 0) {
                if let device {
                    Group {
                        button("Ring phone", .ring) { device.findMyPhone() }
                        button("Share clipboard", .clipboard) { clipboard(device) }
                        button("Send files", .send) { device.sendFiles(FilePicker.chooseFiles(sendingTo: device.name)) }
                    }
                    .disabled(!device.isConnected)
                }
                button("Settings", .settings, action: settings)
            }
            .glassCapsule()
        }
        .opacity(inSettings ? 0 : 1)
        .disabled(inSettings)
        .allowsHitTesting(!inSettings)
        .accessibilityHidden(inSettings)
        .transaction { $0.animation = nil }
    }

    private func button(_ title: String, _ icon: WorkspaceIcon, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            icon.view(17).frame(width: WorkspaceSearch.toolbarHeight, height: WorkspaceSearch.toolbarHeight).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }
}

// MARK: - Menu commands

public struct NearoCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    let appModel: NearoAppModel

    public init(appModel: NearoAppModel) {
        self.appModel = appModel
    }

    public var body: some Commands {
        CommandGroup(replacing: .appTermination) {
            Button("Quit Nearo", action: NearoAppDelegate.quit).keyboardShortcut("q")
        }
        CommandGroup(replacing: .appInfo) {
            Button("About Nearo") { NearoCredits.showAboutPanel() }
            Button("Check for Updates…") { UpdateController.shared.checkForUpdates() }
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                appModel.settingsTab = .general
                openWindow(id: "main")
                NSApp.activate()
            }
            .keyboardShortcut(",")
        }

        CommandGroup(after: .newItem) {
            Button("Connect by Address…") {
                openWindow(id: "main")
                appModel.isShowingConnectByIP = true
            }
            .keyboardShortcut("k")

            Button("Look for Devices") { appModel.refreshDiscovery() }
                .keyboardShortcut("r")
        }

        CommandMenu("Device") {
            let device = appModel.primaryDevice
            Button("Send Files…") {
                if let device { device.sendFiles(FilePicker.chooseFiles(sendingTo: device.name)) }
            }
            .keyboardShortcut("o")
            .disabled(device == nil)

            Button("Send Clipboard") { device?.sendClipboard() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(device == nil)

            Divider()

            Button("Ring Phone") { device?.findMyPhone() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(device == nil)

            if device?.canLock == true {
                Button("Lock") { device?.lockDevice() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
            }

            Button("Ping") { device?.ping() }
                .disabled(device == nil)
        }
    }
}
