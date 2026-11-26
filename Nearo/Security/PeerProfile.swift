import Foundation

/// The native host retains its shipping identity and preferences. A foreground
/// host selects its own storage before constructing any transport objects.
public struct PeerProfile: @unchecked Sendable {
    let directory: URL
    let defaults: UserDefaults
    let importsLegacySettings: Bool
    let name: String?

    private static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Nearo", isDirectory: true)

    #if NEARO_FOREGROUND
    private nonisolated(unsafe) static var selected: PeerProfile?
    static var current: PeerProfile { selected! }

    public static func select(name: String) {
        precondition(selected == nil && !name.isEmpty && name.utf8.count <= 32 &&
                     name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
        selected = Self(directory: root.appendingPathComponent("Profiles").appendingPathComponent(name),
                        defaults: UserDefaults(suiteName: "com.nearo.foreground." + name)!,
                        importsLegacySettings: false, name: name)
    }
    #else
    static let current = Self(directory: root, defaults: .standard, importsLegacySettings: true, name: nil)
    #endif
}
