import SwiftUI
import WebKit
import LocalControl

/// Local, bundled documents are the only origin with access to the desktop bridge.
struct DesktopWorkspaceWindow: View {
    let model: NearoAppModel
    var initialPage = "Overview"
    @Environment(\.openWindow) private var openWindow

    @State private var navigation = WorkspaceNavigation(section: .overview)
    @State private var wideSidebar = true
    @State private var compactSidebar = false
    @State private var clipboardDevice: DeviceViewModel?
    @AppStorage(WorkspaceTheme.key) private var theme = WorkspaceTheme.nearo

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width <= 800
            let sidebar = compact ? compactSidebar : wideSidebar
            ZStack {
                DesktopWorkspace(model: model, initialPage: initialPage, selected: model.selectedDeviceId,
                                 tab: model.settingsTab, connect: model.isShowingConnectByIP,
                                 navigation: navigation, search: navigation.searchText, sidebar: sidebar,
                                 compact: compact) { id in openWindow(id: "remote-input", value: id) }
                if let problem = model.serviceProblem {
                    VStack {
                        Text(problem)
                        Button("Start service") { DesktopClient.active?.requestStart() }
                    }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .toolbar {
                WorkspaceWindowControls(appModel: model, navigation: navigation, showsSidebar: sidebar,
                    columnLeading: sidebar && !compact ? (geometry.size.width <= 1100 ? 210 : 222) : 0,
                    sidebarAnimation: nil, clipboard: { clipboardDevice = $0 }, settings: { model.settingsTab = .general },
                    toggleSidebar: { if compact { compactSidebar.toggle() } else { wideSidebar.toggle() } })
            }
        }
        .containerBackground(theme.color(.toolbar), for: .window)
        .toolbarBackground(theme.color(.toolbar), for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .sheet(item: $clipboardDevice) { ClipboardSheet(device: $0) }
        .environment(\.workspaceTheme, theme)
        .tint(theme.color(.accent))
        .frame(minWidth: 560, minHeight: 390)
        .onAppear { model.checkNotificationStatus(); AppPresence.windowDidAppear() }
        .onDisappear { AppPresence.windowDidDisappear() }
    }
}

struct DesktopWorkspace: NSViewRepresentable {
    let model: NearoAppModel
    let initialPage: String
    var selected: String?
    var tab: SettingsTab?
    let connect: Bool
    var navigation: WorkspaceNavigation? = nil
    var search = ""
    var sidebar = true
    var compact = false
    let remoteInput: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let coordinator = context.coordinator
        configuration.setURLSchemeHandler(coordinator, forURLScheme: "nearo")
        configuration.userContentController.addScriptMessageHandler(coordinator, contentWorld: .page, name: "workspace")
        let view = WorkspaceWebView(frame: .zero, configuration: configuration)
        view.registerForDraggedTypes([.fileURL])
        view.acceptFiles = { [weak coordinator] urls in
            guard let device = coordinator?.parent.model.selectedDevice, device.isConnected else { return false }
            if !urls.isEmpty { device.sendFiles(urls) }
            return true
        }
        view.navigationDelegate = coordinator
        coordinator.webView = view
        view.load(URLRequest(url: Coordinator.root))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.update(self) }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "workspace", contentWorld: .page)
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKURLSchemeHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        static let root = URL(string: "nearo://workspace/")!
        weak var webView: WKWebView?
        fileprivate var parent: DesktopWorkspace
        private var ready = false
        init(_ parent: DesktopWorkspace) { self.parent = parent }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, action.sourceFrame.isMainFrame,
               action.sourceFrame.request.url == Self.root, let url = action.request.url, url.scheme == "mailto" {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url == Self.root ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            updateChrome()
            navigate(page: parent.tab == nil ? parent.initialPage : "Settings")
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false
            webView.load(URLRequest(url: Self.root))
        }

        func update(_ value: DesktopWorkspace) {
            let previous = parent
            parent = value
            guard ready else { return }
            if value.search != previous.search || value.sidebar != previous.sidebar || value.compact != previous.compact {
                updateChrome()
            }
            if value.tab != previous.tab || value.selected != previous.selected {
                navigate(page: value.tab == nil ? "Overview" : "Settings")
            } else if value.connect && !previous.connect { navigate(page: nil) }
        }

        private func updateChrome() {
            guard parent.navigation != nil else { return }
            webView?.callAsyncJavaScript("""
                document.body.classList.add('mac-window');
                document.querySelector('.app').classList.toggle('sidebar-collapsed', !compact && !sidebar);
                document.getElementById('sidebar').classList.toggle('open', compact && sidebar);
                if (state.search !== query) { state.search = query; state.limit = 100; render(); }
                """, arguments: ["query": parent.search, "compact": parent.compact, "sidebar": parent.sidebar], in: nil, in: .page)
        }

        private func navigate(page: String?) {
            guard let view = webView else { return }
            if let page, let section = DeviceSection(rawValue: page.lowercased()) {
                parent.navigation?.section = section
                parent.navigation?.searchText = ""
            }
            let args: [String: Any] = ["page": page ?? "", "device": parent.selected ?? "",
                                       "tab": parent.tab?.rawValue.capitalized ?? "", "connect": parent.connect]
            view.callAsyncJavaScript("if (page) { if (tab) state.tab = tab; navigate(page, device, false); } if (connect) await action('connect', '', null);",
                                     arguments: args, in: nil, in: .page) { _ in }
            if parent.connect { Task { @MainActor in self.parent.model.isShowingConnectByIP = false } }
        }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let resources = ["/": ("html", "text/html"), "/workspace.js": ("js", "text/javascript"),
                             "/workspace.css": ("css", "text/css")]
            guard let url = task.request.url, url.host == "workspace" else {
                task.didFailWithError(URLError(.unsupportedURL)); return
            }
            let data: Data?
            let mime: String
            if let (ext, type) = resources[url.path.isEmpty ? "/" : url.path] {
                data = Bundle.main.url(forResource: "NearoWeb", withExtension: ext).flatMap { try? Data(contentsOf: $0) }
                mime = type
            } else if url.path == "/nearo-logo.png" { data = WebAccess.logoPNG; mime = "image/png" }
            else { data = nil; mime = "" }
            guard let data else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
            task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
            guard message.webView === webView, message.frameInfo.isMainFrame, message.frameInfo.request.url == Self.root,
                  let body = message.body as? [String: Any] else { replyHandler(nil, "Unknown workspace."); return }
            Task {
                do { replyHandler(try await handle(body), nil) }
                catch { replyHandler(nil, error.localizedDescription) }
            }
        }

        private func handle(_ body: [String: Any]) async throws -> Any {
            let model = parent.model, client = DesktopClient.active
            let api = WebWorkspace(model: model, deviceAccess: model.deviceAccess,
                                   domainAddress: model.webAccess.domainAddress, ipAddress: model.webAccess.ipAddress)
            switch body["path"] as? String {
            case "/api/state", "/api/image":
                let query = body["query"] as? [String: String] ?? [:]
                let image = body["path"] as? String == "/api/image"
                let data: Data
                if let client { data = try await client.workspaceContent(image ? "webImage" : "webState", query: query) }
                else { data = image ? try await api.image(query).data : try api.state(query).data }
                return image ? data.base64EncodedString() : String(decoding: data, as: UTF8.self)
            case "/api/action":
                guard let bytes = body["body"] as? String, bytes.utf8.count <= 131_072 else { throw WebFailure("Invalid action.") }
                var command = try JSONDecoder().decode(WorkspaceCommand.self, from: Data(bytes.utf8))
                let device = model.allDevices.first { $0.id == command.device }
                let pairing = device.flatMap { client?.libraries[$0.id]?.pairedSince }
                switch command.name {
                case "copyText":
                    guard let text = command.text else { throw WebFailure("Missing text to copy.") }
                    NSPasteboard.general.clearContents()
                    guard NSPasteboard.general.setString(text, forType: .string) else { throw WebFailure("Couldn’t copy the text.") }
                    return "{}"
                case "remoteWindow":
                    guard let device, device.isConnected, device.onRemoteInput != nil else { throw WebFailure("Device unavailable.") }
                    parent.remoteInput(device.id)
                    return "{}"
                case "openBrowser":
                    guard let link = model.webAccess.link else { throw WebFailure("Enable web access first.") }
                    NSWorkspace.shared.open(link)
                    return "{}"
                case "desktopSelection":
                    // updateNSView should only navigate for changes originating outside the web view.
                    if let page = command.value, let section = DeviceSection(rawValue: page.lowercased()) {
                        parent.navigation?.section = section
                    }
                    parent.navigation?.searchText = ""
                    parent.selected = device?.id ?? model.selectedDeviceId
                    parent.tab = command.id.flatMap(SettingsTab.init(rawValue:))
                    model.selectedDeviceId = parent.selected
                    model.settingsTab = parent.tab
                    return "{}"
                case "receiveFolder", "resetFolder":
                    guard let id = command.device, model.settingsModel.pairedDevices.contains(where: { $0.id == id }) else {
                        throw WebFailure("Pair this device first.")
                    }
                    var folder = ""
                    if command.name == "receiveFolder" {
                        let picker = NSOpenPanel()
                        picker.canChooseDirectories = true
                        picker.canChooseFiles = false
                        picker.canCreateDirectories = true
                        picker.directoryURL = ReceiveFolder.url(for: id)
                        guard picker.runModal() == .OK, let selected = picker.url else { return "{}" }
                        folder = selected.path
                    }
                    guard let client else { return "{}" }
                    try await client.performWorkspaceCommand(.init(name: "setting", device: id, id: "receiveFolder", value: folder), pairing: pairing)
                    return "{}"
                case "sendFiles":
                    guard let device, device.isConnected else { throw WebFailure("Connect a phone first.") }
                    let files = FilePicker.chooseFiles(sendingTo: device.name)
                    guard !files.isEmpty else { return "{}" }
                    command.addresses = files.map(\.path)
                    if client == nil { device.sendFiles(files); return "{}" }
                default: break
                }
                if let client { try await client.performWorkspaceCommand(command, pairing: pairing) }
                else { try await api.perform(command) { true } }
                if command.name == "setting", let value = command.value {
                    if command.id == "theme" { UserDefaults.standard.set(value, forKey: WorkspaceTheme.key) }
                    if command.id == "appearance", let mode = WorkspaceAppearance(rawValue: value) {
                        UserDefaults.standard.set(value, forKey: "workspaceAppearance")
                        NSApp.appearance = mode.appKitAppearance
                    }
                }
                return "{}"
            default: throw WebFailure("Unknown workspace request.")
            }
        }
    }
}

private final class WorkspaceWebView: WKWebView {
    var acceptFiles: (([URL]) -> Bool)?
    private func files(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !files(sender).isEmpty { return acceptFiles?([]) == true ? .copy : [] }
        return super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if sender.draggingPasteboard.types?.contains(.fileURL) == true {
            return acceptFiles?([]) == true ? .copy : []
        }
        return super.draggingUpdated(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(sender)
        if !urls.isEmpty { return acceptFiles?(urls) ?? false }
        return super.performDragOperation(sender)
    }
}
