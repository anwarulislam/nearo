import UserNotifications
import Foundation
import NearoAPI

/// Values crossing the local socket. Selection, drafts, windows and callbacks stay in the client.
struct WorkspaceSnapshot: Codable {
    let devices: [WorkspaceDevice]
    let ringing: String?
    let call: CallPresentation?
    let update: UpdateSnapshot
    let incoming: PairRequestViewModel?
    let settings: RuntimeSettings
    let drives: DriveSnapshot
    let web: BrowserStatus
}

struct WorkspaceDevice: Codable {
    let id: String
    let name: String
    let deviceType: DeviceType
    let status: DeviceStatus
    let lastSeen: Date?
    let batteryPercent: Int?
    let isCharging: Bool
    let networkType: String?
    let cellularSignalStrength: Int?
    let sims: [PhoneSIM]
    let volume: Float
    let isMuted: Bool
    let timeline: PlaybackTimeline
    let nowPlayingTitle: String?
    let nowPlayingArtist: String?
    let nowPlayingAlbum: String?
    let nowPlayingIsPlaying: Bool
    let transfers: [TransferItem]
    let smsThreads: [SMSConversation]
    let contacts: ContactBook
    let calls: [CallEntry]
    let isSyncingCalls: Bool
    let callSyncMessage: String?
    let photos: [PhonePhoto]
    let isLoadingPhotos: Bool
    let commands: [RemoteCommand]
    let notifications: [PhoneNotification]
    let isAwaitingPairing: Bool
    let pairingVerificationCode: String?
    let canLock: Bool
    let canSetVolume: Bool
    let isViaTailscale: Bool
    let isViaBluetooth: Bool
    let lanAddress: String?
    let bluetoothAddress: String?
    let artwork: Data?
    let supportsInput: Bool
    let supportsCallSync: Bool
    let clock: HandsetClock?
    let wallpaper: Data?

    init(_ device: DeviceViewModel) {
        id = device.id
        name = device.name
        deviceType = device.deviceType
        status = device.status
        lastSeen = device.lastSeen
        batteryPercent = device.batteryPercent
        isCharging = device.isCharging
        networkType = device.networkType
        cellularSignalStrength = device.cellularSignalStrength
        sims = device.sims
        volume = device.volume
        isMuted = device.isMuted
        timeline = device.timeline
        nowPlayingTitle = device.nowPlayingTitle
        nowPlayingArtist = device.nowPlayingArtist
        nowPlayingAlbum = device.nowPlayingAlbum
        nowPlayingIsPlaying = device.nowPlayingIsPlaying
        transfers = device.transfers
        smsThreads = device.smsThreads
        contacts = device.contacts
        calls = device.calls
        isSyncingCalls = device.isSyncingCalls
        callSyncMessage = device.callSyncMessage
        photos = device.photos
        isLoadingPhotos = device.isLoadingPhotos
        commands = device.commands
        notifications = device.notifications
        isAwaitingPairing = device.isAwaitingPairing
        pairingVerificationCode = device.pairingVerificationCode
        canLock = device.canLock
        canSetVolume = device.canSetVolume
        isViaTailscale = device.isViaTailscale
        isViaBluetooth = device.isViaBluetooth
        lanAddress = device.lanAddress
        bluetoothAddress = device.bluetoothAddress
        artwork = device.albumArtData
        supportsInput = device.onRemoteInput != nil
        supportsCallSync = device.onSyncCalls != nil
        clock = device.handset.clock
        wallpaper = device.handset.jpeg
    }

    func apply(to device: DeviceViewModel) {
        if device.name != name { device.name = name }
        if device.deviceType != deviceType { device.deviceType = deviceType }
        if device.status != status { device.status = status }
        if device.lastSeen != lastSeen { device.lastSeen = lastSeen }
        if device.batteryPercent != batteryPercent { device.batteryPercent = batteryPercent }
        if device.isCharging != isCharging { device.isCharging = isCharging }
        if device.networkType != networkType { device.networkType = networkType }
        if device.cellularSignalStrength != cellularSignalStrength { device.cellularSignalStrength = cellularSignalStrength }
        if device.sims != sims { device.sims = sims }
        if device.volume != volume { device.volume = volume }
        if device.isMuted != isMuted { device.isMuted = isMuted }
        if device.timeline != timeline { device.timeline = timeline }
        if device.nowPlayingTitle != nowPlayingTitle { device.nowPlayingTitle = nowPlayingTitle }
        if device.nowPlayingArtist != nowPlayingArtist { device.nowPlayingArtist = nowPlayingArtist }
        if device.nowPlayingAlbum != nowPlayingAlbum { device.nowPlayingAlbum = nowPlayingAlbum }
        if device.nowPlayingIsPlaying != nowPlayingIsPlaying { device.nowPlayingIsPlaying = nowPlayingIsPlaying }
        if device.transfers != transfers { device.transfers = transfers }
        if device.smsThreads != smsThreads { device.smsThreads = smsThreads }
        if device.contacts != contacts { device.contacts = contacts }
        if device.calls != calls { device.calls = calls }
        if device.isSyncingCalls != isSyncingCalls { device.isSyncingCalls = isSyncingCalls }
        if device.callSyncMessage != callSyncMessage { device.callSyncMessage = callSyncMessage }
        if device.photos != photos { device.photos = photos }
        if device.isLoadingPhotos != isLoadingPhotos { device.isLoadingPhotos = isLoadingPhotos }
        if device.commands != commands { device.commands = commands }
        if device.notifications != notifications { device.notifications = notifications }
        if device.isAwaitingPairing != isAwaitingPairing { device.isAwaitingPairing = isAwaitingPairing }
        if device.pairingVerificationCode != pairingVerificationCode { device.pairingVerificationCode = pairingVerificationCode }
        if device.canLock != canLock { device.canLock = canLock }
        if device.canSetVolume != canSetVolume { device.canSetVolume = canSetVolume }
        if device.isViaTailscale != isViaTailscale { device.isViaTailscale = isViaTailscale }
        if device.isViaBluetooth != isViaBluetooth { device.isViaBluetooth = isViaBluetooth }
        if device.lanAddress != lanAddress { device.lanAddress = lanAddress }
        if device.bluetoothAddress != bluetoothAddress { device.bluetoothAddress = bluetoothAddress }
        device.setAlbumArt(artwork)
        device.handset.applyRemote(clock: clock, wallpaper: wallpaper)
    }
}

struct DriveSnapshot: Codable {
    let enabled: Bool
    let mounts: [String: URL]
    let mounting: Set<String>
    let ejected: Set<String>
    let adbProblems: [String: String]
    let errors: [String: String]

    init(_ drives: PhoneFilesController) {
        enabled = drives.isEnabled
        mounts = Dictionary(uniqueKeysWithValues: drives.mountedDevices.compactMap { id in
            drives.mountedURL(for: id).map { (id, $0) }
        })
        mounting = drives.mountingDevices
        ejected = drives.ejectedDevices
        adbProblems = drives.adbProblem
        errors = drives.mountError
    }
}

struct BrowserStatus: Codable {
    let enabled: Bool
    let link: URL?
    let ip: URL?
    let problem: String?
    let apacheProblem: String?
    let configuring: Bool

    init(_ web: WebAccess) {
        enabled = web.enabled
        link = web.link
        ip = web.ipAddress
        problem = web.problem
        apacheProblem = web.apacheProblem
        configuring = web.configuringApache
    }
}

struct RuntimeSettings: Codable {
    let name: String
    let identity: String
    let fingerprint: String
    let port: Int
    let paired: [PairedDevice]
    let tailscale: TailscaleStatus
    let tailscaleEnabled: Bool
    let bluetoothEnabled: Bool
    let localBluetoothAddress: String?
    let bluetoothDevices: [String: String]
    let bluetoothStatus: String
    let accessibility: Bool
    let notifications: Int
    let launchAtLogin: Bool

    init(_ settings: SettingsViewModel) {
        name = settings.deviceName
        identity = settings.deviceId
        fingerprint = settings.certificateFingerprint
        port = settings.listeningPort
        paired = settings.pairedDevices
        tailscale = settings.tailscaleStatus
        tailscaleEnabled = settings.isTailscaleDiscoveryEnabled
        bluetoothEnabled = settings.isBluetoothEnabled
        localBluetoothAddress = settings.localBluetoothAddress
        bluetoothDevices = settings.pairedBluetoothDevices
        bluetoothStatus = settings.bluetoothStatusText
        accessibility = settings.isAccessibilityTrusted
        notifications = settings.notificationAuthStatus.rawValue
        launchAtLogin = settings.launchAtLogin
    }

    func apply(to settings: SettingsViewModel) {
        settings.applyingRemote = true
        defer { settings.applyingRemote = false }
        settings.deviceName = name
        settings.deviceId = identity
        settings.certificateFingerprint = fingerprint
        settings.remotePort = port
        settings.pairedDevices = paired
        settings.tailscaleStatus = tailscale
        settings.isTailscaleDiscoveryEnabled = tailscaleEnabled
        settings.isBluetoothEnabled = bluetoothEnabled
        settings.localBluetoothAddress = localBluetoothAddress
        settings.pairedBluetoothDevices = bluetoothDevices
        settings.bluetoothStatusText = bluetoothStatus
        settings.isAccessibilityTrusted = accessibility
        settings.notificationAuthStatus = .init(rawValue: notifications) ?? .notDetermined
        settings.launchAtLogin = launchAtLogin
    }
}

struct UpdateSnapshot: Codable {
    let state: UpdateController.State
    let release: AvailableRelease?
    let lastChecked: Date?
    let automatic: Bool
}
