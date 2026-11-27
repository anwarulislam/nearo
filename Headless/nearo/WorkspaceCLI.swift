import Foundation
import LocalControl

let desktopUsage = """
  service start [--app PATH]          Start the installed runtime without opening the UI
  service run [--app PATH]            Run the full service in the foreground
  service stop                        Drain phone mounts and stop the runtime
  state SECTION [--device ID] [--thread ID]
                                     Overview, Messages, Contacts, Calls, Media,
                                     Notifications, Files, Photos, Commands, SIMs, Drives,
                                     Web, Updates, Call, Settings, Preferences
  send-files --device ID FILE...      Send local files without a file picker
  setting KEY VALUE [--device ID] [--sim ID]     Set a workspace or per-device preference
  action NAME [--device ID] [--id ID] [--text TEXT] [--value VALUE]
              [--sim ID] [--to ADDRESS]...
  Action names
    discover, connect, selectDevice, pair, unpair, ping, lock, refreshHandset,
    refreshContacts, refreshMessages, refreshSettings,
    openThread, earlier, sms, syncCalls, loadCalls, refreshPhotos, savePhoto, mount, eject,
    playPause, next, previous, volume, seek, refreshMedia, remoteInput,
    reply, dismiss, clear, run, saveCommand, duplicateCommand, deleteCommand,
    shareText, shareURL, stopRinging, muteCall, checkUpdate, installUpdate, cancelUpdate, skipUpdate
  Preferences
    mac, bluetooth, tailscale, login, mount, method, adb, receiveFolder,
    deviceClipboard, deviceNotifications, simName, web, apache, appearance, theme,
    reduceMotion, copyCodes, pauseCalls, callCard, shortcuts, awayLock, autoUpdate,
    notificationsPermission, accessibilityPermission
"""

func desktopCommand(_ args: inout [String], endpoint: Endpoint, json: Bool) throws -> Bool {
    func option(_ key: String) throws -> String? {
        guard let i = args.firstIndex(of: key) else { return nil }
        guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { throw ControlError("Supply a value for " + key) }
        let value = args[i + 1]
        args.removeSubrange(i...i + 1)
        return value
    }
    guard let verb = args.first, ["service","state","action","setting","send-files"].contains(verb) else { return false }
    args.removeFirst()
    var request = ControlRequest(.command)
    if verb == "service" {
        let app = try option("--app")
        if args == ["run"], endpoint.name == DesktopService.endpoint.name {
            try DesktopService.run(bundleURL: DesktopService.bundleURL(path: app))
        }
        if args == ["start"], endpoint.name == DesktopService.endpoint.name {
            if (try? DesktopService.request(ControlRequest(.status))) != nil { print(json ? "{\"running\":true}" : "Running."); return true }
            let url = DesktopService.bundleURL(path: app)
            let process = try DesktopService.launch(bundleURL: url)
            for _ in 0..<100 {
                if (try? DesktopService.request(ControlRequest(.status))) != nil { print(json ? "{\"running\":true}" : "Running."); return true }
                if !process.isRunning { break }
                Thread.sleep(forTimeInterval: 0.1)
            }
            throw ControlError("The desktop service did not become ready. Run 'service run' for the startup error.")
        }
        guard args == ["stop"], app == nil else { throw ControlError(desktopUsage) }
        request = ControlRequest(.stop)
        args.removeAll()
    } else {
        let device = try option("--device")
        switch verb {
        case "state":
            request = ControlRequest(.workspace)
            request.device = device
            request.path = try option("--thread")
            guard args.count == 1 else { throw ControlError(desktopUsage) }
            request.section = args.removeFirst().capitalized
        case "setting":
            let sim = try option("--sim")
            guard args.count == 2 else { throw ControlError(desktopUsage) }
            request.operation = .init(name: "setting", device: device, id: args[0], text: args[1], value: args[1], sim: sim)
            args.removeAll()
        case "send-files":
            guard device != nil, !args.isEmpty else { throw ControlError(desktopUsage) }
            request.operation = .init(name: "sendFiles", device: device, addresses: args.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
            args.removeAll()
        default:
            guard !args.isEmpty else { throw ControlError(desktopUsage) }
            let name = args.removeFirst()
            let id = try option("--id"), text = try option("--text"), value = try option("--value"), sim = try option("--sim")
            var addresses = [String]()
            while let address = try option("--to") { addresses.append(address) }
            request.operation = .init(name: name, device: device, id: id, text: text, value: value, sim: sim,
                                      addresses: addresses.isEmpty ? nil : addresses)
        }
    }
    guard args.isEmpty else { throw ControlError(desktopUsage) }
    let reply = try DesktopService.request(request, to: endpoint)
    if request.action == .stop {
        let deadline = Date().addingTimeInterval(60)
        while try ControlListener.hasOwner(endpoint) {
            guard Date() < deadline else { throw ControlError("Timed out waiting for service shutdown.") }
            Thread.sleep(forTimeInterval: 0.1)
        }
        print(json ? "{\"running\":false}" : "Stopped.")
        return true
    }
    if let data = reply.content { try FileHandle.standardOutput.write(contentsOf: data + Data([10])) }
    else { print(json ? "{}" : "Submitted.") }
    return true
}
