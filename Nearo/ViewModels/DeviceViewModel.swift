//
//  DeviceViewModel.swift
//  Nearo
//
//  Observable view state for one device. Instances are cached by device ID in
//  NearoAppModel and updated in place, so view state survives model refreshes.
//

import SwiftUI
import AppKit
import Observation
import NearoAPI

public typealias DeviceStatus = NearoAPI.DeviceStatus

@Observable
@MainActor
public final class DeviceViewModel: Identifiable, Hashable {
    let handset: HandsetPreview
    public let id: String
    public var name: String
    public var deviceType: DeviceType
    public var status: DeviceStatus
    public var lastSeen: Date?

    public var batteryPercent: Int?
    public var isCharging: Bool
    public var networkType: String?
    public var cellularSignalStrength: Int?
    /// The phone's SIMs, when it has reported them.
    public var sims: [PhoneSIM] = []

    public var volume: Float
    public var isMuted: Bool
    var timeline = PlaybackTimeline()
    var onSeek: ((Int) -> Void)?
    var onRefreshMedia: (() -> Void)?
    public var nowPlayingTitle: String?
    public var nowPlayingArtist: String?
    public var nowPlayingAlbum: String?
    public var nowPlayingIsPlaying: Bool
    /// Decoded once when the bytes change, never in a view body.
    public private(set) var albumArt: NSImage?
    @ObservationIgnored private var albumArtData: Data?

    public var transfers: [TransferItem]
    public var smsThreads: [SMSConversation]
    /// The phone's contacts, for names and photos instead of numbers.
    public var contacts = ContactBook()
    var calls: [CallEntry] = []
    var isSyncingCalls = false
    var callSyncMessage: String?
    var onSyncCalls: ((_ automatic: Bool) -> Void)?
    /// The phone's photos gallery.
    public var photos: [PhonePhoto] = []
    public var isLoadingPhotos: Bool = false
    public var commands: [RemoteCommand]
    public var notifications: [PhoneNotification]

    /// A contact or number to start a new message with in MessagesPane.
    public var draftRecipient: (number: String, name: String?)?

    /// True between asking a nearby device to pair and it answering.
    public var isAwaitingPairing = false
    public var pairingVerificationCode: String?
    /// Whether the device accepts lock requests. KDE Connect for Android has no
    /// lock feature, so this is only true for desktops running KDE Connect.
    public var canLock = false
    /// Whether there's anything to set the volume of: on Android, a media app
    /// with an active session.
    public var canSetVolume = false
    /// Connected through Tailscale rather than the local network.
    public var isViaTailscale = false
    /// Connected through Bluetooth RFCOMM.
    public var isViaBluetooth = false
    /// Connected LAN IP or host address.
    public var lanAddress: String?
    /// Bluetooth MAC address.
    public var bluetoothAddress: String?

    // Action handlers injected by NearoAppModel or mocked
    @ObservationIgnored var deviceAccess: (any DeviceAccess)?
    public var onPing: (() -> Void)?
    public var onSendFiles: (([URL]) -> Void)?
    public var onLockDevice: (() -> Void)?
    public var onPair: (() -> Void)?
    public var onUnpair: (() -> Void)?
    public var onExecuteCommand: ((String) -> Void)?
    public var onSaveCommand: ((RemoteCommand) -> Void)?
    public var onDeleteCommand: ((String) -> Void)?
    public var onSendSMS: (([String], String, Int64?, Int64?) -> Void)?
    public var onRefreshMessages: (() -> Void)?
    public var onRefreshContacts: (() -> Void)?
    public var onRefreshPhotos: (() -> Void)?
    public var onStartMessageToContact: ((String, String?) -> Void)?
    public var onOpenThread: ((Int64) -> Void)?
    public var onLoadEarlierMessages: ((Int64) -> Void)?
    public var onSetVolume: ((Float) -> Void)?
    public var onMediaAction: ((String) -> Void)?
    public var onReplyToNotification: ((PhoneNotification, String) -> Void)?
    public var onDismissNotification: ((PhoneNotification) -> Void)?

    public init(
        id: String,
        name: String,
        deviceType: DeviceType = .phone,
        status: DeviceStatus = .connected,
        lastSeen: Date? = nil,
        batteryPercent: Int? = nil,
        isCharging: Bool = false,
        networkType: String? = nil,
        cellularSignalStrength: Int? = nil,
        volume: Float = 0.5,
        isMuted: Bool = false,
        nowPlayingTitle: String? = nil,
        nowPlayingArtist: String? = nil,
        nowPlayingAlbum: String? = nil,
        nowPlayingIsPlaying: Bool = false,
        transfers: [TransferItem] = [],
        smsThreads: [SMSConversation] = [],
        commands: [RemoteCommand] = [],
        notifications: [PhoneNotification] = []
    ) {
        self.handset = HandsetPreview(deviceID: id)
        self.id = id
        self.name = name
        self.deviceType = deviceType
        self.status = status
        self.lastSeen = lastSeen
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.networkType = networkType
        self.cellularSignalStrength = cellularSignalStrength
        self.volume = volume
        self.isMuted = isMuted
        self.nowPlayingTitle = nowPlayingTitle
        self.nowPlayingArtist = nowPlayingArtist
        self.nowPlayingAlbum = nowPlayingAlbum
        self.nowPlayingIsPlaying = nowPlayingIsPlaying
        self.transfers = transfers
        self.smsThreads = smsThreads
        self.commands = commands
        self.notifications = notifications
    }

    public nonisolated static func == (lhs: DeviceViewModel, rhs: DeviceViewModel) -> Bool {
        lhs.id == rhs.id
    }

    public nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    public var isConnected: Bool { status == .connected }

    func setAlbumArt(_ data: Data?) {
        guard data != albumArtData else { return }
        albumArtData = data
        albumArt = data.flatMap(NSImage.init(data:))
    }

    public var hasNowPlaying: Bool {
        !(nowPlayingTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var activeTransferCount: Int {
        transfers.filter { $0.status == .transferring }.count
    }

    /// One-line status used under the device name in lists.
    public var statusLine: String {
        switch status {
        case .connected:
            var parts = ["Connected"]
            if let batteryPercent { parts.append("\(batteryPercent)%") }
            return parts.joined(separator: " · ")
        case .available:
            return isAwaitingPairing ? "Waiting for phone…" : "Ready to pair"
        case .offline:
            if let lastSeen {
                return "Last seen \(lastSeen.formatted(.relative(presentation: .named)))"
            }
            return "Not nearby"
        }
    }

    // Actions
    public func ping() { onPing?() }
    func perform(_ command: DeviceCommand) throws {
        guard let deviceAccess else { throw DeviceActionError.unavailable }
        try deviceAccess.perform(command, on: DeviceID(rawValue: id))
    }

    func sendClipboardContents(of pasteboard: NSPasteboard) throws {
        try perform(.sendClipboard(pasteboard.string(forType: .string) ?? ""))
    }
    public func sendClipboard() { presentActionError { try sendClipboardContents(of: .general) } }
    public func sendFiles(_ urls: [URL]) { onSendFiles?(urls) }
    public func findMyPhone() { presentActionError { try perform(.ring) } }

    private func presentActionError(_ action: () throws -> Void) {
        do { try action() } catch { NSApp.presentError(error) }
    }
    public func lockDevice() { onLockDevice?() }
    public func pair() {
        isAwaitingPairing = true
        onPair?()
    }
    public func unpair() { onUnpair?() }
    public func executeCommand(id: String) { onExecuteCommand?(id) }
    public func saveCommand(_ command: RemoteCommand) { onSaveCommand?(command) }
    public func deleteCommand(id: String) { onDeleteCommand?(id) }
    public func sendSMS(to addresses: [String], message: String, threadId: Int64?, subId: Int64? = nil) {
        onSendSMS?(addresses, message, threadId, subId)
    }

    /// The SIM to offer for a conversation: the one it last used, else the one
    /// the latest sent message went out on, else the first.
    func defaultSIM(for thread: SMSConversation?) -> Int64? {
        let ids = Set(sims.map(\.id))
        if let used = thread?.messages.last(where: { $0.subId.map(ids.contains) ?? false })?.subId {
            return used
        }
        let lastSent = smsThreads
            .flatMap(\.messages)
            .filter { $0.isOutgoing && ($0.subId.map(ids.contains) ?? false) }
            .max { $0.date < $1.date }
        return lastSent?.subId ?? sims.first?.id
    }
    /// The thread's people by name where the phone's contacts know them.
    func title(for thread: SMSConversation) -> String {
        guard !thread.addresses.isEmpty else { return thread.title }
        return thread.addresses.map { contacts.contact(for: $0)?.name ?? $0 }.joined(separator: ", ")
    }

    /// The contact photo for a one-to-one thread.
    func photo(for thread: SMSConversation) -> Data? {
        guard thread.addresses.count == 1, let address = thread.addresses.first else { return nil }
        return contacts.contact(for: address)?.photo
    }

    public func refreshMessages() { onRefreshMessages?() }
    public func refreshContacts() { onRefreshContacts?() }
    public func refreshPhotos() { onRefreshPhotos?() }
    public func startMessage(to number: String, name: String? = nil) {
        draftRecipient = (number, name)
        onStartMessageToContact?(number, name)
    }
    public func openThread(_ threadId: Int64) { onOpenThread?(threadId) }
    public func loadEarlierMessages(_ threadId: Int64) { onLoadEarlierMessages?(threadId) }
    public func setVolume(_ val: Float) { onSetVolume?(val) }
    public func playPauseMedia() { onMediaAction?("PlayPause") }
    public func nextMedia() { onMediaAction?("Next") }
    public func previousMedia() { onMediaAction?("Previous") }
    public func reply(to notification: PhoneNotification, text: String) { onReplyToNotification?(notification, text) }
    public func dismiss(_ notification: PhoneNotification) { onDismissNotification?(notification) }
}

#if DEBUG
// MARK: - Mocks for Previews

extension DeviceViewModel {
    public static func mockConnectedPhone() -> DeviceViewModel {
        let now = Date()
        let alex = SMSConversation(threadId: 101, addresses: ["Alex Rivera"], messages: [
            SMSMessage(body: "Did the slides come through?", addresses: ["Alex Rivera"], date: now.addingTimeInterval(-3600 * 26), type: 1, threadId: 101, read: true),
            SMSMessage(body: "Yep, opening them now", addresses: ["Alex Rivera"], date: now.addingTimeInterval(-3600 * 25), type: 2, threadId: 101, read: true),
            SMSMessage(body: "Are we still on for 4?", addresses: ["Alex Rivera"], date: now.addingTimeInterval(-240), type: 1, threadId: 101, read: false),
            SMSMessage(body: "Running ten minutes late, save me a seat", addresses: ["Alex Rivera"], date: now.addingTimeInterval(-60), type: 2, threadId: 101, read: true)
        ])
        let mom = SMSConversation(threadId: 102, addresses: ["Mom"], messages: [
            SMSMessage(body: "Call me when you land ✈️", addresses: ["Mom"], date: now.addingTimeInterval(-7200), type: 1, threadId: 102, read: true)
        ])
        let sam = SMSConversation(threadId: 103, addresses: ["Sam Chen"], messages: [
            SMSMessage(body: "Sending you the photos from Saturday", addresses: ["Sam Chen"], date: now.addingTimeInterval(-3600 * 30), type: 1, threadId: 103, read: true)
        ])

        var mockBook = ContactBook()
        mockBook.set(Contact(id: "c1", name: "Alex Rivera", numbers: ["+1 555 0101", "+1 555 0199"], emails: ["alex@example.com"]), for: "c1")
        mockBook.set(Contact(id: "c2", name: "Mom", numbers: ["+1 555 0102"]), for: "c2")
        mockBook.set(Contact(id: "c3", name: "Sam Chen", numbers: ["+1 555 0103"], emails: ["sam.chen@example.com"]), for: "c3")
        mockBook.set(Contact(id: "c4", name: "David Kim", numbers: ["+1 555 0104"]), for: "c4")
        mockBook.set(Contact(id: "c5", name: "Elena Rostova", numbers: ["+1 555 0105"], emails: ["elena@rostova.org"]), for: "c5")

        let phone = DeviceViewModel(
            id: "mock_phone",
            name: "Pixel 9 Pro",
            deviceType: .phone,
            status: .connected,
            batteryPercent: 82,
            isCharging: true,
            networkType: "5G",
            cellularSignalStrength: 3,
            volume: 0.6,
            nowPlayingTitle: "Midnight City",
            nowPlayingArtist: "M83",
            nowPlayingAlbum: "Hurry Up, We're Dreaming",
            nowPlayingIsPlaying: true,
            transfers: [
                TransferItem(deviceId: "mock_phone", deviceName: "Pixel 9 Pro", filename: "IMG_2041.HEIC", totalBytes: 3_420_000, transferredBytes: 2_100_000, direction: .incoming, status: .transferring, progress: 0.61),
                TransferItem(deviceId: "mock_phone", deviceName: "Pixel 9 Pro", filename: "Quarterly Report.pdf", totalBytes: 15_420_000, transferredBytes: 15_420_000, direction: .outgoing, status: .completed, progress: 1, timestamp: now.addingTimeInterval(-900)),
                TransferItem(deviceId: "mock_phone", deviceName: "Pixel 9 Pro", filename: "Boarding Pass.pdf", totalBytes: 820_000, transferredBytes: 820_000, direction: .incoming, status: .completed, progress: 1, timestamp: now.addingTimeInterval(-4000))
            ],
            smsThreads: [alex, mom, sam],
            commands: RemoteCommand.defaultCommands,
            notifications: [
                PhoneNotification(id: "n0", deviceId: "mock_phone", appName: "Messages", title: "Northwind", text: "739104 is your Northwind sign-in code. It expires in 10 minutes.", date: now.addingTimeInterval(-30), replyId: nil, isDismissable: true, code: "739104"),
                PhoneNotification(id: "n1", deviceId: "mock_phone", appName: "WhatsApp", title: "Alex Smith", text: "Are we meeting at 4 PM today?", date: now.addingTimeInterval(-120), replyId: "r1", isDismissable: true),
                PhoneNotification(id: "n2", deviceId: "mock_phone", appName: "Gmail", title: "Your order has shipped", text: "Arriving Thursday. Track your package for live updates.", date: now.addingTimeInterval(-1800), replyId: nil, isDismissable: true)
            ]
        )
        phone.contacts = mockBook
        phone.calls = [
            CallEntry(date: now.addingTimeInterval(-300), kind: .missed, number: "+1 555 0101"),
            CallEntry(date: now.addingTimeInterval(-7200), kind: .answered, number: "+1 555 0102")
        ]
        let gallery = [
            ("Mountain escape", "Camera"),
            ("Evening coast", "Camera"),
            ("City at dusk", "Camera"),
            ("Forest trail", "Camera"),
            ("Design notes", "Screenshots"),
            ("Blue hour", "Camera"),
            ("Sunday coffee", "Downloads"),
            ("Desert light", "Camera"),
            ("Travel itinerary", "Downloads"),
            ("Quiet lake", "Camera"),
            ("Cloud study", "Camera"),
            ("Abstract wallpaper", "Screenshots"),
            ("Weekend hike", "Camera"),
            ("Architecture", "Downloads"),
            ("Golden dunes", "Camera")
        ]
        phone.photos = gallery.enumerated().compactMap { index, item in
            let (title, folder) = item
            guard let url = Bundle.main.url(forResource: "PreviewPhoto-" + title, withExtension: "jpg") else { return nil }
            let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            return PhonePhoto(id: "demo-" + title, name: title + ".jpg", relativePath: folder + "/" + title + ".jpg",
                              fullPath: url.path, fileSize: Int64(size ?? 0),
                              modifiedDate: now.addingTimeInterval(Double(-index * 3600)), folder: folder)
        }
        phone.timeline = PlaybackTimeline(length: 244_000, position: 62_000, reportedAt: .now, canSeek: true)
        phone.onSeek = { [weak phone] position in
            phone?.timeline.position = position
            phone?.timeline.reportedAt = .now
        }
        phone.onSetVolume = { [weak phone] in phone?.volume = $0 }
        phone.canSetVolume = true
        phone.lanAddress = "192.168.0.157"
        phone.bluetoothAddress = "b0-d5-fb-ca-52-59"
        phone.sims = [PhoneSIM(id: 1, number: 1, networkType: "5G"), PhoneSIM(id: 2, number: 2, networkType: "4G")]
        return phone
    }

    public static func mockConnectedTablet() -> DeviceViewModel {
        DeviceViewModel(id: "mock_tablet", name: "Galaxy Tab S9", deviceType: .tablet, status: .connected, batteryPercent: 47, networkType: "Wi-Fi")
    }

    public static func mockAvailablePhone() -> DeviceViewModel {
        DeviceViewModel(id: "mock_available", name: "Nothing Phone (2)", deviceType: .phone, status: .available)
    }

    public static func mockOfflinePhone() -> DeviceViewModel {
        DeviceViewModel(id: "mock_offline", name: "OnePlus 12", deviceType: .phone, status: .offline, lastSeen: Date().addingTimeInterval(-3600 * 5))
    }
}
#endif
