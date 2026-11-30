import AppKit
import UserNotifications
import ImageIO
import UniformTypeIdentifiers
import NearoAPI

import LocalControl

typealias WebAction = WorkspaceCommand

/// The browser keeps its own selection. Device operations go through the same view models as SwiftUI.
@MainActor
struct WebWorkspace {
    typealias Object = [String: Any]
    let model: NearoAppModel
    let deviceAccess: any DeviceAccess
    let domainAddress: URL?
    let ipAddress: URL?
    private var drives: PhoneFilesController { .shared }
    private var missing: WebFailure { WebFailure("This item is no longer available. Refresh and try again.") }

    func state(_ query: [String: String]) throws -> WebResponse {
        let devices = model.allDevices
        var result: Object = ["devices": devices.map(summary), "selected": model.selectedDeviceId ?? "",
                              "appearance": UserDefaults.standard.string(forKey: "workspaceAppearance") ?? "system"]
        let theme = WorkspaceTheme.saved
        result["systemDark"] = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        result["reduceMotion"] = UserDefaults.standard.bool(forKey: MotionPreference.key)
        result["theme"] = theme.rawValue
        result["themeColors"] = theme.webColors
        let page = query["page"] ?? "Overview"
        if let pair = model.incomingPairRequest {
            result["request"] = ["id": pair.id, "name": pair.deviceName, "code": pair.verificationCode ?? "",
                                 "fingerprint": pair.fingerprint ?? ""]
        }
        if page == "Settings" {
            result["settings"] = settings()
            result["themeOptions"] = WorkspaceTheme.allCases.map(\.rawValue)
            result["themePalettes"] = Dictionary(uniqueKeysWithValues: WorkspaceTheme.allCases.map { ($0.rawValue, $0.webColors) })
        }
        if let device = devices.first(where: { $0.id == query["device"] }) ?? model.selectedDevice ?? devices.first {
            result["device"] = device.id
            result["detail"] = detail(device, page: page, thread: query["thread"])
        }
        return WebResponse(try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]))
    }

    private func summary(_ d: DeviceViewModel) -> Object {
        ["id": d.id, "name": d.name, "type": d.deviceType.rawValue, "status": d.status.rawValue, "online": d.isConnected,
         "statusLine": d.statusLine, "battery": d.batteryPercent as Any, "charging": d.isCharging, "network": d.networkType ?? "",
         "connection": d.isViaBluetooth ? "Bluetooth" : d.isViaTailscale ? "Tailscale" : "Wi-Fi", "canLock": d.canLock,
         "canInput": d.isConnected && d.onRemoteInput != nil, "canSyncCalls": d.status != .available && d.onSyncCalls != nil,
         "calls": d.status == .available ? 0 : d.calls.count, "contacts": d.contacts.count, "photos": d.photos.count, "commands": d.commands.count, "notifications": d.notifications.count,
         "awaiting": d.isAwaitingPairing, "pairCode": d.pairingVerificationCode ?? ""]
    }

    private func detail(_ d: DeviceViewModel, page: String, thread: String?) -> Object {
        var info = Object()
        if page == "Files" || page == "Overview" {
            switch drives.driveState(for: d.id) {
            case .mounted: info["drive"] = "Mounted"
            case .mounting: info["drive"] = "Mounting"
            case .notConnected: info["drive"] = "Not connected"
            case .turnedOff: info["drive"] = "Turned off"
            case .ejected: info["drive"] = "Ejected"
            case .failed(let reason): info["drive"] = "Failed"; info["driveError"] = reason
            }
        }
        if page == "Contacts" || page == "Messages" {
            let names = UserDefaults.standard.string(forKey: SIMNames.key) ?? ""
            info["sims"] = d.sims.map { ["id": String($0.id), "name": SIMNames.label(for: $0, deviceId: d.id, in: names)] }
        }
        switch page {
        case "Overview":
            if d.isConnected, d.deviceType == .phone {
                d.handset.refreshIfNeeded()
                info["phoneTime"] = d.handset.time(at: .now)
                info["clockDescription"] = d.handset.clockDescription
                info["handsetHelp"] = d.handset.helpText
                info["wallpaper"] = d.handset.version
            }
            info["notices"] = d.notifications.prefix(3).map(notice)
            info["threads"] = d.smsThreads.prefix(1).map { threadInfo($0, d) }
            info["media"] = ["title": d.nowPlayingTitle ?? "", "artist": d.nowPlayingArtist ?? "", "album": d.nowPlayingAlbum ?? "",
                             "playing": d.nowPlayingIsPlaying, "volume": d.volume, "canSetVolume": d.canSetVolume] as Object
        case "Messages":
            info["threads"] = d.smsThreads.map { threadInfo($0, d) }
            let conversation = d.smsThreads.first { String($0.id) == thread } ?? d.smsThreads.first
            if let conversation {
                info["thread"] = String(conversation.id)
                info["messages"] = conversation.messages.sorted { $0.date < $1.date }.map {
                    ["text": $0.body, "out": $0.isOutgoing, "date": $0.date.timeIntervalSince1970, "attachments": $0.attachments.count] as Object
                }
                info["defaultSIM"] = d.defaultSIM(for: conversation).map(String.init)
            }
        case "Calls" where d.status != .available:
            info["syncMessage"] = d.callSyncMessage ?? ""
            info["syncing"] = d.isSyncingCalls
            info["needsSync"] = d.onSyncCalls != nil && !d.isSyncingCalls && d.callSyncMessage == nil
            info["calls"] = d.calls.map { call in
                ["caller": call.caller(in: d.contacts), "number": call.number ?? "", "kind": call.kind.label,
                 "date": call.date.timeIntervalSince1970] as Object
            }
        case "Contacts": info["contacts"] = d.contacts.allContacts.map {
            ["id": $0.id, "name": $0.name, "numbers": $0.numbers, "emails": $0.emails, "photo": $0.photo != nil] as Object
        }
        case "Photos":
            info["loading"] = d.isLoadingPhotos
            info["photos"] = d.photos.map { ["id": $0.id, "name": $0.name, "album": $0.folder, "size": $0.formattedSize,
                                             "modified": $0.modifiedDate.timeIntervalSince1970, "revision": $0.revision] as Object }
        case "Notifications": info["notices"] = d.notifications.map(notice)
        case "Files": info["transfers"] = d.transfers.map { item -> Object in
            let status: String
            switch item.status {
            case .queued: status = "Queued"
            case .transferring: status = "\(Int(item.progress * 100))%"
            case .completed: status = "Completed"
            case .cancelled: status = "Cancelled"
            case .failed(let reason): status = reason
            }
            return ["id": item.id.uuidString, "name": item.filename, "status": status, "direction": item.direction.rawValue,
                    "size": ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file),
                    "reveal": item.localURL != nil && item.status == .completed]
        }
        case "Commands":
            info["commands"] = d.commands.map { ["id": $0.id, "name": $0.name, "code": $0.command] }
            info["shortcuts"] = UserDefaults.standard.bool(forKey: RunCommandPlugin.shortcutsKey)
        default: break
        }
        return info
    }

    private func threadInfo(_ thread: SMSConversation, _ d: DeviceViewModel) -> Object {
        ["id": String(thread.id), "name": d.title(for: thread), "addresses": thread.addresses, "snippet": thread.snippet,
         "date": thread.lastMessage?.date.timeIntervalSince1970 ?? 0, "unread": thread.unreadCount]
    }

    private func notice(_ item: PhoneNotification) -> Object {
        ["id": item.id, "app": item.appName, "title": item.title, "body": item.text, "date": item.date.timeIntervalSince1970,
         "reply": item.replyId != nil, "dismiss": item.isDismissable, "code": item.code ?? "", "image": item.imageData != nil]
    }

    private func settings() -> Object {
        let s = model.settingsModel
        let prefs = UserDefaults.standard
        let network: String
        switch s.tailscaleStatus {
        case .notInstalled: network = "Not installed"
        case .notRunning: network = "Not connected"
        case .running(let ip, let phones): network = ([ip] + phones.map(\.name)).joined(separator: " · ")
        }
        return ["webDomain": domainAddress?.absoluteString ?? "", "webIP": ipAddress?.absoluteString ?? "",
                "webEnabled": model.webAccess.enabled, "apache": model.webAccess.usesApacheAddress,
                "mac": s.deviceName, "identity": s.deviceId, "fingerprint": s.certificateFingerprint, "port": s.listeningPort,
                "version": NearoCredits.version, "login": s.launchAtLogin, "reduceMotion": prefs.bool(forKey: MotionPreference.key),
                "copyCodes": prefs.bool(forKey: OneTimeCode.autoCopyKey), "pauseCalls": prefs.object(forKey: CallMediaPauser.settingKey) as? Bool ?? true,
                "callCard": prefs.object(forKey: CallCard.settingKey) as? Bool ?? true, "awayLock": prefs.bool(forKey: AwayLock.settingKey),
                "bluetooth": s.isBluetoothEnabled, "bluetoothStatus": s.bluetoothStatusText, "tailscale": s.isTailscaleDiscoveryEnabled,
                "tailscaleStatus": network, "mount": drives.isEnabled, "accessibility": s.isAccessibilityTrusted,
                "notifications": s.notificationAuthStatus == .authorized || s.notificationAuthStatus == .provisional,
                "autoUpdate": UpdateController.shared.checksAutomatically,
                "paired": s.pairedDevices.map { d -> Object in
                    ["id": d.id, "name": d.deviceName, "clipboard": d.isClipboardSyncEnabled, "notifications": d.isNotificationSyncEnabled,
                     "receiveFolder": ReceiveFolder.url(for: d.id).path,
                     "customFolder": prefs.string(forKey: ReceiveFolder.preferenceKey(for: d.id)) != nil,
                     "paired": d.pairedDate.timeIntervalSince1970, "method": drives.method(for: d.id).rawValue,
                     "adb": drives.adbAddress(for: d.id), "driveError": drives.mountError[d.id] ?? drives.adbProblem[d.id] ?? ""]
                }]
    }

    func image(_ query: [String: String]) async throws -> WebResponse {
        guard let d = model.allDevices.first(where: { $0.id == query["device"] }), let id = query["id"] else { throw missing }
        switch query["kind"] {
        case "wallpaper":
            guard d.isConnected, let jpeg = d.handset.jpeg else { throw missing }
            return WebResponse(jpeg, mime: "image/jpeg")
        case "contact", "notice":
            let data = query["kind"] == "contact" ? d.contacts.contacts[id]?.photo : d.notifications.first { $0.id == id }?.imageData
            guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 96] as CFDictionary),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw missing }
            return WebResponse(png, mime: "image/png")
        default:
            guard d.status != .available, let photo = d.photos.first(where: { $0.id == id }),
                  photo.library.deviceID == d.id else { throw missing }
            if let version = query["v"], version != photo.revision,
               Double(version) != photo.modifiedDate.timeIntervalSince1970 { throw missing }
            let size: PhotoThumbnailService.Size = query["kind"] == "preview" ? .preview : .grid
            guard let rendered = await PhotoThumbnailService.shared.rendition(photo, size: size),
                  photo.library.isCurrent else { throw WebFailure("Connect the phone drive to load this photo.") }
            return WebResponse(rendered.jpeg, mime: "image/jpeg")
        }
    }

    func perform(_ action: WebAction, isServing: () -> Bool) async throws {
        if action.name == "sendFiles" {
            guard let device = model.connectedDevices.first(where: { $0.id == action.device }) else { throw missing }
            let pairing = PhotoLibraryID.current(for: device.id)
            let urls = try await PickerClient.choose(for: device.name)
            guard !urls.isEmpty else { throw WebFailure("File selection cancelled.") }
            guard isServing(), device.isConnected, model.connectedDevices.contains(where: { $0 === device }),
                  PhotoLibraryID.current(for: device.id) == pairing else { throw missing }
            device.sendFiles(urls)
            return
        }
        do { try await WorkspaceActions(model: model, deviceAccess: deviceAccess).perform(action) }
        catch let error as ControlError { throw WebFailure(error.localizedDescription) }
    }
}
