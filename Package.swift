// swift-tools-version: 6.0
import PackageDescription

let kit: Target.Dependency = .product(name: "NearoKit", package: "NearoKit")
let package = Package(
    name: "NearoHost",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "nearod", targets: ["nearod"]), .executable(name: "nearo", targets: ["nearo"])],
    dependencies: [.package(path: "Packages/NearoKit")],
    targets: [
        .target(name: "NearoPeer", dependencies: [kit], path: "Nearo",
                exclude: ["AppPresence.swift", "Assets.xcassets", "Controls", "Files", "Info.plist", "Input",
                          "NearoApp.swift", "Plugins", "Preview Content", "Resources", "Services", "Updates", "Views",
                          "ViewModels", "Web", "Network/BluetoothService.swift", "Network/PayloadTransfer.swift",
                          "Network/TailscaleDiscovery.swift", "Models/CallHistory.swift", "Models/ContactBook.swift",
                          "Models/PhonePhoto.swift", "Models/PhoneSIM.swift", "Models/RemoteCommand.swift",
                          "Models/SMSConversation.swift", "Models/SMSMessage.swift", "Models/TransferItem.swift"],
                sources: ["Models", "Network", "Security", "Utils"],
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
