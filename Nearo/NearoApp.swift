//
//  NearoApp.swift
//  Nearo
//

import SwiftUI
import LocalControl

@MainActor
final class NearoAppDelegate: NSObject, NSApplicationDelegate {
    var menuModel: NearoAppModel?
    var mainWindowAction: OpenWindowAction?
    private var widgetPublisher: DeviceWidgetPublisher?
    private var statusMenu: StatusMenuController?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let menuModel {
            if DesktopClient.active == nil { widgetPublisher = DeviceWidgetPublisher(model: menuModel) }
            statusMenu = StatusMenuController(model: menuModel) { [weak self] in self?.mainWindowAction?(id: "main") }
            if DesktopClient.active != nil {
                DistributedNotificationCenter.default().addObserver(self, selector: #selector(showClient(_:)),
                    name: DesktopHost.showClient, object: String(getpid()))
                if let index = CommandLine.arguments.firstIndex(of: "--show"),
                   let value = CommandLine.arguments.dropFirst(index + 1).first { show(value) }
            }
            NearoControlSession.showPanel = { [weak self] page in self?.statusMenu?.show(page) ?? false }
        }
    }

    @objc private func showClient(_ notification: Notification) {
        if let value = notification.userInfo?["destination"] as? String { show(value) }
    }

    private func show(_ value: String) {
        switch DesktopHost.Destination(rawValue: value) {
        case .workspace: mainWindowAction?(id: "main")
        case .update: UpdateController.shared.showWindow()
        case .devices: _ = statusMenu?.show(.devices)
        case .media: _ = statusMenu?.show(.media)
        case nil: break
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DesktopClient.active?.stop()
        widgetPublisher?.stopped()
    }

    /// Finish drive work before a menu action enters AppKit’s modal termination loop.
    static func quit() {
        if let host = DesktopHost.current { host.stop(); return }
        if DesktopClient.active != nil { NSApp.terminate(nil); return }
        if PhoneFilesController.shared.prepareToQuit(completion: { NSApp.terminate(nil) }) {
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if DesktopClient.active != nil { return .terminateNow }
        let ready = PhoneFilesController.shared.prepareToQuit { sender.reply(toApplicationShouldTerminate: true) }
        return ready ? .terminateNow : .terminateLater
    }
}

#if NEARO_UPDATER_TEST_HOST
// The hosted installer tests need a bundle identity and an event loop, without
// starting discovery or the interactive workspace on the runner.
@main
enum NearoUpdaterTestHost {
    @MainActor static func main() { NSApplication.shared.run() }
}
#else
@main
enum NearoEntryPoint {
    @MainActor static func main() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--choose-files" {
            do { try PickerClient.run(deviceName: CommandLine.arguments[2]) }
            catch { exit(1) }
        } else if DesktopHost.serving {
            do { try DesktopHost().run() }
            catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        } else { NearoApp.main() }
    }
}

struct NearoApp: App {
    @NSApplicationDelegateAdaptor(NearoAppDelegate.self) private var delegate
    @AppStorage("workspaceAppearance") private var appearance = WorkspaceAppearance.system
    @State private var appModel: NearoAppModel
    @Environment(\.openWindow) private var openWindow

    init() {
        #if DEBUG
        // `-NearoDemoData` fills the UI with sample devices for screenshots and
        // design work, without touching the network.
        // `-NearoDemoRinging` also shows the Ring panel, without sound.
        // `-NearoDemoCall` also shows the incoming-call card.
        let isDemo = ProcessInfo.processInfo.arguments.contains("-NearoDemoData")
        if isDemo {
            let demo = NearoAppModel.mock()
            _appModel = State(initialValue: demo)
            delegate.menuModel = demo
            NearoControlSession.model = demo
            demo.webAccess.restore()
            PhoneFilesController.shared.showDemoDrive(for: "mock_phone")
            if ProcessInfo.processInfo.arguments.contains("-NearoDemoRinging") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    MacRinger.shared.showDemoPanel(deviceName: DemoDevices.phone)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("-NearoDemoCall") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    CallCard.shared.showDemo()
                }
            }
            return
        }
        #endif

        // Unit tests run inside a copy of the app. Starting the services there
        // would connect to the phone next to the real Nearo and unmount its
        // phone drive as a "leftover".
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil &&
            ProcessInfo.processInfo.environment["NEARO_TEST_CLIENT_PROFILE"] == nil {
            _appModel = State(initialValue: NearoAppModel(isMock: true))
            return
        }

        var endpoint = DesktopService.endpoint
        #if DEBUG
        if let name = ProcessInfo.processInfo.environment["NEARO_TEST_CLIENT_PROFILE"], name.hasPrefix("test-"),
           let isolated = try? Endpoint(profile: name) { endpoint = isolated }
        #endif
        let client = DesktopClient(endpoint: endpoint)
        DesktopClient.active = client
        let model = NearoAppModel.shared
        _appModel = State(initialValue: model)
        delegate.menuModel = model
        NearoControlSession.model = model
        client.start(model: model)
    }

    /// Demo data opens the main window at `-NearoDemoSection <section>`
    /// (overview when not given).
    private static var demoSection: DeviceSection? {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-NearoDemoData") else { return nil }
        let key = UserDefaults.standard.string(forKey: "NearoDemoSection")
        return key.flatMap(DeviceSection.init) ?? .overview
        #else
        return nil
        #endif
    }

    var body: some Scene {
        mainWindow
        WindowGroup("Remote Input", id: "remote-input", for: String.self) { $deviceID in
            if let device = appModel.allDevices.first(where: { $0.id == deviceID }) {
                RemoteInputView(device: device)
            } else {
                ContentUnavailableView("Device unavailable", systemImage: "iphone.slash")
            }
        }
        .defaultSize(width: 590, height: 470)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultLaunchBehavior(.suppressed)
        .commandsRemoved()
    }

    private var mainWindow: some Scene {
        // The AppKit status panel uses the same SwiftUI scene even after its last window closes.
        delegate.mainWindowAction = openWindow
        return Window("Nearo", id: "main") {
            DesktopWorkspaceWindow(model: appModel, initialPage: (Self.demoSection ?? .overview).rawValue.capitalized)
                .nearoMotionPreference()
        }
        .defaultSize(width: 1040, height: 700)
        .defaultLaunchBehavior(Self.demoSection == nil ? .automatic : .presented)
        .windowToolbarStyle(.unified(showsTitle: false))
        .onChange(of: appearance, initial: true) { NSApp.appearance = appearance.appKitAppearance }
        .commands {
            NearoCommands(appModel: appModel)
        }

    }
}
#endif
