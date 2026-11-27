import Foundation
import LocalControl
import NearoAPI

/// Machine-readable records for local clients. No browser markup or native presentation is required.
struct WorkspaceQueries {
    let model: NearoAppModel

    func read(_ section: String, device: DeviceViewModel?, thread: String?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        switch section.lowercased() {
        case "preferences":
            let prefs = UserDefaults.standard
            let settings = model.settingsModel
            var values: [String: Any] = [
                "mac": settings.deviceName, "login": settings.launchAtLogin, "bluetooth": settings.isBluetoothEnabled,
                "tailscale": settings.isTailscaleDiscoveryEnabled, "mount": PhoneFilesController.shared.isEnabled,
                "web": model.webAccess.enabled, "apache": model.webAccess.usesApacheAddress,
                "appearance": prefs.string(forKey: "workspaceAppearance") ?? WorkspaceAppearance.system.rawValue,
                "theme": WorkspaceTheme.saved.rawValue, "reduceMotion": prefs.bool(forKey: MotionPreference.key),
                "copyCodes": prefs.bool(forKey: OneTimeCode.autoCopyKey), "awayLock": prefs.bool(forKey: AwayLock.settingKey),
                "shortcuts": prefs.bool(forKey: RunCommandPlugin.shortcutsKey),
                "callCard": prefs.object(forKey: CallCard.settingKey) as? Bool ?? true,
                "pauseCalls": prefs.object(forKey: CallMediaPauser.settingKey) as? Bool ?? true,
                "autoUpdate": UpdateController.shared.checksAutomatically
            ]
            if let device {
                values["method"] = PhoneFilesController.shared.method(for: device.id).rawValue
                values["adb"] = PhoneFilesController.shared.adbAddress(for: device.id)
                values["receiveFolder"] = ReceiveFolder.url(for: device.id).path
                let names = prefs.string(forKey: SIMNames.key) ?? "{}"
                values["simNames"] = Dictionary(uniqueKeysWithValues: device.sims.map {
                    (String($0.id), SIMNames.label(for: $0, deviceId: device.id, in: names))
                })
                if let pair = settings.pairedDevices.first(where: { $0.id == device.id }) {
                    values["deviceClipboard"] = pair.isClipboardSyncEnabled
                    values["deviceNotifications"] = pair.isNotificationSyncEnabled
                }
            }
            return try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        case "settings": return try encoder.encode(RuntimeSettings(model.settingsModel))
        case "updates": return try encoder.encode(UpdateController.shared.snapshot)
        case "drives": return try encoder.encode(DriveSnapshot(.shared))
        case "web": return try encoder.encode(BrowserStatus(model.webAccess))
        case "call": return try encoder.encode(PresentationState.shared.call)
        default: break
        }
        guard let device else { throw ControlError("Supply --device ID from 'nearo devices'.") }
        switch section.lowercased() {
        case "overview": return try encoder.encode(WorkspaceDevice(device))
        case "messages":
            if let thread {
                guard let record = device.smsThreads.first(where: { String($0.threadId) == thread }) else {
                    throw ControlError("Unknown conversation for this device.")
                }
                return try encoder.encode(record)
            }
            return try encoder.encode(device.smsThreads)
        case "contacts": return try encoder.encode(device.contacts.allContacts)
        case "calls": return try encoder.encode(device.calls)
        case "notifications": return try encoder.encode(device.notifications)
        case "photos": return try encoder.encode(device.photos)
        case "files", "transfers": return try encoder.encode(device.transfers)
        case "commands": return try encoder.encode(device.commands)
        case "sims": return try encoder.encode(device.sims)
        case "media":
            return try encoder.encode(MediaState(title: device.nowPlayingTitle, album: device.nowPlayingAlbum,
                artist: device.nowPlayingArtist, playing: device.nowPlayingIsPlaying, volume: device.volume,
                muted: device.isMuted, timeline: device.timeline))
        default: throw ControlError("Unknown workspace section.")
        }
    }

    private struct MediaState: Encodable {
        let title: String?
        let album: String?
        let artist: String?
        let playing: Bool
        let volume: Float
        let muted: Bool
        let timeline: PlaybackTimeline
    }
}
