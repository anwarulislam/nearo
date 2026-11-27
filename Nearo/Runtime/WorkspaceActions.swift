import AppKit
import LocalControl
import NearoAPI
import UserNotifications

@MainActor
struct WorkspaceActions {
    let model: NearoAppModel
    let deviceAccess: any DeviceAccess
    private var drives: PhoneFilesController { .shared }
    private var missing: ControlError { ControlError("This item is no longer available. Refresh and try again.") }

    func perform(_ a: WorkspaceCommand) async throws {
        let text = a.text ?? "", id = a.id ?? ""
        switch a.name {
        case "ring", "clipboard":
            guard let device = a.device else { throw missing }
            let command: DeviceCommand = a.name == "ring" ? .ring : .sendClipboard(text)
            try deviceAccess.perform(command, on: DeviceID(rawValue: device))
            return
        case "discover": model.refreshDiscovery(); return
        case "connect":
            guard !text.isEmpty, await model.addManualPeer(address: text) else { throw ControlError("Couldn’t connect to this address.") }
            return
        case "acceptPair", "declinePair":
            guard let r = model.incomingPairRequest, r.id == id, (r.fingerprint ?? "") == a.value,
                  (r.verificationCode ?? "") == text else { throw missing }
            if a.name == "acceptPair" { model.acceptIncomingPairRequest(r) } else { model.rejectIncomingPairRequest() }
            return
        case "setting": try setPreference(a); return
        default: break
        }
        guard let d = model.allDevices.first(where: { $0.id == a.device }) else { throw missing }
        if a.name == "downloads" {
            NSWorkspace.shared.open(ReceiveFolder.url(for: d.id))
            return
        }
        if a.name == "pair", d.status == .available { d.pair(); return }
        if a.name == "unpair", d.status != .available { d.unpair(); return }
        if ["syncCalls", "loadCalls"].contains(a.name), d.status != .available, let sync = d.onSyncCalls {
            sync(a.name == "loadCalls")
            return
        }
        if a.name == "savePhoto", let photo = d.photos.first(where: { $0.id == id && (a.value == nil || $0.revision == a.value) }) {
            try await PhotoDownloads.shared.save(photo); return
        }
        guard d.isConnected else { throw ControlError("This device is offline.") }
        switch a.name {
        case "ping": d.ping()
        case "lock" where d.canLock: d.lockDevice()
        case "refreshContacts": d.refreshContacts()
        case "refreshMessages": d.refreshMessages()
        case "refreshPhotos": d.refreshPhotos()
        case "openThread", "earlier":
            guard let thread = d.smsThreads.first(where: { String($0.id) == id }) else { throw missing }
            if a.name == "earlier" { d.loadEarlierMessages(thread.id) } else { d.openThread(thread.id) }
        case "sms":
            let thread = d.smsThreads.first { String($0.id) == id }
            guard id.isEmpty || thread != nil else { throw missing }
            if let thread, let addresses = a.addresses, addresses != thread.addresses { throw missing }
            let recipients = thread?.addresses ?? a.addresses ?? []
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !recipients.isEmpty,
                  recipients.allSatisfy({ !$0.isEmpty }), recipients.count <= 100 else { throw ControlError("Enter a recipient and a message.") }
            let sim = a.sim.flatMap(Int64.init)
            guard a.sim == nil || (sim != nil && d.sims.contains(where: { $0.id == sim })) else { throw missing }
            guard d.sendSMS(to: recipients, message: text, threadId: thread?.id, subId: sim) else { throw missing }
        case "dismiss", "reply":
            guard let item = d.notifications.first(where: { $0.id == id }) else { throw missing }
            if a.name == "reply", item.replyId != nil, !text.isEmpty { d.reply(to: item, text: text) }
            else if a.name == "dismiss", item.isDismissable { d.dismiss(item) }
            else { throw missing }
        case "clear": for n in d.notifications where n.isDismissable { d.dismiss(n) }
        case "mount":
            if !drives.isEnabled { drives.isEnabled = true } else { drives.mountAgain(d.id) }
        case "finder", "eject":
            guard drives.mountedDevices.contains(d.id) else { throw missing }
            if a.name == "eject" { drives.eject(d.id) } else { drives.showInFinder(d.id) }
        case "reveal":
            guard let url = d.transfers.first(where: { $0.id.uuidString == id && $0.status == .completed })?.localURL else { throw missing }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case "run", "deleteCommand", "duplicateCommand":
            guard let command = d.commands.first(where: { $0.id == id }) else { throw missing }
            if a.name == "run" { d.executeCommand(id: id) }
            else if a.name == "deleteCommand" { d.deleteCommand(id: id) }
            else { d.saveCommand(RemoteCommand(name: command.name + " copy", command: command.command)) }
        case "saveCommand":
            guard let code = a.value, !code.isEmpty, !text.isEmpty, id.isEmpty || d.commands.contains(where: { $0.id == id }) else { throw missing }
            d.saveCommand(RemoteCommand(id: id.isEmpty ? UUID().uuidString : id, name: text, command: code))
        case "playPause": d.playPauseMedia()
        case "next": d.nextMedia()
        case "previous": d.previousMedia()
        case "volume":
            guard d.canSetVolume, let level = Float(text), (0...1).contains(level) else { throw missing }
            d.setVolume(level)
        default: throw ControlError("Action unavailable.")
        }
    }

    private func setPreference(_ a: WorkspaceCommand) throws {
        let prefs = UserDefaults.standard, s = model.settingsModel, on = a.value == "true"
        if let key = a.id, ["login", "reduceMotion", "copyCodes", "pauseCalls", "callCard", "awayLock", "bluetooth",
                            "tailscale", "mount", "shortcuts", "autoUpdate", "deviceClipboard", "deviceNotifications"].contains(key),
           a.value.flatMap(Bool.init) == nil { throw ControlError("Supply true or false.") }
        switch a.id {
        case "mac":
            guard let name = a.text?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { throw missing }
            s.saveDeviceName(name)
        case "appearance":
            guard let value = a.value, WorkspaceAppearance(rawValue: value) != nil else { throw missing }
            prefs.set(value, forKey: "workspaceAppearance")
        case "theme":
            guard let value = a.value, let theme = WorkspaceTheme(rawValue: value) else { throw missing }
            prefs.set(theme.rawValue, forKey: WorkspaceTheme.key)
        case "login": s.setLaunchAtLogin(on)
        case "reduceMotion": prefs.set(on, forKey: MotionPreference.key)
        case "copyCodes": prefs.set(on, forKey: OneTimeCode.autoCopyKey)
        case "pauseCalls": prefs.set(on, forKey: CallMediaPauser.settingKey)
        case "callCard": prefs.set(on, forKey: CallCard.settingKey)
        case "awayLock": prefs.set(on, forKey: AwayLock.settingKey)
        case "bluetooth": s.isBluetoothEnabled = on
        case "tailscale": s.isTailscaleDiscoveryEnabled = on
        case "mount": drives.isEnabled = on
        case "shortcuts":
            prefs.set(on, forKey: RunCommandPlugin.shortcutsKey)
            NearoService.shared.runCommandPlugin.refreshShortcuts()
        case "autoUpdate": UpdateController.shared.checksAutomatically = on
        case "checkUpdate": UpdateController.shared.checkForUpdates()
        case "notificationsPermission":
            if s.notificationAuthStatus == .notDetermined { s.requestNotificationPermission() } else { s.openNotificationSettings() }
        case "accessibilityPermission": s.promptAccessibility()
        case "pointer": PresenterOverlayWindowController.shared.update(xPos: 0.5, yPos: 0.5)
        case "deviceClipboard", "deviceNotifications", "method", "adb":
            guard let d = s.pairedDevices.first(where: { $0.id == a.device }) else { throw missing }
            if a.id == "method", let method = PhoneFilesMethod(rawValue: a.value ?? "") { drives.setMethod(method, for: d.id) }
            else if a.id == "adb" { drives.setADBAddress(a.text ?? "", for: d.id) }
            else if a.id == "deviceClipboard" || a.id == "deviceNotifications" {
                s.setSync(deviceId: d.id, clipboard: a.id == "deviceClipboard" ? on : d.isClipboardSyncEnabled,
                          notifications: a.id == "deviceNotifications" ? on : d.isNotificationSyncEnabled)
            } else { throw missing }
        default: throw ControlError("Unknown setting.")
        }
    }
}
