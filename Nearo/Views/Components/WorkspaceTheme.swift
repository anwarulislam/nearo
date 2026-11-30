import AppKit
import SwiftUI

enum WorkspaceTheme: String, CaseIterable {
    case nearo = "Nearo", codex = "Codex", ayu = "Ayu", catppuccin = "Catppuccin", dracula = "Dracula"
    case everforest = "Everforest", github = "GitHub", gruvbox = "Gruvbox", linear = "Linear"
    case nord = "Nord", rosePine = "Rose Pine", solarized = "Solarized", tokyoNight = "Tokyo Night"

    static let key = "workspaceTheme"
    static var saved: Self { UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .nearo }

    private static let palettes: [String: [String: [String: String]]] = PhoneCore.read("palettes", []) ?? [:]

    enum Role: String, CaseIterable {
        case background = "--bg", sidebar = "--side", toolbar = "--toolbar", panel = "--panel"
        case field = "--field", accent = "--blue", selection = "--blue-bg"
    }

    func rgb(_ role: Role, dark: Bool) -> Int {
        let value = webColors[dark ? "dark" : "light"]?[role.rawValue] ?? ""
        return Int(value.dropFirst(), radix: 16) ?? 0
    }

    func color(_ role: Role) -> Color {
        WorkspaceColor.adaptive(rgb(role, dark: false), rgb(role, dark: true))
    }

    // Menu icons sit on a white disc in both appearances.
    var badgeInk: Color { WorkspaceColor.adaptive(rgb(.accent, dark: false), rgb(.accent, dark: false)) }

    var webColors: [String: [String: String]] {
        Self.palettes[rawValue] ?? [:]
    }
}

extension EnvironmentValues {
    @Entry var workspaceTheme = WorkspaceTheme.nearo
}

struct WorkspacePaint: ShapeStyle {
    let role: WorkspaceTheme.Role
    func resolve(in environment: EnvironmentValues) -> Color { environment.workspaceTheme.color(role) }
}

/// Sample the desktop behind this window for the continuous frosted surface.
struct WorkspaceBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = WindowBlurView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private final class WindowBlurView: NSVisualEffectView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.isOpaque = false
        window?.backgroundColor = .clear
    }
}
