//
//  Glass.swift
//  Nearo
//
//  Nearo's surface language: Liquid Glass on macOS 26, the system's
//  translucent materials on macOS 15, same shapes and spacing on both.
//  Glass is used for things that float over content (panels, round buttons,
//  status pills), never as a fill for whole screens.
//

import SwiftUI

extension View {
    /// A floating panel: Liquid Glass, or a thick material with a hairline edge.
    @ViewBuilder
    func glassPanel(radius: CGFloat = 20) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: radius, style: .continuous))
        } else {
            self
                .background(.regularMaterial, in: .rect(cornerRadius: radius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
        }
    }

    /// A text field's capsule: glass on macOS 26, a soft fill before.
    @ViewBuilder
    func glassCapsule() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: .capsule)
        } else {
            self
                .background(.quaternary.opacity(0.7), in: .capsule)
        }
    }


}

/// A round glass button with a symbol, and optionally a caption under it.
struct GlassCircleButton: View {
    let title: String
    let systemImage: String
    var showsTitle = true
    var size: CGFloat = 44
    var isProminent = false
    let action: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            button
            if showsTitle {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .help(title)
    }

    @ViewBuilder
    private var button: some View {
        let label = Image(systemName: systemImage)
            .symbolRenderingMode(.hierarchical)
            .font(.system(size: size * 0.38, weight: .medium))
            .frame(width: size, height: size)
            .contentShape(.circle)
            .accessibilityLabel(title)

        if #available(macOS 26.0, *) {
            if isProminent {
                Button(action: action) { label }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
            } else {
                Button(action: action) { label }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
            }
        } else {
            Button(action: action) { label }
                .buttonStyle(.plain)
                .foregroundStyle(isProminent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(isProminent ? AnyShapeStyle(.tint) : AnyShapeStyle(.regularMaterial), in: .circle)
                .overlay(Circle().strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
        }
    }
}

enum DeviceSymbols {
    /// A battery symbol for a level, with a bolt while charging.
    static func battery(_ percent: Int, charging: Bool) -> String {
        if charging { return "battery.100percent.bolt" }
        switch percent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}
