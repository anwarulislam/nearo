//
//  DesignSystem.swift
//  Nearo
//
//  The few pieces the system doesn't provide. Everything else is a stock
//  control, a grouped Form, or a sidebar List, so the app follows the user's
//  appearance, accent colour, text size and accessibility settings for free.
//

import SwiftUI
import AppKit

// MARK: - Devices

/// A device's SF Symbol at the surrounding text or sidebar size. Accent when
/// connected, secondary otherwise.
struct DeviceSymbol: View {
    let type: DeviceType
    var isActive: Bool = true

    var body: some View {
        Image(systemName: type.systemImageName)
            .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .accessibilityHidden(true)
    }
}

enum FilePicker {
    /// Shows an open panel for choosing files to send. Returns an empty array on cancel.
    @MainActor
    static func chooseFiles(sendingTo deviceName: String) -> [URL] {
        let panel = sendPanel(for: deviceName)
        return panel.runModal() == .OK ? panel.urls : []
    }

    @MainActor
    static func sendPanel(for deviceName: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Send"
        panel.message = "Choose files to send to \(deviceName)"
        return panel
    }
}

// MARK: - Motion

enum MotionPreference {
    static let key = "nearo_reduce_motion"
}

private struct MotionPreferenceModifier: ViewModifier {
    @AppStorage(MotionPreference.key) private var reduceMotion = false

    func body(content: Content) -> some View {
        content.transaction { transaction in
            if reduceMotion {
                transaction.disablesAnimations = true
                transaction.animation = nil
            }
        }
    }
}

extension View {
    /// Applies the user's Nearo motion preference to this view and everything inside it.
    func nearoMotionPreference() -> some View {
        modifier(MotionPreferenceModifier())
    }
}
