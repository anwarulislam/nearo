import AppKit

enum WorkspaceAppearance: String, CaseIterable {
    case system, light, dark

    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum SettingsTab: String, CaseIterable {
    case general, themes, devices, files, permissions, about
}

/// Who made Nearo, shared with the app menu's About panel.
public enum NearoCredits {
    public static let author = "Anwarul Islam"
    public static let authorURL = URL(string: "https://github.com/anwarulislam")!
    public static let websiteURL = URL(string: "https://anwar.bd")!
    public static let sourceURL = URL(string: "https://github.com/anwarulislam/Nearo")!
    public static let issuesURL = URL(string: "https://github.com/anwarulislam/Nearo/issues")!

    public static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "Version \(short) (\(build))"
    }

    /// Credits for the standard About panel.
    public static var aboutPanelCredits: NSAttributedString {
        let text = NSMutableAttributedString(
            string: "Nearo — Native macOS Companion for Android\nCreated by \(author)\n",
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)]
        )
        text.append(NSAttributedString(
            string: "github.com/anwarulislam/Nearo • anwar.bd",
            attributes: [.link: sourceURL, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)]
        ))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }

    public static func showAboutPanel() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: aboutPanelCredits])
    }
}
