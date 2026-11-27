import AppKit
import Observation

/// Transient phone events. A connected native client owns each panel's lifetime.
@Observable @MainActor
final class PresentationState {
    static let shared = PresentationState()
    var ringingDevice: String?
    var call: CallPresentation?
    var pointer: CGPoint?
    var pointerDate = Date.distantPast
}

struct CallPresentation: Codable, Equatable {
    let device: String
    let name: String
    let number: String?
    let isContact: Bool
    let deviceName: String
    let photo: Data?
    let phase: CallCard.Phase
}
