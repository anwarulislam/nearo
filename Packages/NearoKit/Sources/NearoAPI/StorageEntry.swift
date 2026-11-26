import Foundation

/// Paths use the phone's shared storage root as displayed to the user.
public struct StorageEntry: Codable, Equatable, Sendable {
    public let name: String
    public let path: String
    public let directory: Bool
    public let photo: Bool
    public let size: Int64
    public let modified: Date?

    public init(name: String, path: String, directory: Bool, photo: Bool, size: Int64, modified: Date?) {
        self.name = name
        self.path = path
        self.directory = directory
        self.photo = photo
        self.size = size
        self.modified = modified
    }
}
