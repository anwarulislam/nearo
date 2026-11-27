// swift-tools-version: 6.0
import PackageDescription

let kit: Target.Dependency = .product(name: "NearoKit", package: "NearoKit")
let appPlugins = [
    "BatteryPlugin", "ClipboardPlugin", "ConnectivityReportPlugin", "ContactsPlugin",
    "FindMyPhonePlugin", "LockDevicePlugin", "MacMediaPlugin", "MacVolumePlugin",
    "MediaControlPlugin", "MousepadPlugin", "NativeNotificationFilter", "NotificationImages",
    "NotificationPlugin", "PingPlugin", "PresenterPlugin", "RemoteVolumePlugin",
    "RunCommandPlugin", "SMSPlugin", "SharePlugin", "TelephonyPlugin"
].map { "Plugins/" + $0 + ".swift" }
let appServices = [
    "AwayLock", "BluetoothCallHistory", "CallCard", "CallMediaPauser",
    "HandsetPreview", "MacBattery", "MacRinger", "NativePhotos",
    "NearoService", "NearoService+DeviceAccess", "NowPlayingReader", "OneTimeCode",
    "PhotoLibraryService", "ShareInbox", "SystemAudio"
].map { "Services/" + $0 + ".swift" }

let package = Package(
    name: "NearoHost",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "nearod", targets: ["nearod"]), .executable(name: "nearo", targets: ["nearo"])],
    dependencies: [.package(path: "Packages/NearoKit")],
    targets: [
        .target(name: "NearoPeer", dependencies: [kit], path: "Nearo",
                exclude: ["AppPresence.swift", "Assets.xcassets", "Controls", "Files/ADBTransport.swift", "Files/NFS", "Files/PhoneFilesController.swift", "Files/ReceiveFolder.swift", "Info.plist", "Input",
                          "NearoApp.swift", "Preview Content", "Resources", "Updates", "Views",
                          "ViewModels", "Web", "Network/BluetoothService.swift", "Network/PayloadTransfer.swift",
                          "Network/TailscaleDiscovery.swift", "Models/CallHistory.swift", "Models/ContactBook.swift",
                          "Models/PhoneSIM.swift", "Models/RemoteCommand.swift",
                          "Models/SMSConversation.swift", "Models/SMSMessage.swift", "Models/TransferItem.swift"] + appPlugins + appServices,
                sources: ["Models", "Network", "Security", "Utils", "Files/RemoteFile.swift", "Files/SSH",
                          "Files/PhoneFileTransport.swift", "Files/PeerFileSession.swift", "Plugins/PluginProtocol.swift",
                          "Plugins/SftpPlugin.swift", "Services/PhotoSource.swift", "Services/PhotoThumbnailService.swift",
                          "Services/PhotosScanner.swift"],
                swiftSettings: [.define("NEARO_FOREGROUND"), .swiftLanguageMode(.v5)]),
        .target(name: "HTTPWire", path: "Nearo/Web",
                exclude: ["ApacheSetup.swift", "WebAccess.swift", "WebWorkspace.swift", "NearoWeb.html", "NearoWeb.js", "NearoWeb.css"],
                sources: ["HTTPWire.swift"]),
        .target(name: "LocalControl", dependencies: [kit], path: "Headless/LocalControl"),
        .executableTarget(name: "nearod", dependencies: ["NearoPeer", "LocalControl", "HTTPWire", kit],
                          path: "Headless/nearod", resources: [.copy("Console")]),
        .executableTarget(name: "nearo", dependencies: ["LocalControl"], path: "Headless/nearo")
    ]
)
